import Foundation
import Testing
@testable import EmulatorShell

/// Finding the frame of a device whose SDK has no skin for it.
@Suite final class ModelArtworkTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ModelArtworkTests-\(UUID().uuidString)")
    private var sdk: URL { folder.appendingPathComponent("sdk") }
    private var studio: URL { folder.appendingPathComponent("studio") }

    init() throws {
        try skin(studio.appendingPathComponent("pixel_9_pro"), 1280, 2856)
        try skin(studio.appendingPathComponent("fold/default"), 2076, 2152)
        try skin(studio.appendingPathComponent("fold/closed"), 1080, 2424)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func skin(_ folder: URL, _ width: Int, _ height: Int) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "parts { device { display { width \(width) height \(height) x 0 y 0 } } }"
            .write(to: folder.appendingPathComponent("layout"), atomically: true, encoding: .utf8)
    }

    private func found(_ config: [String: String]) -> String? {
        let all = ["hw.device.name": "pixel_9_pro", "hw.lcd.width": "1280", "hw.lcd.height": "2856"].merging(config) { $1 }
        return Avd(id: "Test", folder: folder, config: all).skinFolder(models: [sdk, studio])
            .map { String($0.path.dropFirst(folder.path.count + 1)) }
    }

    @Test func takesTheModelsArtwork() {
        #expect(found([:]) == "studio/pixel_9_pro")
        // What avdmanager names when it knows no skin.
        #expect(found(["skin.path": "1280x2856"]) == "studio/pixel_9_pro")
        #expect(found(["hw.lcd.width": "2856", "hw.lcd.height": "1280"]) == "studio/pixel_9_pro")
        #expect(found(["hw.device.name": "fold", "hw.lcd.width": "2076", "hw.lcd.height": "2152"]) == "studio/fold/default")
    }

    @Test func prefersTheNamedSkinThenTheSdks() throws {
        try skin(sdk.appendingPathComponent("pixel_9_pro"), 1280, 2856)
        #expect(found([:]) == "sdk/pixel_9_pro")
        #expect(found(["skin.path": studio.appendingPathComponent("fold").path]) == "studio/fold/default")
    }

    @Test func leavesDevicesWithoutAFrameAlone() {
        #expect(found(["skin.path": "_no_skin"]) == nil)
        #expect(found(["showDeviceFrame": "no"]) == nil)
        #expect(found(["hw.lcd.height": "2400"]) == nil)
        #expect(found(["hw.device.name": "unknown"]) == nil)
        #expect(found(["hw.device.name": "../studio/pixel_9_pro"]) == nil)
    }

    /// An emulator on another computer is only known by its model and display.
    @Test func findsTheFrameOfMirroredDevices() {
        var there = PeerAvd()
        there.form.deviceTypeID = "pixel_9_pro"
        (there.width, there.height) = (1280, 2856)
        #expect(there.model.avd(id: "remote", name: "Theirs").skinFolder(models: [sdk, studio]) == studio.appendingPathComponent("pixel_9_pro"))
        there.form.deviceTypeID = "../studio/pixel_9_pro"
        #expect(there.model.avd(id: "remote", name: "Theirs").skinFolder(models: [sdk, studio]) == nil)
        there.form.deviceTypeID = ""
        #expect(there.model.avd(id: "remote", name: "Theirs").skinFolder(models: [sdk, studio]) == nil)
    }

    /// A foldable's streamed picture tells which of its displays is on, however it is held.
    @Test func tellsDisplaysByTheirShape() {
        let open = CGSize(width: 2076, height: 2152), closed = CGSize(width: 1080, height: 2424)
        #expect(CGSize(width: 712, height: 1600).hasShape(of: closed))
        #expect(CGSize(width: 1600, height: 712).hasShape(of: closed))
        #expect(!CGSize(width: 712, height: 1600).hasShape(of: open))
        #expect(CGSize(width: 1600, height: 1544).hasShape(of: open))
        #expect(!CGSize.zero.hasShape(of: open))
    }
}
