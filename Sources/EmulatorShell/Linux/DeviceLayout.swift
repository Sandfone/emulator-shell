import Foundation

/// Where things are in a device's window, as on the Mac: the device, room above it for the title bar, which stays while
/// the bar is hidden, the button pill below it and, for a foldable, the rail with its postures at its right; the left
/// has as much room, so the device stays centred. Around them is an empty margin the device's shadow falls into.
struct DeviceLayout: Equatable {
    static let bar = 44.0, gap = 12.0
    static let margin = 24.0, below = 8.0
    /// How far into the device the pointer brings the title bar.
    static let band = 84.0
    /// The device's long side is at least this.
    static let shortest = 360.0

    /// What is shown of the device, in any unit.
    var device = CGSize.zero
    var hasRail = false
    /// What the pill needs, and the title bar: with all its buttons, and with the device's name too.
    var pill = 0.0, title = 0.0, fullTitle = 0.0

    private var side: Double { hasRail ? Self.gap + Self.bar : 0 }
    private var above: Double { Self.bar + Self.gap }

    struct Places: Equatable {
        var device = CGRect.zero, title = CGRect.zero, pill = CGRect.zero, rail = CGRect.zero
        /// Whether the title bar has room for the device's name.
        var showsName = false
    }

    private func box(_ device: CGSize) -> CGSize {
        CGSize(width: max(device.width + 2 * side, pill, title), height: above + device.height + Self.gap + Self.bar)
    }

    /// The window's size for a device this big.
    func window(scale: Double) -> CGSize {
        let box = box(CGSize(width: device.width * scale, height: device.height * scale))
        return CGSize(width: (box.width + 2 * Self.margin).rounded(.up), height: (box.height + Self.below).rounded(.up))
    }

    /// The largest scale at which the window is no larger than `size`.
    func scale(within size: CGSize) -> Double {
        guard device.width > 0, device.height > 0 else { return 0 }
        return max(0, min((size.width - 2 * (Self.margin + side)) / device.width, (size.height - above - Self.gap - Self.bar - Self.below) / device.height))
    }

    var smallest: CGSize { window(scale: Self.shortest / max(device.width, device.height, 1)) }

    /// A corner of the device that stays where it is while the window is resized from the one across: how far it is from
    /// the window's.
    struct Pin: Equatable {
        var right = false, bottom = false
        var distance = CGPoint.zero
        init(right: Bool, bottom: Bool, of device: CGRect, in window: CGSize) {
            (self.right, self.bottom) = (right, bottom)
            distance = CGPoint(x: right ? window.width - device.maxX : device.minX, y: bottom ? window.height - device.maxY : device.minY)
        }
    }

    private func device(in window: CGSize, _ pin: Pin?) -> CGRect {
        func sized(_ scale: Double) -> CGSize { CGSize(width: (device.width * scale).rounded(), height: (device.height * scale).rounded()) }
        guard let pin, device.width > 0, device.height > 0 else {
            let size = sized(scale(within: window)), top = (window.height - Self.below - box(size).height) / 2
            return CGRect(x: ((window.width - size.width) / 2).rounded(), y: top.rounded() + above, width: size.width, height: size.height)
        }
        let across = window.width - pin.distance.x - Self.margin - side
        let down = window.height - pin.distance.y - (pin.bottom ? above : Self.gap + Self.bar + Self.below)
        let size = sized(max(0, min(across / device.width, down / device.height)))
        return CGRect(x: pin.right ? window.width - pin.distance.x - size.width : pin.distance.x,
                      y: pin.bottom ? window.height - pin.distance.y - size.height : pin.distance.y, width: size.width, height: size.height)
    }

