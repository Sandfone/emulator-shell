import Foundation

/// One Android SDK on this Mac, as the Android SDK sheet lists it.
struct SdkFolder: Identifiable, Hashable {
    let url: URL
    /// Why it is listed: "ANDROID_HOME", "手动添加", "Homebrew"; empty for the default folder.
    var tags: [String]
    let exists: Bool
    let emulator: String?
    let platformTools: String?
    let cmdlineTools: String?
    let imageCount: Int

    var id: String { url.path }
    var isSdk: Bool { exists && Sdk.isSdk(url) }

    /// What the app cannot do with this SDK, worst first.
    var missing: String? {
        if !exists { return "找不到这个文件夹" }
        if !isSdk { return "这个文件夹里没有 SDK" }
        if emulator == nil { return "没有模拟器，不能启动设备" }
        if cmdlineTools == nil { return "没有命令行工具，不能新建设备" }
        if platformTools == nil { return "没有平台工具，不能连接手机" }
        return nil
    }

    init(url: URL, tags: [String] = []) {
        let url = url.standardizedFileURL
        self.url = url
        self.tags = tags
        var directory: ObjCBool = false
        exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
        emulator = Self.revision(of: url.appendingPathComponent("emulator"))
        platformTools = Self.revision(of: url.appendingPathComponent("platform-tools"))
        cmdlineTools = Self.revision(of: url.appendingPathComponent("cmdline-tools/latest"))
            ?? Self.subfolders(of: url.appendingPathComponent("cmdline-tools")).lazy.compactMap(Self.revision).first
        imageCount = Self.subfolders(of: url.appendingPathComponent("system-images"))
            .flatMap(Self.subfolders).flatMap(Self.subfolders)
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("source.properties").path) }
            .count
    }

    /// Every SDK worth offering: the one in use, the default folder, the environment's, Homebrew's
    /// android-commandlinetools, and those the user added. Folders that hold no SDK are left out unless the user
    /// added or picked them.
    static func scan() -> [SdkFolder] {
        var folders: [SdkFolder] = []
        func add(_ url: URL, tag: String?, always: Bool = false) {
            let url = url.standardizedFileURL
            if let index = folders.firstIndex(where: { $0.url == url }) {
                if let tag, !folders[index].tags.contains(tag) { folders[index].tags.append(tag) }
                return
            }
            let folder = SdkFolder(url: url, tags: tag.map { [$0] } ?? [])
            if always || folder.isSdk { folders.append(folder) }
        }
        add(Sdk.root, tag: nil, always: true)
        add(Sdk.defaultRoot, tag: nil)
        for (name, url) in Sdk.environmentRoots { add(url, tag: name) }
        for path in ["/opt/homebrew/share/android-commandlinetools", "/usr/local/share/android-commandlinetools"] {
            add(URL(fileURLWithPath: path), tag: "Homebrew")
        }
        if let chosen = UserDefaults.standard.string(forKey: Sdk.chosenKey) {
            add(URL(fileURLWithPath: chosen), tag: "手动添加", always: true)
        }
        for path in UserDefaults.standard.stringArray(forKey: Sdk.addedKey) ?? [] {
            add(URL(fileURLWithPath: path), tag: "手动添加", always: true)
        }
        return folders
    }

    /// Remembers a folder the user added, so the sheet lists it next time.
    static func remember(_ url: URL) {
        var added = UserDefaults.standard.stringArray(forKey: Sdk.addedKey) ?? []
        let path = url.standardizedFileURL.path
        guard !added.contains(path) else { return }
        added.append(path)
        UserDefaults.standard.set(added, forKey: Sdk.addedKey)
    }

    /// `Pkg.Revision` from a package's `source.properties`.
    private static func revision(of package: URL) -> String? {
        guard let text = try? String(contentsOf: package.appendingPathComponent("source.properties"), encoding: .utf8) else { return nil }
        return text.split(whereSeparator: \.isNewline)
            .first { $0.hasPrefix("Pkg.Revision=") }
            .map { String($0.dropFirst("Pkg.Revision=".count)).trimmingCharacters(in: .whitespaces) }
    }

    private static func subfolders(of url: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
}

