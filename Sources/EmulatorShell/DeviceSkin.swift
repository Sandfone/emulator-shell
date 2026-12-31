import Accelerate
import CoreGraphics
import Foundation
import ImageIO

/// An emulator skin folder (`layout` + frame image + screen mask), read in the device's natural orientation.
struct DeviceSkin {
    /// Frame artwork with the mask's bezel corners and camera cutout drawn in, at the skin's full size;
    /// transparent over the visible screen.
    let frame: CGImage
    /// Alpha mask for the display layer that hides its square corners where they poke out of the frame.
    let screenClip: CGImage
    /// Size of the whole skin in skin pixels.
    let size: CGSize
    /// Display rectangle in skin pixels, top-left origin. Its size equals the device resolution, unless the
    /// skin has been `scaled(by:)`.
    let display: CGRect
    /// Hardware buttons drawn on the frame's edge, clickable like the real ones.
    let sideButtons: [SideButton]
    /// The device's outline in skin pixels, top-left origin: where the frame artwork is drawn.
    let body: CGRect
    /// The display's size in device pixels.
    let resolution: CGSize

    /// The skin cut down to the device's outline, keeping two pixels around it for its anti-aliased edge. Many
    /// layouts leave empty room around the device (a TV's 86 pixels above it, a Pixel Fold's closed one 59
    /// below), which would count when fitting the device on the screen and push the bars around it away by
    /// an amount that grows with the window.
    func croppedToBody() -> DeviceSkin {
        let whole = CGRect(origin: .zero, size: size)
        let area = body.insetBy(dx: -2, dy: -2).intersection(whole).integral
        guard area != whole, let cropped = frame.cropping(to: area) else { return self }
        let shift = { (rect: CGRect) in rect.offsetBy(dx: -area.minX, dy: -area.minY) }
        return DeviceSkin(frame: cropped, screenClip: screenClip, size: area.size, display: shift(display),
                          sideButtons: sideButtons.map { SideButton(key: $0.key, label: $0.label, rect: shift($0.rect)) },
                          body: shift(body), resolution: resolution)
    }

    /// The skin drawn `factor` times as large in skin pixels; the artwork is resampled when drawn. A foldable's
    /// closed skin has denser pixels than its open one, and is scaled to match it so that the device is as
    /// tall either way.
    func scaled(by factor: CGFloat) -> DeviceSkin {
        let scale = { (rect: CGRect) in
            CGRect(x: rect.minX * factor, y: rect.minY * factor, width: rect.width * factor, height: rect.height * factor)
        }
        return DeviceSkin(frame: frame, screenClip: screenClip,
                          size: CGSize(width: size.width * factor, height: size.height * factor),
                          display: scale(display),
                          sideButtons: sideButtons.map { SideButton(key: $0.key, label: $0.label, rect: scale($0.rect)) },
                          body: scale(body), resolution: resolution)
    }

    /// The AVD's skin, or a plain rounded bezel when it has none: many device definitions ship no artwork.
    static func load(avd: Avd) throws -> DeviceSkin {
        if let folder = avd.skinFolder { return try load(folder: folder) }
        guard let width = avd.config["hw.lcd.width"].flatMap(Double.init),
              let height = avd.config["hw.lcd.height"].flatMap(Double.init)
        else {
            throw ShellError("\(avd.id) has neither a skin nor hw.lcd.width/height")
        }
        return frameless(display: CGSize(width: width, height: height))
    }

