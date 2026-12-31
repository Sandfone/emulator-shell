import AppKit
import Observation

/// The hosts the user added, each with its connection.
@MainActor
@Observable
final class RemoteHostStore {
    private(set) var links: [RemoteHostLink] = []
    @ObservationIgnored private let phones: PhysicalDeviceStore
    @ObservationIgnored private var started = false
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    /// Shown as the manager's alert.
    @ObservationIgnored var onError: ((String) -> Void)?

    private static let key = "remoteHosts"

    init(phones: PhysicalDeviceStore) {
        self.phones = phones
        let saved = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([RemoteHost].self, from: $0) } ?? []
        links = saved.map(makeLink)
    }

    private func makeLink(_ host: RemoteHost) -> RemoteHostLink {
        let link = RemoteHostLink(host: host, phones: phones)
        link.onError = { [weak self] in self?.onError?($0) }
        return link
    }

    /// Connects to the hosts, once: when the manager opens, as an app opened for a single device needs none.
    func start() {
        guard !started else { return }
        started = true
        RemoteShell.closeOrphans()
        links.forEach { $0.start() }
        // The orphans' forwards are gone, but adb still lists what it reached through them.
        Task { [phones] in
            try? await Task.pause(for: .seconds(2))
            phones.disconnectStale(ports: RemoteDevices.ports)
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.links.forEach { $0.reconnect() } }
        }
    }

    /// Adds the host, or replaces the one it is an edited version of.
    func save(_ host: RemoteHost) {
        if let index = links.firstIndex(where: { $0.host.id == host.id }) {
            guard links[index].host != host else { return }
            links[index].stop()
            links[index] = makeLink(host)
            if started { links[index].start() }
        } else {
            let link = makeLink(host)
            links.append(link)
            if started { link.start() }
        }
        persist()
    }

    /// Its emulators keep running.
    func remove(_ id: RemoteHost.ID) {
        guard let index = links.firstIndex(where: { $0.host.id == id }) else { return }
        links[index].stop()
        links.remove(at: index)
        persist()
    }

    private func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(links.map(\.host)), forKey: Self.key)
    }

    /// Quitting: the connections end, the emulators keep running.
    func shutdown() { links.forEach { $0.stop() } }

    func link(tag: String?) -> RemoteHostLink? { links.first { $0.tag == tag } }

    /// The remote emulator a sidebar selection stands for.
    func emulator(tag: String?) -> (link: RemoteHostLink, avd: RemoteAvd)? {
        guard let tag, tag.hasPrefix(RemoteDevices.idPrefix) else { return nil }
        for link in links {
            if let avd = link.avds.first(where: { link.deviceId($0.id) == tag }) { return (link, avd) }
        }
        return nil
    }
}

/// One host: its SSH connection, kept open and made again when it drops, what runs there, and the port forward
/// and adb connection of each running emulator. adb on this Mac then has the emulator as any network device, so it
/// is mirrored, installed to and debugged like one.
@MainActor
@Observable
final class RemoteHostLink {
    enum State: Equatable {
        case connecting, online
        /// `retrying`: it tries again by itself, unlike after a refused login.
        case failed(String, retrying: Bool)
    }

    enum EmulatorState: Equatable {
        case stopped, starting, running, stopping
        /// The host cannot be reached.
        case unknown
    }

    let host: RemoteHost
    private(set) var state: State = .connecting
    private(set) var facts = RemoteScripts.Facts()
    private(set) var avds: [RemoteAvd] = []
    private(set) var running: [String: RemoteScripts.Running] = [:]
    /// Emulators asked to start or stop, and when.
    private(set) var starting: [String: Date] = [:]
    private(set) var stopping: [String: Date] = [:]
    @ObservationIgnored var onError: ((String) -> Void)?

    @ObservationIgnored private let phones: PhysicalDeviceStore
    @ObservationIgnored private var shell: RemoteShell?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Ends the current wait: something was started, or the user asked to reconnect.
    @ObservationIgnored private var hurry = false
    /// The local port of each AVD, the same for as long as the app runs, so adb's serial stays too.
    @ObservationIgnored private var localPorts: [String: Int] = [:]
    /// The host's adb port each AVD's local port leads to now.
    @ObservationIgnored private var forwards: [String: Int] = [:]
    @ObservationIgnored private var connecting: Set<String> = []
    /// Emulators being killed for not reacting to a stop, or for hanging as they start.
    @ObservationIgnored private var killed: Set<String> = []

