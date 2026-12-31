import CGtk
import Foundation

/// The device a window mirrors: an emulator here or on another computer, or a phone. What it reads may change at any time.
@MainActor
struct MirrorTarget {
    enum Phase: Equatable { case stopped, starting, running, stopping, unreachable }

    let id: String
    let name: String
    let phase: () -> Phase
    /// The serial adb has it under, once it has it.
    let serial: () -> String?
    /// What keeps it from being used, for the user.
    let problem: () -> String?
    /// The frames it may be shown in; a foldable has one for each of its screens.
    let frames: (@escaping @MainActor ([DeviceSkin]) -> Void) -> Void
    var category = DeviceCategory.phone
    /// Whether it is a phone rather than an emulator: its own screen can be turned off.
    var physical = false
    /// For an emulator on this computer: what else its own interface offers.
    var emulator: LocalEmulator?
}

/// An emulator of this computer. A class, as Swift 6.1 crashes over a tuple with an `Avd` and closures.
@MainActor
final class LocalEmulator {
    let avd: Avd
    let running: () -> RunningEmulator?, restart: () -> Void
    /// Whether the command that started it decided about its sound.
    let ownSound: () -> Bool
    init(_ avd: Avd, running: @escaping () -> RunningEmulator?, restart: @escaping () -> Void, ownSound: @escaping () -> Bool) {
        (self.avd, self.running, self.restart, self.ownSound) = (avd, running, restart, ownSound)
    }
}

/// A device's screen in a window of its own, with the mouse as its finger and the keyboard as its keyboard. The picture
/// and the input go through scrcpy's server on the device. Closing the window leaves the device running.
@MainActor
final class DeviceWindow {
    private let target: MirrorTarget
    private let phones: PhysicalDeviceStore
    private let onClose: () -> Void
    private let window: Widget
    /// Everything in the window, placed by `layout`; `base` is under it all and holds the least size.
    private let root = gtk_overlay_new()!
    private let base = Gtk.vertical(0)
    private let shadow = es_picture_new()!
    private let nameLabel = Gtk.label("", "heading")
    private let bar = Gtk.horizontal(2), pill = Gtk.horizontal(2), rail = Gtk.vertical(2)
    /// While recording and the title bar is hidden: for how long; it stops the recording.
    private let badge = gtk_button_new_with_label("")!
    /// The device's size while the window is being resized.
    private let readout = Gtk.label("", "es-bar", "es-note", centered: true)
    private var corners: [Widget] = []
    private var layout = DeviceLayout(), places = DeviceLayout.Places(), pin: DeviceLayout.Pin?
    private var silhouette: Silhouette?
    /// Whether the title bar shows, and what is about to change that.
    private var barShown = false, barChange: Bool?, barTurn = 0, barPointer: Double?
    /// Being resized by a corner, which the desktop does; the pointer is away meanwhile.
    private var resizing = false, pointerAway = false, readoutTurn = 0
    /// Since when the frame is held, to move the window with it.
    private var grabbed: CGPoint?
    var panelOpen = false { didSet { if !panelOpen { pointer(nil) } } }
    private let picture = es_picture_new()!
    /// The device: its picture, and what is said over it.
    private let device = gtk_overlay_new()!
    /// Messages, over the device's bottom; there only while there is one, as it would keep clicks from the device.
    private let toasts = adw_toast_overlay_new()!
    private var toastCount = 0
    private let status = Gtk.label("", "title-4", wraps: true, centered: true)
    private let spinner = adw_spinner_new()!
    private let cover = Gtk.vertical(12)
    private let latest = LatestFrame()
    private var stream: ScrcpyStream?
    private var closed = false
    private var wantsShown = false, waited = false
    private var following: Task<Void, Never>?
    private let opened = Date()
    private var wasRunning = false
    private var failures = 0
    private var retryAt = Date.distantPast
    /// Why there is no picture, from the stream's last end.
    private var failure: String?
    private var video = CGSize.zero
    private var frames: [DeviceSkin] = []
    /// The frame that fits the picture, and by how many quarters the device is turned counterclockwise.
    private var skin: DeviceSkin?, turns = 0, choice = 0
    /// The button on the frame that is held down.
    private var held: Int32?
    /// What is on the device's screen.
    private(set) var screen: Texture?
    private var touching = false, pinching = false
    private var clipboard: String?
    private var pendingText: String?
    let panel = PanelState()
    /// The emulator's own interface, once it runs.
    private var client: EmulatorClient?
    private var connections: [Task<Void, Never>] = []
    private let sound = SoundPlayer()
    private var recorder: ScreenRecorder?, recordingSince: Date?, wantsRecording = false
    private let recordButton = gtk_button_new_from_icon_name("media-record-symbolic")!
    /// For the log: how fast pictures come, and how soon after a touch.
    private var shown = 0, countedSince = Date(), touchedAt: Date?

    /// Between the decoder and the main thread: only the newest picture is shown, however late that gets to it.
    private final class LatestFrame: @unchecked Sendable {
        private let lock = NSLock()
        private var frame: VideoFrame?
        /// Whether the main thread has to be told, having taken the one before.
        func put(_ new: VideoFrame) -> Bool {
            lock.withLock {
                defer { frame = new }
                return frame == nil
            }
        }
        func take() -> VideoFrame? {
            lock.withLock {
                defer { frame = nil }
                return frame
            }
        }
    }

    init(application: UnsafeMutablePointer<AdwApplication>, target: MirrorTarget, phones: PhysicalDeviceStore, onClose: @escaping () -> Void) {
        self.target = target
        self.phones = phones
        self.onClose = onClose
        window = gtk_application_window_new(es_gtk_application(application))!
        gtk_window_set_title(es_window(window), target.name)
        gtk_window_set_decorated(es_window(window), 0)
        gtk_widget_add_css_class(window, "es-device")
        gtk_window_set_default_size(es_window(window), 380, 860)
        build()
        target.frames { [weak self] frames in
            guard let self, !self.closed else { return }
            self.frames = frames
            if self.video != .zero { return self.chooseFrame() }
            if let first = frames.first { return self.use(first, first: true) }
            // Until there is a picture that tells.
            SkinStore.shared.load(target.category == .tv ? CGSize(width: 1920, height: 1080) : CGSize(width: 1080, height: 2400)) { [weak self] plain in
                if let self, !self.closed, self.video == .zero { self.use(plain, first: true) }
            }
        }
        // Holds this object for as long as the window is there.
        Gtk.on(window, "destroy") { [self] in close() }
        following = Task { [weak self] in
            while let self, !self.closed {
                await self.step()
                self.tick()
                try? await Task.pause(for: .milliseconds(400))
            }
        }
    }

