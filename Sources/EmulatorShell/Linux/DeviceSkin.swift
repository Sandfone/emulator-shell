import CGtk
import Foundation

/// A picture on the graphics card, let go of with the last reference to this.
final class Texture: @unchecked Sendable {
    let pointer: OpaquePointer
    init(taking pointer: OpaquePointer) { self.pointer = pointer }
    deinit { g_object_unref(UnsafeMutableRawPointer(pointer)) }

    var width: Int { Int(gdk_texture_get_width(pointer)) }
    var height: Int { Int(gdk_texture_get_height(pointer)) }

    /// A smaller copy, as wide or high as `side` at most. GTK draws a picture made much smaller with jagged edges.
    func reduced(to side: Double) -> Texture {
        let scale = side / Double(max(width, height))
        guard scale < 1 else { return self }
        var pixels = RGBABuffer(width: width, height: height)
        pixels.bytes.withUnsafeMutableBufferPointer { es_texture_pixels(pointer, $0.baseAddress) }
        return pixels.averaged(max(1, Int(Double(width) * scale)), max(1, Int(Double(height) * scale))).texture()
    }
}

/// An emulator skin folder (`layout` + frame image + screen mask), read in the device's natural orientation, as on the
/// Mac.
struct DeviceSkin: @unchecked Sendable {
    /// The frame's artwork with the mask's bezel corners and camera cutout, transparent over the screen.
    let frame: Texture
    /// Opaque where the screen shows, of the display's size.
    let screenClip: Texture
    /// Size of the skin in its pixels.
    let size: CGSize
    /// The display in skin pixels, top-left origin.
    let display: CGRect
    let sideButtons: [SideButton]
    /// The display's size in device pixels.
    let resolution: CGSize
    /// The device's shape, for the window around it.
    let silhouette: Silhouette

    /// The AVD's skin, or a plain rounded bezel when it has none: many device definitions ship no artwork.
    static func load(avd: Avd) throws -> DeviceSkin {
        if let folder = avd.skinFolder {
            do { return try load(folder: folder) } catch { Log.error("cannot use the skin in \(folder.path): \(error)") }
        }
        guard let width = avd.config["hw.lcd.width"].flatMap(Double.init), let height = avd.config["hw.lcd.height"].flatMap(Double.init) else {
            throw ShellError("\(avd.id) has neither a skin nor hw.lcd.width/height")
        }
        return frameless(display: CGSize(width: width, height: height))
    }

