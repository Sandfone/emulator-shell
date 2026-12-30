#if canImport(AppKit)
import AppKit
#else
import Foundation
#endif
import GRPCCore
import Observation

/// The other Emulator Shells: the ones paired with, the ones nearby, and this one as they see it.
@MainActor
@Observable
final class PeerStore {
    /// One paired with, as kept in the defaults.
    struct Known: Codable, Hashable, Identifiable {
        let id: PeerID
        var name: String
        var platform: Int
        /// Where it was last reached, for when it is not announced here (another subnet, a VPN).
        var addresses: [String] = []
        var port = PeerServer.defaultPort
        var pairedAt = Date()
    }

    /// Pairing with another computer, from this side.
    struct Pairing: Equatable {
        enum Step: Equatable { case connecting, comparing(String), failed(String) }
        let name: String
        var step: Step = .connecting
    }

    private(set) var links: [PeerLink] = []
    private(set) var found: [PeerDiscovery.Found] = []
    private(set) var pairing: Pairing?
    /// The computer last paired with from this side.
    private(set) var lastPaired: PeerID?
    /// Another computer asking to pair with this one.
    private(set) var incoming: PeerPairingRequest?
    /// Why this computer cannot be used by others although it is shared.
    private(set) var serverProblem: String?
    private(set) var serverPort: Int?
    let computerName: String

    /// Whether other computers find this one and paired ones may use it.
    var isShared: Bool {
        didSet {
            guard isShared != oldValue else { return }
            Self.keep(isShared, Self.sharedKey)
            isShared ? startServer() : stopServer()
        }
    }

    @ObservationIgnored var onError: ((String) -> Void)?
    /// Shows or closes the window asking about `incoming`.
    @ObservationIgnored var onIncoming: ((PeerPairingRequest?) -> Void)?
    @ObservationIgnored private let phones: PhysicalDeviceStore
    @ObservationIgnored private var identity: PeerIdentity?
    @ObservationIgnored private var host: PeerHost?
    @ObservationIgnored private var discovery: PeerDiscovery?
    @ObservationIgnored private var server: PeerServer?
    @ObservationIgnored private var serverTask: Task<Void, Never>?
    @ObservationIgnored private var pairingTask: Task<Void, Never>?
    @ObservationIgnored private var answer: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var refusedAt = Date.distantPast
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?

    private static let knownKey = "pairedPeers", sharedKey = "shareWithPeers"

    /// Off the Mac nothing writes the defaults to disk unless asked to.
    private static func keep(_ value: Any?, _ key: String) {
        UserDefaults.standard.set(value, forKey: key)
        UserDefaults.standard.synchronize()
    }

    init(phones: PhysicalDeviceStore) {
        self.phones = phones
        computerName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        isShared = UserDefaults.standard.object(forKey: Self.sharedKey) as? Bool ?? false
        let known = UserDefaults.standard.data(forKey: Self.knownKey).flatMap { try? JSONDecoder().decode([Known].self, from: $0) } ?? []
        links = known.map { PeerLink(known: $0, phones: phones, store: self) }
    }

