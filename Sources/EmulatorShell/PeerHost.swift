import Foundation
import Observation

/// What this computer does for its peers, with the device manager's means. Peers name AVDs, device types and images;
/// only ones in this manager's own lists are touched, and numbers and words that end up in a config are checked.
@MainActor
final class PeerHost: PeerBackend {
    nonisolated let computerName: String
    private unowned let manager: DeviceManager
    private unowned let peers: PeerStore

    private enum Phase { case booting, stopping }
    private var phases: [String: (phase: Phase, since: Date)] = [:]
    private var failures: [String: String] = [:]
    /// "avd fingerprint" of the adb questions being waited for.
    private var answering: Set<String> = []

    init(manager: DeviceManager, peers: PeerStore, computerName: String) {
        self.manager = manager
        self.peers = peers
        self.computerName = computerName
    }

    // MARK: - Pairing

    func isPaired(_ peer: PeerID) -> Bool { peers.isPaired(peer) }
    func ask(_ request: PeerPairingRequest) async -> Bool { await peers.ask(request) }
    func paired(with peer: PeerID, name: String, platform: PeerPlatform) { peers.remember(peer, name: name, platform: platform) }

    // MARK: - State

    func states() -> AsyncStream<PeerHostState> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { stream in
            let task = Task { [weak self] in
                var last: PeerHostState?, sent = Date.distantPast
                while !Task.isCancelled, let self {
                    let state = self.state()
                    if state != last || -sent.timeIntervalSinceNow > 15 {
                        stream.yield(state)
                        (last, sent) = (state, Date())
                    }
                    try? await Task.pause(for: .milliseconds(500))
                }
                stream.finish()
            }
            stream.onTermination = { _ in task.cancel() }
        }
    }

    private func state() -> PeerHostState {
        .with {
            $0.avds = manager.avds.map(describe)
            $0.problem = manager.sdkInstalled ? "" : "那台电脑上还没有安装 Android SDK。"
            $0.downloads = manager.downloads.sorted { $0.key < $1.key }.map { item in .with { $0.package = item.key; $0.progress = item.value } }
            $0.cpuCount = UInt32(ProcessInfo.processInfo.activeProcessorCount)
            $0.memoryBytes = ProcessInfo.processInfo.physicalMemory
            #if canImport(Darwin)
            let space = try? Sdk.avdHome.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            #else
            let space = (try? FileManager.default.attributesOfFileSystem(forPath: Sdk.root.path)[.systemFreeSize] as? NSNumber)?.int64Value
            #endif
            // Rounded, or every few bytes written would be a new state.
            $0.freeDiskBytes = (UInt64(max(0, space ?? 0)) >> 28) << 28
        }
    }

    private func describe(_ avd: Avd) -> PeerAvd {
        .with {
            $0.id = avd.id
            $0.name = avd.name
            $0.form = PeerAvdForm(manager.editForm(for: avd))
            $0.width = UInt32(avd.config["hw.lcd.width"] ?? "") ?? 0
            $0.height = UInt32(avd.config["hw.lcd.height"] ?? "") ?? 0
            $0.density = UInt32(avd.config["hw.lcd.density"] ?? "") ?? 0
            $0.api = manager.image(of: avd)?.apiLabel ?? ""
            $0.abi = avd.config["abi.type"] ?? ""
            $0.category = manager.category(of: avd).rawValue
            $0.sizeBytes = UInt64(max(0, manager.sizes[avd.id] ?? 0))
            let status = manager.status(of: avd)
            $0.state = switch (phases[avd.id]?.phase, status) {
            case (_, .stopped): phases[avd.id]?.phase == .booting ? .booting : .stopped
            case (.stopping, _), (_, .stopping): .stopping
            case (.booting, _), (_, .booting): .booting
            default: .running
            }
            if case .external = status { $0.external = phases[avd.id] == nil && !startedHere.contains(avd.id) }
            $0.failure = failures[avd.id] ?? ""
        }
    }

    /// Emulators peers had started, which are not some other program's.
    private var startedHere: Set<String> = []

    // MARK: - AVDs

    private func avd(_ id: String) throws -> Avd {
        guard let avd = manager.avds.first(where: { $0.id == id }) else { throw ShellError("那台电脑上没有这个模拟器了") }
        return avd
    }

    private func stoppedAvd(_ id: String) throws -> Avd {
        let avd = try avd(id)
        guard manager.status(of: avd).isStopped, phases[id] == nil else { throw ShellError("“\(avd.name)”正在运行，先停止它") }
        return avd
    }

    func catalog(refresh: Bool) async throws -> PeerCatalog {
        if refresh {
            manager.refreshAvailableImages()
            while manager.loadingAvailableImages { try await Task.pause(for: .milliseconds(300)) }
        }
        return .with {
            $0.deviceTypes = manager.deviceTypes.map { type in
                .with { $0.id = type.id; $0.name = type.name; $0.oem = type.oem; $0.category = type.category.rawValue }
            }
            // Only what runs on this computer's processor: the peer's may be another.
            $0.images = manager.images.filter(\.runsOnThisMac).map { image in
                .with { $0.package = image.package; $0.description_p = image.description; $0.installed = image.status == .installed }
            }
        }
    }

    private func check(_ form: PeerAvdForm, mode: AvdForm.Mode) throws -> AvdForm {
        var checked = AvdForm(form)
        checked.mode = mode
        // The name goes into config.ini, a line per setting.
        checked.name = String(form.name.filter { !$0.isNewline }.prefix(80))
        if let error = manager.nameError(checked) { throw ShellError(error) }
        guard let image = manager.images.first(where: { $0.id == form.image }), image.runsOnThisMac else { throw ShellError("那台电脑上没有这个系统镜像") }
        guard image.status == .installed else { throw ShellError("系统镜像还没有下载") }
        if mode == .create, !manager.deviceTypes.contains(where: { $0.id == form.deviceTypeID }) { throw ShellError("那台电脑上没有这个设备类型") }
        guard (512...65536).contains(form.ramMb), (2...1024).contains(form.dataGb), (0...131_072).contains(form.sdMb) else {
            throw ShellError("内存或存储大小超出范围")
        }
        let cameras = ["none", "emulated", "virtualscene", "webcam0"]
        guard cameras.contains(form.cameraBack), cameras.contains(form.cameraFront) else { throw ShellError("不支持的摄像头设置") }
        return checked
    }

    func create(_ form: PeerAvdForm) async throws -> String {
        let id = try await manager.create(try check(form, mode: .create))
        manager.reload()
        return id
    }

    func edit(_ id: String, _ form: PeerAvdForm) throws {
        try manager.apply(try check(form, mode: .edit(id)), to: try stoppedAvd(id), creating: false)
        manager.reload()
    }

    func delete(_ id: String) async throws {
        _ = try await Sdk.run("avdmanager", ["delete", "avd", "-n", try stoppedAvd(id).id])
        manager.reload()
    }

    func wipe(_ id: String) throws {
        manager.eraseData(of: try stoppedAvd(id))
        manager.reload()
    }

    func download(image package: String) throws {
        guard let image = manager.images.first(where: { $0.id == package }), image.runsOnThisMac else { throw ShellError("没有这个系统镜像") }
        if image.status != .installed { manager.download(image) }
    }

    // MARK: - Running

    func start(_ id: String, coldBoot: Bool) throws {
        let avd = try stoppedAvd(id)
        failures[id] = nil
        try manager.startWithoutWindow(avd, coldBoot: coldBoot) { [weak self] in self?.exited(id) }
        phases[id] = (.booting, Date())
        startedHere.insert(id)
        Log.info("a peer started \(id)")
        Task { await self.followBoot(id) }
    }

    private func exited(_ id: String) {
        if phases[id]?.phase == .booting { failures[id] = EmulatorProcess.failure(inLog: EmulatorProcess.log(of: id)) }
        phases[id] = nil
        startedHere.remove(id)
        manager.reload()
    }

    /// Asks the emulator itself: this computer's adb may not be let in (see `adbKeyOffered`).
    private func followBoot(_ id: String) async {
        var client: EmulatorClient?, connection: Task<Void, Error>?
        defer { client?.shutdown(); connection?.cancel() }
        while let phase = phases[id], phase.phase == .booting {
            if client == nil, let port = manager.running(id)?.grpcPort, let made = try? EmulatorClient(port: port) {
                client = made
                connection = Task { try await made.run() }
            }
            if await client?.isBooted() == true {
                if phases[id]?.phase == .booting { phases[id] = nil }
                return
            }
            // It may still get there; what it does then shows as running.
            if -phase.since.timeIntervalSinceNow > 300 { phases[id] = nil; return }
            try? await Task.pause(for: .seconds(1))
        }
    }

    func stop(_ id: String) throws {
        let avd = try avd(id)
        guard !manager.status(of: avd).isStopped else {
            // Just started, and not to be seen running yet.
            if phases[id] != nil { throw ShellError("它刚开始启动，过几秒再停止") }
            return
        }
        guard phases[id]?.phase != .stopping else { return }
        phases[id] = (.stopping, Date())
        manager.stop(avd)
        let pid = manager.running(id)?.pid
        Task {
            while phases[id]?.phase == .stopping {
                if manager.status(of: avd).isStopped { return phases[id] = nil }
                if let since = phases[id]?.since, -since.timeIntervalSinceNow > Double(EmulatorProcess.shutdownTimeout) {
                    if let pid, manager.running(id)?.pid == pid { kill(pid, SIGTERM) }
                    phases[id] = nil
                }
                try? await Task.pause(for: .milliseconds(500))
            }
        }
    }

    // MARK: - adb

    func adbPort(of id: String) throws -> Int {
        guard let port = manager.running(id)?.serialPort else { throw ShellError("它没有在运行") }
        return port + 1
    }

    func adbKeyOffered(fingerprint: String, on id: String) async {
        guard let serial = manager.running(id)?.serial, answering.insert("\(id) \(fingerprint)").inserted else { return }
        defer { answering.remove("\(id) \(fingerprint)") }
        var answered = false
        for _ in 0..<20 {
            // Connections that broke while it asked leave their questions behind, one over the other: all are answered.
            if await Self.answerPrompt(for: fingerprint, serial: serial) { answered = true } else if answered { break }
            try? await Task.pause(for: .seconds(1))
        }
        if answered {
            Log.info("\(id) now trusts a peer's adb key \(fingerprint)")
            if manager.running(id) != nil { failures[id] = nil }
            return
        }
        guard manager.running(id)?.serial == serial else { return }
        // Such as when `sudo adb` started this computer's adb server, with root's key.
        let trusted = (try? await Adb.text(["-s", serial, "get-state"], timeout: .seconds(5)))?.contains("device") == true
        failures[id] = trusted
            ? "模拟器没有问要不要允许调试。请在那台电脑上打开它的窗口，允许 USB 调试。"
            : "那台电脑自己的 adb 也没有得到这个模拟器的允许，所以没法替你允许。请在那台电脑上打开它的窗口，允许 USB 调试。"
        Log.error("\(id): no way to have it trust a peer's adb key \(fingerprint), own adb trusted: \(trusted)")
    }

    /// Allows the key if it is the one the emulator asks about right now.
    private static func answerPrompt(for fingerprint: String, serial: String) async -> Bool {
        let file = "/data/local/tmp/es-ui.xml"
        let read = "input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard; uiautomator dump \(file) >/dev/null 2>&1; cat \(file); rm -f \(file)"
        guard let xml = try? await Adb.shell(read, serial: serial, timeout: .seconds(15)),
              let prompt = DebuggingPrompt.parse(xml), prompt.fingerprint == fingerprint else { return false }
        let taps = [prompt.always, prompt.allow].compactMap { $0 }.map { "input tap \(Int($0.x)) \(Int($0.y))" }
        return (try? await Adb.shell(taps.joined(separator: "; sleep 0.3; "), serial: serial, timeout: .seconds(15))) != nil
    }
}

extension AvdForm {
    init(_ form: PeerAvdForm) {
        self.init()
        name = form.name
        nameTouched = true
        deviceTypeId = form.deviceTypeID
        imageId = form.image.isEmpty ? nil : form.image
        ramMB = String(form.ramMb)
        dataGB = String(form.dataGb)
        sdMB = String(form.sdMb)
        hostGpu = form.hostGpu
        coldBoot = form.coldBoot
        cameraBack = form.cameraBack
        cameraFront = form.cameraFront
        landscape = form.landscape
    }
}

extension PeerAvdForm {
    init(_ form: AvdForm) {
        self.init()
        name = form.name
        deviceTypeID = form.deviceTypeId
        image = form.imageId ?? ""
        ramMb = UInt32(form.ramMB) ?? 2048
        dataGb = UInt32(form.dataGB) ?? 6
        sdMb = UInt32(form.sdMB) ?? 512
        hostGpu = form.hostGpu
        coldBoot = form.coldBoot
        cameraBack = form.cameraBack
        cameraFront = form.cameraFront
        landscape = form.landscape
    }
}
