import Foundation
import GRPCCore
import NIOCore
import NIOPosix
import Testing
@testable import EmulatorShell

private actor Backend: PeerBackend {
    nonisolated let computerName = "Server"
    var trusted: Set<PeerID> = []
    var asked: [PeerPairingRequest] = []
    var withdrawn = 0
    var answer: Bool?
    var started: [String] = []
    var adbPort = 0

    init(answer: Bool? = true) { self.answer = answer }
    func set(adbPort: Int) { self.adbPort = adbPort }
    func trust(_ id: PeerID) { trusted.insert(id) }
    func forget(_ id: PeerID) { trusted.remove(id) }

    func isPaired(_ peer: PeerID) -> Bool { trusted.contains(peer) }
    func ask(_ request: PeerPairingRequest) async -> Bool {
        asked.append(request)
        if let answer { return answer }
        try? await Task.pause(for: .seconds(30))
        withdrawn += 1
        return false
    }
    func paired(with peer: PeerID, name: String, platform: PeerPlatform) { trusted.insert(peer) }
    func states() -> AsyncStream<PeerHostState> {
        AsyncStream { stream in
            let task = Task {
                for i in 0..<100 { stream.yield(.with { $0.cpuCount = UInt32(i) }); try? await Task.pause(for: .milliseconds(20)) }
                stream.finish()
            }
            stream.onTermination = { _ in task.cancel() }
        }
    }
    func catalog(refresh: Bool) -> PeerCatalog { .init() }
    func create(_ form: PeerAvdForm) throws -> String { throw ShellError("磁盘满了") }
    func edit(_ id: String, _ form: PeerAvdForm) {}
    func delete(_ id: String) {}
    func wipe(_ id: String) {}
    func start(_ id: String, coldBoot: Bool) { started.append(id) }
    func stop(_ id: String) {}
    func download(image: String) {}
    func adbPort(of id: String) throws -> Int {
        guard id == "Pixel" else { throw ShellError("没有在运行") }
        return adbPort
    }
    var offered: [String] = []
    func adbKeyOffered(fingerprint: String, on id: String) { offered.append("\(id) \(fingerprint)") }
}

private final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    var value: T? { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
}

