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
    var sizes: [String: Int64] = [:]
    var imageSizes: [String: Int64] = [:]
    /// Download progress per image package, 0...1.
    var downloads: [String: Double] = [:]
    @ObservationIgnored var downloadTasks: [String: Task<Void, Never>] = [:]
    var busy: Set<String> = []
    /// A short line under the selected emulator's buttons, e.g. after a wipe.
    var note: String?
    private(set) var loadingAvailableImages = false
    var sdkInstalled = Sdk.isInstalled
    /// Looked at only while there is no SDK: downloading one needs Java first.
    var java: JavaStatus = .missing
    /// Why the folder the user just picked was refused, on the onboarding page.
    var sdkFolderError: String?
    var javaFolderError: String?
    let installer = SdkInstaller()
    @ObservationIgnored var sdkRoot = Sdk.root
    var errorMessage: String?
    /// Why emulators do not get through their boot, by AVD (see `watchBoot`).
    var bootProblems: [String: String] = [:]
    /// Pids of the emulators being ended, by AVD (see `EmulatorEnding`).
    var ending: [String: Int32] = [:]
    let phones: PhysicalDeviceStore
    let peers: PeerStore

    private var found: [String: RunningEmulator] = [:] { didSet { seen.formUnion(found.keys) } }
    /// Seen running since they were last started.
    @ObservationIgnored private var seen: Set<String> = []
    /// Why emulators ended before they were seen running, by AVD.
    @ObservationIgnored private(set) var startFailures: [String: String] = [:]
    /// Pids of emulators whose gRPC port was open, by AVD.
    @ObservationIgnored private var listened: [String: Int32] = [:]
    /// The arguments a command gave for the emulators started last.
    @ObservationIgnored private var extraArguments: [String: [String]] = [:]
    private var processes: [String: EmulatorProcess] = [:]
    private var restarting: Set<String> = []
    @ObservationIgnored private var availableImages: [SystemImage] = []
    private static let listCache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("EmulatorShell/sdkmanager-list.txt")

    init() {
        phones = PhysicalDeviceStore()
        peers = PeerStore(phones: phones)
        if let cached = try? String(contentsOf: Self.listCache, encoding: .utf8) { availableImages = SystemImage.parseAvailable(cached) }
        peers.onError = { [weak self] in self?.errorMessage = $0 }
        phones.onError = { [weak self] in self?.errorMessage = $0 }
        installer.onInstalled = { [weak self] in self?.sdkChanged() }
        if !sdkInstalled { java = Java.status }
        reload()
        Task { [weak self] in
            while let self {
                let found = RunningEmulator.scan()
                if found != self.found { self.found = found }
                self.finishShutdowns()
                try? await Task.pause(for: .seconds(1))
            }
        }
        Task { await loadDeviceTypes() }
    }

    func loadDeviceTypes() async {
        guard sdkInstalled else { return }
        do { deviceTypes = try await DeviceType.load() } catch {
            Log.error("cannot list device definitions: \(error)")
            errorMessage = "无法读取设备类型列表：\(error.localizedDescription)"
        }
    }

    func reload() {
        update(\.avds, Avd.loadAll())
        rescanImages()
        update(\.found, RunningEmulator.scan())
        measureSizes()
    }

    func rescanImages() {
        update(\.images, SystemImage.merge(installed: SystemImage.scanInstalled(), available: availableImages))
    }

    /// Only a real change is set: the page is made anew with each, which closes a menu that is open on it.
    private func update<Value: Equatable>(_ path: ReferenceWritableKeyPath<DeviceManager, Value>, _ value: Value) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    func measureSizes() {
        let folders = avds.map { ($0.id, $0.folder) }, installed = images.filter { $0.status == .installed }.map { ($0.id, $0.folder) }
        Task {
            let (sizes, imageSizes) = await Task.detached {
                (Dictionary(folders.map { ($0.0, allocatedSize(of: $0.1)) }, uniquingKeysWith: { $1 }),
                 Dictionary(installed.map { ($0.0, allocatedSize(of: $0.1)) }, uniquingKeysWith: { $1 }))
            }.value
            if sizes != self.sizes { self.sizes = sizes }
            if imageSizes != self.imageSizes { self.imageSizes = imageSizes }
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
                rescanImages()
            } catch { Log.error("sdkmanager --list failed: \(error)") }
        }
    }

    // MARK: - Running

    func status(of avd: Avd) -> Status {
        guard let running = found[avd.id] else { return processes[avd.id] == nil ? .stopped : .booting }
        return ending[avd.id] == running.pid ? .stopping : .external(serial: running.serial)
    }
    func running(_ id: String) -> RunningEmulator? { found[id] }
    /// Started from here and not yet seen running, or not any more.
    func isStarting(_ id: String) -> Bool { processes[id] != nil }

    func start(_ avd: Avd, coldBoot: Bool = false, extraArguments: [String] = []) -> Bool {
        guard status(of: avd).isStopped else { return true }
        note = nil
        self.extraArguments[avd.id] = extraArguments
        startFailures[avd.id] = nil
        seen.remove(avd.id)
        do {
            try startWithoutWindow(avd, coldBoot: coldBoot, extraArguments: extraArguments) { [weak self] in
                guard let self, !self.seen.contains(avd.id) else { return }
                let failure = EmulatorProcess.failure(inLog: EmulatorProcess.log(of: avd.id))
                self.startFailures[avd.id] = failure
                self.errorMessage = "“\(avd.name)”\(failure)"
            }
            Task { await watchBoot(avd.id) }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func startWithoutWindow(_ avd: Avd, coldBoot: Bool, extraArguments: [String] = [], onExit: @escaping @MainActor () -> Void) throws {
        try avd.checkRunsOnThisMac()
        let avd = avd.config["hw.keyboard"] == "yes" ? avd : try enableKeyboard(avd)
        let taken = Set(found.values.compactMap(\.grpcPort))
        var port = 8554
        while taken.contains(port) || !Self.canBind(port) { port += 2 }
        let emulator = EmulatorProcess(avdName: avd.id, grpcPort: port, gpu: EmulatorProcess.gpuMode(for: avd),
                                       extraArguments: (coldBoot ? ["-no-snapshot-load"] : [])
                                           // Its own sound output can hang it, so the app plays the sound; only that reaches the microphone, though.
                                           + (EmulatorForwarder.choosesAudio(extraArguments) ? [] : Self.usesMicrophone(avd.id) ? ["-audio", "pa", "-allow-host-audio"] : ["-audio", "none"])
                                           + EmulatorProcess.linuxArguments(sysdir: avd.sysdir) + extraArguments)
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

    func choosesAudio(_ id: String) -> Bool { EmulatorForwarder.choosesAudio(extraArguments[id] ?? []) }
    static func usesMicrophone(_ id: String) -> Bool { UserDefaults.standard.bool(forKey: "microphone.\(id)") }
    static func setUsesMicrophone(_ on: Bool, _ id: String) { UserDefaults.keep(on, forKey: "microphone.\(id)") }

    func isRestarting(_ id: String) -> Bool { restarting.contains(id) }

    /// Stops it, saving its state, and starts it again.
    func restart(_ avd: Avd) {
        guard let running = found[avd.id], restarting.insert(avd.id).inserted else { return }
        end(running)
        Task {
            defer { restarting.remove(avd.id) }
            for _ in 0..<240 where found[avd.id] != nil || processes[avd.id] != nil { try? await Task.pause(for: .milliseconds(500)) }
            if status(of: avd).isStopped { _ = start(avd, extraArguments: EmulatorForwarder.again(extraArguments[avd.id] ?? [])) }
        }
    }

    func stop(_ avd: Avd) {
        if let running = found[avd.id] { end(running) }
    }

    private func end(_ running: RunningEmulator) {
        // Only for one started from here the log is sure to be its own.
        end(running, byForce: false, log: processes[running.avdId] == nil ? nil : EmulatorProcess.log(of: running.avdId))
    }

    /// Android Studio and `adb emu kill` have an emulator shut down without telling this app. While its screen is
    /// mirrored it then hangs once its state is saved. Its gRPC port closes before, which shows that it is time.
    private func finishShutdowns() {
        let ports = Self.listeningPorts()
        for (id, running) in found where processes[id] != nil && ending[id] != running.pid {
            guard let port = running.grpcPort else { continue }
            if ports.contains(port) { listened[id] = running.pid } else if listened[id] == running.pid { end(running) }
        }
    }

    /// The TCP ports of this computer that take connections.
    static func listeningPorts() -> Set<Int> {
        var ports: Set<Int> = []
        for file in ["/proc/net/tcp", "/proc/net/tcp6"] {
            for line in ((try? String(contentsOfFile: file, encoding: .utf8)) ?? "").split(separator: "\n").dropFirst() {
                // "sl local_address rem_address st …", addresses as hexadecimal "address:port", 0A for listening.
                let fields = line.split(separator: " ")
                guard fields.count > 3, fields[3] == "0A", let port = fields[1].split(separator: ":").last.flatMap({ Int($0, radix: 16) }) else { continue }
                ports.insert(port)
            }
        }
        return ports
    }
}
