import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf

/// A connection to another Emulator Shell.
final class PeerClient: Sendable {
    let api: PeerAPI.Client<HTTP2ClientTransport.Posix>
    private let grpc: GRPCClient<HTTP2ClientTransport.Posix>
    private let identity: PeerIdentity
    private let seen: Seen

    /// `expected`: the peer it must be. nil only to say hello to one not known yet, or to pair with it.
    init(identity: PeerIdentity, host: String, port: Int, expected: PeerID?) throws {
        self.identity = identity
        let seen = Seen()
        self.seen = seen
        let security = PeerTLS.client(identity, expected: expected) { seen.set($0) }
        let config = HTTP2ClientTransport.Posix.Config.defaults {
            // Tells within seconds that a computer went to sleep or off the network.
            $0.connection.keepalive = .init(time: .seconds(10), timeout: .seconds(5), allowWithoutCalls: true)
        }
        let target: any ResolvableTarget = host.contains(":") ? .ipv6(address: host, port: port) : .ipv4(address: host, port: port)
        let transport = try HTTP2ClientTransport.Posix(target: target, transportSecurity: security, config: config)
        grpc = GRPCClient(transport: transport)
        api = .init(wrapping: grpc)
    }

    /// Drives the connection; returns after `close()`.
    func run() async throws { try await grpc.runConnections() }

    func close() { grpc.beginGracefulShutdown() }

    /// Runs `body` with a connection that is closed after it.
    static func with<T: Sendable>(identity: PeerIdentity, host: String, port: Int, expected: PeerID?,
                                  _ body: @escaping @Sendable (PeerClient) async throws -> T) async throws -> T {
        let client = try PeerClient(identity: identity, host: host, port: port, expected: expected)
        return try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await client.run(); return nil }
            defer { client.close() }
            group.addTask { try await body(client) }
            while let result = try await group.next() { if let result { return result } }
            throw CancellationError()
        }
    }

    static func timeout(_ duration: Duration) -> CallOptions {
        var options = CallOptions.defaults
        options.timeout = duration
        return options
    }

    /// Who answered, and what it says of itself.
    func hello(name: String) async throws -> (id: PeerID, reply: Emulatorshell_Peer_V1_HelloReply) {
        let reply = try await api.hello(.with { $0.name = name }, options: Self.timeout(.seconds(6)))
        guard let id = seen.value else { throw ShellError("对方没有出示身份") }
        return (id, reply)
    }

    /// Asks the peer to pair; `show` gets the digits to compare. Returns its user's answer.
    func pair(name: String, show: @escaping @Sendable (PeerID, String) -> Void) async throws -> (PeerID, PeerPairResult) {
        let nonce = PeerPairing.nonce()
        let (serverNonce, gotNonce) = AsyncStream<Void>.makeStream()
        let (done, finish) = AsyncStream<Void>.makeStream()
        return try await api.pair(options: Self.timeout(.seconds(90))) { [identity] writer in
            _ = identity
            try await writer.write(.with {
                $0.commitment = .with { $0.hash = PeerPairing.commitment(to: nonce); $0.name = name; $0.platform = .current }
            })
            for await _ in serverNonce { break }
            try await writer.write(.with { $0.nonce = nonce })
            // Ending this side means giving up.
            for await _ in done {}
        } onResponse: { [identity, seen] response in
            defer { gotNonce.finish(); finish.finish() }
            var answered = false
            for try await reply in response.messages {
                guard let peer = seen.value else { throw ShellError("对方没有出示身份") }
                switch reply.step {
                case let .nonce(server)? where !answered && server.count == 32:
                    answered = true
                    show(peer, PeerPairing.digits(client: identity.id, server: peer, clientNonce: nonce, serverNonce: server))
                    gotNonce.yield()
                // Only after the digits were shown can anyone have compared them.
                case let .result(result)? where answered || result != .allowed: return (peer, result)
                default: throw ShellError("对方的配对回应不对")
                }
            }
            throw ShellError("对方中断了配对")
        }
    }

    /// The peer whose certificate the connection was made with.
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var id: PeerID?
        var value: PeerID? { lock.withLock { id } }
        func set(_ id: PeerID) { lock.withLock { self.id = id } }
    }
}
