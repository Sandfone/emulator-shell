import AppKit
import Observation
import UniformTypeIdentifiers

/// The device manager's state: AVDs, device definitions, system images, and the devices this app runs.
@MainActor
@Observable
final class DeviceManager {
    enum Status: Equatable {
        case stopped, booting, stopping
        case running(serial: String?)
        /// Started by something else (Android Studio, the command line).
        case external(serial: String?)

        var isStopped: Bool { self == .stopped }
    }

    enum Sheet: Identifiable {
        case form(AvdForm)
        case images
        case pairing
        case sdk
        /// Adding a host, or editing one.
        case remoteHost(RemoteHost?)
        /// Finding other computers, pairing with one and sharing this one.
        case peers
        case peerForm(PeerLink, AvdForm)
        case peerImages(PeerLink)
        var id: String {
            switch self {
            case .form: "form"
            case .images: "images"
            case .pairing: "pairing"
            case .sdk: "sdk"
            case .remoteHost: "remoteHost"
            case .peers: "peers"
            case .peerForm: "peerForm"
            case .peerImages: "peerImages"
            }
        }
    }

    enum Confirmation: Identifiable {
        case delete(Avd), wipe(Avd), forceStop(Avd), removeHost(RemoteHost)
        case deletePeerAvd(PeerLink, PeerAvd), wipePeerAvd(PeerLink, PeerAvd), forgetPeer(PeerLink)
        var id: String {
            switch self {
            case let .delete(avd): "delete-\(avd.id)"
            case let .wipe(avd): "wipe-\(avd.id)"
            case let .forceStop(avd): "force-\(avd.id)"
            case let .removeHost(host): "host-\(host.id)"
            case let .deletePeerAvd(link, avd): "delete-\(link.id)-\(avd.id)"
            case let .wipePeerAvd(link, avd): "wipe-\(link.id)-\(avd.id)"
            case let .forgetPeer(link): "peer-\(link.id)"
            }
        }
    }

    var avds: [Avd] = []
    /// Why emulators started without a window do not get through their boot, by AVD (see `watchBoot`).
    var bootProblems: [String: String] = [:]
    /// Pids of the emulators being ended that no window here started, by AVD (see `EmulatorEnding`).
    var ending: [String: Int32] = [:]
    /// AVDs being looked at before their window opens.
    @ObservationIgnored private var attaching: Set<String> = []
    /// Phones and tablets connected over USB or Wi-Fi.
    let phones: PhysicalDeviceStore
    /// Other computers whose emulators are shown here.
    let remotes: RemoteHostStore
    /// Other computers running this app.
    let peers: PeerStore
    var deviceTypes: [DeviceType] = []
    var images: [SystemImage] = []
    var selection: String?
    var filter = ""
    var sheet: Sheet?
    /// The images sheet was opened from the form, which comes back when it closes.
    var formUnderImages: AvdForm?
    var peerFormUnderImages: AvdForm?
    var confirmation: Confirmation?
    var errorMessage: String?
    /// A short line under the selected device's buttons, e.g. after a wipe.
    var note: String?
    var busy: Set<String> = []
    var sizes: [String: Int64] = [:]
    var imageSizes: [String: Int64] = [:]
    /// Download progress per image package, 0...1.
    var downloads: [String: Double] = [:]
    var loadingAvailableImages = false
    var availableImagesUpdated: Date?

    /// Whether `Sdk.root` holds an SDK; without one the detail pane shows the onboarding pages.
    private(set) var sdkInstalled = Sdk.isInstalled
    /// Looked at only while there is no SDK: downloading one needs Java first.
    private(set) var java: JavaStatus = .missing
    /// Why the folder the user just picked was refused, on the onboarding page.
    var sdkFolderError: String?
    var javaFolderError: String?
    let installer = SdkInstaller()
    @ObservationIgnored private var sdkRoot = Sdk.root

