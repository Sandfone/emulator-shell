import Foundation

/// Command line tools run for their output.
enum Subprocess {
    /// Runs a program and returns what it wrote to standard output; throws with its error output when it fails or
    /// takes longer than `timeout`. `name` is what the errors call it.
    static func run(_ executable: URL, _ arguments: [String], name: String, input: Data? = nil,
                    timeout: Duration = .seconds(30)) async throws -> Data {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let stdin = Pipe()
        process.standardInput = stdin
        let out = DataCollector(), err = DataCollector()
        let output = PipeReader { out.append($0) }, errors = PipeReader { err.append($0) }
        process.standardOutput = output.pipe
        process.standardError = errors.pipe

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                process.terminationHandler = { process in
                    timer.cancel()
                    output.finish()
                    errors.finish()
                    if process.terminationStatus == 0, process.terminationReason == .exit {
                        continuation.resume(returning: out.data)
                    } else if process.terminationReason == .uncaughtSignal {
                        continuation.resume(throwing: ShellError("\(name) 超时"))
                    } else {
                        let message = String(decoding: err.data.isEmpty ? out.data : err.data, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        continuation.resume(throwing: ShellError(message.isEmpty ? "\(name) 失败（\(process.terminationStatus)）" : message))
                    }
                }
                do {
                    // Cancelled before it started: it never runs.
                    guard !Task.isCancelled else { throw CancellationError() }
                    try process.run()
                    if let input { stdin.fileHandleForWriting.write(input) }
                    try? stdin.fileHandleForWriting.close()
                    let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
                    DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: timer)
                } catch {
                    output.finish()
                    errors.finish()
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            // `terminate()` raises on a task that has not been launched.
            if process.isRunning { process.terminate() }
        }
    }
}

/// Hands out what a program writes to a pipe as it comes. Not `FileHandle.readabilityHandler`: on Linux a handle that ever
/// had one is not let go of, so each command left its pipes open until the app had no files left to open.
final class PipeReader: @unchecked Sendable {
    /// What the program is given to write to.
    let pipe = Pipe()
    private let queue = DispatchQueue(label: "PipeReader")
    private let file: Int32
    private let source: DispatchSourceRead
    private let onData: @Sendable (Data) -> Void

    init(_ onData: @escaping @Sendable (Data) -> Void) {
        self.onData = onData
        // A copy of its own, closed when nothing reads from it any more.
        let file = dup(pipe.fileHandleForReading.fileDescriptor)
        self.file = file
        _ = fcntl(file, F_SETFL, fcntl(file, F_GETFL) | O_NONBLOCK)
        _ = fcntl(file, F_SETFD, FD_CLOEXEC)
        source = DispatchSource.makeReadSource(fileDescriptor: file, queue: queue)
        source.setEventHandler { [weak self] in self?.read() }
        source.setCancelHandler { close(file) }
        source.resume()
    }

    deinit { source.cancel() }

    /// Reads what is there; at its end, no more.
    private func read() {
        guard !source.isCancelled else { return }
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            #if canImport(Darwin)
            let count = Darwin.read(file, &buffer, buffer.count)
            #else
            let count = Glibc.read(file, &buffer, buffer.count)
            #endif
            if count > 0 { onData(Data(buffer[..<count])) } else {
                if count == 0 || errno != EAGAIN && errno != EINTR { source.cancel() }
                if count == 0 || errno != EINTR { return }
            }
        }
    }

    /// Once the program has ended, or did not start: hands out the rest and closes the pipe.
    func finish() {
        queue.sync {
            read()
            source.cancel()
        }
        try? pipe.fileHandleForReading.close()
    }
}
