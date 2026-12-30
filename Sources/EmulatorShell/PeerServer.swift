import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import SwiftProtobuf
import X509

typealias PeerAPI = Emulatorshell_Peer_V1_Peer
typealias PeerHostState = Emulatorshell_Peer_V1_HostState
typealias PeerAvd = Emulatorshell_Peer_V1_Avd
typealias PeerAvdForm = Emulatorshell_Peer_V1_AvdForm
typealias PeerCatalog = Emulatorshell_Peer_V1_Catalog
typealias PeerPlatform = Emulatorshell_Peer_V1_Platform
typealias PeerPairResult = Emulatorshell_Peer_V1_PairResult

/// What the app does for its peers. Errors are told to them in the words of a `ShellError`.
protocol PeerBackend: Sendable {
    var computerName: String { get }
    func isPaired(_ peer: PeerID) async -> Bool
    /// Asks the user whether to pair. Returns when they answer, or false once the task is cancelled.
    func ask(_ request: PeerPairingRequest) async -> Bool
    func paired(with peer: PeerID, name: String, platform: PeerPlatform) async

    func states() async -> AsyncStream<PeerHostState>
    func catalog(refresh: Bool) async throws -> PeerCatalog
    func create(_ form: PeerAvdForm) async throws -> String
    func edit(_ id: String, _ form: PeerAvdForm) async throws
    func delete(_ id: String) async throws
    func wipe(_ id: String) async throws
    func start(_ id: String, coldBoot: Bool) async throws
    func stop(_ id: String) async throws
    func download(image: String) async throws
    /// The adb port of a running emulator, on this computer.
    func adbPort(of id: String) async throws -> Int
    /// The emulator will ask whether to trust this adb key, a paired peer's.
    func adbKeyOffered(fingerprint: String, on id: String) async
}

struct PeerPairingRequest: Identifiable, Equatable, Sendable {
    let id = UUID()
    let peer: PeerID
    let name: String
    let platform: PeerPlatform
    let digits: String
}

/// Serves peer.proto on this computer's network addresses.
final class PeerServer: Sendable {
    static let protocolVersion: UInt32 = 1
    /// Fixed, so that one firewall rule does; another free one if something else has it.
    static let defaultPort = 47613

    private let server: GRPCServer<HTTP2ServerTransport.Posix>

    init(identity: PeerIdentity, backend: some PeerBackend, host: String = "0.0.0.0", port: Int = defaultPort,
         pairingTimeout: Duration = .seconds(60)) {
        server = GRPCServer(
            transport: .http2NIOPosix(address: .ipv4(host: host, port: port), transportSecurity: PeerTLS.server(identity)),
            services: [PeerService(identity: identity, backend: backend, pairingTimeout: pairingTimeout)])
    }

    /// Returns after `stop()`; throws if the port is taken.
    func run() async throws { try await server.serve() }

    /// The port once it listens.
    var port: Int? {
        get async throws { try await server.listeningAddress?.ipv4?.port }
    }

    func stop() { server.beginGracefulShutdown() }
}

private struct PeerService: PeerAPI.SimpleServiceProtocol {
    let identity: PeerIdentity
    let backend: any PeerBackend
    let pairingTimeout: Duration
    let pairing = PairingTurn()

    private func caller(_ context: ServerContext) throws -> PeerID {
        guard let certificate = (context.transportSpecific as? HTTP2ServerTransport.Posix.Context)?.peerCertificate,
              let der = try? certificate.serializeAsPEM().derBytes else {
            throw RPCError(code: .unauthenticated, message: "no certificate")
        }
        return PeerID(certificate: der)
    }

    /// Every call but `hello` and `pair` starts with this.
    private func requirePaired(_ context: ServerContext) async throws {
        guard await backend.isPaired(try caller(context)) else { throw RPCError(code: .permissionDenied, message: "not paired") }
    }

    private func perform<T>(_ context: ServerContext, _ body: () async throws -> T) async throws -> T {
        try await requirePaired(context)
        do { return try await body() } catch let error as RPCError { throw error } catch {
            throw RPCError(code: .failedPrecondition, message: error.localizedDescription)
        }
    }

    func hello(request: Emulatorshell_Peer_V1_HelloRequest, context: ServerContext) async throws -> Emulatorshell_Peer_V1_HelloReply {
        let paired = await backend.isPaired(try caller(context))
        return .with {
            $0.name = backend.computerName
            $0.platform = .current
            $0.appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
            $0.protocol = PeerServer.protocolVersion
            $0.paired = paired
        }
    }

    func pair(request: RPCAsyncSequence<Emulatorshell_Peer_V1_PairRequest, any Error>,
              response: RPCWriter<Emulatorshell_Peer_V1_PairReply>, context: ServerContext) async throws {
        let peer = try caller(context)
        // One question at a time, so that nobody can cover the one the user expects with others.
        guard await pairing.take() else { return try await response.write(.with { $0.result = .busy }) }
        do {
            let result = try await pair(peer, request, response)
            await pairing.release()
            try await response.write(.with { $0.result = result })
        } catch {
            await pairing.release()
            throw error
        }
    }

