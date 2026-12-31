import Foundation

/// The emulator skin `layout` format: whitespace-separated `key value` pairs and `key { ... }` blocks.
struct LayoutNode {
    var text: String?
    struct Child {
        let key: String
        let value: LayoutNode
    }
    var children: [Child] = []

    subscript(key: String) -> LayoutNode? {
        children.first { $0.key == key }?.value
    }

    func number(_ key: String) -> Double? {
        self[key]?.text.flatMap(Double.init)
    }

    /// The size of the display that the skin in this folder is made for.
    static func display(ofSkin folder: URL) -> CGSize? {
        guard let source = try? String(contentsOf: folder.appendingPathComponent("layout"), encoding: .utf8),
              let display = try? parse(source)["parts"]?["device"]?["display"],
              let width = display.number("width"), let height = display.number("height") else { return nil }
        return CGSize(width: width, height: height)
    }

    static func parse(_ source: String) throws -> LayoutNode {
        var tokens = source.split(whereSeparator: \.isWhitespace).map(String.init)[...]
        let root = try parseBlock(&tokens)
        guard tokens.isEmpty else { throw ShellError("unexpected '}' in layout") }
        return root
    }

    private static func parseBlock(_ tokens: inout ArraySlice<String>) throws -> LayoutNode {
        var node = LayoutNode()
        while let key = tokens.first, key != "}" {
            tokens.removeFirst()
            guard let next = tokens.first else { throw ShellError("layout ends after '\(key)'") }
            tokens.removeFirst()
            if next == "{" {
                let child = try parseBlock(&tokens)
                guard tokens.first == "}" else { throw ShellError("unclosed block '\(key)' in layout") }
                tokens.removeFirst()
                node.children.append(Child(key: key, value: child))
            } else {
                node.children.append(Child(key: key, value: LayoutNode(text: next)))
            }
        }
        return node
    }
}

struct SideButton {
    /// W3C key name sent while the button is held.
    let key: String
    let label: String
    /// Hit area in skin pixels, top-left origin.
    let rect: CGRect
}

/// Premultiplied RGBA8 pixels, top row first.
struct RGBABuffer {
    let width: Int
    let height: Int
    var bytes: [UInt8]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        bytes = [UInt8](repeating: 0, count: width * height * 4)
    }

    func alpha(x: Int, y: Int) -> UInt8 {
        bytes[(y * width + x) * 4 + 3]
    }
}

/// What is read out of a skin's layout and pixels, on every platform.
extension DeviceSkin {
    /// Where the background image goes in skin pixels: at the layout's background part, at the image's
    /// own size. Some skins' images differ from the layout by a few pixels (Pixel 10 Pro: 1410 × 2968
    /// against a 1408 × 2965 layout), and Wear OS ones are smaller and offset.
    static func frameRect(layout: LayoutNode, main: LayoutNode, image: CGSize) -> CGRect {
        let name = framePart(layout: layout, main: main)?.name
        let part = main.children.first { $0.value["name"]?.text == name }?.value
        return CGRect(origin: CGPoint(x: part?.number("x") ?? 0, y: part?.number("y") ?? 0), size: image)
    }

    /// The part holding the frame artwork: the one `main` places besides the display. Phones call it
    /// `portrait`; TV and car skins, which only have a landscape layout, call it `landscape`.
    static func framePart(layout: LayoutNode, main: LayoutNode) -> (name: String, part: LayoutNode)? {
        let parts = layout["parts"]
        let placed = main.children.compactMap { $0.value["name"]?.text }.filter { $0 != "device" }
        for name in placed + ["portrait"] {
            if let part = parts?[name], part["background"]?["image"] != nil { return (name, part) }
        }
        return nil
    }