    /// The window comes once the device's frame is read, so that it has its size from the start: GTK may ignore another
    /// one while the desktop is still giving the window its first. Without a frame it comes too.
    func present() {
        guard skin == nil, !waited else { return gtk_window_present(es_window(window)) }
        wantsShown = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                self.waited = true
                if self.wantsShown { self.showNow() }
            }
        }
    }
    private func showNow() {
        wantsShown = false
        gtk_window_present(es_window(window))
    }
    /// Keys go to the device again.
    func focusScreen() { if !closed { gtk_widget_grab_focus(picture) } }
    func dismiss() { if !closed { gtk_window_destroy(es_window(window)) } }
    /// Before the app quits, which ends windows without telling them.
    func finishRecording() { stopRecording(waiting: true) }

    func confirm(_ heading: String, _ body: String, _ action: String, then run: @escaping @MainActor () -> Void) {
        MainWindow.alert(over: window, heading, body, [("close", "取消", ADW_RESPONSE_DEFAULT), ("yes", action, ADW_RESPONSE_DESTRUCTIVE)]) { if $0 == "yes" { run() } }
    }

    private func close() {
        guard !closed else { return }
        closed = true
        following?.cancel()
        // The app may be about to quit.
        if recorder != nil { stopRecording(waiting: true) }
        endStream()
        disconnect()
        sound.stop()
        onClose()
    }

    private func build() {
        buildBars()
        gtk_box_append(es_box(cover), spinner)
        gtk_box_append(es_box(cover), status)
        gtk_widget_set_size_request(spinner, 32, 32)
        gtk_widget_set_valign(cover, GTK_ALIGN_CENTER)
        gtk_widget_set_halign(cover, GTK_ALIGN_CENTER)
        gtk_widget_add_css_class(cover, "es-cover")
        gtk_widget_set_can_target(cover, 0)
        Gtk.margins(cover, 24)
        es_overlay_set(device, picture, cover)
        es_toast_set_child(toasts, Gtk.vertical(0))
        gtk_widget_set_visible(toasts, 0)

        gtk_widget_set_can_target(shadow, 0)
        gtk_widget_set_focusable(shadow, 0)
        gtk_overlay_set_child(OpaquePointer(root), base)
        for (edge, cursor) in [(GDK_SURFACE_EDGE_NORTH_WEST, "nw-resize"), (GDK_SURFACE_EDGE_NORTH_EAST, "ne-resize"),
                               (GDK_SURFACE_EDGE_SOUTH_WEST, "sw-resize"), (GDK_SURFACE_EDGE_SOUTH_EAST, "se-resize")] {
            corners.append(es_corner_new(edge, cursor, { edge, data in
                nonisolated(unsafe) let data = data
                MainActor.assumeIsolated { Unmanaged<DeviceWindow>.fromOpaque(data!).takeUnretainedValue().beginResizing(GdkSurfaceEdge(UInt32(edge))) }
            }, Unmanaged.passUnretained(self).toOpaque()))
        }
        for child in [shadow, device, pill, rail, badge, bar, readout] + corners + [es_widget(toasts)!] { es_overlay_add(root, child) }
        es_overlay_place(root, { child, width, height, place, data in
            nonisolated(unsafe) let (child, place, data) = (child!, place!, data)
            MainActor.assumeIsolated {
                let this = Unmanaged<DeviceWindow>.fromOpaque(data!).takeUnretainedValue()
                this.arrange(CGSize(width: Double(width), height: Double(height)))
                place.pointee = GdkRectangle(this.frame(of: child))
            }
        }, Unmanaged.passUnretained(self).toOpaque())
        es_on_pointer(root, { x, y, inside, data in
            nonisolated(unsafe) let data = data
            MainActor.assumeIsolated { Unmanaged<DeviceWindow>.fromOpaque(data!).takeUnretainedValue().pointer(inside != 0 ? CGPoint(x: x, y: y) : nil) }
        }, Unmanaged.passUnretained(self).toOpaque())
        gtk_window_set_child(es_window(window), root)

        es_watch_input(picture, EsInput(
            touch: { phase, x, y, control, data in
                nonisolated(unsafe) let data = data
                MainActor.assumeIsolated {
                    Unmanaged<DeviceWindow>.fromOpaque(data!).takeUnretainedValue()
                        .touch(ScrcpyStream.TouchAction(rawValue: UInt8(phase))!, CGPoint(x: x, y: y), control: control != 0)
                }
            },
            button: { button, data in
                nonisolated(unsafe) let data = data
                MainActor.assumeIsolated { Unmanaged<DeviceWindow>.fromOpaque(data!).takeUnretainedValue().pressed(button: button) }
            },
            scroll: { x, y, dx, dy, wheel, data in
                nonisolated(unsafe) let data = data
                MainActor.assumeIsolated {
                    Unmanaged<DeviceWindow>.fromOpaque(data!).takeUnretainedValue()
                        .scroll(CGPoint(x: x, y: y), dx: dx, dy: dy, wheel: wheel != 0)
                }
            },
            key: { key, shift, control, data in
                nonisolated(unsafe) let data = data
                return MainActor.assumeIsolated {
                    Unmanaged<DeviceWindow>.fromOpaque(data!).takeUnretainedValue().key(key, shift: shift != 0, control: control != 0) ? 1 : 0
                }
            },
            text: { text, data in
                nonisolated(unsafe) let data = data
                let text = String(cString: text!)
                MainActor.assumeIsolated { Unmanaged<DeviceWindow>.fromOpaque(data!).takeUnretainedValue().type(text) }
            },
            drop: { paths, data in
                nonisolated(unsafe) let data = data
                var urls: [URL] = [], index = 0
                while let path = paths![index] { urls.append(URL(fileURLWithPath: String(cString: path))); index += 1 }
                MainActor.assumeIsolated { Unmanaged<DeviceWindow>.fromOpaque(data!).takeUnretainedValue().send(urls) }
            },
            data: Unmanaged.passUnretained(self).toOpaque(), x: 0, y: 0))
        gtk_widget_grab_focus(picture)
        // What was copied here goes to the device. A window learns of it only while it is the active one.
        Gtk.on(es_clipboard(window)!, "changed") { [weak self] in self?.shareClipboard() }
        Gtk.on(window, "notify::is-active", argument: { [weak self] _ in self?.shareClipboard() })
        show("正在连接…", busy: true)
    }

    /// The title bar, the pill below the device and a foldable's rail.
    private func buildBars() {
        func button(_ content: Widget, _ hint: String, _ action: @escaping @MainActor (DeviceWindow) -> Void) -> Widget {
            let button = gtk_button_new()!
            gtk_button_set_child(es_button(button), content)
            prepare(button, hint, action)
            return button
        }
        func prepare(_ button: Widget, _ hint: String, _ action: @escaping @MainActor (DeviceWindow) -> Void) {
            gtk_widget_add_css_class(button, "flat")
            gtk_widget_set_tooltip_text(button, hint)
            gtk_widget_set_valign(button, GTK_ALIGN_CENTER)
            // The keyboard stays the device's.
            gtk_widget_set_focusable(button, 0)
            Gtk.on(button, "clicked") { [weak self] in if let self { action(self) } }
        }
        func icon(_ name: String) -> Widget { gtk_image_new_from_icon_name(name)! }

        gtk_label_set_text(es_label(nameLabel), target.name)
        gtk_widget_set_hexpand(nameLabel, 1)
        gtk_widget_add_css_class(bar, "es-bar")
        gtk_widget_add_css_class(bar, "es-title")
        gtk_box_append(es_box(bar), es_controls_new(GTK_PACK_START))
        gtk_box_append(es_box(bar), nameLabel)
        gtk_box_append(es_box(bar), button(icon("camera-photo-symbolic"), "截图（Ctrl+Shift+S）") { $0.screenshot() })
        prepare(recordButton, Self.recordHint) { $0.toggleRecording() }
        gtk_box_append(es_box(bar), recordButton)
        if target.category != .tv {
            for (name, hint, action) in [("object-rotate-right-symbolic", "横屏或竖屏", { $0.turn() }),
                                         ("audio-volume-low-symbolic", "音量减", { $0.tap("AudioVolumeDown") }),
                                         ("audio-volume-high-symbolic", "音量加", { $0.tap("AudioVolumeUp") }),
                                         ("system-shutdown-symbolic", "电源键", { $0.tap("Power") })] as [(String, String, @MainActor (DeviceWindow) -> Void)] {
                gtk_box_append(es_box(bar), button(icon(name), hint, action))
            }
        }
        let more = MorePanel.button(for: self)
        gtk_widget_add_css_class(more, "flat")
        gtk_widget_set_focusable(more, 0)
        gtk_widget_set_valign(more, GTK_ALIGN_CENTER)
        gtk_box_append(es_box(bar), more)
        gtk_box_append(es_box(bar), es_controls_new(GTK_PACK_END))
        gtk_widget_set_can_target(bar, 0)

        if target.category == .tv {
            // A television is worked with its remote.
            for (name, hint, code) in [
                ("system-shutdown-symbolic", "电源", 26), ("go-previous-symbolic", "左", 21), ("go-up-symbolic", "上", 19), ("go-down-symbolic", "下", 20),
                ("go-next-symbolic", "右", 22), ("object-select-symbolic", "确定", 23), ("edit-undo-symbolic", "返回（Esc 或鼠标右键）", 4),
                ("go-home-symbolic", "主屏幕（鼠标中键）", 3), ("emblem-system-symbolic", "设置", 176), ("media-seek-backward-symbolic", "快退", 89),
                ("media-playback-start-symbolic", "播放或暂停", 85), ("media-seek-forward-symbolic", "快进", 90),
                ("audio-volume-muted-symbolic", "静音", 164), ("audio-volume-low-symbolic", "音量减", 25), ("audio-volume-high-symbolic", "音量加", 24),
            ] as [(String, String, Int32)] { gtk_box_append(es_box(pill), button(icon(name), hint) { $0.tap(code: code, meta: 0) }) }
        } else {
            for (glyph, hint, key) in [(0, "返回（Esc 或鼠标右键）", "GoBack"), (1, "主屏幕（鼠标中键）", "GoHome"), (2, "最近的应用", "AppSwitch")] as [(Int32, String, String)] {
                gtk_box_append(es_box(pill), button(es_glyph_new(glyph), hint) { $0.tap(key) })
            }
        }
        layout.hasRail = target.emulator?.avd.config["hw.sensor.hinge"] == "yes"
        if layout.hasRail {
            let postures: [(Int32, String, PostureValue)] = [(3, "展开", .postureOpened), (4, "合上", .postureClosed), (5, "半开", .postureHalfOpened)]
            for (glyph, hint, posture) in postures {
                let button = button(es_glyph_new(glyph), hint) { window in
                    guard let controls = window.panel.controls else { return window.toast("设备启动完成后才能折叠") }
                    Task { await controls.setPosture(posture) }
                }
                gtk_box_append(es_box(rail), button)
                Gtk.follow(button) { [weak self] in
                    if self?.panel.controls?.posture == posture { gtk_widget_add_css_class(button, "on") } else { gtk_widget_remove_css_class(button, "on") }
                }
            }
        }
        gtk_widget_set_visible(rail, layout.hasRail ? 1 : 0)
        for widget in [pill, rail] {
            gtk_widget_add_css_class(widget, "es-bar")
            gtk_widget_add_css_class(widget, "es-pill")
        }
        for widget in [bar, pill, rail] { es_drag_moves(widget) }

        gtk_widget_add_css_class(badge, "es-bar")
        gtk_widget_add_css_class(badge, "es-note")
        gtk_widget_add_css_class(badge, "error")
        gtk_widget_set_tooltip_text(badge, "停止录屏（Ctrl+Shift+R）")
        gtk_widget_set_focusable(badge, 0)
        Gtk.on(badge, "clicked") { [weak self] in self?.toggleRecording() }
        gtk_widget_set_visible(badge, 0)
        gtk_widget_set_visible(readout, 0)
        gtk_widget_set_can_target(readout, 0)
    }

    // MARK: - Where things are

    private func width(of widget: Widget) -> (least: Double, wanted: Double) {
        var least: Int32 = 0, wanted: Int32 = 0
        gtk_widget_measure(widget, GTK_ORIENTATION_HORIZONTAL, -1, &least, &wanted, nil, nil)
        return (Double(least), Double(wanted))
    }

    /// What the bars need, which is known only once the window has its style.
    private func measure() {
        let title = width(of: bar)
        (layout.pill, layout.title, layout.fullTitle) = (width(of: pill).wanted, title.least, title.wanted + 48)
        layout.device = outline
    }

    /// For a window of this size.
    private func arrange(_ size: CGSize) {
        measure()
        let new = layout.places(in: size, pin: pin, pointer: barPointer)
        guard new != places else { return }
        let resized = new.device.size != places.device.size
        places = new
        // Not from here, while GTK is giving out the places.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                gtk_widget_set_opacity(self.nameLabel, self.places.showsName ? 1 : 0)
                self.takeInput()
                if resized, self.resizing { self.showSize() }
            }
        }
    }

    private func frame(of child: Widget) -> CGRect {
        let device = places.device
        switch child {
        case shadow:
            guard let silhouette, silhouette.height > 0 else { return device }
            let pixel = device.height / Double(silhouette.height), reach = Double(Silhouette.blur) * pixel
            return device.insetBy(dx: -reach, dy: -reach).offsetBy(dx: 0, dy: pixel)
        case pill: return places.pill
        case rail: return places.rail
        case bar: return places.title
        case es_widget(toasts):
            // On a small device they are wider than it, or there would be no telling what they say.
            let width = min(max(device.width, 360), Double(gtk_widget_get_width(root))), left = device.midX - width / 2
            return CGRect(x: max(0, min(left, Double(gtk_widget_get_width(root)) - width)).rounded(), y: device.maxY - 76, width: width, height: 70)
        case badge, readout:
            let width = width(of: child).wanted
            return CGRect(x: (device.midX - width / 2).rounded(), y: places.title.minY + 6, width: width, height: 32)
        default:
            return corners.firstIndex(of: child).map { corner($0) } ?? device
        }
    }

    /// Where the device is resized from a corner: a little outside it, and in to where its rounded body begins.
    private func corner(_ index: Int) -> CGRect {
        let right = index % 2 == 1, bottom = index > 1, device = places.device, outside = 8.0
        let inset = (silhouette?.inset(right: right, bottom: bottom) ?? 0) * max(device.width, device.height)
        let side = (outside + inset + 8).rounded()
        return CGRect(x: right ? device.maxX + outside - side : device.minX - outside, y: bottom ? device.maxY + outside - side : device.minY - outside,
                      width: side, height: side)
    }

    /// The window takes clicks where there is something to be seen.
    private func takeInput() {
        guard !closed, gtk_widget_get_realized(window) != 0 else { return }
        var taken = (silhouette?.rows(in: places.device) ?? [places.device]) + corners.indices.map { corner($0) } + [places.pill]
        if layout.hasRail { taken.append(places.rail) }
        if toastCount > 0 { taken.append(frame(of: es_widget(toasts))) }
        if barShown {
            // With the gap below it, for the pointer to get there.
            taken.append(CGRect(x: places.title.minX, y: places.title.minY, width: places.title.width, height: places.device.minY - places.title.minY))
        } else if gtk_widget_get_visible(badge) != 0 { taken.append(frame(of: badge)) }
        es_take_input(window, taken.map { GdkRectangle($0) }, Int32(taken.count))
    }

    /// The pointer is at `point`, or not on the window. The title bar comes while it is near the device's top.
    private func pointer(_ point: CGPoint?) {
        guard !closed else { return }
        if resizing {
            // The first events after the press may still be from before the desktop took over.
            if point == nil { pointerAway = true } else if pointerAway { endResizing() }
        }
        var near = panelOpen
        if let point, !touching, grabbed == nil {
            let device = places.device
            near = near || places.title.contains(point) && barShown || point.y < device.minY + DeviceLayout.band && point.x >= device.minX && point.x <= device.maxX
        }
        if near != barShown, barChange != near {
            barChange = near
            barTurn += 1
            let turn = barTurn
            DispatchQueue.main.asyncAfter(deadline: .now() + (near ? 0.12 : 0.6)) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.barTurn == turn else { return }
                    self.showBar(near)
                }
            }
        } else if near == barShown { cancelBarChange() }
        if !barShown { barPointer = point.map { Double($0.x) } ?? barPointer }
    }

    private func cancelBarChange() {
        barChange = nil
        barTurn += 1
    }

    private func showBar(_ show: Bool) {
        cancelBarChange()
        guard !closed, show != barShown, show || !panelOpen else { return }
        barShown = show
        if show { gtk_widget_add_css_class(bar, "shown") } else { gtk_widget_remove_css_class(bar, "shown") }
        gtk_widget_set_can_target(bar, show ? 1 : 0)
        tick()
        // It may be somewhere else than last time.
        if show { gtk_widget_queue_allocate(root) }
        takeInput()
    }

    // MARK: - Resizing by a corner

    private func beginResizing(_ edge: GdkSurfaceEdge) {
        // The window's corner across stays put, and so does the device's.
        pin = DeviceLayout.Pin(right: edge == GDK_SURFACE_EDGE_NORTH_WEST || edge == GDK_SURFACE_EDGE_SOUTH_WEST,
                               bottom: edge == GDK_SURFACE_EDGE_NORTH_WEST || edge == GDK_SURFACE_EDGE_NORTH_EAST, of: places.device,
                               in: CGSize(width: Double(gtk_widget_get_width(root)), height: Double(gtk_widget_get_height(root))))
        (resizing, pointerAway) = (true, false)
        showBar(false)
        gtk_widget_queue_allocate(root)
    }

    /// The device keeps its shape, so the window may be larger than it now needs. It loses that at its right and bottom,
    /// which only does not move the device when that is where the room is; elsewhere the room stays, unseen.
    private func endResizing() {
        resizing = false
        guard let pin, !pin.right, !pin.bottom, gtk_window_is_maximized(es_window(window)) == 0 else { return }
        let size = layout.window(around: places)
        gtk_window_set_default_size(es_window(window), Int32(size.width), Int32(size.height))
    }

    /// How large the device is, against one of its pixels on each of the monitor's.
    private func showSize() {
        guard outline.width > 0 else { return }
        let scale = places.device.width / outline.width * Double(gtk_widget_get_scale_factor(window))
        let shown = CGSize(width: area.width * scale, height: area.height * scale), pixels = skin?.resolution.turned(turns) ?? video
        gtk_label_set_text(es_label(readout), "\(Int((shown.width / max(pixels.width, 1) * 100).rounded()))% · \(Int(shown.width.rounded())) × \(Int(shown.height.rounded()))")
        gtk_widget_set_visible(readout, 1)
        readoutTurn += 1
        let turn = readoutTurn
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            MainActor.assumeIsolated { if let self, !self.closed, self.readoutTurn == turn { gtk_widget_set_visible(self.readout, 0) } }
        }
    }

    // MARK: - The device's state

    /// Starts the stream when the device can be mirrored, says why while it cannot, and goes when it has stopped.
    private func step() async {
        let phase = target.phase()
        if phase != .stopped { wasRunning = true }
        // It is being restarted; the connection is to the one before.
        if phase == .starting, client != nil { disconnect() }
        switch phase {
        case .stopped:
            // It takes a moment to be seen starting.
            guard wasRunning || -opened.timeIntervalSinceNow > 15 else { return }
            return gtk_window_destroy(es_window(window))
        case .stopping:
            // With these open an emulator hangs once it has saved its state, until it is ended by force.
            endStream()
            disconnect()
            return show("正在关机…", busy: true)
        case .unreachable:
            endStream()
            return show("和那台电脑的连接断开了，恢复后会自动继续。", busy: true)
        case .starting, .running: break
        }
        if let problem = target.problem() { return show(problem, busy: false) }
        connect()
        guard let serial = target.serial(), phones.adbState(of: serial) == "device" else {
            // A stream that still goes on knows better than the list, which lags behind.
            if stream?.state != .streaming { show(phase == .starting ? "正在开机…" : "正在连接 adb…", busy: true) }
            return
        }
        if let stream, stream.serial == serial {
            guard case .ended = stream.state else { return }
        }
        endStream()
        guard Date() >= retryAt else { return }
        guard (try? await Adb.shell("getprop sys.boot_completed", serial: serial, timeout: .seconds(5)))?.hasPrefix("1") == true else {
            return show("正在开机…", busy: true)
        }
        guard !closed, stream == nil else { return }
        startStream(serial)
    }

    private func startStream(_ serial: String) {
        show(failure.map { "投屏中断了，正在重试…\n\($0)" } ?? "正在连接画面…", busy: true)
        let stream = ScrcpyStream(serial: serial, options: phones.options(for: target.id))
        stream.onStateChange = { [weak self, weak stream] state in
            guard let self, let stream, self.stream === stream else { return }
            switch state {
            case .connecting: break
            case .streaming:
                self.failure = nil
                self.panel.ready = true
                if let text = self.pendingText { self.sendText(text) }
            case let .ended(message):
                self.failures += 1
                self.retryAt = Date().addingTimeInterval(Double(min(self.failures, 5)))
                self.failure = message
                (self.panel.ready, self.panel.screenOff) = (false, false)
            }
        }
        stream.onInputRefused = { [weak self] in self?.toast("这台手机拒绝来自电脑的点按。请在开发者选项里打开“USB 调试（安全设置）”。") }
        stream.onVideoSize = { [weak self] in self?.resized($0) }
        stream.onClipboard = { [weak self] text in
            guard let self, self.phones.savedOptions(for: self.target.id).clipboardSync, text != self.clipboard else { return }
            self.clipboard = text
            es_clipboard_write(self.window, text)
        }
        let latest = self.latest
        stream.addFrameSink("window") { [weak self] frame, _ in
            guard latest.put(frame) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.showFrame() } }
        }
        stream.addAudioSink("sound") { [sound] samples, _ in sound.play(samples) }
        self.stream = stream
        if let recorder { feed(recorder) }
        stream.start()
    }

    private func endStream() {
        guard let stream else { return }
        self.stream = nil
        for sink in ["window", "sound", "recorder"] { stream.removeSinks(sink) }
        stream.stop()
        _ = latest.take()
    }

    private func showFrame() {
        guard let frame = latest.take(), !closed, stream != nil else { return }
        screen = Texture(taking: OpaquePointer(g_object_ref(UnsafeMutableRawPointer(frame.texture))))
        // The decoder follows a turn on its own and may be ahead of what the stream says.
        let size = CGSize(width: frame.width, height: frame.height)
        if size != video { resized(size) }
        paint()
        if wantsRecording { startRecording(frame) }
        if gtk_widget_get_visible(cover) != 0 { gtk_widget_set_visible(cover, 0) }
        failures = 0
        shown += 1
        if let touched = touchedAt {
            touchedAt = nil
            Log.debug("\(target.name): a picture \(Int(-touched.timeIntervalSinceNow * 1000)) ms after the touch")
        }
        let seconds = -countedSince.timeIntervalSinceNow
        if seconds >= 5 {
            Log.debug("\(target.name): \(shown) pictures in \(String(format: "%.1f", seconds)) s")
            (shown, countedSince) = (0, Date())
        }
    }

    private func show(_ text: String, busy: Bool) {
        guard !closed else { return }
        gtk_label_set_text(es_label(status), text)
        gtk_widget_set_visible(spinner, busy ? 1 : 0)
        gtk_widget_set_visible(cover, 1)
        screen = nil
        paint()
    }

    // MARK: - The frame

    /// The whole of what is shown, in the units of the frame, and where in it the screen is.
    private var outline: CGSize { skin?.size.turned(turns) ?? video }
    private var area: CGRect { skin.map { $0.display.turned(turns, in: $0.size) } ?? CGRect(origin: .zero, size: video) }

    private func paint() {
        guard let skin else { return es_picture_show(picture, screen?.pointer) }
        let paintable = skin.paintable(screen: screen, turns: turns)
        es_picture_paint(picture, paintable)
        g_object_unref(UnsafeMutableRawPointer(paintable))
    }

    /// Shows the device in this frame, and the window around it.
    private func use(_ skin: DeviceSkin, first: Bool) {
        self.skin = skin
        turns = video != .zero && skin.display.size.isWide != video.isWide && video.width != video.height ? 1 : 0
        let shape = skin.silhouette.turned(turns)
        if shape != silhouette {
            silhouette = shape
            let (width, height, darkness) = shape.shadow()
            var pixels = RGBABuffer(width: width, height: height)
            for (index, value) in darkness.enumerated() { pixels.bytes[index * 4 + 3] = UInt8(value * 0.38 * 255) }
            withExtendedLifetime(pixels.texture()) { es_picture_show(shadow, $0.pointer) }
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.takeInput() } }
        }
        if first { fit(first: true) }
        gtk_widget_queue_allocate(root)
        paint()
        if wantsShown { showNow() }
    }

    /// The device's frame if one has the picture's shape, which a foldable's other screen may not have; else a plain one.
    private func chooseFrame() {
        choice += 1
        let choice = choice
        let wanted = video
        if let fitting = frames.fitting(wanted) { return use(fitting, first: false) }
        skin = nil
        SkinStore.shared.load(wanted.isWide ? wanted.turned(1) : wanted) { [weak self] plain in
            // The device's own frames may have arrived meanwhile.
            guard let self, !self.closed, self.choice == choice else { return }
            self.use(plain, first: true)
        }
    }

    private func resized(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size != video else { return }
        let first = video == .zero, turned = !first && video.isWide != size.isWide
        let before = outline
        video = size
        chooseFrame()
        if first || turned || abs(outline.width / outline.height - before.width / before.height) > 0.02 { fit(first: first) }
    }

    /// Fits the window to the device's shape: as long as before when it turns, at most most of the screen.
    private func fit(first: Bool) {
        let size = outline
        guard size.width > 0 else { return }
        measure()
        let least = layout.smallest
        gtk_widget_set_size_request(base, Int32(least.width), Int32(least.height))
        guard gtk_window_is_maximized(es_window(window)) == 0, gtk_window_is_fullscreen(es_window(window)) == 0 else { return }
        let screen = es_screen(window), width = Double(screen.width), height = Double(screen.height)
        let long = first || places.device.height < 2 ? max(width * 0.6, height * 0.88) : max(places.device.width, places.device.height)
        let scale = min(layout.scale(within: CGSize(width: width * 0.94, height: height * 0.94)), long / max(size.width, size.height), 1)
        let fitted = layout.window(scale: scale)
        pin = nil
        gtk_window_set_default_size(es_window(window), Int32(fitted.width), Int32(fitted.height))
    }

    // MARK: - Input

    /// A place on the widget in the units of the frame, which is centred in it.
    private func onFrame(_ point: CGPoint) -> CGPoint? {
        let width = Double(gtk_widget_get_width(picture)), height = Double(gtk_widget_get_height(picture)), size = outline
        guard video.width > 0, size.width > 0, width > 0, height > 0 else { return nil }
        let scale = min(width / size.width, height / size.height)
        return CGPoint(x: (point.x - (width - size.width * scale) / 2) / scale, y: (point.y - (height - size.height * scale) / 2) / scale)
    }

    /// The same in the video's pixels.
    private func place(_ point: CGPoint, inside: Bool) -> CGPoint? {
        guard let point = onFrame(point) else { return nil }
        let area = self.area
        if inside, !area.contains(point) { return nil }
        let x = (point.x - area.minX) / area.width * video.width, y = (point.y - area.minY) / area.height * video.height
        return CGPoint(x: min(max(x, 0), video.width - 1), y: min(max(y, 0), video.height - 1))
    }

    /// The key of the button drawn on the frame at this place.
    private func button(at point: CGPoint) -> Int32? {
        guard let skin, let point = onFrame(point), !area.contains(point) else { return nil }
        let reach = max(skin.size.width, skin.size.height) * 0.012
        return skin.sideButtons.first { $0.rect.insetBy(dx: -reach, dy: -reach).turned(turns, in: skin.size).contains(point) }
            .flatMap { AndroidKey.code(for: $0.key) }
    }

    private func touch(_ action: ScrcpyStream.TouchAction, _ point: CGPoint, control: Bool) {
        if action == .down, let key = button(at: point) {
            held = key
            stream?.injectKey(key, action: .down)
        }
        if action == .down, place(point, inside: true) == nil, held == nil { grabbed = point }
        if let grabbed {
            if action == .up { self.grabbed = nil }
            guard action == .move, hypot(point.x - grabbed.x, point.y - grabbed.y) > 4 else { return }
            self.grabbed = nil
            return es_move_window(picture)
        }
        if let held {
            guard action == .up else { return }
            stream?.injectKey(held, action: .up)
            return self.held = nil
        }
        guard let stream, let place = place(point, inside: action == .down), action == .down || touching else { return }
        if action == .down {
            (pinching, touchedAt) = (control, Date())
            showBar(false)
        }
        touching = action != .up
        stream.injectTouch(action, at: place)
        // With Ctrl held, a second finger mirrors the first about the middle, to pinch.
        if pinching {
            stream.injectTouch(action, pointer: ScrcpyStream.virtualFingerPointer,
                               at: CGPoint(x: video.width - 1 - place.x, y: video.height - 1 - place.y))
        }
    }

    private func pressed(button: UInt32) {
        if button == 3 { tap("GoBack") } else if button == 2 { tap("GoHome") }
    }

    private func scroll(_ point: CGPoint, dx: Double, dy: Double, wheel: Bool) {
        guard let place = place(point, inside: true) else { return }
        // A touchpad reports distances, a wheel its clicks; scrcpy wants clicks.
        let factor = wheel ? 1 : 0.08
        stream?.injectScroll(at: place, horizontal: dx * factor, vertical: -dy * factor)
    }

    private static let keys: [Int32: String] = [
        GDK_KEY_Return: "Enter", GDK_KEY_KP_Enter: "Enter", GDK_KEY_Tab: "Tab", GDK_KEY_ISO_Left_Tab: "Tab",
        GDK_KEY_BackSpace: "Backspace", GDK_KEY_Delete: "Delete", GDK_KEY_KP_Delete: "Delete", GDK_KEY_Escape: "GoBack",
        GDK_KEY_Left: "ArrowLeft", GDK_KEY_Right: "ArrowRight", GDK_KEY_Up: "ArrowUp", GDK_KEY_Down: "ArrowDown",
        GDK_KEY_Home: "Home", GDK_KEY_End: "End", GDK_KEY_Page_Up: "PageUp", GDK_KEY_Page_Down: "PageDown",
    ]

    /// Keys that type no text. Ctrl+V pastes this computer's clipboard; Ctrl with another letter is the device's shortcut.
    private func key(_ key: UInt32, shift: Bool, control: Bool) -> Bool {
        guard stream?.state == .streaming else { return false }
        // Android's META_SHIFT_ON and META_CTRL_ON, each with its left key's.
        let meta: Int32 = (shift ? 0x41 : 0) | (control ? 0x3000 : 0)
        if let name = Self.keys[Int32(key)] {
            tap(name, meta: meta)
            return true
        }
        let letter = Int32(gdk_keyval_to_lower(key)) - GDK_KEY_a
        guard control, (0..<26).contains(letter) else { return false }
        if shift, letter == GDK_KEY_s - GDK_KEY_a { screenshot(); return true }
        if shift, letter == GDK_KEY_r - GDK_KEY_a { toggleRecording(); return true }
        if letter == GDK_KEY_v - GDK_KEY_a { paste() } else { tap(code: 29 + letter, meta: meta) }
        return true
    }

    private func tap(_ name: String, meta: Int32 = 0) {
        if let code = AndroidKey.code(for: name) { tap(code: code, meta: meta) }
    }

    /// Turns the device on its side and keeps it so, or back, after which it follows its sensors again. scrcpy's own
    /// request leaves it to the sensors at once, and an emulator's say that it is held upright.
    private func turn() {
        guard let serial = stream?.serial else { return }
        let command = """
            if [ "$(settings get system accelerometer_rotation)$(settings get system user_rotation)" = 01 ]; \
            then settings put system user_rotation 0; settings put system accelerometer_rotation 1; \
            else settings put system accelerometer_rotation 0; settings put system user_rotation 1; fi
            """
        Task {
            do { _ = try await Adb.shell(command, serial: serial, timeout: .seconds(10)) } catch { toast("没能旋转：\(error.localizedDescription)") }
        }
    }

    private func tap(code: Int32, meta: Int32) {
        stream?.injectKey(code, action: .down, metaState: meta)
        stream?.injectKey(code, action: .up, metaState: meta)
    }

    /// Text the device's keyboard can type goes as keys; anything else (Chinese, emoji) is pasted.
    private func type(_ text: String) {
        if text.allSatisfy(\.isASCII) { stream?.injectText(text) } else { stream?.setClipboard(text, paste: true) }
    }

    private func paste() {
        es_clipboard_read(window, { text, data in
            let this = Unmanaged<DeviceWindow>.fromOpaque(data!).takeRetainedValue()
            guard let text = text.map({ String(cString: $0) }), !text.isEmpty else { return }
            MainActor.assumeIsolated {
                this.clipboard = text
                this.stream?.setClipboard(text, paste: true)
            }
        }, Unmanaged.passRetained(self).toOpaque())
    }

    /// Dropped files: APKs are installed, others go to the device's Download folder.
    private func send(_ urls: [URL]) {
        guard let serial = target.serial(), stream?.state == .streaming else { return toast("设备启动完成后才能安装或传文件") }
        toast(Adb.sendingMessage(urls))
        Task {
            let (summary, failures) = await Adb.send(urls, serial: serial)
            toast(failures.isEmpty ? summary : failures.joined(separator: "\n"))
        }
    }

    func chooseFiles() {
        Gtk.chooseFiles(over: window, Self.filesTitle, "传到设备") { [weak self] in self?.send($0) }
    }
    static let filesTitle = "APK 会安装到设备上，其他文件存到设备的“下载”文件夹"

    /// Gives the device what was copied here, for it to paste.
    private func shareClipboard() {
        guard !closed, gtk_window_is_active(es_window(window)) != 0, stream?.state == .streaming, phones.savedOptions(for: target.id).clipboardSync else { return }
        es_clipboard_read(window, { text, data in
            let this = Unmanaged<DeviceWindow>.fromOpaque(data!).takeRetainedValue()
            guard let text = text.map({ String(cString: $0) }), !text.isEmpty else { return }
            MainActor.assumeIsolated {
                guard text != this.clipboard else { return }
                this.clipboard = text
                this.stream?.setClipboard(text, paste: false)
            }
        }, Unmanaged.passRetained(self).toOpaque())
    }

    // MARK: - Screenshots and recordings

    func screenshot() {
        guard let serial = target.serial(), stream?.state == .streaming else { return toast("画面出现后才能截图") }
        Task {
            do {
                saved("截图已保存", try await ScreenRecorder.screenshot(target.name, serial: serial))
            } catch { toast("截图失败：\(error.localizedDescription)") }
        }
    }

    static let recordHint = "录屏（Ctrl+Shift+R）"
    var onRecording: (Bool) -> Void = { _ in }
    var isRecording: Bool { wantsRecording || recorder != nil }

    func toggleRecording() {
        if recorder != nil { return stopRecording(waiting: false) }
        if wantsRecording { wantsRecording = false; return }
        guard stream?.state == .streaming else {
            // Asked for with the window: it begins with the first picture.
            wantsRecording = true
            return
        }
        if let frame = stream?.lastFrame { startRecording(frame) } else { wantsRecording = true }
    }

    private func startRecording(_ frame: VideoFrame) {
        wantsRecording = false
        do {
            let recorder = try ScreenRecorder(url: ScreenRecorder.file(target.name, "mp4"), first: frame, withAudio: client != nil || stream?.options.audio == true)
            self.recorder = recorder
            recordingSince = Date()
            onRecording(true)
            feed(recorder)
        } catch { return toast("无法录屏：\(error.localizedDescription)") }
        gtk_button_set_icon_name(es_button(recordButton), "media-playback-stop-symbolic")
        gtk_widget_add_css_class(recordButton, "destructive-action")
        gtk_widget_set_tooltip_text(recordButton, "停止录屏（Ctrl+Shift+R）")
        tick()
    }

    private func feed(_ recorder: ScreenRecorder) {
        stream?.addFrameSink("recorder") { frame, _ in recorder.append(frame) }
        stream?.addAudioSink("recorder") { samples, _ in recorder.appendAudio(samples) }
        emulatorSound.recorder = recorder
    }

    private func stopRecording(waiting: Bool) {
        guard let recorder else { return }
        stream?.removeSinks("recorder")
        emulatorSound.recorder = nil
        (self.recorder, recordingSince) = (nil, nil)
        onRecording(false)
        gtk_button_set_icon_name(es_button(recordButton), "media-record-symbolic")
        gtk_widget_remove_css_class(recordButton, "destructive-action")
        gtk_widget_set_tooltip_text(recordButton, Self.recordHint)
        tick()
        if waiting { _ = recorder.finish(); return }
        Task {
            let complete = await Task.detached { recorder.finish() }.value
            if complete { saved("录屏已保存", recorder.url) } else { toast("录屏没有完成，没有保存") }
        }
    }

    /// What changes with time.
    private func tick() {
        guard !closed else { return }
        if let recordingSince {
            let seconds = Int(-recordingSince.timeIntervalSinceNow)
            gtk_button_set_label(es_button(badge), "● " + String(format: "%02d:%02d", seconds / 60, seconds % 60))
        }
        let shows = recordingSince != nil && !barShown
        guard shows != (gtk_widget_get_visible(badge) != 0) else { return }
        gtk_widget_set_visible(badge, shows ? 1 : 0)
        takeInput()
    }

    // MARK: - The emulator's own interface

    /// Where the emulator's sound goes: played, and into a recording while there is one. Used from the connection's threads.
    private final class EmulatorSound: @unchecked Sendable {
        private let lock = NSLock()
        private var _recorder: ScreenRecorder?, _plays = true
        var recorder: ScreenRecorder? { get { lock.withLock { _recorder } } set { lock.withLock { _recorder = newValue } } }
        var plays: Bool { get { lock.withLock { _plays } } set { lock.withLock { _plays = newValue } } }
    }
    private let emulatorSound = EmulatorSound()

    /// Connects to the emulator's own interface, which only the ones on this computer have: for its sound and its sensors.
    private func connect() {
        guard client == nil, let emulator = target.emulator, let running = emulator.running(), let port = running.grpcPort, !running.usesJwt,
              let client = try? EmulatorClient(port: port, token: running.grpcToken) else { return }
        self.client = client
        let options = phones.savedOptions(for: target.id), microphone = DeviceManager.usesMicrophone(emulator.avd.id)
        let controls = DeviceControls(client: client, avd: emulator.avd, clipboardSync: options.clipboardSync)
        controls.onClipboardSync = { [weak self] on in self?.change { $0.clipboardSync = on } }
        controls.serial = { [weak self] in self?.target.serial() }
        controls.usesMicrophone = microphone
        controls.restartForMicrophone = { on in
            DeviceManager.setUsesMicrophone(on, emulator.avd.id)
            emulator.restart()
        }
        panel.controls = controls
        emulatorSound.plays = options.audio
        connections = [Task.detached { try? await client.run() }]
        // With the microphone the emulator plays its sound itself.
        if !microphone, !emulator.ownSound() {
            let sound = self.sound, target = emulatorSound
            connections.append(Task.detached {
                while !Task.isCancelled {
                    try? await client.streamAudio(sampleRate: 48_000) { samples in
                        if target.plays { sound.play(samples) }
                        target.recorder?.appendAudio(samples)
                    }
                    try? await Task.pause(for: .seconds(1))
                }
            })
        }
        if controls.isFoldable {
            connections.append(Task.detached { [weak controls] in
                try? await client.streamPosture { posture in Task { @MainActor in controls?.posture = posture } }
            })
        }
    }

    private func disconnect() {
        connections.forEach { $0.cancel() }
        connections = []
        client?.shutdown()
        client = nil
        panel.controls = nil
    }

    // MARK: - Options

    var options: ScrcpyStream.Options { phones.savedOptions(for: target.id) }
    var isEmulatorHere: Bool { target.emulator != nil }
    var isPhysical: Bool { target.physical }
    var name: String { target.name }
    /// Whether the device can send its sound: Android 11 and later.
    var canPlaySound: Bool { isEmulatorHere || (phones.device(target.id)?.info?.sdk ?? 0) >= 30 }

    func change(_ edit: (inout ScrcpyStream.Options) -> Void) {
        var options = self.options
        edit(&options)
        phones.setOptions(options, for: target.id)
        panel.options = options
        emulatorSound.plays = options.audio
        if !options.audio { sound.stop() }
        let effective = phones.options(for: target.id)
        if let stream, stream.options != effective { stream.restart(with: effective) }
    }

    func setScreenOff(_ off: Bool) {
        guard stream?.state == .streaming else { return }
        stream?.setDisplayPower(!off)
        panel.screenOff = off
    }

    func sendText(_ text: String) {
        // Asked for with the window: it goes once the device can be reached.
        guard stream?.state == .streaming else { return pendingText = text }
        pendingText = nil
        stream?.setClipboard(text) { [weak self] in self?.toast("已添加到设备的剪贴板，在设备上长按输入框粘贴") }
    }

    private func saved(_ text: String, _ url: URL) {
        Log.info("saved \(url.path)")
        notify(text, url)
    }

    func toast(_ text: String) { notify(text, nil) }

    private func notify(_ text: String, _ file: URL?) {
        guard !closed else { return }
        toastCount += 1
        gtk_widget_set_visible(toasts, 1)
        guard let toast = MainWindow.show(text, file, in: toasts, over: window) else { return }
        takeInput()
        Gtk.on(toast, "dismissed") { [weak self] in
            guard let self else { return }
            self.toastCount -= 1
            // Once it has slid away.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.closed, self.toastCount == 0 else { return }
                    gtk_widget_set_visible(self.toasts, 0)
                    self.takeInput()
                }
            }
        }
    }
}

extension Texture {
    /// Whether next to nothing on it is lighter than black.
    var isBlack: Bool {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBufferPointer { es_texture_pixels(pointer, $0.baseAddress) }
        return stride(from: 0, to: pixels.count, by: 4 * 97).allSatisfy { max(pixels[$0], pixels[$0 + 1], pixels[$0 + 2]) < 6 }
    }
}

private extension GdkRectangle {
    init(_ rect: CGRect) {
        let left = rect.minX.rounded(.down), top = rect.minY.rounded(.down)
        self.init(x: Int32(left), y: Int32(top), width: Int32(rect.maxX.rounded(.up) - left), height: Int32(rect.maxY.rounded(.up) - top))
    }
}