    static func load(folder: URL) throws -> DeviceSkin {
        let layout = try LayoutNode.parse(String(contentsOf: folder.appendingPathComponent("layout"), encoding: .utf8))

        // Tablets and other landscape-first devices only define a landscape layout, which is then their
        // natural orientation: the one the emulator calls unrotated.
        guard let displayNode = layout["parts"]?["device"]?["display"],
              let displayWidth = displayNode.number("width"),
              let displayHeight = displayNode.number("height"),
              let mainLayout = layout["layouts"]?["portrait"] ?? layout["layouts"]?["landscape"],
              let skinWidth = mainLayout.number("width"),
              let skinHeight = mainLayout.number("height"),
              let devicePart = mainLayout.children.first(where: { $0.value["name"]?.text == "device" })?.value,
              let displayX = devicePart.number("x"),
              let displayY = devicePart.number("y"),
              let (_, framePart) = Self.framePart(layout: layout, main: mainLayout),
              let frameName = framePart["background"]?["image"]?.text
        else {
            throw ShellError("unsupported layout in \(folder.path)")
        }

        let display = CGRect(x: displayX, y: displayY, width: displayWidth, height: displayHeight)
        let skinSize = CGSize(width: skinWidth, height: skinHeight)
        let artwork = try loadImage(folder.appendingPathComponent(frameName))
        // Like the emulator, the image keeps its own pixel size; stretching it to the layout size shifts the
        // frame's edge away from the mask's near the far corners.
        let frameRect = Self.frameRect(layout: layout, main: mainLayout, image: CGSize(width: artwork.width, height: artwork.height))
        let background = Self.openingScreen(in: artwork, display: display.offsetBy(dx: -frameRect.minX, dy: -frameRect.minY))
        let mask = try framePart["foreground"]?["mask"]?.text.map { try loadImage(folder.appendingPathComponent($0)) }

        // The mask draws the bezel's corners and the camera cutout over the display, partly repeating the
        // frame's edge. Drawn into the frame here, both are resampled together; as separate layers each is
        // scaled to a slightly different rectangle and the edge they share no longer lines up.
        let flipped = { (rect: CGRect) in CGRect(x: rect.minX, y: skinHeight - rect.maxY, width: rect.width, height: rect.height) }
        let frameOnly = render(skinSize) { context in context.draw(background, in: flipped(frameRect)) }
        let frame = mask.map { mask in
            render(skinSize) { context in
                context.draw(mask, in: flipped(display))
                context.draw(frameOnly, in: CGRect(origin: .zero, size: skinSize))
            }
        } ?? frameOnly

        let screenClip: CGImage
        if let mask {
            screenClip = try makeScreenClip(mask: mask, displaySize: display.size)
        } else {
            let radius = displayNode.number("corner_radius") ?? 0
            screenClip = render(display.size) { context in
                context.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: display.size),
                                       cornerWidth: radius, cornerHeight: radius, transform: nil))
                context.setFillColor(.white)
                context.fillPath()
            }
        }

        let pixels = try RGBABuffer(image: frameOnly, width: frameOnly.width, height: frameOnly.height)
        return DeviceSkin(
            frame: frame,
            screenClip: screenClip,
            size: skinSize,
            display: display,
            sideButtons: findSideButtons(frame: pixels, display: display),
            body: opaqueBounds(of: pixels),
            resolution: display.size
        )
    }

    /// `image` with `display` (in the image's pixels, top-left origin) made transparent if the image is solid
    /// there. Phone frames leave the screen open, but TV skins paint a whole television: the emulator draws the
    /// screen over that, while here the frame is drawn over the screen and would hide it.
    static func openingScreen(in image: CGImage, display: CGRect) -> CGImage {
        let probe = render(CGSize(width: 1, height: 1)) { context in
            context.draw(image, in: CGRect(x: -display.midX, y: -(CGFloat(image.height) - display.midY),
                                           width: CGFloat(image.width), height: CGFloat(image.height)))
        }
        guard let pixel = try? RGBABuffer(image: probe, width: 1, height: 1), pixel.alpha(x: 0, y: 0) > 128 else { return image }
        let size = CGSize(width: image.width, height: image.height)
        return render(size) { context in
            context.draw(image, in: CGRect(origin: .zero, size: size))
            context.clear(CGRect(x: display.minX, y: size.height - display.maxY, width: display.width, height: display.height))
        }
    }

    /// A dark rounded bezel around a display of the given pixel size, for devices without skin artwork.
    static func frameless(display size: CGSize) -> DeviceSkin {
        let short = min(size.width, size.height)
        let bezel = (short * 0.035).rounded()
        let outerRadius = short * 0.09
        let innerRadius = outerRadius - bezel
        let skinSize = CGSize(width: size.width + 2 * bezel, height: size.height + 2 * bezel)
        let display = CGRect(origin: CGPoint(x: bezel, y: bezel), size: size)

        let frame = render(skinSize) { context in
            let bounds = CGRect(origin: .zero, size: skinSize)
            context.addPath(CGPath(roundedRect: bounds, cornerWidth: outerRadius, cornerHeight: outerRadius, transform: nil))
            context.addPath(CGPath(roundedRect: display, cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil))
            context.setFillColor(CGColor(gray: 0.11, alpha: 1))
            context.fillPath(using: .evenOdd)
            context.addPath(CGPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5),
                                   cornerWidth: outerRadius - 1.5, cornerHeight: outerRadius - 1.5, transform: nil))
            context.setStrokeColor(CGColor(gray: 0.32, alpha: 1))
            context.setLineWidth(3)
            context.strokePath()
        }
        let screenClip = render(size) { context in
            context.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: size),
                                   cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil))
            context.setFillColor(.white)
            context.fillPath()
        }
        return DeviceSkin(frame: frame, screenClip: screenClip,
                          size: skinSize, display: display, sideButtons: [],
                          body: CGRect(origin: .zero, size: skinSize), resolution: size)
    }

    private static func render(_ size: CGSize, _ draw: (CGContext) -> Void) -> CGImage {
        let context = CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        draw(context)
        return context.makeImage()!
    }

    private static func loadImage(_ url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            throw ShellError("cannot decode \(url.path)")
        }
        return image
    }

    private static func makeScreenClip(mask: CGImage, displaySize: CGSize) throws -> CGImage {
        let width = Int(displaySize.width), height = Int(displaySize.height)
        let opening = screenOpening(mask: try RGBABuffer(image: mask, width: width, height: height))
        var clip = RGBABuffer(width: width, height: height)
        for index in 0..<(width * height) where opening[index] {
            clip.bytes.replaceSubrange(index * 4..<(index * 4 + 4), with: [255, 255, 255, 255])
        }
        return try clip.makeImage()
    }
}

