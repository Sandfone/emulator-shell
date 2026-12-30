import CGtk
import Foundation

// GTK owns the main thread; the main actor's work is done from its loop.
setvbuf(stdout, nil, _IOLBF, 0)
// A tunnel's or tool's other end may close first; that is an error to handle, not a reason to quit.
signal(SIGPIPE, SIG_IGN)
MainActor.assumeIsolated { App.shared.run() }
