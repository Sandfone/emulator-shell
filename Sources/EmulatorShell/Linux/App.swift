import CGtk
import Foundation

/// The app: one window with the computers on the left and the chosen one on the right.
@MainActor
final class App {
    static let shared = App()

    static let id = "com.emulatorshell.EmulatorShell"
    /// GLib's own argument: runs without opening the manager, until a command wants something of it.
    static let asService = "--gapplication-service"

    // Made only for the app itself, not for a command (see `LaunchCommand`).
    private lazy var application = adw_application_new(Self.id, es_application_flags(0))!
    private var manager: DeviceManager?
    private var window: MainWindow?
    /// Whether the manager's window has been shown.
    private var opened = false

    func run() {
        // Read while the file is there: an update of the app replaces it.
        _ = EmulatorForwarder.appPath
        Gtk.on(application, "activate") { [self] in activate() }
        let onCommand: @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UnsafeMutableRawPointer?) -> CInt = { _, line, _ in
            MainActor.assumeIsolated { App.shared.command(line) }
            // What it returns becomes the command's exit status.
            return g_application_command_line_get_exit_status(es_command_line(line))
        }
        es_connect(application, "command-line", unsafeBitCast(onCommand, to: GCallback.self), nil, nil)
        es_serve_main_queue()
        // Ctrl+C and a session's end close it as the window does.
        for signal in [SIGINT, SIGTERM] {
            g_unix_signal_add(signal, { _ in
                MainActor.assumeIsolated { App.shared.quit() }
                return 0
            }, nil)
        }
        let status = g_application_run(es_application(application), CommandLine.argc, CommandLine.unsafeArgv)
        manager?.peers.shutdown()
        exit(status)
    }

    private func activate() {
        let window = prepared()
        window.present()
        if !opened { window.checkForwarder() }
        opened = true
    }

    /// Without a device to open it is the app that was opened again.
    private func command(_ line: UnsafeMutableRawPointer) {
        var count: CInt = 0
        let list = g_application_command_line_get_arguments(es_command_line(line), &count)
        defer { g_strfreev(list) }
        let arguments = (0..<Int(count)).compactMap { list?[$0].map { String(cString: $0) } }
        guard arguments.count > 2 else { return activate() }
        prepared().open(arguments[2], Array(arguments.dropFirst(3)), for: Launch(line, from: arguments[1]))
    }

    private func prepared() -> MainWindow {
        if let window { return window }
        es_add_css(MorePanel.css)
        let manager = DeviceManager()
        let window = MainWindow(application: application, manager: manager)
        self.manager = manager
        self.window = window
        manager.peers.start(manager: manager)
        return window
    }

    /// Without the manager's window the app stays only for devices that commands opened.
    func quitIfUnused() {
        if let window, !window.isPresented, !window.isNeeded { quit() }
    }

    func quit() {
        window?.finishRecordings()
        g_application_quit(es_application(application))
    }
}
