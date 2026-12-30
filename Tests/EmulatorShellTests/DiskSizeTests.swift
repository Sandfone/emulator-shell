import Foundation
import Testing
@testable import EmulatorShell

@Suite struct DiskSizeTests {
    /// What an AVD takes on disk: the blocks in use, neither the holes of its disk images nor a multiple.
    @Test func countsBlocksInUse() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("disk-size-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let megabyte = 1 << 20
        try Data((0..<megabyte).map { _ in UInt8.random(in: 0...255) }).write(to: folder.appendingPathComponent("full"))
        let sparse = folder.appendingPathComponent("sparse")
        FileManager.default.createFile(atPath: sparse.path, contents: nil)
        let handle = try FileHandle(forWritingTo: sparse)
        try handle.truncate(atOffset: UInt64(50 * megabyte))
        try handle.synchronize()
        try handle.close()
        let size = allocatedSize(of: folder)
        #expect(size >= megabyte && size < 2 * megabyte)
    }
}
