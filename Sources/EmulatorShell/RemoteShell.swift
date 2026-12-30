import Foundation

/// A computer whose emulators this app lists, starts and shows, reached over SSH.
struct RemoteHost: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    /// What `ssh` is given: `user@host`, or a `Host` of `~/.ssh/config`.
    var destination = ""
    var port: Int?
    /// Where the Android SDK is, if not in a usual place.
    var sdkPath: String?

    var title: String { name.isEmpty ? destination : name }

    /// The arguments naming the host, for `ssh` and the commands shown to the user.
    var sshArguments: [String] { (port.map { ["-p", String($0)] } ?? []) + [destination] }

    /// What is wrong with the address, or nil. One starting with "-" would be taken for an option by `ssh`.
    static func problem(withDestination text: String) -> String? {
        if text.isEmpty { return "请输入 SSH 地址。" }
        if text.hasPrefix("-") || text.contains(where: { $0.isWhitespace || $0.isNewline }) { return "地址里不能有空格，也不能以“-”开头。" }
        return nil
    }
}

/// One SSH connection to a host. A master connection (`ssh -M`) stays open; commands and port forwards go
/// through it, so each costs a round trip instead of a login, and all of them end together with it.
final class RemoteShell: @unchecked Sendable {
    let host: RemoteHost
    /// Called once, on an arbitrary thread, when the connection ends by itself.
    var onClose: (@Sendable () -> Void)?

    struct ConnectionError: LocalizedError {
        let message: String
        /// Trying again changes nothing until the user does something, and a host may lock out an address that
        /// keeps failing to log in.
        let needsUser: Bool
        var errorDescription: String? { message }
    }

    private static let ssh = URL(fileURLWithPath: "/usr/bin/ssh")
    private static let socketPrefix = "es-ssh-"
    private let controlPath: String
    private let lock = NSLock()
    private var master: Process?
    private var closed = false
    private let errors = DataCollector()

    init(host: RemoteHost) {
        self.host = host
        // Unix socket paths are limited to 104 bytes, and ssh adds 17 while it makes one.
        controlPath = NSTemporaryDirectory() + Self.socketPrefix + "\(getpid())-" + String(UInt32.random(in: 0...UInt32.max), radix: 36)
    }

    /// Logs in. Without a terminal there is nobody to ask, so a password or an unknown host key is an error, which
    /// `explain` puts into words.
    func open() async throws {
        let process = Process()
        process.executableURL = Self.ssh
        process.arguments = [
            "-M", "-N", "-S", controlPath,
            "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "ControlPersist=no",
            // Notices a dead connection (the Mac slept, the network changed) within 15 s.
            "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3",
            // The user's config may open forwards or run a command for logins of their own.
            "-o", "ClearAllForwardings=yes", "-o", "RemoteCommand=none", "-o", "RequestTTY=no",
        ] + host.sshArguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [errors] in errors.append($0.availableData) }
        process.terminationHandler = { [weak self] _ in
            pipe.fileHandleForReading.readabilityHandler = nil
            self?.ended()
        }
        try process.run()
        lock.withLock { master = process }

        for _ in 0..<60 {
            try await Task.pause(for: .milliseconds(200))
            guard process.isRunning else { break }
            if FileManager.default.fileExists(atPath: controlPath), (try? await control("check")) != nil { return }
        }
        close()
        let message = String(decoding: errors.data, as: UTF8.self)
        throw ConnectionError(message: Self.explain(message, host: host), needsUser: Self.isRefusal(message))
    }

    private func ended() {
        let byItself = lock.withLock {
            defer { closed = true }
            return !closed
        }
        if byItself { onClose?() }
    }

    func close() {
        let process = lock.withLock {
            closed = true
            return master
        }
        if let process, process.isRunning { process.terminate() }
    }

    /// Runs a bash script on the host and returns its output.
    func run(_ script: String, timeout: Duration = .seconds(15)) async throws -> String {
        let arguments = ["-S", controlPath, "-o", "BatchMode=yes", "-o", "ControlMaster=no", "-o", "RemoteCommand=none"]
            + host.sshArguments + ["exec bash -s"]
        return String(decoding: try await Subprocess.run(Self.ssh, arguments, name: "远程命令", input: Data(script.utf8), timeout: timeout),
                      as: UTF8.self)
    }

    /// Makes `local` on this Mac's loopback lead to `remote` on the host's.
    func forward(local: Int, remote: Int) async throws {
        try await control("forward", ["-L", "127.0.0.1:\(local):127.0.0.1:\(remote)"])
    }

    func cancelForward(local: Int, remote: Int) async throws {
        try await control("cancel", ["-L", "127.0.0.1:\(local):127.0.0.1:\(remote)"])
    }

    @discardableResult
    private func control(_ command: String, _ options: [String] = []) async throws -> Data {
        try await Subprocess.run(Self.ssh, ["-S", controlPath, "-O", command] + options + host.sshArguments, name: "ssh \(command)",
                                 timeout: .seconds(5))
    }

    /// Ends the connections of an app that quit without closing them (it crashed or was killed).
    static func closeOrphans() {
        let folder = NSTemporaryDirectory()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where name.hasPrefix(socketPrefix) {
            guard let pid = Int32(name.dropFirst(socketPrefix.count).prefix { $0 != "-" }), kill(pid, 0) != 0, errno == ESRCH else { continue }
            let process = Process()
            process.executableURL = ssh
            process.arguments = ["-S", folder + name, "-O", "exit", "orphan"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
        }
    }

    private static func isRefusal(_ message: String) -> Bool {
        ["IDENTIFICATION HAS CHANGED", "Host key verification failed", "Permission denied", "Too many authentication failures"]
            .contains { message.localizedCaseInsensitiveContains($0) }
    }

    /// What to do about ssh's error output.
    static func explain(_ message: String, host: RemoteHost) -> String {
        let command = host.sshArguments.joined(separator: " ")
        let has = { (text: String) in message.localizedCaseInsensitiveContains(text) }
        if has("IDENTIFICATION HAS CHANGED") {
            return "这台主机的 SSH 密钥和以前不一样了。如果你没有重装过它，可能连到了别的机器；确认无误后，更新 ~/.ssh/known_hosts 里的记录再试。"
        }
        if has("Host key verification failed") {
            return "这台 Mac 还没有连接过它。先在终端运行 ssh \(command)，核对指纹并确认，再回来重新连接。"
        }
        if has("Permission denied") || has("Too many authentication failures") {
            return "SSH 登录被拒绝。这里只能用密钥登录：在终端运行 ssh-copy-id \(command)，再回来重新连接。"
        }
        if has("Could not resolve") { return "找不到“\(host.destination)”，检查地址有没有写错。" }
        if has("Connection refused") { return "主机拒绝了 SSH 连接，检查它有没有开启 SSH 服务，端口对不对。" }
        if message.isEmpty || has("timed out") || has("No route") || has("Host is down") || has("unreachable") {
            return "连不上主机。检查它是否开机，以及和这台 Mac 是否在同一个网络。"
        }
        let line = message.split(whereSeparator: \.isNewline).last.map(String.init) ?? message
        return "SSH 连接失败：\(line)"
    }
}