    /// Starts looking around and serving, once: when the manager opens.
    func start(manager: DeviceManager) {
        guard discovery == nil else { return }
        do { identity = try PeerIdentity.load() } catch {
            serverProblem = error.localizedDescription
            Log.error("no peer identity: \(error)")
            return
        }
        host = PeerHost(manager: manager, peers: self, computerName: computerName)
        let discovery = PeerDiscovery { [weak self] found in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.discovered(found) } }
        }
        self.discovery = discovery
        discovery.browse()
        if isShared { startServer() }
        links.forEach { $0.start() }
        #if canImport(AppKit)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.links.forEach { $0.reconnect() } }
        }
        #endif
    }

    func shutdown() {
        links.forEach { $0.stop() }
        stopServer()
        discovery?.stop()
        discovery = nil
    }

    // MARK: - Serving

    private func startServer() {
        guard server == nil, let identity, let host else { return }
        serverProblem = nil
        serverTask = Task { [weak self] in
            // The usual port, or any other while something else has it.
            for port in [PeerServer.defaultPort, 0] {
                let server = PeerServer(identity: identity, backend: host, port: port)
                self?.server = server
                let running = Task { try await server.run() }
                if let bound = try? await server.port {
                    guard let self, self.server === server else { server.stop(); return }
                    self.serverPort = bound
                    self.discovery?.announce(name: self.computerName, id: identity.id, port: bound)
                    Log.info("other computers can use this one on port \(bound), as \(identity.id)")
                }
                do {
                    try await running.value
                    return
                } catch {
                    Log.error("peer server on port \(port): \(error)")
                    guard let self, self.server === server else { return }
                    self.serverPort = nil
                    if port == 0 { self.serverProblem = "其他电脑暂时连不上这台：\(error.localizedDescription)"; self.server = nil }
                }
            }
        }
    }

    private func stopServer() {
        discovery?.withdraw()
        server?.stop()
        server = nil
        serverTask?.cancel()
        serverTask = nil
        serverPort = nil
        settle(false)
    }

    /// The question comes up on this computer's screen; the task is cancelled when it is no longer asked.
    func ask(_ request: PeerPairingRequest) async -> Bool {
        // Whoever was just refused cannot keep the question coming back, under whatever name.
        guard -refusedAt.timeIntervalSinceNow > 30 else { return false }
        settle(false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: false) }
                answer = continuation
                incoming = request
                onIncoming?(request)
            }
        } onCancel: {
            DispatchQueue.main.async { MainActor.assumeIsolated { if self.incoming == request { self.settle(false) } } }
        }
    }

    /// The user said no.
    func refuse() {
        refusedAt = Date()
        settle(false)
    }

    func settle(_ allowed: Bool) {
        let waiting = answer
        answer = nil
        if incoming != nil { incoming = nil; onIncoming?(nil) }
        waiting?.resume(returning: allowed)
    }

    // MARK: - Paired computers

    func isPaired(_ id: PeerID) -> Bool { links.contains { $0.known.id == id } }

    func remember(_ id: PeerID, name: String, platform: PeerPlatform, address: String? = nil, port: Int? = nil) {
        if let link = links.first(where: { $0.known.id == id }) {
            link.update { $0.name = name; $0.platform = platform.rawValue }
            link.reconnect()
        } else {
            var known = Known(id: id, name: name, platform: platform.rawValue)
            if let address { known.addresses = [address] }
            if let port { known.port = port }
            let link = PeerLink(known: known, phones: phones, store: self)
            links.append(link)
            if discovery != nil { link.start() }
        }
        persist()
    }

    /// Neither may use the other from here on; the other one learns of it when it next asks.
    func forget(_ id: PeerID) {
        guard let index = links.firstIndex(where: { $0.known.id == id }) else { return }
        links[index].stop()
        links.remove(at: index)
        persist()
    }

    func persist() {
        Self.keep(try? JSONEncoder().encode(links.map(\.known)), Self.knownKey)
    }

    // MARK: - Nearby

    /// Computers found that are not paired yet.
    var nearby: [PeerDiscovery.Found] { found.filter { !isPaired($0.id) } }

    private func discovered(_ list: [PeerDiscovery.Found]) {
        found = list.filter { $0.id != identity?.id }
        for link in links { if let here = found.first(where: { $0.id == link.known.id }) { link.found(here) } }
    }

    func pair(with peer: PeerDiscovery.Found) {
        pair(name: peer.name, addresses: peer.addresses, port: peer.port, expected: peer.id)
    }

    /// `address`: a host's address, with a port if it is not the usual one.
    func pair(address: String) {
        let parts = address.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard let host = parts.first.map(String.init), parts.count <= 2, let port = parts.count == 2 ? Int(parts[1]) : PeerServer.defaultPort,
              (1...65535).contains(port) else {
            pairing = Pairing(name: address, step: .failed("地址应该像 192.168.1.20 或 192.168.1.20:\(PeerServer.defaultPort)。"))
            return
        }
        pair(name: host, addresses: [], port: port, expected: nil, lookUp: host)
    }

    private func pair(name: String, addresses: [String], port: Int, expected: PeerID?, lookUp: String? = nil) {
        guard let identity else { return }
        cancelPairing()
        pairing = Pairing(name: name)
        let myName = computerName
        pairingTask = Task {
            do {
                let candidates = if let lookUp { await Task.detached { PeerLink.resolve(lookUp) }.value } else { addresses }
                let (address, reply) = try await PeerLink.reach(candidates, port: port, identity: identity, expected: expected, name: myName)
                pairing = Pairing(name: reply.name.isEmpty ? name : reply.name)
                let (id, result) = try await PeerClient.with(identity: identity, host: address, port: port, expected: expected) { client in
                    try await client.pair(name: myName) { _, digits in
                        DispatchQueue.main.async { MainActor.assumeIsolated { self.pairing?.step = .comparing(digits) } }
                    }
                }
                guard !Task.isCancelled else { return }
                switch result {
                case .allowed:
                    guard id != identity.id else { throw ShellError("这就是这台电脑自己。") }
                    remember(id, name: reply.name, platform: reply.platform, address: address, port: port)
                    lastPaired = id
                    pairing = nil
                case .refused: throw ShellError("对方没有允许。")
                case .timedOut: throw ShellError("对方一分钟内没有回应。请在那台电脑上点“允许”。")
                case .busy: throw ShellError("那台电脑正在和别的电脑配对，稍后再试。")
                default: throw ShellError("对方的回应不对。")
                }
            } catch {
                guard !Task.isCancelled else { return }
                Log.error("pairing with \(name): \(error)")
                pairing?.step = .failed(PeerLink.explain(error))
            }
        }
    }

    func cancelPairing() {
        pairingTask?.cancel()
        pairingTask = nil
        pairing = nil
    }

    // MARK: - Selection

    func link(tag: String?) -> PeerLink? { links.first { $0.tag == tag } }

    func emulator(tag: String?) -> (link: PeerLink, avd: PeerAvd)? {
        guard let tag else { return nil }
        for link in links { if let avd = link.avds.first(where: { link.deviceId($0.id) == tag }) { return (link, avd) } }
        return nil
    }

    fileprivate var ownIdentity: PeerIdentity? { identity }
}