    /// Where `pixels` are more than half opaque, top-left origin; all of it if nowhere is.
    static func opaqueBounds(of pixels: RGBABuffer) -> CGRect {
        let opaque = { (x: Int, y: Int) in pixels.alpha(x: x, y: y) > 128 }
        let rows = (0..<pixels.height).filter { y in (0..<pixels.width).contains { opaque($0, y) } }
        guard let top = rows.first, let bottom = rows.last else {
            return CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height)
        }
        let columns = (0..<pixels.width).filter { x in (top...bottom).contains { opaque(x, $0) } }
        let left = columns.first ?? 0, right = columns.last ?? pixels.width - 1
        return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
    }

    /// Skins carry no button metadata, so the buttons are found as bumps on the frame's right edge:
    /// the longer one is the volume rocker (top half up, bottom half down), the shorter one power.
    static func findSideButtons(frame pixels: RGBABuffer, display: CGRect) -> [SideButton] {
        func rightEdge(_ y: Int) -> Int {
            var x = pixels.width - 1
            while x > 0 && pixels.alpha(x: x, y: y) < 128 { x -= 1 }
            return x
        }
        let edges = (0..<pixels.height).map(rightEdge)
        // The median over the display's rows: any single row may be one of the buttons.
        let body = edges[Int(display.minY)..<Int(display.maxY)].sorted()[Int(display.height) / 2]
        var bumps: [Range<Int>] = []
        var start: Int?
        for y in 0..<pixels.height {
            let out = edges[y] > body + 2
            if out, start == nil { start = y }
            if !out, let first = start {
                bumps.append(first..<y)
                start = nil
            }
        }
        Log.debug("side buttons: frame edge at x \(body), bumps at rows \(bumps)")
        guard (1...2).contains(bumps.count) else { return [] }

        // A hit area reaching into the bezel, since the drawn bumps are only a few pixels wide.
        func rect(_ rows: Range<Int>) -> CGRect {
            CGRect(x: body - 24, y: rows.lowerBound, width: pixels.width - body + 24, height: rows.count)
        }
        let sorted = bumps.sorted { $0.count < $1.count }
        var buttons = [SideButton(key: "Power", label: "电源", rect: rect(sorted[0]))]
        if sorted.count == 2 {
            let rocker = sorted[1]
            let middle = rocker.lowerBound + rocker.count / 2
            buttons.append(SideButton(key: "AudioVolumeUp", label: "音量 +", rect: rect(rocker.lowerBound..<middle)))
            buttons.append(SideButton(key: "AudioVolumeDown", label: "音量 −", rect: rect(middle..<rocker.upperBound)))
        }
        return buttons
    }

    /// Where the screen shows: the mask's opening, reaching a little under the bezel around it.
    ///
    /// The display rectangle's square corners stick out past the rounded frame on some skins. The stock
    /// emulator hides them by shaping its window; here they are flood-filled from each corner through the
    /// mask's transparent pixels and left out. The screen must not run under the whole bezel either: it
    /// would show through the bezel's soft outer edge, and the screen layer sits on a rectangle rounded out
    /// to whole pixels, so it can stick out past that edge.
    static func screenOpening(mask pixels: RGBABuffer) -> [Bool] {
        let width = pixels.width, height = pixels.height

        let corners = [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1)]
        var outside = [Bool](repeating: false, count: width * height)
        var stack = corners.filter { pixels.alpha(x: $0.0, y: $0.1) < 128 }.map { $0.1 * width + $0.0 }
        var filled = 0
        while let index = stack.popLast() {
            if outside[index] || pixels.bytes[index * 4 + 3] >= 128 { continue }
            outside[index] = true
            filled += 1
            let x = index % width, y = index / width
            if x > 0 { stack.append(index - 1) }
            if x < width - 1 { stack.append(index + 1) }
            if y > 0 { stack.append(index - width) }
            if y < height - 1 { stack.append(index + width) }
        }
        // A fill this large means the mask is open to the screen area; keep the corners rather than lose the screen.
        if filled > width * height / 100 {
            Log.error("corner flood reached \(filled) px; skipping corner clipping")
            outside = [Bool](repeating: false, count: width * height)
        }

        // The opening, grown by a few skin pixels so it runs under the bezel's soft inner edge at any scale
        // while staying far inside the bezel's outer edge.
        let reach = 4
        func dilate(_ source: [Bool], along step: Int, _ length: Int, across: Int, _ count: Int) -> [Bool] {
            var result = source
            source.withUnsafeBufferPointer { source in
                result.withUnsafeMutableBufferPointer { result in
                    for line in 0..<count {
                        // How many more places the last opening seen reaches.
                        for backwards in [false, true] {
                            var left = 0
                            for place in 0..<length {
                                let index = line * across + (backwards ? length - 1 - place : place) * step
                                if source[index] { left = reach } else if left > 0 { left -= 1; result[index] = true }
                            }
                        }
                    }
                }
            }
            return result
        }
        var opening = (0..<(width * height)).map { !outside[$0] && pixels.bytes[$0 * 4 + 3] < 128 }
        opening = dilate(opening, along: 1, width, across: width, height)
        opening = dilate(opening, along: width, height, across: 1, width)
        for index in opening.indices where outside[index] { opening[index] = false }
        return opening
    }
}

extension CGSize {
    /// Whether a picture of the other size is of a display of this one, whichever way it is held: streams are scaled and
    /// rounded to whole blocks.
    func hasShape(of other: CGSize) -> Bool {
        guard min(width, height) > 0, min(other.width, other.height) > 0 else { return false }
        let shape = max(width, height) / min(width, height), otherShape = max(other.width, other.height) / min(other.width, other.height)
        return abs(shape / otherShape - 1) < 0.04
    }

    /// The size of a device of this size turned by `turns` quarters.
    func turned(_ turns: Int) -> CGSize { turns % 2 == 0 ? self : CGSize(width: height, height: width) }
    var isWide: Bool { width > height }
}

extension CGRect {
    /// Where this part of a device of `size` is once that is turned `turns` quarters counterclockwise.
    func turned(_ turns: Int, in size: CGSize) -> CGRect {
        switch (turns % 4 + 4) % 4 {
        case 1: CGRect(x: minY, y: size.width - maxX, width: height, height: width)
        case 2: CGRect(x: size.width - maxX, y: size.height - maxY, width: width, height: height)
        case 3: CGRect(x: size.height - maxY, y: minX, width: height, height: width)
        default: self
        }
    }
}

extension CGPoint {
    /// A point on a display of this size, in its natural orientation, as a pixel of a video that shows it held `turns`
    /// quarters counterclockwise.
    func inVideo(_ video: CGSize, turns: Int, display: CGSize) -> CGPoint {
        let (w, h) = (display.width, display.height), size = display.turned(turns)
        let point = switch (turns % 4 + 4) % 4 {
        case 1: CGPoint(x: y, y: w - x)
        case 2: CGPoint(x: w - x, y: h - y)
        case 3: CGPoint(x: h - y, y: x)
        default: self
        }
        return CGPoint(x: min(max(point.x * video.width / size.width, 0), video.width - 1),
                       y: min(max(point.y * video.height / size.height, 0), video.height - 1))
    }
}