    private(set) var sessionStates: [String: DeviceSession.State] = [:]
    private var external: [String: RunningEmulator] = [:]
    /// The app each external emulator was started from, by emulator pid; `nil` once looked for and none found.
    @ObservationIgnored private var owners: [Int32: NSRunningApplication?] = [:]
    @ObservationIgnored private var sessions: [String: DeviceSession] = [:]
    /// Emulators started for peers, kept to hear of their exit.
    @ObservationIgnored private var withoutWindow: [String: EmulatorProcess] = [:]
    /// Devices being restarted, with the arguments they start again with once stopped.
    @ObservationIgnored private var restarting: [String: [String]] = [:]
    @ObservationIgnored private var downloadTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var availableImages: [SystemImage] = []
    @ObservationIgnored private var timer: Timer?

    private static let listCache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("EmulatorShell/sdkmanager-list.txt")

    init() {
        phones = PhysicalDeviceStore()
        remotes = RemoteHostStore(phones: phones)
        peers = PeerStore(phones: phones)
        if let cached = try? String(contentsOf: Self.listCache, encoding: .utf8) {
            availableImages = SystemImage.parseAvailable(cached)
            availableImagesUpdated = (try? Self.listCache.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        phones.onError = { [weak self] message in self?.errorMessage = message }
        remotes.onError = { [weak self] message in self?.errorMessage = message }
        peers.onError = { [weak self] message in self?.errorMessage = message }
        installer.onInstalled = { [weak self] in self?.sdkChanged() }
        if !sdkInstalled { java = Java.status }
        reload()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshRunning() }
        }
        Task { await loadDeviceTypes() }
    }

    // MARK: - SDK

    /// The onboarding pages replace the detail pane while there is no SDK, and stay through a download
    /// (the first part to arrive already makes the folder an SDK) and its failure.
    var showsOnboarding: Bool { !sdkInstalled || installer.phase == .installing || installer.phase == .failed }

    /// Looks for the SDK and Java again: when the app comes to the front, the user may have installed or moved
    /// either meanwhile.
    func refreshEnvironment() {
        guard !installer.isInstalling else { return }
        Sdk.refresh()
        if Sdk.root != sdkRoot || Sdk.isInstalled != sdkInstalled {
            sdkChanged()
        } else {
            if !sdkInstalled { java = Java.status }
            installer.refreshStatuses()
            reload()
        }
    }

    /// Everything read from the SDK is read again from the one now in use.
    func sdkChanged() {
        Sdk.refresh()
        sdkRoot = Sdk.root
        sdkInstalled = Sdk.isInstalled
        java = sdkInstalled ? java : Java.status
        sdkFolderError = nil
        installer.refreshStatuses()
        deviceTypes = []
        reload()
        phones.sdkChanged()
        Task { await loadDeviceTypes() }
    }

    /// Uses `folder` from now on, also when launched with `ANDROID_HOME` set.
    func useSdk(_ folder: URL) {
        UserDefaults.standard.set(folder.standardizedFileURL.path, forKey: Sdk.chosenKey)
        SdkFolder.remember(folder)
        sdkChanged()
    }

    /// The onboarding page's 选择 SDK 文件夹…: a folder that holds no SDK is refused there. Picking its parent
    /// (`~/Library/Android`) is taken to mean the `sdk` inside.
    func chooseSdkFolder() {
        guard let picked = Self.pickFolder(message: "选择 Android SDK 所在的文件夹（含有 emulator、platform-tools 的那个）",
                                           startingAt: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library"))
        else { return }
        if let folder = [picked, picked.appendingPathComponent("sdk")].first(where: Sdk.isSdk) {
            useSdk(folder)
        } else {
            sdkFolderError = "「\(picked.lastPathComponent)」不是 Android SDK 文件夹：里面没有 emulator、platform-tools 或 cmdline-tools。"
        }
    }

    /// The onboarding page's 选择 Java 位置…: a JDK's home folder or its `.jdk` bundle, version 17 or later.
    func chooseJava() {
        guard let picked = Self.pickFolder(message: "选择 Java 17 或更高版本的文件夹（JDK 的 Home 文件夹或 .jdk）",
                                           startingAt: URL(fileURLWithPath: "/Library/Java/JavaVirtualMachines"))
        else { return }
        guard let home = Java.normalizedHome(picked), let version = Java.version(ofHome: home) else {
            javaFolderError = "「\(picked.lastPathComponent)」里没有 Java（找不到 bin/java）。"
            return
        }
        guard version.major >= Java.minimumVersion else {
            javaFolderError = "「\(picked.lastPathComponent)」是 Java \(version.text)，需要 \(Java.minimumVersion) 或更高版本。"
            return
        }
        javaFolderError = nil
        UserDefaults.standard.set(home.path, forKey: Java.chosenKey)
        Java.refresh()
        java = Java.status
    }

    static func pickFolder(message: String, startingAt folder: URL) -> URL? {
        let panel = NSOpenPanel()
        panel.message = message
        panel.prompt = "选择"
        panel.canChooseDirectories = true
        // A .jdk is a bundle, which only a panel that also picks files lets one choose.
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.folder, .bundle, .package]
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder
        return panel.runModal() == .OK ? panel.url : nil
    }

