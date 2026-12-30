import Foundation
import Testing
@testable import EmulatorShell

@Suite struct PeerIdentityTests {
    @Test func identityIsKeptAndPrivate() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("peer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try PeerIdentity.load(from: folder)
        #expect(try PeerIdentity.load(from: folder).id == first.id)
        let mode = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("identity.pem").path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(try PeerIdentity.make().0.id != first.id)
    }

    @Test func idsAreCheckedAndConverted() throws {
        let id = try PeerIdentity.make().0.id
        #expect(PeerID(hex: id.hex) == id)
        #expect(id.bytes.map { String(format: "%02x", $0) }.joined() == id.hex)
        #expect(PeerID(hex: "abc") == nil)
        #expect(PeerID(hex: String(repeating: "G", count: 64)) == nil)
    }

    /// Fixed values, for the other platforms' implementations to be checked against.
    @Test func digitsFollowTheProtocol() throws {
        let a = try #require(PeerID(hex: String(repeating: "11", count: 32))), b = try #require(PeerID(hex: String(repeating: "22", count: 32)))
        let c = Data(repeating: 0x33, count: 32), s = Data(repeating: 0x44, count: 32)
        let digits = PeerPairing.digits(client: a, server: b, clientNonce: c, serverNonce: s)
        #expect(digits.count == 6)
        #expect(digits != PeerPairing.digits(client: b, server: a, clientNonce: c, serverNonce: s))
        #expect(digits != PeerPairing.digits(client: a, server: a, clientNonce: c, serverNonce: s))
        #expect(PeerPairing.commitment(to: c) != PeerPairing.commitment(to: s))
        #expect(digits == "107189")
        #expect(PeerPairing.commitment(to: c).map { String(format: "%02x", $0) }.joined()
            == "5eec5fa5c037158bb1c93c91af0374ca4af0a27fccde61aee5047b1a7de26e18")
    }
}
