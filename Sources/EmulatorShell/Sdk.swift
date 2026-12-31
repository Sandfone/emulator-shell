import Foundation

/// Where the Android SDK and its AVDs live, and how to run the SDK's command-line tools.
enum Sdk {
    /// The folder with a skin's `layout`: the skin folder itself, or for a foldable its `default` folder,
    /// which shows the device unfolded (`closed` holds the folded one).
    static func skinArtwork(in folder: URL) -> URL? {
        [folder, folder.appendingPathComponent("default")].first {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("layout").path)
        }
    }

    /// Where a model's artwork is looked for by its name: the SDK's skins, then the ones Android Studio brings along. It
    /// copies them to the SDK only for the devices it creates itself.
    static var modelArtworkFolders: [URL] {
        [root.appendingPathComponent("skins")] + androidStudios.map {
            #if os(macOS)
            $0.appendingPathComponent("Contents/plugins/android/resources/device-art-resources")
            #else
            $0.appendingPathComponent("plugins/android/resources/device-art-resources")
            #endif
        }
    }

    /// The artwork of a device definition such as `pixel_9_pro`.
    static func modelArtwork(_ id: String, in folders: [URL] = modelArtworkFolders) -> URL? {
        guard !id.isEmpty, !id.hasPrefix("."), !id.contains("/") else { return nil }
        return folders.lazy.compactMap { skinArtwork(in: $0.appendingPathComponent(id)) }.first
    }

    private static var androidStudios: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #if os(macOS)
        let places = [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")], prefix = "Android Studio"
        #else
        let places = [URL(fileURLWithPath: "/opt"), URL(fileURLWithPath: "/usr/local"), home,
                      home.appendingPathComponent(".local/share/JetBrains/Toolbox/apps")], prefix = "android-studio"
        #endif
        let found = places.flatMap { place in
            ((try? FileManager.default.contentsOfDirectory(atPath: place.path)) ?? [])
                .filter { $0.hasPrefix(prefix) }.sorted().map { place.appendingPathComponent($0) }
        }
        #if os(macOS)
        return found
        #else
        return found + [URL(fileURLWithPath: "/snap/android-studio/current")]
        #endif
    }

    /// The folder the user picked (`Android SDK…`, or a folder chosen on the onboarding page).
    static let chosenKey = "sdkPath"
    /// Folders the user added in the Android SDK sheet, offered there again.
    static let addedKey = "sdkFolders"

    /// Where Android Studio and this app's installer put the SDK.
    static var defaultRoot: URL {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Android/sdk")
        #else
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Android/Sdk")
        #endif
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cachedRoot: URL?

    /// The SDK in use: the folder the user picked, else `ANDROID_HOME` / `ANDROID_SDK_ROOT`, else the default
    /// folder, each only if it holds an SDK. With none, the default folder, where the installer puts one.
    /// Read once and kept until `refresh()`, as it is asked for often.
    static var root: URL {
        lock.lock()
        defer { lock.unlock() }
        if let cachedRoot { return cachedRoot }
        let root = resolveRoot()
        cachedRoot = root
        return root
    }

    /// Looks for the SDK (and Java) again, e.g. when the app comes to the front or the user picks a folder.
    static func refresh() {
        lock.lock()
        cachedRoot = nil
        lock.unlock()
        Java.refresh()
    }

    static var isInstalled: Bool { isSdk(root) }

    private static func resolveRoot() -> URL {
        if let path = UserDefaults.standard.string(forKey: chosenKey), isSdk(URL(fileURLWithPath: path)) {
            return URL(fileURLWithPath: path)
        }
        if let url = environmentRoots.map(\.url).first(where: isSdk) { return url }
        return defaultRoot
    }

    /// `ANDROID_HOME` and `ANDROID_SDK_ROOT`, as launchers such as Android Studio and Flutter pass them. Some
    /// (the `android` CLI) pass the path with an unexpanded `~`.
    static var environmentRoots: [(name: String, url: URL)] {
        let env = ProcessInfo.processInfo.environment
        return ["ANDROID_HOME", "ANDROID_SDK_ROOT"].compactMap { name in
            guard let path = env[name], !path.isEmpty else { return nil }
            return (name, URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
        }
    }

    /// A folder counts as an SDK when it has any of the parts this app uses.
    static func isSdk(_ url: URL) -> Bool {
        ["emulator", "platform-tools", "cmdline-tools"].contains {
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path, isDirectory: &directory) && directory.boolValue
        }
    }

    /// `~/…` for a folder in the home folder.
    static func displayPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return url.path.hasPrefix(home + "/") ? "~" + url.path.dropFirst(home.count) : url.path
    }

    static var avdHome: URL {
        if let path = ProcessInfo.processInfo.environment["ANDROID_AVD_HOME"] {
            return URL(fileURLWithPath: path)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".android/avd")
    }

    /// Each running emulator writes `pid_<pid>.ini` here with its AVD, adb and gRPC ports.
    static var runningEmulatorsDirectory: URL {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/TemporaryItems/avd/running")
        #else
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"] ?? "/run/user/\(getuid())")
            .appendingPathComponent("avd/running")
        #endif
    }

    /// The real emulator launcher. With the forwarder installed (`EmulatorForwarder`) the SDK's `emulator`
    /// is a script and the original sits beside it as `emulator.real`.
    static var emulatorExecutable: URL {
        let folder = root.appendingPathComponent("emulator")
        let real = folder.appendingPathComponent("emulator.real")
        return FileManager.default.isExecutableFile(atPath: real.path) ? real : folder.appendingPathComponent("emulator")
    }

    static func tool(_ name: String) -> URL {
        root.appendingPathComponent("cmdline-tools/latest/bin/\(name)")
    }

    /// The environment SDK tools run with: this SDK, and the Java `Java` found, as avdmanager needs one and an
    /// app started from Finder has no JAVA_HOME.
    static var toolEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["ANDROID_HOME"] = root.path
        if case let .found(home, _) = Java.status { env["JAVA_HOME"] = home }
        return env
    }

    /// Runs an SDK tool and returns its output. `onLine` sees each line as it arrives, including lines ended by
    /// a carriage return, which is how sdkmanager redraws its progress bar. Cancelling the task stops the tool.
    static func run(
        _ tool: String,
        _ arguments: [String],
        input: String? = nil,
        onLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        let process = Process()
        process.executableURL = Self.tool(tool)
        process.arguments = arguments
        process.environment = toolEnvironment
        let stdin = Pipe()
        process.standardInput = stdin
        let collector = OutputCollector(onLine: onLine), output = PipeReader { collector.append($0) }
        process.standardOutput = output.pipe
        process.standardError = output.pipe

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                process.terminationHandler = { process in
                    output.finish()
                    let text = collector.text
                    if process.terminationStatus == 0 {
                        continuation.resume(returning: text)
                    } else if process.terminationReason == .uncaughtSignal {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        let tail = text.split(whereSeparator: \.isNewline).suffix(3).joined(separator: "\n")
                        continuation.resume(throwing: ShellError("\(tool) failed (\(process.terminationStatus)): \(tail)"))
                    }
                }
                do {
                    try process.run()
                    if let input { stdin.fileHandleForWriting.write(Data(input.utf8)) }
                    try? stdin.fileHandleForWriting.close()
                } catch {
                    output.finish()
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            process.terminate()
        }
    }
}