    // MARK: - Reading

    func reload() {
        avds = Avd.loadAll()
        if selection == nil || !avds.contains(where: { $0.id == selection }) && selectedPhysical == nil
            && !(selection == Self.physicalHelpTag && showsPhysicalHelp) && !selectionIsRemote {
            selection = phones.ownDevices.first?.id ?? avds.first?.id
        }
        images = SystemImage.merge(installed: SystemImage.scanInstalled(), available: availableImages)
        refreshRunning()
        measureSizes()
    }

    var selectedAvd: Avd? { avds.first { $0.id == selection } }
    /// A remote host or one of its emulators is selected, also while the host's AVDs are not known.
    var selectionIsRemote: Bool {
        remotes.link(tag: selection) != nil || remotes.links.contains { selection?.hasPrefix($0.deviceId("")) == true }
            || peers.link(tag: selection) != nil || peers.links.contains { selection?.hasPrefix($0.deviceId("")) == true }
    }
    var selectedPhysical: PhysicalDevice? { phones.devices.first { $0.id == selection } }
    var runningSessions: [DeviceSession] { Array(sessions.values) }

    /// The windows of the devices shown in this app, emulators and phones, minimized ones included.
    var deviceWindows: [NSWindow] {
        (sessions.values.compactMap(\.window) + phones.sessions.values.compactMap(\.window))
            .filter { $0.isVisible || $0.isMiniaturized }
    }

    func session(for window: NSWindow?) -> DeviceSession? {
        guard let window else { return nil }
        return sessions.values.first { $0.window === window } ?? phones.sessions.values.first { $0.window === window }
    }

    /// The selection of the sidebar's row offering to install platform-tools, shown only without adb.
    static let physicalHelpTag = "device:"
    var showsPhysicalHelp: Bool { !phones.adbInstalled }

    /// A physical device's row is keyed by its serial number once that is read; until then by adb's serial.
    /// A selected row whose key changed stays selected.
    func followPhysicalSelection() {
        // The help row goes once adb is installed.
        if selection == Self.physicalHelpTag && !showsPhysicalHelp { selection = phones.ownDevices.first?.id ?? avds.first?.id }
        guard let selection, selection.hasPrefix("device:"), selection != Self.physicalHelpTag, selectedPhysical == nil else { return }
        let serial = String(selection.dropFirst("device:".count))
        if let device = phones.devices.first(where: { $0.serials.contains(serial) }) {
            self.selection = device.id
        }
    }

    func removeHost(_ host: RemoteHost) {
        let wasSelected = selectionIsRemote
        remotes.remove(host.id)
        if wasSelected, !selectionIsRemote { selection = phones.ownDevices.first?.id ?? avds.first?.id }
    }

    func forgetPeer(_ link: PeerLink) {
        let wasSelected = selectionIsRemote
        peers.forget(link.known.id)
        if wasSelected, !selectionIsRemote { selection = phones.ownDevices.first?.id ?? avds.first?.id }
    }