/// A computer paired with: the connection to it, kept open and made again when it drops, what it has, and for each
/// emulator running there a port on this Mac that adb is connected to. The emulator then is a device here like any
/// other: mirrored, installed to and debugged.
@MainActor
@Observable
final class PeerLink {
    enum State: Equatable { case connecting, online, failed(String) }

    nonisolated let id: PeerID
    private(set) var known: PeerStore.Known
    private(set) var state: State = .connecting
    private(set) var remote = PeerHostState()
    private(set) var catalog = PeerCatalog()
    private(set) var loadingCatalog = false
    /// Being created, saved, deleted or wiped: an AVD's id, or "form".
    private(set) var busy: Set<String> = []

    @ObservationIgnored private let phones: PhysicalDeviceStore
    @ObservationIgnored private unowned let store: PeerStore
    @ObservationIgnored private var client: PeerClient?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var hurry = false
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var lastFailure: State?
    /// The local port of each AVD, the same for as long as the app runs, so adb's serial stays too.
    @ObservationIgnored private var ports: [String: Int] = [:]
    @ObservationIgnored private var tunnels: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var connecting: Set<String> = []
    /// Since when adb waits to be let in.
    @ObservationIgnored private var unauthorized: [String: Date] = [:]

    init(known: PeerStore.Known, phones: PhysicalDeviceStore, store: PeerStore) {
        id = known.id
        self.known = known
        self.phones = phones
        self.store = store
    }

    var avds: [PeerAvd] { remote.avds }
    var platform: PeerPlatform { PeerPlatform(rawValue: known.platform) ?? .unspecified }
    var tag: String { "peer:\(known.id.hex)" }
    func deviceId(_ avd: String) -> String { "\(RemoteDevices.idPrefix)\(known.id.hex)/\(avd)" }

    func update(_ change: (inout PeerStore.Known) -> Void) { change(&known) }