/// The Java this app gives avdmanager, which needs 17 or later.
enum JavaStatus: Equatable {
    case found(home: String, version: String)
    /// Only an older Java: the one the user picked, else the newest found.
    case tooOld(home: String, version: String)
    case missing
}

enum Java {
    /// The Java home the user picked on the onboarding page.
    static let chosenKey = "javaHome"
    static let minimumVersion = 17

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: JavaStatus?

    /// Looked for once and kept until `refresh()`: finding it may run `/usr/libexec/java_home`.
    static var status: JavaStatus {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let status = detect()
        cached = status
        return status
    }

    static func refresh() {
        lock.lock()
        cached = nil
        lock.unlock()
    }

    /// The user's pick, JAVA_HOME, Android Studio's, Homebrew's, then whatever macOS knows of. The first of
    /// version 17 or later wins; a pick that is too old is reported as such rather than passed over.
    private static func detect() -> JavaStatus {
        var older: (home: String, version: String, major: Int)?
        func consider(_ path: String?) -> JavaStatus? {
            guard let path, let home = normalizedHome(URL(fileURLWithPath: path)), let version = version(ofHome: home) else { return nil }
            if version.major >= minimumVersion { return .found(home: home.path, version: version.text) }
            if older == nil || version.major > older!.major { older = (home.path, version.text, version.major) }
            return nil
        }
        if let chosen = UserDefaults.standard.string(forKey: chosenKey) {
            if let found = consider(chosen) { return found }
            if let older, let home = normalizedHome(URL(fileURLWithPath: chosen)), older.home == home.path {
                return .tooOld(home: older.home, version: older.version)
            }
        }
        #if os(macOS)
        let homebrew = ["/opt/homebrew", "/usr/local"].flatMap { prefix in
            ["openjdk", "openjdk@21", "openjdk@17"].map { "\(prefix)/opt/\($0)/libexec/openjdk.jdk/Contents/Home" }
        }
        let candidates: [String?] = [ProcessInfo.processInfo.environment["JAVA_HOME"],
                          "/Applications/Android Studio.app/Contents/jbr/Contents/Home",
                          FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Android Studio.app/Contents/jbr/Contents/Home").path]
            + homebrew
        #else
        let installed = ((try? FileManager.default.contentsOfDirectory(atPath: "/usr/lib/jvm")) ?? []).sorted(by: >).map { "/usr/lib/jvm/\($0)" }
        let candidates: [String?] = [ProcessInfo.processInfo.environment["JAVA_HOME"], "/opt/android-studio/jbr", "/snap/android-studio/current/jbr"] + installed
        #endif
        for candidate in candidates {
            if let found = consider(candidate) { return found }
        }
        #if os(macOS)
        if let found = consider(systemJavaHome(["-v", "\(minimumVersion)+"])) { return found }
        _ = consider(systemJavaHome([]))
        #endif
        if let older { return .tooOld(home: older.home, version: older.version) }
        return .missing
    }

    /// A Java home inside what the user picked: the folder itself, or `Contents/Home` of a `.jdk` bundle.
    static func normalizedHome(_ url: URL) -> URL? {
        [url, url.appendingPathComponent("Contents/Home"), url.appendingPathComponent("Home")]
            .first { FileManager.default.isExecutableFile(atPath: $0.appendingPathComponent("bin/java").path) }
    }

    /// From the `release` file every JDK and JRE has: `JAVA_VERSION="17.0.12"` (or `"1.8.0_402"` for Java 8).
    static func version(ofHome home: URL) -> (text: String, major: Int)? {
        guard let text = try? String(contentsOf: home.appendingPathComponent("release"), encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("JAVA_VERSION=") })
        else { return nil }
        let version = line.dropFirst("JAVA_VERSION=".count).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        let parts = version.split(separator: ".").compactMap { Int($0.prefix { $0.isNumber }) }
        guard let first = parts.first else { return nil }
        return (version, first == 1 && parts.count > 1 ? parts[1] : first)
    }

    private static func systemJavaHome(_ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/libexec/java_home")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return process.terminationStatus == 0 && !path.isEmpty ? path : nil
    }
}