/// Gathers a tool's output and hands out complete lines.
private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var pending = ""
    private let onLine: (@Sendable (String) -> Void)?

    init(onLine: (@Sendable (String) -> Void)?) {
        self.onLine = onLine
    }

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        data.append(chunk)
        pending += String(decoding: chunk, as: UTF8.self)
        var lines: [String] = []
        while let end = pending.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            lines.append(String(pending[..<end]))
            pending = String(pending[pending.index(after: end)...])
        }
        lock.unlock()
        lines.filter { !$0.isEmpty }.forEach { onLine?($0) }
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

/// `key=value` lines such as an AVD's `config.ini`. Edits keep the other lines and their order.
struct IniFile {
    private var lines: [String]

    init(contentsOf url: URL) throws {
        lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
    }

    var values: [String: String] {
        var values: [String: String] = [:]
        for line in lines {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                values[parts[0].trimmingCharacters(in: .whitespaces)] = parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return values
    }

    subscript(key: String) -> String? {
        get { values[key] }
        set {
            let index = lines.firstIndex { $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) == key }
            switch (index, newValue) {
            case let (index?, value?): lines[index] = "\(key)=\(value)"
            case let (index?, nil): lines.remove(at: index)
            case let (nil, value?):
                let end = lines.last?.isEmpty == true ? lines.count - 1 : lines.count
                lines.insert("\(key)=\(value)", at: end)
            case (nil, nil): break
            }
        }
    }

    func write(to url: URL) throws {
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}
