#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import GRPCCore
import NIOCore
import NIOPosix

/// Finds the public key adb offers at the start of a connection to a device that does not know it yet.
struct AdbKeyWatch {
    private var buffer = Data()
    private var done = false

    /// Takes the next bytes adb sends; returns the key's fingerprint, as Android shows it, once it went by.
    mutating func read(_ bytes: Data) -> String? {
        guard !done else { return nil }
        buffer.append(bytes)
        // Packets: command, two arguments, length, checksum and magic, 32 bits each, little-endian; then the data.
        while buffer.count >= 24 {
            let header = Array(buffer.prefix(24))
            let word = { (i: Int) in (0..<4).reduce(UInt32(0)) { $0 | UInt32(header[i * 4 + $1]) << (8 * UInt32($1)) } }
            let command = String(decoding: header[0..<4], as: UTF8.self), length = Int(word(3))
            // Anything else means the device has let it in.
            guard command == "CNXN" || command == "AUTH", length <= 1 << 16 else { break }
            guard buffer.count >= 24 + length else { return nil }
            let data = Data(buffer.dropFirst(24).prefix(length))
            buffer = Data(buffer.dropFirst(24 + length))
            if command == "AUTH", word(1) == 3 {
                done = true
                buffer = Data()
                return Self.fingerprint(ofKey: data)
            }
        }
        if buffer.count >= 24 { done = true; buffer = Data() }
        return nil
    }

    /// `data`: base64, then " user@host" and a zero byte.
    static func fingerprint(ofKey data: Data) -> String? {
        let text = String(decoding: data.prefix { $0 != 0 && $0 != UInt8(ascii: " ") }, as: UTF8.self)
        guard let key = Data(base64Encoded: text), !key.isEmpty else { return nil }
        return Insecure.MD5.hash(data: key).map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

/// Carries TCP connections to an emulator's adb port through the connection to its computer.
enum PeerTunnel {
    private typealias Bytes = NIOAsyncChannel<ByteBuffer, ByteBuffer>
    private typealias Packet = Emulatorshell_Peer_V1_TunnelData

    private static func wrap(_ channel: any Channel) -> EventLoopFuture<Bytes> {
        channel.eventLoop.makeCompletedFuture { try Bytes(wrappingChannelSynchronously: channel) }
    }

    /// The emulator's end: joins the packets with a connection to `port` here, until either side closes.
    static func connect(toLocalPort port: Int, first: Data, incoming: UncheckedIterator<Emulatorshell_Peer_V1_TunnelData>,
                        outgoing: RPCWriter<Emulatorshell_Peer_V1_TunnelData>,
                        keyOffered: @escaping @Sendable (String) -> Void = { _ in }) async throws {
        let channel = try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .channelOption(.tcpOption(.tcp_nodelay), value: 1)
            .connect(host: "127.0.0.1", port: port) { wrap($0) }
        try await channel.executeThenClose { inbound, outbound in
            if !first.isEmpty { try await outbound.write(ByteBuffer(bytes: first)) }
            try await firstToFinish {
                var watch = AdbKeyWatch()
                watch.read(first).map(keyOffered)
                while let packet = try await incoming.next() {
                    watch.read(packet.data).map(keyOffered)
                    try await outbound.write(ByteBuffer(bytes: packet.data))
                }
            } or: {
                for try await bytes in inbound { try await outgoing.write(.with { $0.data = Data(bytes.readableBytesView) }) }
            }
        }
    }

    /// The user's end: listens on this computer only, and takes each connection to `avd` through `client`.
    /// Runs until cancelled.
    static func listen(on port: Int, avd: String, client: PeerClient, listening: @Sendable (Int) -> Void = { _ in }) async throws {
        let server = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.tcpOption(.tcp_nodelay), value: 1)
            .bind(host: "127.0.0.1", port: port) { wrap($0) }
        listening(server.channel.localAddress?.port ?? port)
        try await server.executeThenClose { connections in
            try await withThrowingDiscardingTaskGroup { group in
                for try await connection in connections {
                    group.addTask {
                        // adb sees the connection close, and says so itself.
                        do { try await carry(connection, avd: avd, client: client) } catch {
                            if !(error is CancellationError) { Log.debug("tunnel to \(avd): \(error)") }
                        }
                    }
                }
            }
        }
    }

    private static func carry(_ connection: Bytes, avd: String, client: PeerClient) async throws {
        try await connection.executeThenClose { inbound, outbound in
            try await client.api.openAdb(options: .defaults) { writer in
                try await writer.write(.with { $0.avd = avd })
                for try await bytes in inbound { try await writer.write(.with { $0.data = Data(bytes.readableBytesView) }) }
            } onResponse: { response in
                for try await packet in response.messages { try await outbound.write(ByteBuffer(bytes: packet.data)) }
                // The emulator's side closed; that ends this one, whose reading then ends, too.
                try? await connection.channel.close()
            }
        }
    }

    private static func firstToFinish(_ a: @escaping @Sendable () async throws -> Void,
                                      or b: @escaping @Sendable () async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask(operation: a)
            group.addTask(operation: b)
            defer { group.cancelAll() }
            try await group.next()
        }
    }
}
