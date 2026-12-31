import Foundation

/// Tells a system that restarts over and over from one that takes its time to boot. Android restarts everything when
/// its display service goes, which happens every few seconds where a system image and the emulator do not get along
/// (see `EmulatorProcess.linuxArguments`), so that service is what is watched.
struct RestartCount {
    static let limit = 3
    private var last: String?
    private(set) var restarts = 0
    var isLooping: Bool { restarts >= Self.limit }

    /// Takes the service's process ID as `pidof` prints it: nothing while it is not running.
    mutating func see(_ output: String) {
        let pid = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pid.isEmpty, pid.allSatisfy(\.isNumber) else { return }
        if let last, last != pid { restarts += 1 }
        last = pid
    }
}

extension DeviceManager {
    /// Follows an emulator without a window from its start until a while after its boot, and leaves in `bootProblems`
    /// why it does not get there. `settled` is called once it has booted or there is a problem to be told.
    func watchBoot(_ id: String, settled: () -> Void = {}) async {
        bootProblems[id] = nil
        var client: EmulatorClient?, connection: Task<Void, Error>?
        defer { client?.shutdown(); connection?.cancel() }
        var count = RestartCount(), pid: Int32?, booted: Date?, looked = Date.distantPast
        let started = Date()
        while !Task.isCancelled {
            guard let emulator = running(id) else {
                // It takes a moment to be seen running.
                if pid != nil || -started.timeIntervalSinceNow > 60 { return }
                try? await Task.pause(for: .seconds(1))
                continue
            }
            guard pid == nil || pid == emulator.pid else { return }
            pid = emulator.pid
            if client == nil, let port = emulator.grpcPort, let made = try? EmulatorClient(port: port) {
                client = made
                connection = Task { try await made.run() }
            }
            if booted == nil, await client?.isBooted() == true {
                booted = Date()
                bootProblems[id] = nil
                settled()
            }
            // Some get to the end of the boot between two restarts.
            if let booted, -booted.timeIntervalSinceNow > 120 { return }
            if let serial = emulator.serial, -looked.timeIntervalSinceNow > 2 {
                looked = Date()
                if let output = try? await Adb.shell("pidof surfaceflinger", serial: serial, timeout: .seconds(4)) { count.see(output) }
                if running(id)?.pid == pid, count.isLooping {
                    let image = avds.first { $0.id == id }.flatMap { self.image(of: $0)?.apiLabel }
                    bootProblems[id] = "这个模拟器开不了机：Android 的显示服务一再崩溃，系统在反复重启。多半是系统镜像\(image.map { "（\($0)）" } ?? "")"
                        + "和这个版本的模拟器不合，再等或重试都没有用。请停止它，换一个旧一些的系统镜像新建。"
                    Log.error("\(id): surfaceflinger restarted \(count.restarts) times in \(Int(-started.timeIntervalSinceNow)) s, giving up on its boot")
                    return settled()
                }
            }
            if booted == nil, bootProblems[id] == nil, -started.timeIntervalSinceNow > 300 {
                // It may still get there, which clears this.
                bootProblems[id] = "开机超过 5 分钟还没有完成，可能卡住了。一直这样的话，请停止它再启动一次，或者换一个系统镜像。"
                Log.error("\(id): has not booted in 300 s")
                settled()
            }
            try? await Task.pause(for: .seconds(1))
        }
    }
}