    /// Local ports in use by any host's emulators.
    /// Clear of 5555–5585, where adb looks for emulators by itself, and of scrcpy's ports.
    private static let startTimeout: TimeInterval = 180
    /// The emulator gives itself 20 s to shut down before it ends itself.
    private static let stopTimeout: TimeInterval = 30

    init(host: RemoteHost, phones: PhysicalDeviceStore) {
        self.host = host
        self.phones = phones
    }

    /// The sidebar tag of the host's own row.
    var tag: String { "host:\(host.id.uuidString)" }
    /// The id of an emulator, here and as a device in `PhysicalDeviceStore`.
    func deviceId(_ avd: String) -> String { "\(RemoteDevices.idPrefix)\(host.id.uuidString)/\(avd)" }

    func state(of avd: String) -> EmulatorState {
        guard state == .online else { return .unknown }
        if stopping[avd] != nil { return .stopping }
        if starting[avd] != nil { return .starting }
        return running[avd].map { $0.booted ? .running : .starting } ?? .stopped
    }

    /// Why emulators cannot start on this host, and the command that helps, if one does.
    var problem: (text: String, command: String?)? {
        guard state == .online else { return nil }
        if facts.os != "Linux" { return ("只支持 Linux 主机，这台是 \(facts.os)。", nil) }
        if facts.sdk == nil { return ("没有找到 Android 模拟器。如果 SDK 不在 ~/Android/Sdk，在“编辑”里填写它的路径。", nil) }
        switch facts.kvm {
        case .missing: return ("主机没有开启硬件虚拟化（/dev/kvm 不存在）。在 BIOS 里打开虚拟化后再试。", nil)
        case .denied:
            return ("SSH 登录的用户没有硬件虚拟化（KVM）权限，模拟器启动不了。在终端运行下面的命令，再点“重新连接”。",
                    "ssh -t \(host.sshArguments.joined(separator: " ")) 'sudo gpasswd -a \"$USER\" kvm'")
        case .ok: break
        }
        if facts.display == nil { return ("主机上没有登录桌面，模拟器用不了显卡。先在主机上登录一次桌面。", nil) }
        return nil
    }

