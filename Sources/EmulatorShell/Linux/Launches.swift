import CGtk
import Foundation

// `emulator-shell <avd> [emulator arguments…]`, which is also how the SDK forwarder hands over launches from Android
// Studio and Flutter. The app is one process, so the command is another that hands the device to it, starting it first
// if need be, and stays for as long as the emulator runs: launchers watch it as they would the emulator. Its end by
// Ctrl+C or a signal stops the emulator, and closing the device's window does too, as with the emulator's own window.

/// The command's side.
@MainActor
enum LaunchCommand {
    static let usage = """
    用法：emulator-shell                     打开设备管理器
          emulator-shell <AVD> [模拟器参数…]  启动模拟器并打开它的窗口；关闭窗口或按 Ctrl+C 会停止它
    """

    static func run(_ avd: String, _ arguments: [String]) -> Never {
        // Scripts start their background commands with this ignored, which the emulator does not go by either.
        signal(SIGINT, SIG_DFL)
        var app = reach()
        if app == nil {
            do { try startApp() } catch { fail("无法启动 Emulator Shell：\(error.localizedDescription)") }
            let deadline = Date().addingTimeInterval(15)
            while app == nil, Date() < deadline {
                usleep(100_000)
                app = reach()
            }
        }
        guard let app, let bus = g_application_get_dbus_connection(app), let name = g_dbus_connection_get_unique_name(bus) else {
            fail("无法打开 Emulator Shell：需要已登录的图形桌面。")
        }
        // The app sees by the name on the bus when this process ends.
        var argv = ([CommandLine.arguments[0], String(cString: name), avd] + arguments).map { strdup($0) }
        exit(g_application_run(app, Int32(argv.count), &argv))
    }

    /// The running app, for handing it a command; nil if there is none.
    private static func reach() -> UnsafeMutablePointer<GApplication>? {
        let app = g_application_new(App.id, es_application_flags(1))!
        if g_application_register(app, nil, nil) != 0 { return app }
        g_object_unref(app)
        return nil
    }

    /// In a session of its own, as it outlives this process and the terminal.
    private static func startApp() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/setsid")
        process.arguments = [EmulatorForwarder.appPath, App.asService]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.runWithSignals()
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}

/// The app's side: a command that waits for the emulator it started.
@MainActor
final class Launch {
    private var line: UnsafeMutableRawPointer?
    private var watch: guint = 0
    /// Its window was closed or the command ended, maybe before the emulator could be told to stop.
    var leaving = false
    /// The AVD, should its list lose it meanwhile.
    var avd: Avd?
    private var onGone: (() -> Void)?

    /// `sender` is the command's name on the bus.
    init(_ line: UnsafeMutableRawPointer, from sender: String) {
        self.line = g_object_ref(line)
        watch = g_bus_watch_name(G_BUS_TYPE_SESSION, sender, GBusNameWatcherFlags(rawValue: 0), nil, { _, _, data in
            MainActor.assumeIsolated { Unmanaged<Launch>.fromOpaque(data!).takeUnretainedValue().onGone?() }
        }, Unmanaged.passRetained(self).toOpaque(), { Unmanaged<Launch>.fromOpaque($0!).release() })
    }

    func whenGone(_ run: @escaping () -> Void) { onGone = run }

    /// Lets the command end, with an error if there was a problem.
    func end(_ problem: String? = nil) {
        guard let line else { return }
        self.line = nil
        onGone = nil
        if let problem { es_command_line_fail(line, problem) }
        g_object_unref(line)
        g_bus_unwatch_name(watch)
    }
}

extension MainWindow {
    /// Starts and shows the AVD a command asks for, or only shows it if it runs already.
    func open(_ id: String, _ arguments: [String], for launch: Launch) {
        // It may have been made since.
        manager.reload()
        guard let avd = manager.avds.first(where: { $0.id == id }) else {
            let names = manager.avds.map(\.id).joined(separator: "、")
            launch.end("没有名为 \(id) 的模拟器。" + (names.isEmpty ? "" : "现有的：\(names)"))
            return App.shared.quitIfUnused()
        }
        if manager.status(of: avd) == .stopping || shown.launched[id]?.leaving == true { return wait(for: avd, arguments, launch) }
        guard manager.status(of: avd).isStopped else {
            launch.end()
            visited.insert(id)
            return open(avd)
        }
        guard manager.start(avd, extraArguments: EmulatorForwarder.forwardable(arguments)) else {
            // The app shows it too, as a launcher may keep it to itself.
            return launch.end(manager.errorMessage)
        }
        shown.launched[id] = launch
        launch.whenGone { [weak self] in self?.leave(id) }
        mirror(avd)
    }