    // MARK: - Connection

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in while !Task.isCancelled { await self?.step() } }
    }

    func stop() {
        task?.cancel()
        task = nil
        dropped()
        for (avd, port) in ports {
            phones.setRemote(nil, serial: Self.serial(port))
            phones.closeSession(deviceId(avd))
            RemoteDevices.takenPorts.remove(port)
        }
        ports = [:]
    }

    func reconnect() {
        failures = 0
        hurry = true
        client?.close()
    }

    /// It was announced on the network.
    func found(_ peer: PeerDiscovery.Found) {
        let addresses = peer.addresses + known.addresses.filter { !peer.addresses.contains($0) }
        guard known.addresses != Array(addresses.prefix(8)) || known.port != peer.port || known.name != peer.name else { return }
        known.addresses = Array(addresses.prefix(8))
        known.port = peer.port
        known.name = peer.name
        store.persist()
        if state != .online { hurry = true }
    }

    private static func serial(_ port: Int) -> String { "127.0.0.1:\(port)" }

    private func step() async {
        guard let identity = store.ownIdentity else { return await wait(5) }
        hurry = false
        do {
            let (address, reply) = try await Self.reach(known.addresses, port: known.port, identity: identity, expected: known.id, name: store.computerName)
            guard reply.paired else { throw ShellError("那台电脑已经取消了配对。移除后重新配对。") }
            // Next time this one is tried along with the others, but wins ties.
            if known.addresses.first != address || known.name != reply.name {
                known.addresses = [address] + known.addresses.filter { $0 != address }
                known.name = reply.name
                store.persist()
            }
            Log.info("connected to \(known.name) at \(address)")
            try await PeerClient.with(identity: identity, host: address, port: known.port, expected: known.id) { client in
                await self.connected(client)
                try await client.api.watch(.init()) { response in
                    for try await state in response.messages { await self.apply(state) }
                }
            }
            guard !Task.isCancelled else { return }
            state = .connecting
        } catch {
            guard !Task.isCancelled else { return }
            if !hurry {
                let failed = State.failed(Self.explain(error))
                if failures == 0 || lastFailure != failed { Log.info("\(known.name): \(error)") }
                lastFailure = failed
                state = failed
                failures += 1
            } else { state = .connecting }
        }
        dropped()
        await wait([1, 3, 5, 10, 20][min(failures, 4)])
    }

    private func wait(_ seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !hurry, !Task.isCancelled { try? await Task.pause(for: .milliseconds(200)) }
    }

    private func connected(_ client: PeerClient) {
        self.client = client
        failures = 0
        if catalog.deviceTypes.isEmpty { loadCatalog() }
    }

    private func dropped() {
        client = nil
        tunnels.values.forEach { $0.cancel() }
        // adb would keep them, offline, and refuse to connect to them again.
        for avd in tunnels.keys { if let port = ports[avd] { Adb.disconnectLater(Self.serial(port)) } }
        tunnels = [:]
    }

    /// Says hello at every address at once; the first answer is from the quickest way there.
    nonisolated static func reach(_ addresses: [String], port: Int, identity: PeerIdentity, expected: PeerID?, name: String) async throws
        -> (String, Emulatorshell_Peer_V1_HelloReply) {
        guard !addresses.isEmpty else { throw ShellError("在网络里没有找到它。它可能没有打开 Emulator Shell，或者没有允许其他电脑使用它的模拟器。") }
        return try await withThrowingTaskGroup(of: (String, Emulatorshell_Peer_V1_HelloReply)?.self) { group in
            let failure = LastError()
            for address in addresses {
                group.addTask {
                    do {
                        let reply = try await PeerClient.with(identity: identity, host: address, port: port, expected: expected) { try await $0.hello(name: name).reply }
                        return (address, reply)
                    } catch { failure.set(error); return nil }
                }
            }
            defer { group.cancelAll() }
            while let answer = try await group.next() { if let answer { return answer } }
            throw failure.value ?? ShellError("连不上那台电脑")
        }
    }

    private final class LastError: @unchecked Sendable {
        private let lock = NSLock()
        private var error: (any Error)?
        var value: (any Error)? { lock.withLock { error } }
        func set(_ error: any Error) { lock.withLock { self.error = error } }
    }

    /// The IPv4 addresses of a host name; blocks.
    nonisolated static func resolve(_ host: String) -> [String] {
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        hints.ai_family = AF_INET
        hints.ai_socktype = streamSocket
        guard getaddrinfo(host, nil, &hints, &list) == 0 else { return [] }
        defer { freeaddrinfo(list) }
        var found: [String] = [], next = list
        while let info = next {
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 {
                found.append(String(cString: text))
            }
            next = info.pointee.ai_next
        }
        return found
    }

    nonisolated static func explain(_ error: any Error) -> String {
        guard let error = error as? RPCError else { return error.localizedDescription }
        switch error.code {
        case .permissionDenied: return "那台电脑已经取消了配对。移除后重新配对。"
        case .unavailable, .deadlineExceeded:
            return "连不上那台电脑。确认它开着 Emulator Shell、在同一个网络里，并且防火墙放行了 TCP 端口 \(PeerServer.defaultPort)。"
        case .unimplemented: return "两台电脑上的 Emulator Shell 版本不一致，请都更新到最新版。"
        default: return error.message.isEmpty ? "\(error.code)" : error.message
        }
    }

    // MARK: - State

    private func apply(_ new: PeerHostState) {
        let finished = Set(remote.downloads.map(\.package)).subtracting(new.downloads.map(\.package))
        if new != remote { remote = new }
        if state != .online { state = .online }
        if !finished.isEmpty { loadCatalog() }

        let running = Set(new.avds.filter { $0.state == .running }.map(\.id))
        for (avd, tunnel) in tunnels where !running.contains(avd) {
            tunnel.cancel()
            tunnels[avd] = nil
            if let port = ports[avd] { Adb.disconnectLater(Self.serial(port)) }
        }
        running.forEach(connectAdb)
    }

    private func connectAdb(_ avd: String) {
        guard let client, let name = avds.first(where: { $0.id == avd })?.name, let port = port(for: avd) else { return }
        let serial = Self.serial(port)
        phones.setRemote(.init(id: deviceId(avd), name: name, host: known.name), serial: serial)
        if tunnels[avd] == nil {
            tunnels[avd] = Task { [weak self] in
                do { try await PeerTunnel.listen(on: port, avd: avd, client: client) } catch {
                    guard !Task.isCancelled else { return }
                    Log.error("cannot listen on \(port) for \(avd): \(error)")
                    self?.lost(avd)
                }
            }
        }
        let adbState = phones.adbState(of: serial)
        if adbState != "unauthorized" { unauthorized[avd] = nil } else if unauthorized[avd] == nil {
            unauthorized[avd] = Date()
            Task {
                try? await Task.pause(for: .seconds(21))
                if tunnels[avd] != nil { connectAdb(avd) }
            }
        }
        // Its question may have been answered for a connection that is gone; a new one is then let in.
        let stuck = unauthorized[avd].map { -$0.timeIntervalSinceNow > 20 } ?? false
        guard adbState == nil || adbState == "offline" || stuck, !connecting.contains(avd) else { return }
        unauthorized[avd] = nil
        connecting.insert(avd)
        Task {
            // Until it listens; and the device list lags a little behind.
            try? await Task.pause(for: .milliseconds(300))
            if adbState != nil { try? await Adb.disconnect(serial) }
            do { try await Adb.connect(serial) } catch { Log.debug("\(serial): \(error.localizedDescription)") }
            try? await Task.pause(for: .seconds(2))
            connecting.remove(avd)
            if avds.contains(where: { $0.id == avd && $0.state == .running }), tunnels[avd] != nil { connectAdb(avd) }
        }
    }

    private func port(for avd: String) -> Int? {
        if let port = ports[avd] { return port }
        guard let port = RemoteDevices.ports.first(where: { !RemoteDevices.takenPorts.contains($0) && DeviceManager.canBind($0) }) else { return nil }
        ports[avd] = port
        RemoteDevices.takenPorts.insert(port)
        return port
    }

    /// Something else took the port; the next state tries another.
    private func lost(_ avd: String) {
        tunnels[avd] = nil
        guard let port = ports.removeValue(forKey: avd) else { return }
        phones.setRemote(nil, serial: Self.serial(port))
        RemoteDevices.takenPorts.remove(port)
    }

    // MARK: - Actions

    /// Sends a request, telling the user what became of it if it fails.
    private func send(_ what: String, busy key: String? = nil, _ body: @escaping @Sendable (PeerClient) async throws -> Void,
                      then done: (() -> Void)? = nil) {
        guard let client else { store.onError?("没有连上“\(known.name)”。"); return }
        if let key { guard busy.insert(key).inserted else { return } }
        Task {
            defer { if let key { busy.remove(key) } }
            do { try await body(client); done?() } catch { store.onError?("\(what)没有完成：\(Self.explain(error))") }
        }
    }

    func start(_ avd: PeerAvd, coldBoot: Bool = false) {
        send("启动“\(avd.name)”") { _ = try await $0.api.startAvd(.with { $0.id = avd.id; $0.coldBoot = coldBoot }) }
    }

    func stop(_ avd: PeerAvd) {
        // Its window would wait for the device to come back.
        phones.closeSession(deviceId(avd.id))
        send("停止“\(avd.name)”") { _ = try await $0.api.stopAvd(.with { $0.id = avd.id }) }
    }

    func delete(_ avd: PeerAvd) {
        send("删除“\(avd.name)”", busy: avd.id) { _ = try await $0.api.deleteAvd(.with { $0.id = avd.id }) }
    }

    func wipe(_ avd: PeerAvd) {
        send("擦除“\(avd.name)”", busy: avd.id) { _ = try await $0.api.wipeAvd(.with { $0.id = avd.id }) }
    }

    func submit(_ form: AvdForm, then done: @escaping () -> Void) {
        let sent = PeerAvdForm(form)
        switch form.mode {
        case .create: send("新建“\(form.name)”", busy: "form", { _ = try await $0.api.createAvd(sent) }, then: done)
        case let .edit(id): send("保存“\(form.name)”", busy: "form", { _ = try await $0.api.editAvd(.with { $0.id = id; $0.form = sent }) }, then: done)
        }
    }

    func download(_ image: String) { send("下载系统镜像") { _ = try await $0.api.downloadImage(.with { $0.package = image }) } }

    func loadCatalog(refresh: Bool = false) {
        guard let client, !loadingCatalog else { return }
        loadingCatalog = true
        Task {
            defer { loadingCatalog = false }
            do { catalog = try await client.api.getCatalog(.with { $0.refresh = refresh }) } catch { Log.error("\(known.name): no catalog: \(error)") }
        }
    }
}
