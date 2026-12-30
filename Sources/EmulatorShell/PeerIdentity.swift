#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import GRPCNIOTransportHTTP2
import NIOCore
import NIOSSL
import X509

/// Who this copy of the app is to others: a certificate of its own, made on first use and kept.
struct PeerIdentity: Sendable {
    let id: PeerID
    let certificate: [UInt8]
    let privateKeyPEM: String

    /// The one of this computer. The key is a file only the user can read, rather than in the keychain, which
    /// would ask again after every update of an app that is not signed by a registered developer.
    static func load(from folder: URL = defaultFolder) throws -> PeerIdentity {
        let file = folder.appendingPathComponent("identity.pem")
        if let text = try? String(contentsOf: file, encoding: .utf8) { return try PeerIdentity(pem: text) }
        let (identity, pem) = try make()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard FileManager.default.createFile(atPath: file.path, contents: Data(pem.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw ShellError("无法保存这台电脑的身份：\(file.path)")
        }
        return identity
    }

    static var defaultFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("\(ProcessInfo.processInfo.processName)/peer")
    }

    static func make() throws -> (PeerIdentity, pem: String) {
        let key = P256.Signing.PrivateKey()
        let name = try DistinguishedName { CommonName("Emulator Shell") }
        // Peers compare certificates and look at neither dates nor names, so it never has to be renewed.
        let certificate = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: .init(key.publicKey),
            notValidBefore: Date(timeIntervalSinceNow: -86400), notValidAfter: Date(timeIntervalSinceNow: 50 * 365 * 86400),
            issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256, extensions: .init(),
            issuerPrivateKey: .init(key))
        let pem = key.pemRepresentation + "\n" + (try certificate.serializeAsPEM().pemString) + "\n"
        return (try PeerIdentity(pem: pem), pem)
    }

    init(pem: String) throws {
        guard let start = pem.range(of: "-----BEGIN CERTIFICATE-----") else { throw ShellError("这台电脑的身份文件已损坏") }
        privateKeyPEM = String(pem[..<start.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try P256.Signing.PrivateKey(pemRepresentation: privateKeyPEM)
        certificate = try Certificate(pemEncoded: String(pem[start.lowerBound...])).serializeAsPEM().derBytes
        id = PeerID(certificate: certificate)
    }
}

/// The SHA-256 of a peer's certificate.
struct PeerID: Hashable, Codable, Sendable, CustomStringConvertible {
    let hex: String

    init(certificate der: some Sequence<UInt8>) {
        hex = SHA256.hash(data: Data(der)).map { String(format: "%02x", $0) }.joined()
    }

    /// nil unless `hex` is one in full.
    init?(hex: String) {
        guard hex.utf8.count == 64, hex.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        self.hex = hex
    }

    var bytes: [UInt8] {
        let digits = Array(hex.utf8).map { $0 < 58 ? $0 - 48 : $0 - 87 }
        return stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] }
    }

    var description: String { String(hex.prefix(12)) }
}

/// The digits both computers show while pairing (see peer.proto).
enum PeerPairing {
    static func nonce() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    static func commitment(to nonce: Data) -> Data {
        Data(SHA256.hash(data: Data("emulator-shell pair commit v1".utf8) + nonce))
    }

    static func digits(client: PeerID, server: PeerID, clientNonce: Data, serverNonce: Data) -> String {
        let hash = SHA256.hash(data: Data("emulator-shell pair code v1".utf8) + Data(client.bytes) + Data(server.bytes)
            + clientNonce + serverNonce)
        let number = hash.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return String(format: "%06d", Int(number % 1_000_000))
    }
}

/// TLS for both ends: each shows its certificate, and what counts is only whose it is.
enum PeerTLS {
    static func server(_ identity: PeerIdentity) -> HTTP2ServerTransport.Posix.TransportSecurity {
        .mTLS(certificateChain: [.bytes(identity.certificate, format: .der)],
              privateKey: .bytes(Array(identity.privateKeyPEM.utf8), format: .pem)) {
            $0.requireALPN = true
            // Any certificate gets in, to be able to pair; `PeerService` looks at whose it is on every call.
            $0.customVerificationCallback = { certificates, promise in accept(certificates, promise) { _ in true } }
        }
    }

    /// Connects only to the peer `expected`; with nil to any, telling `seen` which it is.
    static func client(_ identity: PeerIdentity, expected: PeerID?, seen: (@Sendable (PeerID) -> Void)? = nil)
        -> HTTP2ClientTransport.Posix.TransportSecurity {
        .mTLS(certificateChain: [.bytes(identity.certificate, format: .der)],
              privateKey: .bytes(Array(identity.privateKeyPEM.utf8), format: .pem)) {
            $0.serverCertificateVerification = .noHostnameVerification
            $0.customVerificationCallback = { certificates, promise in
                accept(certificates, promise) { id in
                    seen?(id)
                    return expected == nil || id == expected
                }
            }
        }
    }

    private static func accept(_ certificates: [NIOSSLCertificate], _ promise: EventLoopPromise<NIOSSLVerificationResultWithMetadata>,
                               if allowed: (PeerID) -> Bool) {
        guard let leaf = certificates.first, let der = try? leaf.toDERBytes(), allowed(PeerID(certificate: der)) else {
            return promise.succeed(.failed)
        }
        promise.succeed(.certificateVerified(.init(.init([leaf]))))
    }
}