    private func pair(_ peer: PeerID, _ request: RPCAsyncSequence<Emulatorshell_Peer_V1_PairRequest, any Error>,
                      _ response: RPCWriter<Emulatorshell_Peer_V1_PairReply>) async throws -> PeerPairResult {
        // Someone who starts and then says nothing must not hold the turn.
        let timeout = pairingTimeout
        return try await withThrowingTaskGroup(of: PeerPairResult.self) { group in
            group.addTask {
                try await Task.pause(for: timeout)
                return .timedOut
            }
            group.addTask {
                var steps = request.makeAsyncIterator()
                guard case let .commitment(commitment)? = try await steps.next()?.step, commitment.hash.count == 32 else {
                    throw RPCError(code: .invalidArgument, message: "commitment expected")
                }
                let nonce = PeerPairing.nonce()
                try await response.write(.with { $0.nonce = nonce })
                guard case let .nonce(clientNonce)? = try await steps.next()?.step, clientNonce.count == 32,
                      PeerPairing.commitment(to: clientNonce) == commitment.hash else {
                    throw RPCError(code: .invalidArgument, message: "the nonce is not the one committed to")
                }
                let name = String(commitment.name.filter { !$0.isNewline }.prefix(60))
                let question = PeerPairingRequest(
                    peer: peer, name: name.isEmpty ? "未命名的电脑" : name, platform: commitment.platform,
                    digits: PeerPairing.digits(client: peer, server: identity.id, clientNonce: clientNonce, serverNonce: nonce))
                return try await withThrowingTaskGroup(of: PeerPairResult.self) { answers in
                    answers.addTask { await backend.ask(question) ? .allowed : .refused }
                    // The client keeps its side open until it has the result; an end before means it gave up.
                    let rest = UncheckedIterator(steps)
                    answers.addTask {
                        while try await rest.next() != nil {}
                        throw RPCError(code: .cancelled, message: "the client gave up")
                    }
                    defer { answers.cancelAll() }
                    let answer = try await answers.next()!
                    if answer == .allowed { await backend.paired(with: peer, name: question.name, platform: question.platform) }
                    return answer
                }
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    func watch(request: Emulatorshell_Peer_V1_WatchRequest, response: RPCWriter<PeerHostState>, context: ServerContext) async throws {
        try await requirePaired(context)
        let peer = try caller(context)
        for await state in await backend.states() {
            // Unpairing takes effect on what is open, too.
            guard await backend.isPaired(peer) else { throw RPCError(code: .permissionDenied, message: "not paired") }
            try await response.write(state)
        }
    }

    func getCatalog(request: Emulatorshell_Peer_V1_CatalogRequest, context: ServerContext) async throws -> PeerCatalog {
        try await perform(context) { try await backend.catalog(refresh: request.refresh) }
    }

    func createAvd(request: PeerAvdForm, context: ServerContext) async throws -> Emulatorshell_Peer_V1_AvdReply {
        try await perform(context) { let id = try await backend.create(request); return .with { $0.id = id } }
    }

    func editAvd(request: Emulatorshell_Peer_V1_EditAvdRequest, context: ServerContext) async throws -> Emulatorshell_Peer_V1_AvdReply {
        try await perform(context) { try await backend.edit(request.id, request.form); return .with { $0.id = request.id } }
    }

    func deleteAvd(request: Emulatorshell_Peer_V1_AvdRequest, context: ServerContext) async throws -> Emulatorshell_Peer_V1_Done {
        try await perform(context) { try await backend.delete(request.id); return .init() }
    }

    func wipeAvd(request: Emulatorshell_Peer_V1_AvdRequest, context: ServerContext) async throws -> Emulatorshell_Peer_V1_Done {
        try await perform(context) { try await backend.wipe(request.id); return .init() }
    }

    func startAvd(request: Emulatorshell_Peer_V1_StartAvdRequest, context: ServerContext) async throws -> Emulatorshell_Peer_V1_Done {
        try await perform(context) { try await backend.start(request.id, coldBoot: request.coldBoot); return .init() }
    }

    func stopAvd(request: Emulatorshell_Peer_V1_AvdRequest, context: ServerContext) async throws -> Emulatorshell_Peer_V1_Done {
        try await perform(context) { try await backend.stop(request.id); return .init() }
    }

    func downloadImage(request: Emulatorshell_Peer_V1_DownloadImageRequest, context: ServerContext) async throws -> Emulatorshell_Peer_V1_Done {
        try await perform(context) { try await backend.download(image: request.package); return .init() }
    }

    func openAdb(request: RPCAsyncSequence<Emulatorshell_Peer_V1_TunnelData, any Error>,
                 response: RPCWriter<Emulatorshell_Peer_V1_TunnelData>, context: ServerContext) async throws {
        try await perform(context) {
            var packets = request.makeAsyncIterator()
            guard let first = try await packets.next(), !first.avd.isEmpty else {
                throw RPCError(code: .invalidArgument, message: "no emulator named")
            }
            let port = try await backend.adbPort(of: first.avd)
            let avd = first.avd
            try await PeerTunnel.connect(toLocalPort: port, first: first.data, incoming: UncheckedIterator(packets), outgoing: response) {
                fingerprint in Task { await backend.adbKeyOffered(fingerprint: fingerprint, on: avd) }
            }
        }
    }
}

private actor PairingTurn {
    private var taken = false
    func take() -> Bool {
        defer { taken = true }
        return !taken
    }
    func release() { taken = false }
}

/// An iterator handed from one task to another, which then is the only one to use it.
final class UncheckedIterator<Element: Sendable>: @unchecked Sendable {
    private var iterator: RPCAsyncSequence<Element, any Error>.AsyncIterator
    init(_ iterator: RPCAsyncSequence<Element, any Error>.AsyncIterator) { self.iterator = iterator }
    func next() async throws -> Element? { try await iterator.next() }
}

extension PeerPlatform {
    static var current: PeerPlatform {
        #if os(macOS)
        .macos
        #elseif os(Linux)
        .linux
        #else
        .windows
        #endif
    }

    var title: String {
        switch self {
        case .macos: "macOS"
        case .linux: "Linux"
        case .windows: "Windows"
        default: ""
        }
    }
}
