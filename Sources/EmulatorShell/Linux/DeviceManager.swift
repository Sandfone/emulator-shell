import Foundation
import Observation

/// This computer's AVDs, device types and system images, and the emulators running here.
@MainActor
@Observable
final class DeviceManager {
    enum Status: Equatable {
        case stopped, booting, stopping
        case running(serial: String?)
        case external(serial: String?)
        var isStopped: Bool { self == .stopped }
    }

    var avds: [Avd] = []
    var deviceTypes: [DeviceType] = []
    var images: [SystemImage] = []
    private(set) var sizes: [String: Int64] = [:]
    private(set) var downloads: [String: Double] = [:]
    private(set) var loadingAvailableImages = false
    private(set) var sdkInstalled = Sdk.isInstalled
    var errorMessage: String?
    let phones: PhysicalDeviceStore
    let peers: PeerStore

    private var found: [String: RunningEmulator] = [:]
    @ObservationIgnored private var processes: [String: EmulatorProcess] = [:]
    @ObservationIgnored private var availableImages: [SystemImage] = []
    private static let listCache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("EmulatorShell/sdkmanager-list.txt")

    init() {
        phones = PhysicalDeviceStore()
        peers = PeerStore(phones: phones)
        if let cached = try? String(contentsOf: Self.listCache, encoding: .utf8) { availableImages = SystemImage.parseAvailable(cached) }
        peers.onError = { [weak self] in self?.errorMessage = $0 }
        reload()
        Task { [weak self] in
            while let self {
                let found = RunningEmulator.scan()
                if found != self.found { self.found = found }
                try? await Task.pause(for: .seconds(1))
            }
        }
        Task {
            guard sdkInstalled else { return }
            do { deviceTypes = try await DeviceType.load() } catch {
                Log.error("cannot list device definitions: \(error)")
                errorMessage = "无法读取设备类型列表：\(error.localizedDescription)"
            }
        }
    }

    func reload() {
        sdkInstalled = Sdk.isInstalled
        avds = Avd.loadAll()
        images = SystemImage.merge(installed: SystemImage.scanInstalled(), available: availableImages)
        found = RunningEmulator.scan()
        let folders = avds.map { ($0.id, $0.folder) }
        Task {
            let sizes = await Task.detached { Dictionary(folders.map { ($0.0, allocatedSize(of: $0.1)) }, uniquingKeysWith: { $1 }) }.value
            if sizes != self.sizes { self.sizes = sizes }
        }
    }

    func refreshAvailableImages() {
        guard !loadingAvailableImages else { return }
        loadingAvailableImages = true
        Task {
            defer { loadingAvailableImages = false }
            do {
                let output = try await Sdk.run("sdkmanager", ["--list"])
                try? FileManager.default.createDirectory(at: Self.listCache.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? output.write(to: Self.listCache, atomically: true, encoding: .utf8)
                availableImages = SystemImage.parseAvailable(output)
                images = SystemImage.merge(installed: SystemImage.scanInstalled(), available: availableImages)
            } catch { Log.error("sdkmanager --list failed: \(error)") }
        }
    }

    func download(_ image: SystemImage) {
        guard downloads[image.id] == nil else { return }
        downloads[image.id] = 0
        Task {
            do {
                if image.status == .broken, (try? FileManager.default.contentsOfDirectory(atPath: image.folder.path))?.isEmpty == true {
                    try FileManager.default.removeItem(at: image.folder)
                }
                _ = try await Sdk.run("sdkmanager", ["--install", image.package], input: String(repeating: "y\n", count: 8)) { line in
                    guard let range = line.range(of: "[0-9]+(?=%)", options: .regularExpression), let percent = Double(line[range]) else { return }
                    Task { @MainActor in if self.downloads[image.id] != nil { self.downloads[image.id] = percent / 100 } }
                }
            } catch { errorMessage = "无法下载 \(image.apiLabel)：\(error.localizedDescription)" }
            downloads[image.id] = nil
            images = SystemImage.merge(installed: SystemImage.scanInstalled(), available: availableImages)
        }
    }

    // MARK: - Running

    func status(of avd: Avd) -> Status { found[avd.id].map { .external(serial: $0.serial) } ?? .stopped }
    func running(_ id: String) -> RunningEmulator? { found[id] }
    /// Started from here and not yet seen running, or not any more.
    func isStarting(_ id: String) -> Bool { processes[id] != nil }

    func startWithoutWindow(_ avd: Avd, coldBoot: Bool, onExit: @escaping @MainActor () -> Void) throws {
        try avd.checkRunsOnThisMac()
        let avd = avd.config["hw.keyboard"] == "yes" ? avd : try enableKeyboard(avd)
        let taken = Set(found.values.compactMap(\.grpcPort))
        var port = 8554
        while taken.contains(port) || !Self.canBind(port) { port += 2 }
        let emulator = EmulatorProcess(avdName: avd.id, grpcPort: port, gpu: EmulatorProcess.gpuMode(for: avd),
                                       extraArguments: (coldBoot ? ["-no-snapshot-load"] : []) + ["-audio", "none"])
        emulator.onExit = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.processes[avd.id] = nil
                    onExit()
                }
            }
        }
        try emulator.start(logFile: EmulatorProcess.log(of: avd.id))
        processes[avd.id] = emulator
    }

    func stop(_ avd: Avd) {
        if let running = found[avd.id] { kill(running.pid, SIGINT) }
    }
}