    /// A selected emulator that was deleted gives way to its computer. While a computer is away its emulators stay.
    func followPeerSelection() {
        guard let selection, peers.emulator(tag: selection) == nil,
              let link = peers.links.first(where: { $0.state == .online && selection.hasPrefix($0.deviceId("")) }) else { return }
        self.selection = link.tag
    }

    func newPeerAvd(on link: PeerLink) { sheet = .peerForm(link, AvdForm()) }

    func editPeerAvd(_ avd: PeerAvd, on link: PeerLink) {
        var form = AvdForm(avd.form)
        form.mode = .edit(avd.id)
        sheet = .peerForm(link, form)
    }

    func mirror(_ device: PhysicalDevice) {
        phones.mirror(device.id, cascade: sessions.count + phones.sessions.count)
    }

    func status(of avd: Avd) -> Status {
        switch sessionStates[avd.id] {
        case .booting: return .booting
        case .running: return .running(serial: external[avd.id]?.serial)
        case .stopping: return .stopping
        case .stopped, nil:
            guard let running = external[avd.id] else { return .stopped }
            return ending[avd.id] == running.pid ? .stopping : .external(serial: running.serial)
        }
    }

    func thumbnail(of avd: Avd) -> DeviceThumbnail? {
        sessions[avd.id]?.thumbnail()
    }

    private func refreshRunning() {
        let found = RunningEmulator.scan()
        if found != external { external = found }
        let pids = Set(found.values.map(\.pid))
        owners = owners.filter { pids.contains($0.key) }
    }

    private func measureSizes() {
        let folders = avds.map { ($0.id, $0.folder) }
        let installed = images.filter { $0.status == .installed }.map { ($0.id, $0.folder) }
        Task { [weak self] in
            let (avdSizes, imageSizes) = await Task.detached {
                (Dictionary(uniqueKeysWithValues: folders.map { ($0.0, allocatedSize(of: $0.1)) }),
                 Dictionary(uniqueKeysWithValues: installed.map { ($0.0, allocatedSize(of: $0.1)) }))
            }.value
            self?.sizes = avdSizes
            self?.imageSizes = imageSizes
        }
    }

    private func loadDeviceTypes() async {
        // Without avdmanager or Java there is nothing to read; the onboarding page or the form says why.
        guard sdkInstalled, FileManager.default.isExecutableFile(atPath: Sdk.tool("avdmanager").path),
              case .found = Java.status else { return }
        do {
            deviceTypes = try await DeviceType.load()
        } catch {
            Log.error("cannot list device definitions: \(error)")
            errorMessage = "无法读取设备类型列表：\(error.localizedDescription)"
        }
    }

