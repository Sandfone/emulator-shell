#if os(Linux)
import Foundation
import Testing
@testable import EmulatorShell

@Suite struct DeviceLayoutTests {
    private let phone = DeviceLayout(device: CGSize(width: 1000, height: 2000), pill: 120, title: 330, fullTitle: 500)

    @Test func windowFitsTheDeviceExactly() {
        let size = phone.window(scale: 0.4), places = phone.places(in: size, pointer: nil)
        #expect(size == CGSize(width: 448, height: 920))
        #expect(places.device == CGRect(x: 24, y: 56, width: 400, height: 800))
        #expect(places.pill == CGRect(x: 164, y: 868, width: 120, height: 44))
        // No wider than the device, and with its name.
        #expect(places.title == CGRect(x: 24, y: 0, width: 400, height: 44))
        #expect(places.showsName)
    }

    @Test func narrowDeviceKeepsEveryButtonAndLosesItsName() {
        let places = phone.places(in: phone.smallest, pointer: nil)
        #expect(places.device.size == CGSize(width: 180, height: 360))
        #expect(places.title.width == 330 && !places.showsName)
        #expect(abs(places.title.midX - places.device.midX) <= 1)
    }

    @Test func cornerAcrossStaysPutWhileResizing() {
        let size = phone.window(scale: 0.4), before = phone.places(in: size, pointer: nil).device
        for (right, bottom) in [(false, false), (true, false), (false, true), (true, true)] {
            let pin = DeviceLayout.Pin(right: right, bottom: bottom, of: before, in: size)
            #expect(phone.places(in: size, pin: pin, pointer: nil).device == before)
            // Down to where the title bar is wider than the device, and to a window of another shape.
            for smaller in [CGSize(width: 440, height: 600), CGSize(width: 700, height: 500), CGSize(width: 378, height: 920)] {
                let places = phone.places(in: smaller, pin: pin, pointer: nil), after = places.device
                #expect((right ? smaller.width - after.maxX : after.minX) == (right ? size.width - before.maxX : before.minX))
                #expect((bottom ? smaller.height - after.maxY : after.minY) == (bottom ? size.height - before.maxY : before.minY))
                #expect(places.title.minX >= 0 && places.title.maxX <= smaller.width)
            }
        }
    }

    @Test func roomLeftAfterResizingGoesWithoutMovingTheDevice() {
        let size = phone.window(scale: 0.4), pin = DeviceLayout.Pin(right: false, bottom: false, of: phone.places(in: size, pointer: nil).device, in: size)
        let places = phone.places(in: CGSize(width: 900, height: 600), pin: pin, pointer: nil)
        let trimmed = phone.window(around: places)
        #expect(trimmed.width < 500 && trimmed.height == 600)
        #expect(phone.places(in: trimmed, pin: pin, pointer: nil).device == places.device)
    }

    @Test func titleBarOpensWhereThePointerIs() {
        let wide = DeviceLayout(device: CGSize(width: 2000, height: 1000), pill: 120, title: 330, fullTitle: 500)
        let size = wide.window(scale: 0.5)
        #expect(wide.places(in: size, pointer: 600).title.midX == 600)
        #expect(wide.places(in: size, pointer: 0).title.minX == 24)
        #expect(wide.places(in: size, pointer: 5000).title.maxX == 1024)
    }

    @Test func foldableStaysCentredBesideItsRail() {
        var foldable = phone
        foldable.hasRail = true
        let size = foldable.window(scale: 0.4), places = foldable.places(in: size, pointer: nil)
        #expect(places.device.midX == size.width / 2)
        #expect(places.rail.minX == places.device.maxX + 12 && places.rail.maxX == size.width - 24)
    }

    /// A 20 × 40 device with corners cut off by three pixels and a button at its right.
    private let shape = Silhouette(width: 21, height: 40) { x, y in
        if x == 20 { return (10..<15).contains(y) }
        return min(x, 19 - x) + min(y, 39 - y) >= 6
    }

    @Test func clicksOutsideTheBodyGoThrough() {
        let rows = shape.rows(in: CGRect(x: 100, y: 50, width: 210, height: 400))
        #expect(rows.count == 40)
        #expect(rows[0] == CGRect(x: 160, y: 50, width: 80, height: 10))
        #expect(rows[20] == CGRect(x: 100, y: 250, width: 200, height: 10))
        #expect(rows[12].maxX == 310)
        #expect(shape.inset(right: false, bottom: false) == 3.0 / 40)
    }

    @Test func turnedCounterclockwiseTheRightSideIsOnTop() {
        let turned = shape.turned(1)
        #expect(turned.width == 40 && turned.height == 21)
        #expect(turned[12, 0] && !turned[30, 0])
        #expect(shape.turned(4) == shape)
    }

    @Test func shadowFadesOutBesideTheDevice() {
        let shadow = shape.shadow(), row = (20 + Silhouette.blur) * shadow.width
        #expect(shadow.darkness[row + 16] > 0.99)
        #expect(shadow.darkness[row] < 0.01)
        #expect((0..<10).allSatisfy { shadow.darkness[row + $0] <= shadow.darkness[row + $0 + 1] })
    }
}
#endif