@Suite(.timeLimit(.minutes(1))) struct PeerConnectionTests {
    private let serverIdentity = try! PeerIdentity.make().0
    private let clientIdentity = try! PeerIdentity.make().0

    private func serving<T: Sendable>(_ backend: Backend, pairingTimeout: Duration = .seconds(20),
                                      _ body: @escaping @Sendable (Int) async throws -> T) async throws -> T {
        let server = PeerServer(identity: serverIdentity, backend: backend, host: "127.0.0.1", port: 0, pairingTimeout: pairingTimeout)
        return try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await server.run(); return nil }
            group.addTask { try await body(try #require(try await server.port)) }
            defer { group.cancelAll() }
            while let result = try await group.next() { if let result { return result } }
            throw CancellationError()
        }
    }

    private func calling<T: Sendable>(_ port: Int, as identity: PeerIdentity? = nil, expected: PeerID?,
                                      _ body: @escaping @Sendable (PeerClient) async throws -> T) async throws -> T {
        try await PeerClient.with(identity: identity ?? clientIdentity, host: "127.0.0.1", port: port, expected: expected, body)
    }

    private func code(_ body: () async throws -> Void) async -> RPCError.Code? {
        do { try await body(); return nil } catch { return (error as? RPCError)?.code }
    }

    @Test func strangersMayOnlySayHello() async throws {
        let backend = Backend()
        let id = serverIdentity.id
        try await serving(backend) { port in
            try await calling(port, expected: nil) { client in
                let (seen, reply) = try await client.hello(name: "Client")
                #expect(seen == id)
                #expect(reply.name == "Server" && !reply.paired)
                #expect(await code { _ = try await client.api.startAvd(.with { $0.id = "Pixel" }) } == .permissionDenied)
                #expect(await code { _ = try await client.api.getCatalog(.init()) } == .permissionDenied)
                #expect(await code { try await client.api.watch(.init()) { for try await _ in $0.messages {} } } == .permissionDenied)
                #expect(await code {
                    try await client.api.openAdb { try await $0.write(.with { $0.avd = "Pixel" }) } onResponse: { for try await _ in $0.messages {} }
                } == .permissionDenied)
            }
        }
        #expect(await backend.started.isEmpty)
    }

    @Test func pairingShowsTheSameDigitsAndLetsIn() async throws {
        let backend = Backend()
        let shown = Box<String>(), id = serverIdentity.id
        try await serving(backend) { port in
            let (peer, result) = try await calling(port, expected: nil) { client in
                try await client.pair(name: "我的\nMac") { shown.value = $1 }
            }
            #expect(peer == id && result == .allowed)
            try await calling(port, expected: id) { client in
                _ = try await client.api.startAvd(.with { $0.id = "Pixel" })
                #expect(try await client.hello(name: "").reply.paired)
                do { _ = try await client.api.createAvd(.init()); Issue.record("should fail") } catch let error as RPCError {
                    #expect(error.message == "磁盘满了")
                }
            }
        }
        let asked = await backend.asked
        #expect(asked.count == 1 && asked[0].digits == shown.value && asked[0].peer == clientIdentity.id)
        #expect(asked[0].name == "我的Mac")
        #expect(await backend.started == ["Pixel"])
    }

    @Test func refusalLeavesUnpaired() async throws {
        let backend = Backend(answer: false)
        try await serving(backend) { port in
            let result = try await calling(port, expected: nil) { try await $0.pair(name: "Client") { _, _ in }.1 }
            #expect(result == .refused)
        }
        #expect(await backend.trusted.isEmpty)
    }

    @Test func unansweredPairingTimesOutAndWithdrawsTheQuestion() async throws {
        let backend = Backend(answer: nil)
        try await serving(backend, pairingTimeout: .milliseconds(400)) { port in
            let result = try await calling(port, expected: nil) { try await $0.pair(name: "Client") { _, _ in }.1 }
            #expect(result == .timedOut)
        }
        #expect(await backend.withdrawn == 1)
        #expect(await backend.trusted.isEmpty)
    }

    @Test func aSecondPairingIsTurnedAwayAndGivingUpFreesTheTurn() async throws {
        let backend = Backend(answer: nil)
        let other = try PeerIdentity.make().0
        try await serving(backend) { port in
            let showing = Box<Bool>()
            let first = Task { try await calling(port, expected: nil) { try await $0.pair(name: "One") { _, _ in showing.value = true }.1 } }
            while showing.value == nil { try await Task.pause(for: .milliseconds(10)) }
            while await backend.asked.isEmpty { try await Task.pause(for: .milliseconds(10)) }
            let second = try await calling(port, as: other, expected: nil) { try await $0.pair(name: "Two") { _, _ in }.1 }
            #expect(second == .busy)
            first.cancel()
            _ = try? await first.value
            for _ in 0..<200 where await backend.withdrawn == 0 { try await Task.pause(for: .milliseconds(10)) }
            #expect(await backend.withdrawn == 1)
        }
        #expect(await backend.trusted.isEmpty)
    }

    @Test func aChangedNonceIsRefused() async throws {
        let backend = Backend()
        try await serving(backend) { port in
            try await calling(port, expected: nil) { client in
                let error = await code {
                    try await client.api.pair { writer in
                        try await writer.write(.with { $0.commitment = .with { $0.hash = PeerPairing.commitment(to: PeerPairing.nonce()) } })
                        try await writer.write(.with { $0.nonce = PeerPairing.nonce() })
                    } onResponse: { for try await _ in $0.messages {} }
                }
                #expect(error == .invalidArgument)
            }
        }
        #expect(await backend.asked.isEmpty)
    }

    /// Someone in between can only show certificates of their own, and then the digits differ.
    @Test func digitsDifferWithSomeoneInBetween() throws {
        let middle = try PeerIdentity.make().0.id
        let a = PeerPairing.nonce(), b = PeerPairing.nonce()
        #expect(PeerPairing.digits(client: clientIdentity.id, server: middle, clientNonce: a, serverNonce: b)
            != PeerPairing.digits(client: middle, server: serverIdentity.id, clientNonce: a, serverNonce: b))
    }

    @Test func anotherComputerAtTheAddressIsNotTalkedTo() async throws {
        let backend = Backend(), someoneElse = try PeerIdentity.make().0.id
        await backend.trust(clientIdentity.id)
        try await serving(backend) { port in
            try await calling(port, expected: someoneElse) { client in
                await #expect(throws: (any Error).self) {
                    _ = try await client.api.startAvd(.with { $0.id = "Pixel" }, options: PeerClient.timeout(.seconds(2)))
                }
            }
        }
        #expect(await backend.started.isEmpty)
    }

    @Test func unpairingEndsWhatIsOpen() async throws {
        let backend = Backend(), id = clientIdentity.id
        await backend.trust(id)
        try await serving(backend) { port in
            try await calling(port, expected: nil) { client in
                let error = await code {
                    try await client.api.watch(.init()) { response in
                        for try await state in response.messages where state.cpuCount == 2 { await backend.forget(id) }
                    }
                }
                #expect(error == .permissionDenied)
            }
        }
    }

    /// The connection adb opens to a device that does not know its key: CNXN, AUTH with a signature, AUTH with the key.
    @Test func theAdbKeyIsRecognizedInAnyPieces() throws {
        func packet(_ command: String, _ argument: UInt32, _ data: Data) -> Data {
            var packet = Data(command.utf8)
            for word in [argument, 0, UInt32(data.count), 0, 0] { withUnsafeBytes(of: word.littleEndian) { packet.append(contentsOf: $0) } }
            return packet + data
        }
        let key = Data((0..<524).map { UInt8(truncatingIfNeeded: $0 * 7) })
        let offer = packet("AUTH", 3, Data((key.base64EncodedString() + " me@mac\0").utf8))
        let stream = packet("CNXN", 0x0100_0001, Data("host::features=x".utf8)) + packet("AUTH", 2, Data(repeating: 9, count: 256)) + offer
        for size in [1, 7, 24, 100, stream.count] {
            var watch = AdbKeyWatch(), seen: [String] = []
            for start in stride(from: 0, to: stream.count, by: size) {
                if let key = watch.read(stream.dropFirst(start).prefix(size)) { seen.append(key) }
            }
            #expect(seen.count == 1 && seen.first?.split(separator: ":").count == 16)
        }
        // Let in with the signature: what follows is not read, whatever it looks like.
        var watch = AdbKeyWatch()
        #expect(watch.read(packet("CNXN", 1, Data()) + packet("OPEN", 1, Data("shell:".utf8)) + offer) == nil)
        #expect(watch.read(offer) == nil)
    }

    /// 8 MB there and back through both ends of the tunnel, on several connections at once.
    @Test func adbConnectionsPassThrough() async throws {
        let backend = Backend()
        await backend.trust(clientIdentity.id)
        let echo = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .childChannelInitializer { $0.pipeline.addHandler(Echo()) }.bind(host: "127.0.0.1", port: 0).get()
        await backend.set(adbPort: echo.localAddress!.port!)
        let payload = Data((0..<8 << 20).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        try await serving(backend) { port in
            try await calling(port, expected: nil) { client in
                let local = Box<Int>()
                let tunnel = Task { try await PeerTunnel.listen(on: 0, avd: "Pixel", client: client) { local.value = $0 } }
                while local.value == nil { try await Task.pause(for: .milliseconds(5)) }
                let start = ContinuousClock.now
                try await withThrowingTaskGroup(of: Bool.self) { group in
                    for _ in 0..<3 { group.addTask { try await roundTrip(payload, port: local.value!) == payload } }
                    for try await same in group { #expect(same) }
                }
                print("tunnel: 3 x 8 MB each way in \(ContinuousClock.now - start)")
                tunnel.cancel()
            }
        }
        try await echo.close()
    }

    private func roundTrip(_ data: Data, port: Int) async throws -> Data {
        let channel = try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup).connect(host: "127.0.0.1", port: port) { channel in
            channel.eventLoop.makeCompletedFuture { try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel) }
        }
        return try await channel.executeThenClose { inbound, outbound in
            async let sent: Void = outbound.write(ByteBuffer(bytes: data))
            var received = Data()
            for try await bytes in inbound {
                received.append(contentsOf: bytes.readableBytesView)
                if received.count >= data.count { break }
            }
            try await sent
            return received
        }
    }
}

private final class Echo: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    func channelRead(context: ChannelHandlerContext, data: NIOAny) { context.writeAndFlush(data, promise: nil) }
}