extension RGBABuffer {
    init(image: CGImage, width: Int, height: Int) throws {
        self.init(width: width, height: height)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = Self.context(buffer.baseAddress, width: width, height: height) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        if !drawn { throw ShellError("cannot create bitmap context") }
    }

    func makeImage() throws -> CGImage {
        var copy = bytes
        let image = copy.withUnsafeMutableBytes { buffer -> CGImage? in
            Self.context(buffer.baseAddress, width: width, height: height)?.makeImage()
        }
        guard let image else { throw ShellError("cannot create image") }
        return image
    }

    private static func context(_ data: UnsafeMutableRawPointer?, width: Int, height: Int) -> CGContext? {
        CGContext(
            data: data,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }
}

/// Where a skin's frame image and display are, read from its `layout` alone: enough for small previews.
struct SkinGeometry {
    let frameURL: URL
    /// Where the frame image goes, in skin pixels.
    let frameRect: CGRect
    /// Size of the whole skin in skin pixels, in the device's natural orientation.
    let size: CGSize
    /// Display rectangle in skin pixels, top-left origin.
    let display: CGRect
    let cornerRadius: CGFloat

    static func read(_ folder: URL) -> SkinGeometry? {
        guard let text = try? String(contentsOf: folder.appendingPathComponent("layout"), encoding: .utf8),
              let layout = try? LayoutNode.parse(text),
              let displayNode = layout["parts"]?["device"]?["display"],
              let main = layout["layouts"]?["portrait"] ?? layout["layouts"]?["landscape"],
              let device = main.children.first(where: { $0.value["name"]?.text == "device" })?.value,
              let frameName = DeviceSkin.framePart(layout: layout, main: main)?.part["background"]?["image"]?.text,
              let width = main.number("width"), let height = main.number("height"),
              let source = CGImageSourceCreateWithURL(folder.appendingPathComponent(frameName) as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let imageWidth = properties[kCGImagePropertyPixelWidth] as? Double,
              let imageHeight = properties[kCGImagePropertyPixelHeight] as? Double
        else { return nil }
        return SkinGeometry(
            frameURL: folder.appendingPathComponent(frameName),
            frameRect: DeviceSkin.frameRect(layout: layout, main: main, image: CGSize(width: imageWidth, height: imageHeight)),
            size: CGSize(width: width, height: height),
            display: CGRect(x: device.number("x") ?? 0, y: device.number("y") ?? 0,
                            width: displayNode.number("width") ?? 0, height: displayNode.number("height") ?? 0),
            cornerRadius: displayNode.number("corner_radius") ?? 0
        )
    }
}

extension DeviceSkin {
    /// How far in from each corner of the skin the device's body starts, measured along the diagonal (in skin
    /// pixels per axis): where a rounded phone's visible corner is. Clockwise from the top left.
    func cornerInsets() -> [CGFloat] {
        guard let buffer = try? RGBABuffer(image: frame, width: frame.width, height: frame.height) else { return [0, 0, 0, 0] }
        let right = buffer.width - 1, bottom = buffer.height - 1
        let corners = [(0, 0, 1, 1), (right, 0, -1, 1), (right, bottom, -1, -1), (0, bottom, 1, -1)]
        let limit = min(buffer.width, buffer.height) / 2
        return corners.map { x, y, dx, dy in
            let steps = (0..<limit).first { buffer.alpha(x: x + $0 * dx, y: y + $0 * dy) > 128 } ?? 0
            return CGFloat(steps) * size.width / CGFloat(buffer.width)
        }
    }
}