    static func load(folder: URL) throws -> DeviceSkin {
        let layout = try LayoutNode.parse(String(contentsOf: folder.appendingPathComponent("layout"), encoding: .utf8))
        // Tablets and other landscape-first devices only define a landscape layout.
        guard let displayNode = layout["parts"]?["device"]?["display"],
              let displayWidth = displayNode.number("width"), let displayHeight = displayNode.number("height"),
              let main = layout["layouts"]?["portrait"] ?? layout["layouts"]?["landscape"],
              let width = main.number("width"), let height = main.number("height"),
              let device = main.children.first(where: { $0.value["name"]?.text == "device" })?.value,
              let x = device.number("x"), let y = device.number("y"),
              let part = framePart(layout: layout, main: main)?.part, let name = part["background"]?["image"]?.text
        else { throw ShellError("unsupported layout in \(folder.path)") }

        let display = CGRect(x: x, y: y, width: displayWidth, height: displayHeight)
        var artwork = try RGBABuffer(contentsOf: folder.appendingPathComponent(name))
        let place = frameRect(layout: layout, main: main, image: CGSize(width: artwork.width, height: artwork.height))
        // TV skins paint a whole television, screen and all.
        let hole = display.offsetBy(dx: -place.minX, dy: -place.minY)
        if artwork.contains(hole.midX, hole.midY), artwork.alpha(x: Int(hole.midX), y: Int(hole.midY)) > 128 { artwork.clear(hole) }
        var frame = RGBABuffer(width: Int(width), height: Int(height))
        frame.draw(artwork, x: Int(place.minX.rounded()), y: Int(place.minY.rounded()))
        let buttons = findSideButtons(frame: frame, display: display), body = opaqueBounds(of: frame)

        let screenClip: RGBABuffer
        if let name = part["foreground"]?["mask"]?.text {
            var mask = try RGBABuffer(contentsOf: folder.appendingPathComponent(name))
            if mask.width != Int(displayWidth) || mask.height != Int(displayHeight) { mask = mask.resized(Int(displayWidth), Int(displayHeight)) }
            screenClip = RGBABuffer(opaque: screenOpening(mask: mask), width: mask.width, height: mask.height)
            var whole = RGBABuffer(width: frame.width, height: frame.height)
            whole.draw(mask, x: Int(x.rounded()), y: Int(y.rounded()))
            whole.draw(frame, x: 0, y: 0)
            frame = whole
        } else {
            screenClip = .rounded(Int(displayWidth), Int(displayHeight), radius: displayNode.number("corner_radius") ?? 0) { _ in 255 }
        }

        // Without the empty room many layouts leave around the device.
        let area = body.insetBy(dx: -2, dy: -2).intersection(CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
        let moved = { (rect: CGRect) in rect.offsetBy(dx: -area.minX, dy: -area.minY) }
        let whole = frame.cropped(area)
        return DeviceSkin(frame: whole.texture(), screenClip: screenClip.texture(), size: area.size, display: moved(display),
                          sideButtons: buttons.map { SideButton(key: $0.key, label: $0.label, rect: moved($0.rect)) }, resolution: display.size,
                          silhouette: whole.silhouette(display: moved(display)))
    }

    /// A dark rounded bezel around a display of the given pixel size, for devices without skin artwork.
    static func frameless(display size: CGSize) -> DeviceSkin {
        let short = min(size.width, size.height)
        let bezel = (short * 0.035).rounded(), outer = short * 0.09, inner = outer - bezel
        let width = Int(size.width + 2 * bezel), height = Int(size.height + 2 * bezel)
        var frame = RGBABuffer.rounded(width, height, radius: outer) { depth in depth < 3 ? 82 : 28 }
        let clip = RGBABuffer.rounded(Int(size.width), Int(size.height), radius: inner) { _ in 255 }
        frame.cut(clip, x: Int(bezel), y: Int(bezel))
        return DeviceSkin(frame: frame.texture(), screenClip: clip.texture(), size: CGSize(width: width, height: height),
                          display: CGRect(origin: CGPoint(x: bezel, y: bezel), size: size), sideButtons: [], resolution: size,
                          silhouette: frame.silhouette(display: CGRect(x: bezel, y: bezel, width: size.width, height: size.height)))
    }

    /// The same drawn smaller; its sizes stay.
    func reduced(to side: Double) -> DeviceSkin {
        DeviceSkin(frame: frame.reduced(to: side), screenClip: screenClip.reduced(to: side), size: size, display: display, sideButtons: sideButtons, resolution: resolution,
                   silhouette: silhouette)
    }

    /// The device as it is held, `turns` quarters counterclockwise, with `screen` upright for whoever looks.
    @MainActor
    func paintable(screen: Texture?, turns: Int = 0, within box: CGSize? = nil) -> OpaquePointer {
        func draw(_ within: UnsafePointer<graphene_size_t>?) -> OpaquePointer {
            es_device_paintable(frame.pointer, screenClip.pointer, size.width, size.height, display.minX, display.minY, display.width, display.height,
                                screen?.pointer, Int32(turns), within)
        }
        guard let box else { return draw(nil) }
        var limit = graphene_size_t(width: Float(box.width), height: Float(box.height))
        return draw(&limit)
    }
}

extension [DeviceSkin] {
    /// The one around a display of this shape, whichever way it is held.
    func fitting(_ size: CGSize) -> DeviceSkin? {
        first { $0.resolution.hasShape(of: size) }
    }
}

extension RGBABuffer {
    init(contentsOf url: URL) throws {
        guard let decoded = es_texture_load(url.path) else { throw ShellError("cannot decode \(url.path)") }
        let texture = Texture(taking: decoded)
        self.init(width: texture.width, height: texture.height)
        bytes.withUnsafeMutableBufferPointer { es_texture_pixels(texture.pointer, $0.baseAddress) }
    }

    init(opaque: [Bool], width: Int, height: Int) {
        self.init(width: width, height: height)
        bytes.withUnsafeMutableBufferPointer { bytes in
            for index in opaque.indices where opaque[index] { for part in 0..<4 { bytes[index * 4 + part] = 255 } }
        }
    }