    // MARK: - Connection

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled { await self?.step() }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        shell?.onClose = nil
        shell?.close()
        shell = nil
        forwards = [:]
        for (avd, port) in localPorts {
            phones.setRemote(nil, serial: Self.serial(port))
            RemoteDevices.takenPorts.remove(port)
            phones.closeSession(deviceId(avd))
            // Not awaited: the app may be quitting. Otherwise adb keeps listing the device as offline.
            Adb.disconnectLater(Self.serial(port))
        }
        localPorts = [:]
    }

    /// Logs in anew, also to pick up a group the user was just added to.
    func reconnect() {
        dropped()
        state = .connecting
        hurry = true
    }

    private static func serial(_ port: Int) -> String { "127.0.0.1:\(port)" }

    private var failures = 0

    private func step() async {
        if shell == nil {
            let shell = RemoteShell(host: host)
            shell.onClose = { [weak self, weak shell] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let shell, self.shell === shell else { return }
                        Log.info("\(self.host.destination): the SSH connection ended")
                        self.dropped()
                        self.state = .connecting
                        self.hurry = true
                    }
                }
            }
            do {
                try await shell.open()
                guard !Task.isCancelled else { return shell.close() }
                self.shell = shell
                failures = 0
                Log.info("\(host.destination): connected over SSH")
            } catch {
                guard !Task.isCancelled else { return }
                let retrying = (error as? RemoteShell.ConnectionError)?.needsUser != true
                state = .failed(error.localizedDescription, retrying: retrying)
                failures += 1
                await wait(retrying ? [3, 5, 10, 20, 30][min(failures - 1, 4)] : .infinity)
                return
            }
        }
        guard let shell else { return }
        do {
            let report = try RemoteScripts.parse(try await shell.run(RemoteScripts.poll(host)))
            guard self.shell === shell, !Task.isCancelled else { return }
            failures = 0
            await apply(report, shell: shell)
        } catch {
            guard self.shell === shell, !Task.isCancelled else { return }
            Log.error("\(host.destination): \(error.localizedDescription)")
            failures += 1
            // Once may be a moment without network, which ssh itself gives 15 s.
            if failures >= 2 {
                dropped()
                state = .failed("主机没有响应。", retrying: true)
            }
        }
        await wait(starting.isEmpty && stopping.isEmpty ? 4 : 1.5)
    }

    private func wait(_ seconds: Double) async {
        let end = Date().addingTimeInterval(min(seconds, 1e9))
        while Date() < end, !hurry, !Task.isCancelled { try? await Task.pause(for: .milliseconds(200)) }
        hurry = false
    }

    /// The connection is gone, and with it the forwards. adb would keep the devices, offline, and refuse to
    /// connect to them again.
    private func dropped() {
        shell?.onClose = nil
        shell?.close()
        shell = nil
        for avd in forwards.keys { if let port = localPorts[avd] { Adb.disconnectLater(Self.serial(port)) } }
        forwards = [:]
    }

    // MARK: - State

    private func apply(_ report: RemoteScripts.Report, shell: RemoteShell) async {
        if facts != report.facts { facts = report.facts }
        if avds != report.avds { avds = report.avds }
        if running != report.running { running = report.running }
        if state != .online { state = .online }

        for (avd, since) in starting {
            let name = self.name(avd)
            if let emulator = report.running[avd] {
                if emulator.stuck {
                    starting[avd] = nil
                    kill(avd)
                    onError?("“\(name)”启动失败：模拟器用不了主机的显卡。确认主机已登录桌面，再试一次。日志在主机的 ~/.cache/emulator-shell/\(avd).log。")
                } else if emulator.booted {
                    starting[avd] = nil
                    Log.info("\(host.destination): \(avd) booted in \(Int(-since.timeIntervalSinceNow)) s")
                } else if -since.timeIntervalSinceNow > Self.startTimeout {
                    starting[avd] = nil
                    onError?("“\(name)”启动了 3 分钟还没有完成。它还在主机上运行，可以继续等，或者停止后重试。")
                }
            } else if let error = report.exits[avd] {
                starting[avd] = nil
                onError?("“\(name)”启动失败：\(error.isEmpty ? "模拟器自己退出了" : error)。日志在主机的 ~/.cache/emulator-shell/\(avd).log。")
            } else if -since.timeIntervalSinceNow > 15 {
                starting[avd] = nil
                onError?("“\(name)”没有启动起来。日志在主机的 ~/.cache/emulator-shell/\(avd).log。")
            }
        }
        for (avd, since) in stopping {
            if report.running[avd] == nil {
                stopping[avd] = nil
                killed.remove(avd)
            } else if -since.timeIntervalSinceNow > Self.stopTimeout {
                kill(avd)
            }
        }

        for (avd, remote) in forwards where report.running[avd]?.adbPort != remote {
            guard let port = localPorts[avd] else { continue }
            forwards[avd] = nil
            try? await shell.cancelForward(local: port, remote: remote)
            try? await Adb.disconnect(Self.serial(port))
        }
        // Before Android is up there is nothing to answer "Allow USB debugging?" on.
        for (avd, emulator) in report.running where emulator.booted && !emulator.stuck && stopping[avd] == nil {
            guard let remote = emulator.adbPort, self.shell === shell else { continue }
            await connect(avd, remote: remote, shell: shell)
        }
    }

    private func name(_ avd: String) -> String { avds.first { $0.id == avd }?.name ?? avd }

    private func connect(_ avd: String, remote: Int, shell: RemoteShell) async {
        if forwards[avd] == nil {
            guard let port = localPort(for: avd) else { return }
            do {
                try await shell.forward(local: port, remote: remote)
                guard self.shell === shell else { return }
                forwards[avd] = remote
                Log.info("\(host.destination): \(avd) is at \(Self.serial(port))")
            } catch {
                Log.error("\(host.destination): cannot forward \(port) to \(remote): \(error.localizedDescription)")
                // Something else may have taken it meanwhile; the next report tries another.
                releasePort(of: avd)
                return
            }
        }
        guard let port = localPorts[avd], !connecting.contains(avd) else { return }
        let serial = Self.serial(port)
        phones.setRemote(.init(id: deviceId(avd), name: name(avd), host: host.title, model: avds.first { $0.id == avd }?.model), serial: serial)
        let adbState = phones.adbState(of: serial)
        guard adbState == nil || adbState == "offline" else { return }
        connecting.insert(avd)
        Task {
            if adbState != nil { try? await Adb.disconnect(serial) }
            // Refused until the user allows this Mac's key, which adb's device list then says.
            do { try await Adb.connect(serial) } catch { Log.debug("\(serial): \(error.localizedDescription)") }
            connecting.remove(avd)
        }
    }

    private func localPort(for avd: String) -> Int? {
        if let port = localPorts[avd] { return port }
        guard let port = RemoteDevices.ports.first(where: { !RemoteDevices.takenPorts.contains($0) && DeviceManager.canBind($0) }) else { return nil }
        localPorts[avd] = port
        RemoteDevices.takenPorts.insert(port)
        return port
    }

    private func releasePort(of avd: String) {
        guard let port = localPorts.removeValue(forKey: avd) else { return }
        phones.setRemote(nil, serial: Self.serial(port))
        RemoteDevices.takenPorts.remove(port)
    }

    // MARK: - Actions

    func start(_ avd: String) {
        guard state(of: avd) == .stopped, let shell else { return }
        if let problem {
            onError?(problem.text)
            return
        }
        starting[avd] = Date()
        let sysdir = avds.first { $0.id == avd }?.config["image.sysdir.1"]
        Task {
            do {
                _ = try await shell.run(RemoteScripts.start(avd, sysdir: sysdir, on: host), timeout: .seconds(20))
            } catch {
                starting[avd] = nil
                onError?("“\(name(avd))”没有启动：\(error.localizedDescription)")
            }
            hurry = true
        }
    }

    func stop(_ avd: String) {
        guard running[avd] != nil, stopping[avd] == nil, let shell else { return }
        starting[avd] = nil
        stopping[avd] = Date()
        // Its window would wait for the device to come back.
        phones.closeSession(deviceId(avd))
        Task {
            do {
                _ = try await shell.run(RemoteScripts.stop(avd, force: false, on: host))
            } catch {
                stopping[avd] = nil
                onError?("“\(name(avd))”没有停止：\(error.localizedDescription)")
            }
            hurry = true
        }
    }

    private func kill(_ avd: String) {
        guard let shell, killed.insert(avd).inserted else { return }
        Log.info("\(host.destination): \(avd) does not react; killing it")
        Task {
            _ = try? await shell.run(RemoteScripts.stop(avd, force: true, on: host))
            killed.remove(avd)
            hurry = true
        }
    }

    // MARK: - "Allow USB debugging?"

    /// The emulator's prompt for this Mac's key; nil while it shows none.
    func debuggingPrompt(_ avd: String) async throws -> DebuggingPrompt? {
        guard let shell, let port = running[avd]?.adbPort else { return nil }
        return DebuggingPrompt.parse(try await shell.run(RemoteScripts.readPrompt(adbPort: port, on: host), timeout: .seconds(40)))
    }

    /// Answers the prompt the user agreed to, and the same one asked again: adb asks once per attempt to connect.
    func allowDebugging(_ prompt: DebuggingPrompt, on avd: String) async throws {
        guard let shell, let port = running[avd]?.adbPort else { throw ShellError("模拟器没有在运行") }
        var current: DebuggingPrompt? = prompt
        for _ in 0..<6 {
            guard let shown = current, shown.fingerprint == prompt.fingerprint else { break }
            _ = try await shell.run(RemoteScripts.answer(shown, adbPort: port, on: host), timeout: .seconds(40))
            current = try await debuggingPrompt(avd)
        }
        hurry = true
    }
}
