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
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let stdin = Pipe()
        process.standardInput = stdin
        let out = DataCollector(), err = DataCollector()
        output.fileHandleForReading.readabilityHandler = { out.append($0.availableData) }
        errors.fileHandleForReading.readabilityHandler = { err.append($0.availableData) }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                process.terminationHandler = { process in
                    timer.cancel()
                    output.fileHandleForReading.readabilityHandler = nil
                    errors.fileHandleForReading.readabilityHandler = nil
                    out.append(output.fileHandleForReading.readDataToEndOfFile())
                    err.append(errors.fileHandleForReading.readDataToEndOfFile())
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
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            // `terminate()` raises on a task that has not been launched.
            if process.isRunning { process.terminate() }
        }
    }
}