    /// A grey rounded rectangle; `shade` is told how deep inside the edge a pixel is.
    static func rounded(_ width: Int, _ height: Int, radius: Double, shade: (Double) -> UInt8) -> RGBABuffer {
        var result = RGBABuffer(width: width, height: height)
        result.bytes.withUnsafeMutableBufferPointer { bytes in
            for y in 0..<height {
                let down = min(Double(y), Double(height - 1 - y)) + 0.5
                for x in 0..<width {
                    let across = min(Double(x), Double(width - 1 - x)) + 0.5
                    var depth = min(across, down)
                    if across < radius, down < radius {
                        depth = radius - ((radius - across) * (radius - across) + (radius - down) * (radius - down)).squareRoot()
                    }
                    let alpha = min(max(depth + 0.5, 0), 1)
                    guard alpha > 0 else { continue }
                    let grey = UInt8(Double(shade(depth)) * alpha), index = (y * width + x) * 4
                    (bytes[index], bytes[index + 1], bytes[index + 2], bytes[index + 3]) = (grey, grey, grey, UInt8(255 * alpha))
                }
            }
        }
        return result
    }

    mutating func set(_ x: Int, _ y: Int, _ grey: UInt8) {
        let index = (y * width + x) * 4
        (bytes[index], bytes[index + 1], bytes[index + 2], bytes[index + 3]) = (grey, grey, grey, 255)
    }

    func contains(_ x: Double, _ y: Double) -> Bool { x >= 0 && y >= 0 && Int(x) < width && Int(y) < height }

    mutating func clear(_ rect: CGRect) {
        let area = rect.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !area.isEmpty else { return }
        for y in Int(area.minY)..<Int(area.maxY) {
            let start = (y * width + Int(area.minX)) * 4
            bytes.replaceSubrange(start..<(start + Int(area.width) * 4), with: repeatElement(0, count: Int(area.width) * 4))
        }
    }

    /// Runs `body` with the index of each pixel of `other` placed at `x`, `y`, and of the one under it here.
    private mutating func over(_ other: RGBABuffer, _ x: Int, _ y: Int, _ body: (UnsafeMutablePointer<UInt8>, UnsafePointer<UInt8>) -> Void) {
        let columns = max(0, -x)..<max(max(0, -x), min(other.width, width - x)), rows = max(0, -y)..<max(max(0, -y), min(other.height, height - y))
        let width = self.width
        bytes.withUnsafeMutableBufferPointer { to in
            other.bytes.withUnsafeBufferPointer { from in
                for row in rows {
                    for column in columns {
                        body(to.baseAddress! + ((row + y) * width + column + x) * 4, from.baseAddress! + (row * other.width + column) * 4)
                    }
                }
            }
        }
    }

    mutating func draw(_ other: RGBABuffer, x: Int, y: Int) {
        over(other, x, y) { to, from in
            let rest = 255 - Int(from[3])
            for part in 0..<4 { to[part] = UInt8(min(255, Int(from[part]) + (Int(to[part]) * rest + 127) / 255)) }
        }
    }

    /// Makes this transparent where `other` is opaque.
    mutating func cut(_ other: RGBABuffer, x: Int, y: Int) {
        over(other, x, y) { to, from in
            let rest = 255 - Int(from[3])
            for part in 0..<4 { to[part] = UInt8((Int(to[part]) * rest + 127) / 255) }
        }
    }

    func cropped(_ rect: CGRect) -> RGBABuffer {
        var result = RGBABuffer(width: Int(rect.width), height: Int(rect.height))
        result.draw(self, x: -Int(rect.minX), y: -Int(rect.minY))
        return result
    }

    /// Smaller, each pixel being the average of those it stands for.
    func averaged(_ width: Int, _ height: Int) -> RGBABuffer {
        var result = RGBABuffer(width: width, height: height)
        bytes.withUnsafeBufferPointer { from in
            result.bytes.withUnsafeMutableBufferPointer { to in
                for y in 0..<height {
                    let top = y * self.height / height, bottom = max(top + 1, (y + 1) * self.height / height)
                    for x in 0..<width {
                        let left = x * self.width / width, right = max(left + 1, (x + 1) * self.width / width)
                        var sums = (0, 0, 0, 0)
                        for row in top..<bottom {
                            for index in stride(from: (row * self.width + left) * 4, to: (row * self.width + right) * 4, by: 4) {
                                sums = (sums.0 + Int(from[index]), sums.1 + Int(from[index + 1]), sums.2 + Int(from[index + 2]), sums.3 + Int(from[index + 3]))
                            }
                        }
                        let count = (bottom - top) * (right - left), index = (y * width + x) * 4
                        (to[index], to[index + 1], to[index + 2], to[index + 3]) =
                            (UInt8(sums.0 / count), UInt8(sums.1 / count), UInt8(sums.2 / count), UInt8(sums.3 / count))
                    }
                }
            }
        }
        return result
    }