    /// `sdkmanager --list` needs the network and takes a while, so the last result is shown meanwhile.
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
                availableImagesUpdated = Date()
                images = SystemImage.merge(installed: SystemImage.scanInstalled(), available: availableImages)
            } catch {
                Log.error("sdkmanager --list failed: \(error)")
            }
        }
    }

    // MARK: - Running devices

    func start(_ avd: Avd, coldBoot: Bool = false, extraArguments: [String] = []) {
        guard status(of: avd).isStopped else { return }
        var avd = avd
        var notes: [String] = []
        if avd.config["hw.keyboard"] != "yes" {
            do {
                avd = try enableKeyboard(avd)
                notes.append("已开启键盘输入：没有它，按键和文字输入都到不了设备。硬件配置变了，这次会冷启动。")
            } catch {
                errorMessage = "无法开启“\(avd.name)”的键盘输入：\(error.localizedDescription)"
                return
            }
        }
        if coldBoot { notes.append("冷启动：忽略快照，从头开机。") }
        do {
            let session = try DeviceSession(avd: avd, grpcPort: freeGrpcPort(), coldBoot: coldBoot,
                                            extraArguments: extraArguments, cascade: sessions.count)
            register(session)
            session.onRestart = { [weak self, weak session] in
                guard let self, let session else { return }
                self.restarting[avd.id] = extraArguments
                session.stop()
            }
            note = notes.isEmpty ? nil : notes.joined(separator: "\n")
        } catch {
            errorMessage = "无法启动“\(avd.name)”：\(error.localizedDescription)"
        }
    }

    /// Follows a session's state until it stops, then starts it again if it is restarting.
    private func register(_ session: DeviceSession) {
        let avd = session.avd
        sessions[avd.id] = session
        sessionStates[avd.id] = session.state
        session.onStateChange = { [weak self] state in
            guard let self else { return }
            self.sessionStates[avd.id] = state
            if state == .stopped {
                self.sessions[avd.id] = nil
                self.sessionStates[avd.id] = nil
                self.refreshRunning()
                self.measureSizes()
                if let arguments = self.restarting.removeValue(forKey: avd.id) {
                    self.start(self.avds.first { $0.id == avd.id } ?? avd, extraArguments: arguments)
                }
            }
        }
    }

    /// Why a device another program runs cannot be shown in this app; nil if it can.
    func attachProblem(_ avd: Avd) -> String? {
        guard let running = external[avd.id] else { return nil }
        if running.grpcPort == nil { return "它启动时没有开启 gRPC，本 App 连不上。" }
        if running.usesJwt && running.grpcToken == nil {
            return "它用 JWT 校验 gRPC 访问（新版 Android Studio 的做法），本 App 还不支持。"
        }
        return nil
    }

    enum Attachment { case shown, failed, stuck, ended }

    /// Shows a device another program runs in a window of this app, over its gRPC port. Closing the window
    /// leaves the device running.
    func attach(_ avd: Avd) { Task { await attachIfAnswering(avd) } }

    /// For one that hangs, offers to end it instead: a window would only wait for it.
    @discardableResult
    func attachIfAnswering(_ avd: Avd) async -> Attachment {
        guard case .external = status(of: avd), let running = external[avd.id] else { return .failed }
        // Another Emulator Shell already shows it in a window like this one: a second would only repeat it.
        if isInOtherEmulatorShell(avd) {
            showInOwner(avd)
            return .shown
        }
        if let problem = attachProblem(avd) {
            errorMessage = "无法在本 App 中显示“\(avd.name)”：\(problem)"
            return .failed
        }
        guard attaching.insert(avd.id).inserted else { return .failed }
        defer { attaching.remove(avd.id) }
        if await running.isStuck() {
            Log.error("\(avd.id) (pid \(running.pid)) does not answer on its gRPC port")
            let alert = NSAlert()
            alert.messageText = "“\(avd.name)”没有响应"
            alert.informativeText = Self.stuckWarning
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "强制结束").hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return .stuck }
            end(running, byForce: true)
            return .ended
        }
        // It may have been stopped, or shown, meanwhile.
        guard case .external = status(of: avd), external[avd.id]?.pid == running.pid else { return .failed }
        if avd.config["hw.keyboard"] != "yes" {
            note = "这台设备没开键盘输入（hw.keyboard），按键和文字输入到不了它；由本 App 启动时会自动开启。"
        }
        do {
            register(try DeviceSession(avd: avd, attachingTo: running, cascade: sessions.count))
            return .shown
        } catch {
            errorMessage = "无法在本 App 中显示“\(avd.name)”：\(error.localizedDescription)"
            return .failed
        }
    }

    /// The app a device another program runs was started from: the nearest of the emulator process and its
    /// ancestors that is an app with windows (Android Studio, Terminal, another Emulator Shell, or the
    /// emulator itself when it has its own window).
    func owner(of avd: Avd) -> NSRunningApplication? {
        guard let running = external[avd.id] else { return nil }
        if let known = owners[running.pid] { return known }
        var pid = running.pid
        var found: NSRunningApplication?
        while pid > 1 {
            if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular {
                found = app == .current ? nil : app
                break
            }
            guard let parent = Self.parent(of: pid) else { break }
            pid = parent
        }
        owners[running.pid] = .some(found)
        return found
    }

    private static func parent(of pid: Int32) -> Int32? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    /// Brings forward the app a device another program runs was started from; another Emulator Shell is
    /// also asked to bring that device's window forward.
    func showInOwner(_ avd: Avd) {
        guard let app = owner(of: avd) else { return }
        if Self.isEmulatorShell(app) {
            DistributedNotificationCenter.default().postNotificationName(
                Self.showDeviceNotification, object: avd.id,
                userInfo: ["pid": Int(app.processIdentifier)], deliverImmediately: true)
        }
        app.activate()
    }

    /// Whether a device another program runs was started, and is shown, by another copy of this app.
    func isInOtherEmulatorShell(_ avd: Avd) -> Bool {
        owner(of: avd).map(Self.isEmulatorShell) ?? false
    }

    /// Whether `app` is another copy of this app, also when run through the `emulator-shell` link.
    static func isEmulatorShell(_ app: NSRunningApplication) -> Bool {
        app.bundleIdentifier == "EmulatorShell"
            || app.executableURL?.resolvingSymlinksInPath().lastPathComponent == "EmulatorShell"
    }

    /// Posted by one Emulator Shell to another, with the AVD id as object and the receiver's pid in userInfo.
    static let showDeviceNotification = Notification.Name("EmulatorShell.showDevice")

    /// Brings forward this app's window of a device when another Emulator Shell asks.
    func listenForShowRequests() {
        DistributedNotificationCenter.default().addObserver(forName: Self.showDeviceNotification, object: nil, queue: .main) { [weak self] note in
            guard let avdId = note.object as? String,
                  note.userInfo?["pid"] as? Int == Int(ProcessInfo.processInfo.processIdentifier) else { return }
            MainActor.assumeIsolated { self?.sessions[avdId]?.bringToFront() }
        }
    }

    /// Runs an emulator for a peer: without a window here. To this app it is then like one another program
    /// started, which the user can show, and which goes on when the app quits.
    func startWithoutWindow(_ avd: Avd, coldBoot: Bool, onExit: @escaping @MainActor () -> Void) throws {
        try avd.checkRunsOnThisMac()
        let avd = avd.config["hw.keyboard"] == "yes" ? avd : try enableKeyboard(avd)
        let emulator = EmulatorProcess(avdName: avd.id, grpcPort: freeGrpcPort(), gpu: EmulatorProcess.gpuMode(for: avd),
                                       extraArguments: (coldBoot ? ["-no-snapshot-load"] : []) + ["-audio", "none"])
        emulator.onExit = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.withoutWindow[avd.id] = nil
                    onExit()
                }
            }
        }
        try emulator.start(logFile: EmulatorProcess.log(of: avd.id))
        withoutWindow[avd.id] = emulator
    }

    /// The emulator process of an AVD, whoever started it, with its ports.
    func running(_ id: String) -> RunningEmulator? { external[id] }

    func stop(_ avd: Avd) {
        if let session = sessions[avd.id] {
            session.stop()
        } else if let running = external[avd.id] {
            end(running, byForce: false)
        }
    }

    func showWindow(of avd: Avd) {
        sessions[avd.id]?.bringToFront()
    }

    /// The first even port from 8554 that no emulator uses and nothing else is listening on.
    private func freeGrpcPort() -> Int {
        let taken = Set(sessions.values.map(\.grpcPort) + external.values.compactMap(\.grpcPort))
        var port = 8554
        while taken.contains(port) || !Self.canBind(port) { port += 2 }
        return port
    }

    // MARK: - Creating and editing

    func imageProblem(_ form: AvdForm, category: DeviceCategory) -> String? {
        guard let image = images.first(where: { $0.id == form.imageId }), image.family == category.family else {
            return "还没有安装\(category.title)可用的系统镜像。"
        }
        if let progress = downloads[image.id] { return "正在下载 \(image.apiLabel)（\(Int(progress * 100))%）…" }
        if image.status == .broken { return "这个镜像目录是空的，安装没有完成。重新下载后才能使用。" }
        if image.status == .available { return "这个镜像还没有下载。" }
        if !image.runsOnThisMac { return "这个镜像是 \(image.platformLabel) 平台的，这台 Mac（\(HostPlatform.chip)）运行不了。请换一个 \(HostPlatform.label) 平台的镜像。" }
        return nil
    }

    func submit(_ form: AvdForm) {
        busy.insert("form")
        Task {
            defer { busy.remove("form") }
            do {
                switch form.mode {
                case .create:
                    let id = try await create(form)
                    reload()
                    selection = id
                    note = nil
                case let .edit(id):
                    guard let avd = avds.first(where: { $0.id == id }) else { return }
                    try apply(form, to: avd, creating: false)
                    reload()
                    note = "已保存。改动在下次启动时生效。"
                }
                sheet = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func duplicate(_ avd: Avd) {
        var form = editForm(for: avd)
        form.mode = .create
        form.name = uniqueName("\(avd.name) 副本")
        submit(form)
    }

    // MARK: - Removing

    /// Deletes the user data and snapshots, as a factory reset; the next boot starts like a new device.
    func wipe(_ avd: Avd) {
        eraseData(of: avd)
        note = "数据已擦除，下次启动会像新机一样开机。"
        measureSizes()
    }

    func delete(_ avd: Avd) {
        busy.insert(avd.id)
        Task {
            defer { busy.remove(avd.id) }
            do {
                _ = try await Sdk.run("avdmanager", ["delete", "avd", "-n", avd.id])
                note = nil
                reload()
            } catch {
                errorMessage = "无法删除“\(avd.name)”：\(error.localizedDescription)"
            }
        }
    }

    func reveal(_ avd: Avd) {
        NSWorkspace.shared.activateFileViewerSelecting([avd.folder])
    }

    // MARK: - System images

    func download(_ image: SystemImage) {
        guard downloads[image.id] == nil else { return }
        downloads[image.id] = 0
        let package = image.package
        downloadTasks[image.id] = Task {
            defer {
                downloads[image.id] = nil
                downloadTasks[image.id] = nil
            }
            do {
                // An interrupted install leaves an empty folder that sdkmanager treats as installed.
                let folder = image.folder
                if image.status == .broken, (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
                    try FileManager.default.removeItem(at: folder)
                }
                _ = try await Sdk.run("sdkmanager", ["--install", package], input: String(repeating: "y\n", count: 8)) { line in
                    guard let range = line.range(of: #"[0-9]+(?=%)"#, options: .regularExpression),
                          let percent = Double(line[range]) else { return }
                    Task { @MainActor in
                        if self.downloads[image.id] != nil { self.downloads[image.id] = percent / 100 }
                    }
                }
            } catch is CancellationError {
            } catch {
                errorMessage = "无法下载 \(image.apiLabel)：\(error.localizedDescription)"
            }
            images = SystemImage.merge(installed: SystemImage.scanInstalled(), available: availableImages)
            measureSizes()
        }
    }

    func cancelDownload(_ image: SystemImage) {
        downloadTasks[image.id]?.cancel()
    }

    func isInUse(_ image: SystemImage) -> Bool {
        avds.contains { $0.sysdir == image.sysdir }
    }

    func uninstall(_ image: SystemImage) {
        busy.insert(image.id)
        Task {
            defer { busy.remove(image.id) }
            do {
                _ = try await Sdk.run("sdkmanager", ["--uninstall", image.package])
            } catch {
                errorMessage = "无法删除 \(image.apiLabel)：\(error.localizedDescription)"
            }
            images = SystemImage.merge(installed: SystemImage.scanInstalled(), available: availableImages)
        }
    }

    // MARK: - Quitting

    var hasSessions: Bool { !sessions.isEmpty || phones.hasWork }
    /// Whether a device is between its two runs of a restart, with no window meanwhile.
    var isRestarting: Bool { !restarting.isEmpty }

    /// Shuts every device down, saving snapshots, and calls `done` once all emulators have exited.
    func stopAllSessions(then done: @escaping () -> Void) {
        var waiting = 2
        let finished = { waiting -= 1; if waiting == 0 { done() } }
        phones.stopAll(then: finished)
        DeviceSession.stopAll(Array(sessions.values), then: finished)
    }

    func stopAllSessions() {
        DeviceSession.stopAll(Array(sessions.values))
    }
}
