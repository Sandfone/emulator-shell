import Foundation
import Testing
@testable import EmulatorShell
#if canImport(CoreImage)
import CoreImage
#endif

@Suite struct DeviceShapeTests {
    /// A part near the top left goes to the bottom left as the device is turned counterclockwise.
    @Test func turnsPartsWithTheDevice() {
        let size = CGSize(width: 100, height: 200), part = CGRect(x: 10, y: 20, width: 30, height: 40)
        #expect(part.turned(0, in: size) == part)
        #expect(part.turned(1, in: size) == CGRect(x: 20, y: 60, width: 40, height: 30))
        #expect(part.turned(2, in: size) == CGRect(x: 60, y: 140, width: 30, height: 40))
        #expect(part.turned(1, in: size).turned(3, in: size.turned(1)) == part)
        #expect(size.turned(1) == CGSize(width: 200, height: 100))
    }

    /// The outer display's skin is drawn at another scale than its pixels, and the video at a third.
    @Test func findsTouchesInTheVideo() {
        let display = CGSize(width: 500, height: 1000), upright = CGSize(width: 1000, height: 2000), across = CGSize(width: 2000, height: 1000)
        let point = CGPoint(x: 100, y: 200)
        #expect(point.inVideo(upright, turns: 0, display: display) == CGPoint(x: 200, y: 400))
        #expect(point.inVideo(across, turns: 1, display: display) == CGPoint(x: 400, y: 800))
        #expect(point.inVideo(upright, turns: 2, display: display) == CGPoint(x: 800, y: 1600))
        #expect(point.inVideo(across, turns: -1, display: display) == CGPoint(x: 1600, y: 200))
        #expect(CGPoint(x: 500, y: 1000).inVideo(upright, turns: 0, display: display) == CGPoint(x: 999, y: 1999))
    }

    #if canImport(CoreImage)
    /// The system reads back what was written.
    @Test(arguments: ["WIFI:T:ADB;S:emulator-shell-482913;P:k7m2xq9pzt;;", "a", String(repeating: "Z9", count: 31)])
    func qrCodesCanBeRead(text: String) throws {
        let code = try #require(QrCode(text)), scale = 8, side = (QrCode.size + 8) * scale
        var pixels = [UInt8](repeating: 255, count: side * side)
        for y in 0..<(QrCode.size * scale) {
            for x in 0..<(QrCode.size * scale) where code.modules[y / scale][x / scale] { pixels[(y + 4 * scale) * side + x + 4 * scale] = 0 }
        }
        let context = try #require(CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        let image = CIImage(cgImage: try #require(context.makeImage()))
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: nil)
        #expect((detector?.features(in: image).first as? CIQRCodeFeature)?.messageString == text)
    }

    @Test func refusesTooLongTexts() { #expect(QrCode(String(repeating: "x", count: 63)) == nil) }
    #endif
}
