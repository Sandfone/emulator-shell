import CGtk
import Foundation

// GTK owns the main thread; the main actor's work is done from its loop.
setvbuf(stdout, nil, _IOLBF, 0)
// A tunnel's or tool's other end may close first; that is an error to handle, not a reason to quit.
signal(SIGPIPE, SIG_IGN)
let arguments = Array(CommandLine.arguments.dropFirst())
MainActor.assumeIsolated {
    switch arguments.first {
    case nil, App.asService: App.shared.run()
    case "-h", "-help", "--help": print(LaunchCommand.usage)
    case let avd?: LaunchCommand.run(avd, Array(arguments.dropFirst()))
    }
}
