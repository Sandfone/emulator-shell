import CGtk
import Foundation

/// The device a window mirrors: an emulator here or on another computer. What it reads may change at any time.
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
}

/// A device's screen in a window of its own, with the mouse as its finger and the keyboard as its keyboard. The picture
/// and the input go through scrcpy's server on the device. Closing the window leaves the device running.
@MainActor
final class DeviceWindow {
    private let target: MirrorTarget
    private let phones: PhysicalDeviceStore
    private let onClose: () -> Void
    private let window: Widget
    private let picture = es_picture_new()!
    private let toasts = adw_toast_overlay_new()!
    private let status = Gtk.label("", "title-4", wraps: true, centered: true)
    private let spinner = adw_spinner_new()!
    private let cover = Gtk.vertical(12)
    private let latest = LatestFrame()
    private var stream: ScrcpyStream?
    private var closed = false
    private var following: Task<Void, Never>?
    private let opened = Date()
    private var wasRunning = false
    private var failures = 0
    private var retryAt = Date.distantPast
    /// Why there is no picture, from the stream's last end.
    private var failure: String?
    private var video = CGSize.zero
    private var touching = false, pinching = false
    private var clipboard: String?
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
        window = adw_application_window_new(es_gtk_application(application))!
        gtk_window_set_title(es_window(window), target.name)
        gtk_window_set_default_size(es_window(window), 380, 860)
        build()
        // Holds this object for as long as the window is there.
        Gtk.on(window, "destroy") { [self] in close() }
        following = Task { [weak self] in
            while let self, !self.closed {
                await self.step()
                try? await Task.pause(for: .milliseconds(400))
            }
        }
    }

    func present() { gtk_window_present(es_window(window)) }

    private func close() {
        guard !closed else { return }
        closed = true
        following?.cancel()
        endStream()
        onClose()
    }

    private func build() {
        let view = adw_toolbar_view_new()!
        let header = adw_header_bar_new()!
        adw_toolbar_view_add_top_bar(es_toolbar(view), header)

        gtk_box_append(es_box(cover), spinner)
        gtk_box_append(es_box(cover), status)
        gtk_widget_set_size_request(spinner, 32, 32)
        gtk_widget_set_valign(cover, GTK_ALIGN_CENTER)
        gtk_widget_set_halign(cover, GTK_ALIGN_CENTER)
        Gtk.margins(cover, 24)
        let overlay = gtk_overlay_new()!
        es_overlay_set(overlay, picture, cover)
        es_toast_set_child(toasts, overlay)
        adw_toolbar_view_set_content(es_toolbar(view), es_widget(toasts))

        let bar = Gtk.horizontal(4)
        gtk_widget_set_halign(bar, GTK_ALIGN_CENTER)
        Gtk.margins(bar, 6)
        func add(_ icon: String, _ name: String, _ action: @escaping @MainActor (DeviceWindow) -> Void) {
            let button = gtk_button_new_from_icon_name(icon)!
            gtk_widget_add_css_class(button, "flat")
            gtk_widget_set_tooltip_text(button, name)
            // The keyboard stays the device's.
            gtk_widget_set_focusable(button, 0)
            Gtk.on(button, "clicked") { [weak self] in if let self { action(self) } }
            gtk_box_append(es_box(bar), button)
        }
        add("go-previous-symbolic", "返回（Esc 或鼠标右键）") { $0.tap("GoBack") }
        add("go-home-symbolic", "主屏幕（鼠标中键）") { $0.tap("GoHome") }
        add("view-grid-symbolic", "最近的应用") { $0.tap("AppSwitch") }
        add("object-rotate-right-symbolic", "横屏或竖屏") { $0.turn() }
        add("audio-volume-low-symbolic", "音量减") { $0.tap("AudioVolumeDown") }
        add("audio-volume-high-symbolic", "音量加") { $0.tap("AudioVolumeUp") }
        add("system-shutdown-symbolic", "电源键") { $0.tap("Power") }
        adw_toolbar_view_add_bottom_bar(es_toolbar(view), bar)
        adw_application_window_set_content(es_adw_window(window), view)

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
        show("正在连接…", busy: true)
    }

    // MARK: - The device's state

    /// Starts the stream when the device can be mirrored, says why while it cannot, and goes when it has stopped.
    private func step() async {
        let phase = target.phase()
        if phase != .stopped { wasRunning = true }
        switch phase {
        case .stopped:
            // It takes a moment to be seen starting.
            guard wasRunning || -opened.timeIntervalSinceNow > 15 else { return }
            return gtk_window_destroy(es_window(window))
        case .stopping:
            return show("正在关机…", busy: true)
        case .unreachable:
            endStream()
            return show("和那台电脑的连接断开了，恢复后会自动继续。", busy: true)
        case .starting, .running: break
        }
        if let problem = target.problem() { return show(problem, busy: false) }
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
        var options = ScrcpyStream.Options()
        options.audio = false
        let stream = ScrcpyStream(serial: serial, options: options)
        stream.onStateChange = { [weak self, weak stream] state in
            guard let self, let stream, self.stream === stream else { return }
            switch state {
            case .connecting: break
            case .streaming: self.failure = nil
            case let .ended(message):
                self.failures += 1
                self.retryAt = Date().addingTimeInterval(Double(min(self.failures, 5)))
                self.failure = message
            }
        }
        stream.onVideoSize = { [weak self] in self?.resized($0) }
        stream.onClipboard = { [weak self] text in
            guard let self, text != self.clipboard else { return }
            self.clipboard = text
            es_clipboard_write(self.window, text)
        }
        let latest = self.latest
        stream.addFrameSink("window") { [weak self] frame, _ in
            guard latest.put(frame) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.showFrame() } }
        }
        self.stream = stream
        stream.start()
    }

    private func endStream() {
        guard let stream else { return }
        self.stream = nil
        stream.removeSinks("window")
        stream.stop()
        _ = latest.take()
    }

    private func showFrame() {
        guard let frame = latest.take(), !closed, stream != nil else { return }
        es_picture_show(picture, frame.texture)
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
        es_picture_show(picture, nil)
    }

    /// Fits the window to the device's shape: as long as before when it turns, at most most of the screen.
    private func resized(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let first = video == .zero, turned = !first && (video.width > video.height) != (size.width > size.height)
        video = size
        guard (first || turned), gtk_window_is_maximized(es_window(window)) == 0, gtk_window_is_fullscreen(es_window(window)) == 0 else { return }
        let bars = Double(gtk_widget_get_height(window) - gtk_widget_get_height(picture))
        let screen = es_screen(window)
        let long = first ? Double.infinity : Double(max(gtk_widget_get_width(picture), gtk_widget_get_height(picture)))
        let scale = min(Double(screen.width) * 0.9 / size.width, (Double(screen.height) * 0.88 - bars) / size.height,
                        long / max(size.width, size.height), 1)
        gtk_window_set_default_size(es_window(window), Int32((size.width * scale).rounded()), Int32((size.height * scale + bars).rounded()))
    }

    // MARK: - Input

    /// A place on the widget in the video's pixels; the picture is centred in it.
    private func place(_ point: CGPoint, inside: Bool) -> CGPoint? {
        let width = Double(gtk_widget_get_width(picture)), height = Double(gtk_widget_get_height(picture))
        guard video.width > 0, width > 0, height > 0 else { return nil }
        let scale = min(width / video.width, height / video.height)
        let x = (point.x - (width - video.width * scale) / 2) / scale, y = (point.y - (height - video.height * scale) / 2) / scale
        if inside, x < 0 || y < 0 || x >= video.width || y >= video.height { return nil }
        return CGPoint(x: min(max(x, 0), video.width - 1), y: min(max(y, 0), video.height - 1))
    }

    private func touch(_ action: ScrcpyStream.TouchAction, _ point: CGPoint, control: Bool) {
        guard let stream, let place = place(point, inside: action == .down), action == .down || touching else { return }
        if action == .down { (pinching, touchedAt) = (control, Date()) }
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

    private func toast(_ text: String) { if !closed { es_toast(toasts, text) } }
}
