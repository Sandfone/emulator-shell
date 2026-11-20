import AppKit

/// How TV device windows show their remote, one setting for every TV: whether it shows (on until the user turns
/// it off) and whether it is docked to the TV (until the user frees it).
@MainActor
enum TvRemote {
    private static let shownKey = "showsTvRemote"
    private static let dockedKey = "docksTvRemote"
    /// Posted when either setting changes, so every open TV window follows it.
    static let changed = Notification.Name("EmulatorShell.TvRemoteVisibilityChanged")

    static var isShown: Bool {
        get { UserDefaults.standard.object(forKey: shownKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: shownKey)
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    /// Docked, the remote sits beside the TV, on its right unless the screen has no room there, and goes where
    /// the TV goes; free, it stays wherever it is dragged.
    static var isDocked: Bool {
        get { UserDefaults.standard.object(forKey: dockedKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: dockedKey)
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }
}

/// A TV remote beside a TV's device window: a window of its own, so that, freed, it can be dragged anywhere. It
/// never becomes key: the keyboard stays with the device.
@MainActor
final class TvRemotePanel: NSPanel {
    /// A device key went down (`true`) or up; the key is a W3C key name, or an `adbKey`.
    var onKey: ((_ key: String, _ pressed: Bool) -> Void)?

    /// A key the emulator's `sendKey` cannot send, named by its Android key code for `input keyevent`. OK is
    /// DPAD_CENTER, which has no W3C name ("Enter" sends ENTER, which on a TV's on-screen keyboard submits the
    /// form rather than typing the focused key); the emulator knows "Settings", "AudioVolumeMute" and the media
    /// keys' names but sends nothing for them.
    static func adbKey(_ code: String) -> String { adbPrefix + code }
    /// The Android key code of an `adbKey`, nil for a W3C name.
    static func adbCode(_ key: String) -> String? { key.hasPrefix(adbPrefix) ? String(key.dropFirst(adbPrefix.count)) : nil }
    private static let adbPrefix = "adb:"
    /// The dock button was clicked.
    var onToggleDock: (() -> Void)?
    /// Docked, dragging the remote drags the TV it belongs to.
    var onDockedDrag: ((NSEvent) -> Void)?

    private static let padding: CGFloat = 14
    /// The strip above the keys holding the dock button and the grip, set apart from the keys.
    private static let header: CGFloat = 26
    private static let button: CGFloat = 36
    private static let spacing: CGFloat = 10
    private static let padDiameter: CGFloat = 128
    static let size = CGSize(width: padding * 2 + button * 3 + spacing * 2 + 8,
                             height: header + padding * 2 + button + 16 + padDiameter + 16 + button * 3 + spacing * 2)

    private var buttons: [ToolbarButton] = []
    private let dockButton = ToolbarButton(symbol: "pin.fill", label: "吸附在电视旁", shortcut: nil, size: 22)
    private(set) var isDocked = true

    init() {
        super.init(contentRect: CGRect(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        title = "遥控器"
        let glass = GlassView(cornerRadius: 30)
        glass.frame = CGRect(origin: .zero, size: Self.size)
        contentView = glass
        build(in: glass.content)
    }

    override func performDrag(with event: NSEvent) {
        if isDocked, let onDockedDrag { onDockedDrag(event) } else { super.performDrag(with: event) }
    }

    /// Shows the dock button's state: a filled pin while docked, an open one while free.
    func setDocked(_ docked: Bool) {
        isDocked = docked
        dockButton.update(symbol: docked ? "pin.fill" : "pin.slash",
                          label: docked ? "已吸附在电视旁：点按改为独立放置" : "独立放置：点按吸附到电视旁", shortcut: nil)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Until the guest has booted the buttons are disabled, like the title bar's.
    func setReady(_ ready: Bool) {
        buttons.forEach { $0.isEnabled = ready }
    }

    /// Puts the remote beside `box` (a device window's box, in screen coordinates): to its right, or to its
    /// left when the screen has no room on the right, centred on it vertically.
    func place(beside box: CGRect, on screen: NSScreen?) {
        let visible = screen?.visibleFrame ?? box
        let gap: CGFloat = 16
        var x = box.maxX + gap
        if x + Self.size.width > visible.maxX, box.minX - gap - Self.size.width >= visible.minX {
            x = box.minX - gap - Self.size.width
        }
        x = min(x, visible.maxX - Self.size.width)
        let y = min(max(box.midY - Self.size.height / 2, visible.minY), visible.maxY - Self.size.height)
        setFrameOrigin(CGPoint(x: x.rounded(), y: y.rounded()))
    }

    // MARK: - Building

    /// From the top: power; the directional pad with OK in its middle; back, home and settings; the media
    /// keys; volume.
    private func build(in content: NSView) {
        let width = Self.size.width
        var top = Self.size.height - Self.padding

        // Above the keys and unlike them: a grip that says the remote can be dragged, and the dock button, small,
        // grey and without a round key's backing, in the corner.
        let grip = NSView(frame: CGRect(x: (width - 28) / 2, y: Self.size.height - 12, width: 28, height: 4))
        grip.wantsLayer = true
        grip.layer?.cornerRadius = 2
        grip.layer?.backgroundColor = NSColor.secondaryLabelColor.withAlphaComponent(0.5).cgColor
        content.addSubview(grip)
        dockButton.translatesAutoresizingMaskIntoConstraints = true
        dockButton.frame = CGRect(x: width - 18 - 22, y: Self.size.height - 10 - 22, width: 22, height: 22)
        dockButton.layer?.cornerRadius = 6
        dockButton.tint = .secondaryLabelColor
        dockButton.onPress = { [weak self] pressed in if !pressed { self?.onToggleDock?() } }
        content.addSubview(dockButton)
        setDocked(true)
        top -= Self.header

        let power = key("power", "电源", "Power")
        power.tint = .systemRed
        place(power, centreX: width / 2, top: top)
        top -= Self.button + 16

        let pad = NSView(frame: CGRect(x: (width - Self.padDiameter) / 2, y: top - Self.padDiameter,
                                       width: Self.padDiameter, height: Self.padDiameter))
        pad.wantsLayer = true
        pad.layer?.cornerRadius = Self.padDiameter / 2
        pad.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
        content.addSubview(pad)
        let reach = Self.padDiameter / 2 - Self.button / 2 - 4
        let centre = CGPoint(x: pad.frame.midX, y: pad.frame.midY)
        for (symbol, label, name, dx, dy) in [
            ("chevron.up", "上", "ArrowUp", 0.0, 1.0), ("chevron.down", "下", "ArrowDown", 0, -1),
            ("chevron.left", "左", "ArrowLeft", -1, 0), ("chevron.right", "右", "ArrowRight", 1, 0),
        ] {
            let arrow = key(symbol, label, name)
            arrow.layer?.cornerRadius = Self.button / 2
            arrow.frame.origin = CGPoint(x: centre.x + dx * reach - Self.button / 2, y: centre.y + dy * reach - Self.button / 2)
            content.addSubview(arrow)
        }
        let ok = key("circle.fill", "确定", Self.adbKey("DPAD_CENTER"), size: 44)
        ok.layer?.cornerRadius = 22
        ok.layer?.borderWidth = 1
        ok.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.25).cgColor
        ok.frame.origin = CGPoint(x: centre.x - 22, y: centre.y - 22)
        content.addSubview(ok)
        top -= Self.padDiameter + 16

        for row in [
            [("arrow.uturn.backward", "返回", "GoBack"), ("house", "主屏幕", "GoHome"), ("gearshape", "设置", Self.adbKey("SETTINGS"))],
            [("backward.fill", "快退", Self.adbKey("MEDIA_REWIND")), ("playpause.fill", "播放 / 暂停", Self.adbKey("MEDIA_PLAY_PAUSE")),
             ("forward.fill", "快进", Self.adbKey("MEDIA_FAST_FORWARD"))],
            [("speaker.wave.1", "音量 −", "AudioVolumeDown"), ("speaker.slash", "静音", Self.adbKey("VOLUME_MUTE")),
             ("speaker.wave.3", "音量 +", "AudioVolumeUp")],
        ] {
            let rowWidth = Self.button * 3 + Self.spacing * 2
            for (index, (symbol, label, name)) in row.enumerated() {
                let button = key(symbol, label, name)
                button.layer?.cornerRadius = Self.button / 2
                button.frame.origin = CGPoint(x: (width - rowWidth) / 2 + CGFloat(index) * (Self.button + Self.spacing),
                                              y: top - Self.button)
                content.addSubview(button)
            }
            top -= Self.button + Self.spacing
        }
    }

    private func key(_ symbol: String, _ label: String, _ name: String, size: CGFloat? = nil) -> ToolbarButton {
        let size = size ?? Self.button
        let button = ToolbarButton(symbol: symbol, label: label, shortcut: nil, size: size)
        // Placed by frame, not by the constraints it sets on its own size.
        button.translatesAutoresizingMaskIntoConstraints = true
        button.frame.size = CGSize(width: size, height: size)
        button.onPress = { [weak self] pressed in self?.onKey?(name, pressed) }
        buttons.append(button)
        return button
    }

    private func place(_ button: ToolbarButton, centreX: CGFloat, top: CGFloat) {
        button.layer?.cornerRadius = button.frame.width / 2
        button.frame.origin = CGPoint(x: (centreX - button.frame.width / 2).rounded(), y: top - button.frame.height)
        contentView.map { ($0 as? GlassView)?.content ?? $0 }?.addSubview(button)
    }
}