    /// The window need not have the device's shape. `pointer` is what a title bar narrower than the device is centred on.
    func places(in window: CGSize, pin: Pin? = nil, pointer: Double?) -> Places {
        let device = device(in: window, pin), size = device.size, middle = device.midX
        // Beside a narrow device that is not in the middle there may be less room than a bar needs.
        func within(_ x: Double, _ width: Double) -> Double { max(0, min(x, window.width - width)).rounded() }
        var places = Places()
        places.device = device
        places.pill = CGRect(x: within(middle - pill / 2, pill), y: places.device.maxY + Self.gap, width: pill, height: Self.bar)
        let widest = max(size.width, title), width = min(fullTitle, widest).rounded(.up)
        let first = middle - widest / 2, last = first + widest - width, wanted = (pointer ?? middle) - width / 2
        places.title = CGRect(x: within(min(max(wanted, first), last), width), y: device.minY - above, width: width, height: Self.bar)
        places.showsName = width >= title + 50
        if hasRail {
            // Three buttons of 36, 2 between them and 4 at the ends.
            let height = 120.0, y: Double = (places.device.midY - height / 2).rounded()
            places.rail = CGRect(x: places.device.maxX + Self.gap, y: y, width: Self.bar, height: height)
        }
        return places
    }

    /// The least window for what is at these places, without moving any of it from the top left.
    func window(around places: Places) -> CGSize {
        let right = max(places.device.maxX + side, places.device.midX + max(pill, title) / 2, places.pill.maxX)
        return CGSize(width: (right + Self.margin).rounded(.up), height: places.pill.maxY + Self.below)
    }
}

/// Which parts of a frame's artwork are the device, much reduced: for its shadow, and for where the window takes clicks.
struct Silhouette: Equatable, Sendable {
    let width: Int, height: Int
    private(set) var solid: [Bool]

    init(width: Int, height: Int, solid: (Int, Int) -> Bool) {
        (self.width, self.height) = (width, height)
        self.solid = (0..<width * height).map { solid($0 % width, $0 / width) }
    }

    static func nearCorner(_ point: CGPoint, of rect: CGRect) -> Bool {
        let reach = min(rect.width, rect.height) * 0.2
        return min(point.x - rect.minX, rect.maxX - point.x) < reach && min(point.y - rect.minY, rect.maxY - point.y) < reach
    }

    subscript(x: Int, y: Int) -> Bool { solid[y * width + x] }

    /// Turned by quarters counterclockwise.
    func turned(_ turns: Int) -> Silhouette {
        guard turns % 4 != 0 else { return self }
        let once = Silhouette(width: height, height: width) { x, y in self[width - 1 - y, x] }
        return once.turned(turns - 1)
    }

    /// The device in `rect` as rows from its left to its right edge.
    func rows(in rect: CGRect) -> [CGRect] {
        let across = rect.width / Double(width), down = rect.height / Double(height)
        return (0..<height).compactMap { y in
            guard let first = (0..<width).first(where: { self[$0, y] }), let last = (0..<width).last(where: { self[$0, y] }) else { return nil }
            return CGRect(x: rect.minX + Double(first) * across, y: rect.minY + Double(y) * down, width: Double(last - first + 1) * across, height: down)
        }
    }

    /// How far in from a corner along both sides the device begins, as a part of its long side.
    func inset(right: Bool, bottom: Bool) -> Double {
        let short = min(width, height)
        let steps = (0..<short / 2).first { self[right ? width - 1 - $0 : $0, bottom ? height - 1 - $0 : $0] } ?? 0
        return Double(steps) / Double(max(width, height))
    }

    /// How far the shadow reaches past the device on every side, in this one's pixels.
    static let blur = 6
    /// How dark the shadow is at each pixel, from 0 to 1, with `blur` more pixels on every side.
    func shadow() -> (width: Int, height: Int, darkness: [Double]) {
        let reach = Self.blur, across = width + 2 * reach, down = height + 2 * reach
        var values = [Double](repeating: 0, count: across * down)
        for y in 0..<height { for x in 0..<width where self[x, y] { values[(y + reach) * across + x + reach] = 1 } }
        // Three averages over five pixels, each way, come close to a Gaussian.
        for _ in 0..<3 {
            for (step, line, count) in [(1, across, down), (across, 1, across)] {
                let length = step == 1 ? across : down
                for start in 0..<count {
                    let before = (0..<length).map { values[start * line + $0 * step] }
                    for index in 0..<length {
                        var sum = 0.0
                        for near in max(0, index - 2)...min(length - 1, index + 2) { sum += before[near] }
                        values[start * line + index * step] = sum / 5
                    }
                }
            }
        }
        return (across, down, values)
    }
}
