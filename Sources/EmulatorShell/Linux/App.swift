import CGtk
import Foundation

/// The app: one window with the computers on the left and the chosen one on the right.
@MainActor
final class App {
    static let shared = App()

    private let application = adw_application_new("com.emulatorshell.EmulatorShell", GApplicationFlags(rawValue: 0))!
    private var manager: DeviceManager?
    private var window: MainWindow?

    func run() {
        Gtk.on(application, "activate") { [self] in activate() }
        es_serve_main_queue()
        // Ctrl+C and a session's end close it as the window does.
        for signal in [SIGINT, SIGTERM] {
            g_unix_signal_add(signal, { _ in
                MainActor.assumeIsolated { App.shared.quit() }
                return 0
            }, nil)
        }
        let status = g_application_run(es_application(application), 0, nil)
        manager?.peers.shutdown()
        exit(status)
    }

    private func activate() {
        if let window { return window.present() }
        es_add_css(MorePanel.css)
        let manager = DeviceManager()
        let window = MainWindow(application: application, manager: manager)
        self.manager = manager
        self.window = window
        manager.peers.start(manager: manager)
        window.present()
    }

    func quit() {
        window?.finishRecordings()
        g_application_quit(es_application(application))
    }
}