    /// What of this is the device; the frame is transparent where the screen is.
    func silhouette(display: CGRect) -> Silhouette {
        let scale = 200 / Double(max(width, height)), hole = display.insetBy(dx: display.width * 0.05, dy: display.height * 0.05)
        let across = max(1, Int(Double(width) * scale)), down = max(1, Int(Double(height) * scale))
        return Silhouette(width: across, height: down) { x, y in
            let place = CGPoint(x: (Double(x) + 0.5) * Double(width) / Double(across), y: (Double(y) + 0.5) * Double(height) / Double(down))
            // The bezel reaches past the display's rounded corners, but not all artwork is opaque everywhere along its edge.
            return hole.contains(place) || alpha(x: Int(place.x), y: Int(place.y)) > 128
                || display.contains(place) && !Silhouette.nearCorner(place, of: display)
        }
    }

    func resized(_ width: Int, _ height: Int) -> RGBABuffer {
        var result = RGBABuffer(width: width, height: height)
        for y in 0..<height {
            for x in 0..<width {
                let from = (y * self.height / height * self.width + x * self.width / width) * 4, to = (y * width + x) * 4
                for part in 0..<4 { result.bytes[to + part] = bytes[from + part] }
            }
        }
        return result
    }

    func texture() -> Texture {
        Texture(taking: bytes.withUnsafeBufferPointer { es_texture_new($0.baseAddress, Int32(width), Int32(height)) })
    }
}

/// Skins being shown, read once each and off the main thread: it takes a moment.
@MainActor
final class SkinStore {
    static let shared = SkinStore()
    private var loaded: [String: DeviceSkin] = [:]
    private var waiting: [String: [@MainActor (DeviceSkin) -> Void]] = [:]

    /// Calls back at once if it is there.
    func load(_ avd: Avd, then done: @escaping @MainActor (DeviceSkin) -> Void) {
        load(avd.skinFolder?.path ?? "\(avd.config["hw.lcd.width"] ?? "")x\(avd.config["hw.lcd.height"] ?? "")", done) { try DeviceSkin.load(avd: avd) }
    }

    /// An emulator's frames: a foldable has another for when it is closed.
    func loadAll(_ avd: Avd, then done: @escaping @MainActor ([DeviceSkin]) -> Void) {
        load(avd) { [self] open in
            guard let closed = avd.closedSkinFolder else { return done([open]) }
            done([open])
            load(closed.path, { done([open, $0]) }) { try DeviceSkin.load(folder: closed) }
        }
    }

    /// A plain frame around a display of this size.
    func load(_ size: CGSize, then done: @escaping @MainActor (DeviceSkin) -> Void) {
        load("\(Int(size.width))x\(Int(size.height))", done) { DeviceSkin.frameless(display: size) }
    }

    /// A skin for a small picture, `side` pixels long at most.
    func reduce(_ skin: DeviceSkin, to side: Double, then done: @escaping @MainActor (DeviceSkin) -> Void) {
        // The full one is kept as long as the app runs, so its address stands for it.
        load("\(skin.frame.pointer) \(side)", done) { skin.reduced(to: side) }
    }

    /// For a device definition; without artwork only its shape is roughly known.
    func load(_ type: DeviceType?, landscape: Bool, then done: @escaping @MainActor (DeviceSkin) -> Void) {
        let folder = type?.skinFolder
        load(folder?.path ?? (landscape ? "landscape" : "portrait"), done) {
            if let folder, let skin = try? DeviceSkin.load(folder: folder) { return skin }
            return DeviceSkin.frameless(display: landscape ? CGSize(width: 960, height: 600) : CGSize(width: 540, height: 1170))
        }
    }

    private func load(_ key: String, _ done: @escaping @MainActor (DeviceSkin) -> Void, _ read: @escaping @Sendable () throws -> DeviceSkin) {
        if let skin = loaded[key] { return done(skin) }
        waiting[key, default: []].append(done)
        guard waiting[key]!.count == 1 else { return }
        Task {
            do {
                let skin = try await Task.detached { try read() }.value
                loaded[key] = skin
                for done in waiting[key] ?? [] { done(skin) }
            } catch { Log.error("no picture of the device: \(error)") }
            waiting[key] = nil
        }
    }
}
