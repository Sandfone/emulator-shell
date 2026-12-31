import Foundation

/// Launches `emulator -avd <name> -no-window -gpu <mode> -grpc <port>` and stops it on request.
final class EmulatorProcess: @unchecked Sendable {
    let avdName: String
    let grpcPort: Int
    private let gpu: String
    private let extraArguments: [String]
    private var process: Process?

    /// How long an emulator may take to save its quick-boot snapshot and exit before it is considered stuck.
    /// Saving has taken over 30 s here.
    static let shutdownTimeout = 90

    /// Called on an arbitrary thread when the emulator exits, however that happens.
    var onExit: (@Sendable () -> Void)?

    init(avdName: String, grpcPort: Int, gpu: String = "host", extraArguments: [String] = []) {
        self.avdName = avdName
        self.grpcPort = grpcPort
        self.gpu = gpu
        self.extraArguments = extraArguments
    }

    static func gpuMode(for avd: Avd) -> String {
        #if os(Linux)
        // Without an X display (XWayland's counts) the emulator hangs at "Could not start renderer".
        if (ProcessInfo.processInfo.environment["DISPLAY"] ?? "").isEmpty { return "swiftshader_indirect" }
        #endif
        let software = ["swiftshader_indirect", "swiftshader", "swangle", "swangle_indirect", "lavapipe"]
        return software.contains(avd.config["hw.gpu.mode"] ?? "") ? "swiftshader_indirect" : "host"
    }

    /// Emulator arguments an AVD needs on a Linux host, by the `image.sysdir.1` of its image. Newer x86_64 images
    /// (API 37.2, and 36.1 by other projects' reports) read pictures back through direct memory only, and their
    /// display service aborts every few seconds ("Assertion failed: !…hasReadColorBufferDma") where the emulator does
    /// not offer that. Emulator 37.3 offers it with both of these on, and has the first one off. Older images do without.
    static func linuxArguments(sysdir: String?) -> [String] {
        guard let folder = sysdir?.split(separator: "/").first(where: { $0.hasPrefix("android-") }) else { return [] }
        let api = Int(folder.dropFirst("android-".count).prefix(while: \.isNumber))
        // Previews go by a name.
        if let api, api < 36 { return [] }
        return ["-feature", "GLDirectMem,HasSharedSlotsHostMemoryAllocator"]
    }

    static func log(of avdId: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("emulator-shell-\(avdId).log")
    }

    /// Whether an emulator that is shutting down has saved its state, after which it has nothing left to lose.
    static func hasSavedState(inLog file: URL) -> Bool {
        guard let log = try? FileHandle(forReadingFrom: file), let size = try? log.seekToEnd() else { return false }
        defer { try? log.close() }
        try? log.seek(toOffset: size > 8192 ? size - 8192 : 0)
        return String(decoding: (try? log.readToEnd()) ?? Data(), as: UTF8.self).contains("Saving snapshot 'default_boot' took")
    }

    /// Why the emulator gave up, from its log: the last line it marked fatal or an error, else the last one
    /// that is not its own running commentary (QEMU's complaints come unmarked), else its last line.
    static func failure(inLog file: URL) -> String {
        let lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "")
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let chatter = ["INFO", "WARNING", "DEBUG", "VERBOSE"]
        let line = lines.last { $0.hasPrefix("FATAL") || $0.hasPrefix("ERROR") }
            ?? lines.last { line in !chatter.contains { line.hasPrefix($0) } }
            ?? lines.last
        // "FATAL        | message" → "message"
        let message = line.map { $0.split(separator: "|", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? $0 }
        return message.map { "模拟器启动后就退出了：\($0)" } ?? "模拟器启动后就退出了。"
    }

    func start(logFile: URL) throws {
        let emulator = Sdk.emulatorExecutable
        guard FileManager.default.isExecutableFile(atPath: emulator.path) else {
            throw ShellError("emulator binary not found at \(emulator.path)")
        }
        FileManager.default.createFile(atPath: logFile.path, contents: nil)
        let log = try FileHandle(forWritingTo: logFile)

        let process = Process()
        process.executableURL = emulator
        process.arguments = ["-avd", avdName, "-no-window", "-gpu", gpu, "-grpc", String(grpcPort)] + extraArguments
        process.environment = ProcessInfo.processInfo.environment.merging([
            // Tells the forwarder, should this still reach it, to run the real emulator instead of this app.
            EmulatorForwarder.passThroughVariable: "1",
            // After SIGINT the emulator kills itself after 20 s by default, even in the middle of saving the
            // snapshot, which is then lost.
            "ANDROID_EMULATOR_WAIT_TIME_BEFORE_KILL": String(Self.shutdownTimeout),
        ]) { $1 }
        process.standardOutput = log
        process.standardError = log
        process.terminationHandler = { [weak self] _ in self?.onExit?() }
        try process.runWithSignals()
        self.process = process
    }

    var isRunning: Bool { process?.isRunning ?? false }

    /// SIGINT lets the emulator shut down the same way as closing its window (quick-boot snapshot included).
    /// It goes to the emulator process alone: `Process.interrupt()` would signal the child's whole
    /// process group, netsimd included (the Bluetooth/Wi-Fi daemon the emulator starts, which other running
    /// emulators share too): netsimd then quits while qemu is still saving the snapshot, and qemu's attempt to
    /// reconnect to it crashes in gRPC (`bad_function_call`), losing the snapshot.
    func interrupt() {
        guard let process, process.isRunning else { return }
        kill(process.processIdentifier, SIGINT)
    }

    /// For one that did not exit after `interrupt()`.
    func forceEnd() async {
        guard let process, process.isRunning else { return }
        await EmulatorEnding.end(process.processIdentifier, patience: nil) { process.isRunning }
    }

    /// Interrupts and waits up to `timeout` for the snapshot to be saved, then kills the process.
    func stop(timeout: TimeInterval = TimeInterval(shutdownTimeout)) {
        guard let process, process.isRunning else { return }
        interrupt()
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        // SIGTERM does nothing to one this stuck (see `EmulatorEnding`).
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
}

extension Process {
    /// `run()` for a process that is to react to signals: on Linux Dispatch's threads block nearly all of them, and
    /// what they start inherits that.
    func runWithSignals() throws {
        #if os(Linux)
        var none = sigset_t(), before = sigset_t()
        sigemptyset(&none)
        pthread_sigmask(SIG_SETMASK, &none, &before)
        defer { pthread_sigmask(SIG_SETMASK, &before, nil) }
        #endif
        try run()
    }
}

struct ShellError: Error, CustomStringConvertible, LocalizedError {
    let description: String
    init(_ description: String) { self.description = description }
    var errorDescription: String? { description }
}
