import Foundation
import Testing
@testable import EmulatorShell

/// With shells that react to signals the way emulators do.
@Suite struct EmulatorEndingTests {
    private func shell(_ script: String) throws -> Process {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", script + "; echo ready; while true; do sleep 0.05; done"]
        process.standardOutput = output
        try process.runWithSignals()
        // The traps are set by then.
        _ = output.fileHandleForReading.availableData
        return process
    }

    private func end(_ script: String, patience: Duration?) async throws -> (gone: Bool, process: Process) {
        let process = try shell(script)
        let gone = await EmulatorEnding.end(process.processIdentifier, patience: patience, forceDelay: .milliseconds(400)) { process.isRunning }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        return (gone, process)
    }

    @Test func oneThatShutsDownIsNotForced() async throws {
        let (gone, process) = try await end("trap 'sleep 0.3; exit 7' INT", patience: .seconds(10))
        #expect(gone && process.terminationReason == .exit && process.terminationStatus == 7)
    }

    @Test func oneThatHangsIsKilled() async throws {
        let (gone, process) = try await end("trap '' INT TERM", patience: .milliseconds(400))
        #expect(gone && process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL)
    }

    @Test func oneThatHangsWithItsStateSavedIsNotWaitedFor() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("ending \(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: log) }
        try Data("INFO | Saving with gfxstream=1\n".utf8).write(to: log)
        #expect(!EmulatorProcess.hasSavedState(inLog: log))
        let process = try shell("trap 'echo \"INFO | Saving snapshot '\\''default_boot'\\'' took 1381 ms\" >> \"\(log.path)\"' INT; trap 'exit 8' TERM")
        let start = ContinuousClock.now
        let gone = await EmulatorEnding.end(process.processIdentifier, patience: .seconds(30), forceDelay: .seconds(5), savedDelay: .milliseconds(300),
                                            hasSaved: { EmulatorProcess.hasSavedState(inLog: log) }) { process.isRunning }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        #expect(gone && process.terminationStatus == 8 && .now - start < .seconds(15))
    }

    @Test func forceLeavesOutTheShutdown() async throws {
        let (gone, process) = try await end("trap 'exit 7' INT; trap 'exit 8' TERM", patience: nil)
        #expect(gone && process.terminationStatus == 8)
    }

    @Test func cancellingSendsNoFurtherSignal() async throws {
        let process = try shell("trap '' INT TERM")
        defer { kill(process.processIdentifier, SIGKILL) }
        let pid = process.processIdentifier
        let task = Task { await EmulatorEnding.end(pid, patience: .seconds(20), forceDelay: .zero) { process.isRunning } }
        try await Task.pause(for: .milliseconds(200))
        task.cancel()
        #expect(await task.value == false)
        #expect(process.isRunning)
    }

    @Test func aClosedPortDoesNotAnswer() async {
        #expect(await EmulatorClient.answers(port: 1, token: nil, within: .seconds(1)) == false)
    }
}
