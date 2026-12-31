import Foundation

/// Ending an emulator, whoever started it: the way closing its window does, and by force if that does not work.
/// One that hangs in its own shutdown stays for days, does not even react to SIGTERM, and still looks like a
/// running device although nothing can connect to it any more.
enum EmulatorEnding {
    /// How long an emulator may take to react to SIGTERM before SIGKILL.
    static let forceDelay = Duration.seconds(5)

    /// SIGINT and up to `patience` for the snapshot to be saved (left out if that is nil), then SIGTERM, then SIGKILL.
    /// It goes to the process alone, see `EmulatorProcess.interrupt`. Returns whether the emulator is gone.
    @discardableResult
    static func end(_ pid: Int32, patience: Duration?, forceDelay: Duration = forceDelay,
                    savedDelay: Duration = .seconds(8), hasSaved: @Sendable () -> Bool = { false },
                    isRunning: @Sendable () -> Bool) async -> Bool {
        let steps: [(Int32, Duration)] = (patience.map { [(SIGINT, $0)] } ?? []) + [(SIGTERM, forceDelay), (SIGKILL, .seconds(5))]
        for (signal, wait) in steps {
            guard isRunning() else { return true }
            if signal != SIGINT { Log.error("emulator (pid \(pid)) is ended with signal \(signal)") }
            kill(pid, signal)
            var deadline = ContinuousClock.now + wait, saved = false
            while ContinuousClock.now < deadline {
                guard isRunning() else { return true }
                if signal == SIGINT, !saved, hasSaved() {
                    saved = true
                    deadline = min(deadline, .now + savedDelay)
                }
                // The signals after a cancelled wait would come at once.
                do { try await Task.pause(for: .milliseconds(100)) } catch { return !isRunning() }
            }
        }
        return !isRunning()
    }
}

extension RunningEmulator {
    private var file: URL { Sdk.runningEmulatorsDirectory.appendingPathComponent("pid_\(pid).ini") }

    /// Whether this very emulator still runs: its pid may be another program's by now.
    var isRunning: Bool { Self.read(file)?.avdId == avdId }

    /// `log`: its output, if it is known to be this one's.
    func end(byForce: Bool, log: URL? = nil) async {
        let gone = await EmulatorEnding.end(pid, patience: byForce ? nil : .seconds(EmulatorProcess.shutdownTimeout),
                                            hasSaved: { log.map(EmulatorProcess.hasSavedState) ?? false }) { isRunning }
        // A killed one leaves its file, which would name whatever gets the pid next.
        if gone { try? FileManager.default.removeItem(at: file) }
    }

    /// Whether it is past its start and yet does not answer: it is shutting down, or hangs.
    func isStuck() async -> Bool {
        guard let port = grpcPort,
              let registered = try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date,
              -registered.timeIntervalSinceNow > 60 else { return false }
        return await !EmulatorClient.answers(port: port, token: grpcToken, within: .seconds(5))
    }
}

extension DeviceManager {
    /// Ends an emulator no window of this app started; meanwhile its AVD's status is `.stopping`.
    func end(_ emulator: RunningEmulator, byForce: Bool, log: URL? = nil) {
        guard byForce || ending[emulator.avdId] != emulator.pid else { return }
        ending[emulator.avdId] = emulator.pid
        Task {
            await emulator.end(byForce: byForce, log: log)
            // Until it is no longer seen running.
            try? await Task.pause(for: .milliseconds(1500))
            if ending[emulator.avdId] == emulator.pid { ending[emulator.avdId] = nil }
        }
    }

    func forceStop(_ avd: Avd) {
        if let emulator = running(avd.id) { end(emulator, byForce: true) }
    }

    static let forceStopWarning = "正常关机最多等 \(EmulatorProcess.shutdownTimeout) 秒，之后会自动强制结束。现在就强制结束的话，还没有存盘的内容和这次的快照会丢失。"
    static let stuckWarning = "它可能正在关机，也可能卡住了。可以过一会儿再试；强制结束的话，还没有存盘的内容和快照会丢失。"
}