    /// The emulator is still saving its state from the last time.
    private func wait(for avd: Avd, _ arguments: [String], _ launch: Launch) {
        waiting += 1
        Task {
            let deadline = Date().addingTimeInterval(TimeInterval(EmulatorProcess.shutdownTimeout + 20))
            while shown.launched[avd.id] != nil || !manager.status(of: avd).isStopped, Date() < deadline { try? await Task.pause(for: .milliseconds(300)) }
            waiting -= 1
            guard manager.status(of: avd).isStopped else {
                launch.end("“\(avd.name)”还没有关机，请稍后再试。")
                return App.shared.quitIfUnused()
            }
            open(avd.id, arguments, for: launch)
        }
    }

    /// Whether something opened by a command keeps the app there without its main window.
    var isNeeded: Bool { waiting > 0 || !shown.launched.isEmpty || visited.contains { mirror(of: "local:\($0)") != nil } }

    /// A device's window has closed.
    func left(_ target: String) {
        guard target.hasPrefix("local:") else { return }
        let id = String(target.dropFirst("local:".count))
        visited.remove(id)
        if shown.launched[id] != nil { leave(id) } else { App.shared.quitIfUnused() }
    }

    private func leave(_ id: String) {
        shown.launched[id]?.leaving = true
        followLaunches()
    }

    /// Stops the emulators whose command or window is gone, and lets the commands end whose emulator has. Run anew
    /// whenever an emulator's state changes.
    func followLaunches() {
        for (id, launch) in shown.launched {
            guard let avd = manager.avds.first(where: { $0.id == id }) ?? launch.avd else { continue }
            launch.avd = avd
            let status = manager.status(of: avd), restarting = manager.isRestarting(id)
            if status.isStopped, !restarting {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard self.shown.launched[id] === launch, self.manager.status(of: avd).isStopped else { return }
                        self.shown.launched[id] = nil
                        launch.end(self.manager.startFailures[id])
                        App.shared.quitIfUnused()
                    }
                }
            } else if launch.leaving, case .external = status {
                DispatchQueue.main.async { MainActor.assumeIsolated { self.manager.stop(avd) } }
            }
        }
    }

    // MARK: - SDK forwarder

    private static let forwarderWantedKey = "forwarderWanted"

    func showForwarder() {
        if case .installed = EmulatorForwarder.state {
            alert("Android Studio 等工具正在使用 Emulator Shell",
                  "关闭后，它们会重新启动 SDK 自带的模拟器：emulator.real 会改回原来的名字。",
                  [("close", "取消", ADW_RESPONSE_DEFAULT), ("yes", "关闭并恢复原样", ADW_RESPONSE_DESTRUCTIVE)]) { [weak self] in
                guard $0 == "yes", self?.perform("恢复 SDK 原来的模拟器", { try EmulatorForwarder.uninstall() }) == true else { return }
                UserDefaults.keep(false, forKey: Self.forwarderWantedKey)
            }
            return
        }
        alert("让 Android Studio 等工具使用 Emulator Shell？", """
        Android Studio、Flutter 和 android 命令行都直接运行 SDK 里的 emulator/emulator。这会把它换成一个转发脚本：\
        启动设备时打开 Emulator Shell，其他用途（列出 AVD、查版本、Gradle 的无窗口测试）仍交给原来的模拟器，它会改名为 emulator.real。

        Android Studio 里还要关掉 Settings › Tools › Emulator ›「Launch in the Running Devices tool window」。\
        SDK 更新模拟器后需要重新开启；随时可以在这里关闭，恢复原样。
        """, [("close", "取消", ADW_RESPONSE_DEFAULT), ("yes", "开启", ADW_RESPONSE_SUGGESTED)]) { [weak self] in
            guard $0 == "yes", self?.perform("开启转发", { try EmulatorForwarder.install() }) == true else { return }
            UserDefaults.keep(true, forKey: Self.forwarderWantedKey)
        }
    }

    /// On opening the manager: an SDK update replaces the forwarder with a new emulator, and another build of the app
    /// leaves it pointing at a stale path or running an older script.
    func checkForwarder() {
        switch EmulatorForwarder.state {
        case .replacedBySdkUpdate where UserDefaults.standard.bool(forKey: Self.forwarderWantedKey):
            alert("SDK 更新替换了模拟器转发", "Android Studio 等工具现在会启动 SDK 自带的模拟器。要重新让它们使用 Emulator Shell 吗？",
                  [("close", "不用了", ADW_RESPONSE_DEFAULT), ("yes", "重新开启", ADW_RESPONSE_SUGGESTED)]) { [weak self] in
                if $0 == "yes" {
                    _ = self?.perform("重新开启转发") { try EmulatorForwarder.install() }
                } else {
                    UserDefaults.keep(false, forKey: Self.forwarderWantedKey)
                }
            }
        case .installed where EmulatorForwarder.isOutdated:
            _ = perform("更新转发脚本") { try EmulatorForwarder.install() }
        default:
            break
        }
    }

    private func perform(_ action: String, _ body: () throws -> Void) -> Bool {
        do {
            try body()
            return true
        } catch {
            Log.error("\(action): \(error)")
            manager.errorMessage = "\(action)失败：\(error.localizedDescription)"
            return false
        }
    }
}
