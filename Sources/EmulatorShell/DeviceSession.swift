import AppKit
import CoreImage
import SwiftUI

/// A device-window command, from the main menu, the window's context menu or the chrome.
enum DeviceCommand {
    case key(String)
    case action(DeviceChrome.Action)

    /// The Device menu: title, command, key equivalent, modifiers; groups are separated.
    @MainActor static let menuGroups: [[(String, DeviceCommand, String, NSEvent.ModifierFlags)]] = {
        let left = String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!))
        let right = String(Character(UnicodeScalar(NSRightArrowFunctionKey)!))
        let up = String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))
        let down = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
        return [
            [
                ("返回", .key("GoBack"), "b", [.command]),
                ("主屏幕", .key("GoHome"), "h", [.command, .shift]),
                ("最近任务", .key("AppSwitch"), "o", [.command, .shift]),
            ],
            [
                ("截图", .action(.screenshot), "s", [.command]),
                ("开始或停止录屏", .action(.record), "r", [.command, .shift]),
                ("发送文字到剪贴板…", .action(.sendClipboard), "v", [.command, .control]),
                ("向左旋转", .action(.rotateLeft), left, [.command]),
                ("向右旋转", .action(.rotateRight), right, [.command]),
                ("折叠 / 展开", .action(.toggleFold), "f", [.command, .shift]),
            ],
            [
                ("音量 −", .key("AudioVolumeDown"), down, [.command, .option]),
                ("音量 +", .key("AudioVolumeUp"), up, [.command, .option]),
                ("电源", .key("Power"), "l", [.command]),
            ],
        ]
    }()
}

/// A window size the Window menu offers.
enum DeviceZoom {
    /// One device pixel per screen pixel.
    case actualPixels
    /// The display as large as the real device's, judging by the AVD's density and the Mac screen's size.
    case physical
    /// As large as fits the screen.
    case fit
    case larger, smaller

    /// The Window menu's items: title, zoom, key equivalent; all with ⌘.
    static let menuItems: [(String, DeviceZoom, String)] = [
        ("像素一比一", .actualPixels, "1"),
        ("物理尺寸", .physical, "2"),
        ("适合屏幕", .fit, "3"),
        ("放大", .larger, "+"),
        ("缩小", .smaller, "-"),
    ]
}

/// One running device: the emulator process, its gRPC connection and the window that shows it.
@MainActor
final class DeviceSession {
    enum State { case booting, running, stopping, stopped }

    let avd: Avd
    let grpcPort: Int
    private(set) var state: State = .booting {
        didSet { onStateChange?(state) }
    }
    var onStateChange: ((State) -> Void)?
    /// Asks for the device to be stopped and started again with the same arguments.
    var onRestart: (() -> Void)?
    private(set) var window: DeviceWindow?

    private var emulator: EmulatorProcess?
    /// Set for a device another program started, which this window only shows: closing it leaves the
    /// emulator running, and only stopping it from the manager shuts it down.
    private(set) var attached: RunningEmulator?
    /// Tells an attached session that its emulator has exited.
    private var exitWatch: DispatchSourceProcess?
    private var client: EmulatorClient?
    private var deviceView: DeviceView?
    private var shell: DeviceShellView?
    private var chrome: DeviceChrome?
    /// A TV's remote, while it shows (see `TvRemote`).
    private var remote: TvRemotePanel?
    private var remoteObserver: NSObjectProtocol?
    /// The device window's moves and resizes, which a docked remote follows.
    private var remoteObservers: [NSObjectProtocol] = []
    /// An emulated TV, which gets a remote.
    private var isTv: Bool { physical == nil && avd.isTv }
    /// The skin shown: a foldable's `closedSkin` while it is closed, otherwise `openSkin`.
    private var skin: DeviceSkin
    private let openSkin: DeviceSkin
    private let closedSkin: DeviceSkin?
    /// Whether a foldable with `closedSkin` is closed, which shows that skin.
    private var isClosed = false {
        didSet { recorder.setFolded(isClosed) }
    }
    /// Whether an open foldable is half open, which turns the half left of its hinge toward the viewer by
    /// `halfOpenAngle`, about as Xcode's iPhone Duo shows its "Partially Open".
    private var halfOpen = false
    private static let halfOpenAngle: CGFloat = .pi / 6
    private var openAngle: CGFloat { halfOpen ? Self.halfOpenAngle : 0 }
    /// For a foldable, until its first frame: the turn it is held at, which the emulator's own (on its side
    /// while open) may differ from. Then, until frames report that turn or `holdingSince` is a few seconds
    /// old, other turns they report are not followed.
    private var heldTurns: Int?
    private var holdingSince: Date?
    /// A fold or unfold playing, with the live view hidden.
    private var foldAnimation: FoldAnimation?
    /// A Window menu size change playing, with the live view hidden.
    private var zoomAnimation: ZoomAnimation?
    /// After folding: where the closed device was put, and where the open one was, so that unfolding a device
    /// that has not been moved meanwhile puts it back exactly, without rounding creeping in.
    private var unfoldsTo: (closed: CGPoint, open: CGPoint)?
    /// From a posture change until its animation has ended (it starts once its pictures are drawn).
    private var folding = false {
        didSet {
            guard folding != oldValue else { return }
            // A recording keeps its last frame meanwhile, as the window does: the display entered sends a
            // garbled frame or two as it turns on. It goes on from the frame the live view takes over with.
            recorder.setHolding(folding)
            if !folding, let lastSurface { recorder.append(lastSurface) }
        }
    }
    /// Tells a fold whose pictures are being drawn whether another has come since.
    private var foldID = 0
    private var liveTargetDrawing = false
    /// Ends a fold animation that finished before the display entered lit up with a live frame.
    private var foldEndWaiting: (() -> Void)?
    /// While folding: when the posture changed, and when Android turned the display entered on, with what it
    /// showed then (see `liveFrameSettled`).
    private var foldStartedAt: Date?
    private var screenOn: (at: Date, signature: [UInt8])?
    /// Watches the guest's log for the display entered turning on.
    private var screenOnWatch: GuestLogWatch?
    /// Pixels per point of the pictures in the animation playing.
    private var pictureScale: CGFloat = 2
    /// Points per skin pixel the user chose. The device is shown smaller only while it does not fit the
    /// screen, e.g. turned on its side; it returns to this size when it fits again.
    private var preferredScale: CGFloat = 1
    /// During a corner drag: the dragged corner, where it started, the opposite corner (which stays put) and
    /// the scale the drag started at.
    private var resizing: (corner: ResizeHandle.Corner, start: CGPoint, anchor: CGPoint, scale: CGFloat)?
    /// Side of the square box the screen stream was last requested at, in pixels.
    private var streamSide = 0
    private var clipboard: ClipboardSync?
    private var sharedFrames: SharedFrameBuffer?
    private var tasks: [Task<Void, Never>] = []
    private var streamTask: Task<Void, Never>?
    private var postureTask: Task<Void, Never>?
    /// The device's sound, when this app plays it (see `DeviceAudio`).
    private var audio: DeviceAudio?
    private var audioTask: Task<Void, Never>?
    /// Records the screen and sound streams on request (see `toggleRecording`); a physical device's
    /// recording is its store's.
    private let recorder = EmulatorRecorder()
    /// When the recording running started.
    private var recordingSince: Date?
    /// A stopped recording's file being completed, which quitting waits for.
    private var savingRecording: Task<Void, Never>?
    /// Device input, sent strictly in order: separate Tasks may run out of order and swap a key's down and up.
    private var input: AsyncStream<@Sendable () async -> Void>.Continuation?
    /// Counterclockwise quarter turns the emulator reports the device is held at.
    private var deviceTurns = 0
    private var lastSurface: IOSurface?
    /// The quarter turns `lastSurface` was reported at.
    private var lastRotation = 0
    /// Set for a physical device, mirrored through scrcpy rather than run by an emulator.
    private var physical: PhysicalLink?
    /// A physical device's latest frames, kept alive so the decoder does not reuse their surfaces while they
    /// are still on screen.
    private var heldFrames: [CVPixelBuffer] = []

    /// `cascade` offsets the window so several devices do not open on top of each other.
    /// `extraArguments` go to the emulator as they are, e.g. the ones Android Studio or Flutter passed.
    init(avd: Avd, grpcPort: Int, coldBoot: Bool, extraArguments: [String] = [], cascade: Int) throws {
        try avd.checkRunsOnThisMac()
        self.avd = avd
        self.grpcPort = grpcPort
        openSkin = try DeviceSkin.load(avd: avd).croppedToBody()
        skin = openSkin
        closedSkin = Self.loadClosedSkin(avd: avd, openSkin: openSkin)
        showWindow(cascade: cascade)
        try startEmulator(coldBoot: coldBoot, extraArguments: extraArguments)
    }

    /// Shows a device another program (Android Studio, the command line, another Emulator Shell) started,
    /// over the gRPC port it announced. Its sound stays with that program.
    init(avd: Avd, attachingTo running: RunningEmulator, cascade: Int) throws {
        guard let port = running.grpcPort else { throw ShellError("emulator announced no gRPC port") }
        self.avd = avd
        grpcPort = port
        attached = running
        openSkin = try DeviceSkin.load(avd: avd).croppedToBody()
        skin = openSkin
        closedSkin = Self.loadClosedSkin(avd: avd, openSkin: openSkin)
        showWindow(cascade: cascade)
        try attach(running)
    }

    /// Mirrors a physical device through its scrcpy stream, in the same kind of window as an emulator: a
    /// plain bezel around a display of the size adb reports, which the Window menu's sizes use, the
    /// physical size from the panel's real dots per inch.
    init(physical device: PhysicalDevice, info: DeviceInfo, stream: ScrcpyStream, store: PhysicalDeviceStore, cascade: Int) throws {
        let density = info.xdpi.map { Int($0.rounded()) } ?? info.density ?? 420
        avd = Avd(id: device.id, folder: FileManager.default.temporaryDirectory, config: [
            "avd.ini.displayname": device.name,
            "hw.lcd.width": String(info.width), "hw.lcd.height": String(info.height), "hw.lcd.density": String(density),
        ])
        grpcPort = 0
        physical = PhysicalLink(id: device.id, stream: stream, store: store, info: info, isWireless: device.isWireless)
        openSkin = try DeviceSkin.load(avd: avd).croppedToBody()
        skin = openSkin
        closedSkin = nil
        showWindow(cascade: cascade)
        connect(to: stream)
    }

    /// The outer display's pixels are denser than the inner one's, so its skin draws the same device taller;
    /// scaled to the open skin's, the closed device is the open one's right half. Cut down to the device
    /// first, so that it fits the screen wherever the open one does.
    private static func loadClosedSkin(avd: Avd, openSkin: DeviceSkin) -> DeviceSkin? {
        do {
            return try avd.closedSkinFolder.map(DeviceSkin.load(folder:)).map {
                $0.croppedToBody().scaled(by: openSkin.body.height / $0.body.height)
            }
        } catch {
            Log.error("\(avd.id): closed skin unusable, staying with the open one: \(error)")
            return nil
        }
    }

    var serial: String? {
        RunningEmulator.scan()[avd.id]?.serial
    }

    func bringToFront() {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// Shuts the emulator down like closing its window: the quick-boot snapshot is saved first.
    func stop() {
        // A phone keeps running; its window only lets go of it.
        if physical != nil { return tearDown() }
        guard state == .booting || state == .running else { return }
        state = .stopping
        remote?.orderOut(nil)
        window?.orderOut(nil)
        closeStreams()
        if let attached {
            // Whoever started it sees it exit, as when its own window closes; the exit watch ends this session.
            kill(attached.pid, SIGINT)
            return
        }
        emulator?.interrupt()
        tasks.append(Task { [weak self] in
            try? await Task.pause(for: .seconds(EmulatorProcess.shutdownTimeout))
            self?.emulator?.terminate()
        })
    }

    /// Closing the window: shuts down a device this app started, only lets go of one it is just showing.
    func close() {
        if attached != nil || physical != nil { tearDown() } else { stop() }
    }

    /// For quitting: every device window goes away at once and the emulators save their snapshots in
    /// parallel, without holding up the main thread; `done` runs once they have all exited.
    static func stopAll(_ sessions: [DeviceSession], then done: @escaping () -> Void) {
        sessions.filter { $0.attached != nil }.forEach { $0.tearDown() }
        let stopping = sessions.filter { $0.attached == nil && ($0.state == .booting || $0.state == .running) }
        for session in stopping {
            session.state = .stopping
            session.remote?.orderOut(nil)
            session.window?.orderOut(nil)
            session.closeStreams()
        }
        stopping.forEach { $0.emulator?.interrupt() }
        Task {
            let deadline = ContinuousClock.now + .seconds(EmulatorProcess.shutdownTimeout)
            while sessions.contains(where: { $0.emulator?.isRunning == true }), ContinuousClock.now < deadline {
                try? await Task.pause(for: .milliseconds(100))
            }
            sessions.forEach { $0.emulator?.terminate() }
            for session in sessions { await session.savingRecording?.value }
            done()
        }
    }

    /// The last resort when the app ends without `stopAll(_:then:)` having finished: waits on the main thread.
    static func stopAll(_ sessions: [DeviceSession]) {
        sessions.forEach { $0.closeStreams() }
        sessions.forEach { $0.emulator?.interrupt() }
        sessions.forEach { $0.emulator?.stop() }
        sessions.forEach { $0.tearDown() }
    }

    /// Ends the screen, posture, sound and clipboard streams, so nothing is drawn, played or synced while the
    /// emulator shuts down.
    private func closeStreams() {
        stopRecording()
        streamTask?.cancel()
        streamTask = nil
        postureTask?.cancel()
        postureTask = nil
        screenOnWatch?.stop()
        screenOnWatch = nil
        audioTask?.cancel()
        audioTask = nil
        audio?.stop()
        clipboard?.stop()
    }

    func run(_ command: DeviceCommand) {
        switch command {
        case let .key(key) where physical != nil: AndroidKey.code(for: key).map(tapKey)
        case let .key(key): enqueue { await $0.sendKey(key) }
        case let .action(action): perform(action)
        }
    }

    /// The latest frame, for the device manager's preview, with the skin and turn it is shown at.
    func thumbnail() -> DeviceThumbnail? {
        guard let lastSurface else { return nil }
        let image = CIImage(ioSurface: lastSurface)
        guard let screen = Self.imageContext.createCGImage(image, from: image.extent) else { return nil }
        return DeviceThumbnail(screen: screen, quarterTurns: lastRotation,
                               skinFolder: isClosed ? avd.closedSkinFolder : nil)
    }

    // MARK: - Window

    private func showWindow(cascade: Int) {
        let saved = UserDefaults.standard.dictionary(forKey: placementKey)
        let savedTopLeft = (saved?["x"] as? Double).flatMap { x in (saved?["top"] as? Double).map { CGPoint(x: x, y: $0) } }
        let screen = savedTopLeft.flatMap { point in NSScreen.screens.first { $0.frame.contains(point) } } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let longSide = max(skin.size.width, skin.size.height)
        preferredScale = (saved?["scale"] as? Double).map { CGFloat($0) }
            ?? min(fitScale(turns: 0, in: visible.size), 900 / longSide)
        // Opened the way it was last held, which is how a quick boot brings the device back.
        let turns = (saved?["turns"] as? Int).map { ($0 % 4 + 4) % 4 } ?? 0
        let scale = shownScale(turns: turns, on: screen)

        let view = DeviceView(skin: skin, scale: scale)
        view.setQuarterTurns(turns, animated: false)
        if closedSkin != nil { heldTurns = turns }
        deviceTurns = turns
        let shell = DeviceShellView(deviceView: view, sideRoom: sideRoom)
        let size = DeviceShellView.boxSize(device: view.size(forQuarterTurns: turns), sideRoom: sideRoom)
        let window = DeviceWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .miniaturizable], backing: .buffered, defer: false)
        shell.setFrameSize(window.frame.size)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.contentView = shell
        window.title = avd.name
        window.isReleasedWhenClosed = false
        window.onMoved = { [weak self] in self?.windowMoved() }
        window.onScreenTopReached = { [weak self] reached in self?.chrome?.holdTitleBar(reached) }
        var frame = CGRect(origin: .zero, size: size)
        if let savedTopLeft {
            frame.origin = CGPoint(x: savedTopLeft.x, y: savedTopLeft.y - size.height)
        } else {
            let offset = CGFloat(cascade % 6) * 32
            frame.origin = CGPoint(x: (visible.midX - size.width / 2 + offset).rounded(),
                                   y: (visible.midY - size.height / 2 - offset).rounded())
        }
        window.setBox(DeviceWindow.fitted(frame, on: screen), display: false)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)

        let chrome = DeviceChrome(container: shell, deviceName: avd.name, subtitle: subtitle(skin: skin), foldable: closedSkin != nil,
                                  physical: physical != nil, tv: isTv)
        chrome.onKey = { [weak self] key, pressed in self?.sendKey(key, pressed: pressed) }
        chrome.onAction = { [weak self] action in self?.perform(action) }
        shell.chrome = chrome
        shell.onResize = { [weak self] phase in self?.resize(phase) }

        view.onTouch = { [weak self] point, pressed in
            guard let self else { return }
            if self.physical != nil { return self.physicalTouch(point, pressed: pressed) }
            let point = self.touchPoint(point)
            Log.debug("touch \(pressed ? "down" : "up") at \(Int(point.x)),\(Int(point.y))")
            self.enqueue { await $0.sendTouch(x: Int(point.x), y: Int(point.y), pressed: pressed) }
        }
        view.onSideButton = { [weak self] key, pressed in self?.sendKey(key, pressed: pressed) }
        view.onScreenPress = { [weak chrome] in chrome?.dismiss() }
        view.onKey = { [weak self] event in
            guard let output = KeyMapping.map(event) else { return }
            if self?.physical != nil { return self?.physicalKey(output) ?? () }
            switch output {
            case let .key(key): self?.enqueue { await $0.sendKey(key) }
            case let .text(text): self?.enqueue { await $0.sendText(text) }
            }
        }
        view.contextMenuProvider = { [weak self] in self?.makeContextMenu() ?? NSMenu() }
        // A phone's window replaces this once its stream is connected.
        view.onDropFiles = { [weak self] urls in self?.sendFiles(urls) }

        self.window = window
        self.shell = shell
        self.chrome = chrome
        deviceView = view
        shell.layoutSubtreeIfNeeded()

        if isTv {
            remoteObserver = NotificationCenter.default.addObserver(forName: TvRemote.changed, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateRemote() }
            }
            updateRemote()
        }
    }

    /// Shows or hides the TV's remote, docked or free, as the global settings say.
    ///
    /// Docked, it is a child window of the device window, which takes it along when it moves, and is put
    /// beside it again whenever the window moves or changes size, so that it changes sides as the room on the
    /// screen does. Free, it is a window on its own that stays where it is.
    private func updateRemote() {
        guard let window else { return }
        let shown = TvRemote.isShown
        chrome?.showRemoteState(shown)
        guard shown else {
            if let panel = remote {
                window.removeChildWindow(panel)
                panel.orderOut(nil)
            }
            return
        }
        let panel = remote ?? makeRemote()
        panel.setDocked(TvRemote.isDocked)
        if TvRemote.isDocked {
            if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
            dockRemote()
        } else if panel.parent != nil {
            window.removeChildWindow(panel)
        }
        panel.orderFront(nil)
    }

    private func makeRemote() -> TvRemotePanel {
        let panel = TvRemotePanel()
        panel.onKey = { [weak self] key, pressed in self?.sendKey(key, pressed: pressed) }
        panel.onToggleDock = { TvRemote.isDocked.toggle() }
        panel.onDockedDrag = { [weak self] event in self?.window?.drag(with: event) }
        panel.setReady(state == .running)
        // Freed for the first time, it starts out beside the TV like a docked one.
        if let window { panel.place(beside: window.box, on: window.screen) }
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
            remoteObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dockRemote() }
            })
        }
        // A free remote is no child window, so bringing the TV forward would leave it behind.
        remoteObservers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let remote = self?.remote, !remote.isDocked, remote.isVisible else { return }
                remote.orderFront(nil)
            }
        })
        window?.onDragging = { [weak self] in self?.dockRemote() }
        remote = panel
        return panel
    }

    /// Puts a docked remote beside the device window where it is now.
    private func dockRemote() {
        guard let window, let remote, remote.isDocked, remote.isVisible || remote.parent != nil else { return }
        remote.place(beside: window.box, on: window.screen)
    }

    private func closeRemote() {
        (remoteObservers + [remoteObserver].compactMap { $0 }).forEach(NotificationCenter.default.removeObserver)
        remoteObservers = []
        remoteObserver = nil
        window?.onDragging = nil
        if let remote {
            window?.removeChildWindow(remote)
            remote.close()
        }
        remote = nil
    }

    /// "API 37.1 · 1280 × 2856", from the system image folder name and the display size.
    private func subtitle(skin: DeviceSkin) -> String {
        let resolution = "\(Int(skin.resolution.width)) × \(Int(skin.resolution.height))"
        if let info = physical?.info { return "Android \(info.androidVersion) · \(resolution)" }
        guard let folder = avd.sysdir?.split(separator: "/").first(where: { $0.hasPrefix("android-") }) else { return resolution }
        return "API \(folder.dropFirst("android-".count)) · \(resolution)"
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu(title: "设备")
        for (index, group) in DeviceCommand.menuGroups.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            for (title, command, shortcut, modifiers) in group where isAvailable(command) {
                let item = ClosureMenuItem(title: title, keyEquivalent: shortcut) { [weak self] in self?.run(command) }
                item.keyEquivalentModifierMask = modifiers
                menu.addItem(item)
            }
        }
        return menu
    }

    // MARK: - Size

    /// Shows the device at one of the Window menu's sizes.
    func zoom(_ zoom: DeviceZoom) {
        guard let window, let view = deviceView, !folding else { return }
        let screen = window.screen ?? NSScreen.main
        // One still playing ends where the window is now, which the next starts from.
        if let playing = zoomAnimation {
            window.stopBoxAnimation()
            view.isHidden = false
            playing.finish()
            zoomAnimation = nil
        }
        let target: CGFloat
        switch zoom {
        case .actualPixels:
            target = pixelScale(on: screen)
        case .physical:
            guard let scale = physicalScale(on: screen) else {
                chrome?.showResizeReadout("不知道这台 Mac 屏幕的尺寸")
                chrome?.showResizeReadout(nil)
                return
            }
            target = scale
        case .fit:
            target = fitScale(turns: deviceTurns, in: screen?.visibleFrame.size ?? window.box.size)
        case .larger, .smaller:
            // In steps of 10 % of one-to-one pixels: 50 %, 60 %, 70 % …
            let pixel = pixelScale(on: screen)
            let percent = view.scale / pixel * 10
            let step = zoom == .larger ? (percent + 0.05).rounded(.down) + 1 : (percent - 0.05).rounded(.up) - 1
            target = max(step, 1) / 10 * pixel
        }
        let scale = min(max(target, minScale), fitScale(turns: deviceTurns, in: screen?.visibleFrame.size ?? window.box.size))
        preferredScale = scale
        let box = DeviceShellView.boxSize(device: view.size(forQuarterTurns: deviceTurns, scale: scale), sideRoom: sideRoom)
        let old = window.box
        let frame = CGRect(x: (old.midX - box.width / 2).rounded(), y: (old.maxY - box.height).rounded(), width: box.width, height: box.height)
        chrome?.showResizeReadout(readout(scale, on: screen))
        chrome?.showResizeReadout(nil)
        let fitted = DeviceWindow.fitted(frame, on: screen)
        // The window resizes over the same time, its bars with it. The device is stretched to fit each step's
        // box, as during a corner drag, and drawn anew at the end; while a picture of it plays the change
        // (`ZoomAnimation`) it is hidden, as the steps of the window and of the device drawn to fit them would
        // reach the screen a frame apart. A half-open device, which a flat picture would not show, is seen
        // stepping.
        let animation = view.foldAngle == 0 ? zoomPicture(to: scale, box: fitted) : nil
        let start = animation?.start ?? CACurrentMediaTime()
        zoomAnimation = animation
        let rooms = DeviceShellView.topRoom + DeviceShellView.bottomRoom
        let skinHeight = view.skinSize(forQuarterTurns: deviceTurns).height
        window.setBox(fitted, duration: Self.zoomDuration, start: start, step: { [weak view] box in
            view?.setLiveScale((box.height - rooms) / skinHeight)
            if animation != nil { view?.isHidden = true }
        }, completion: { [weak self, weak view] in
            view?.setLiveScale(scale)
            self?.commitSize()
            view?.isHidden = false
            guard let animation, self?.zoomAnimation === animation else { return }
            self?.zoomAnimation = nil
            // A moment after the live view is back, so that no frame shows neither.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { animation.finish() }
        })
    }

    /// The device as it is now, playing its change to `scale` in `box`.
    private func zoomPicture(to scale: CGFloat, box: CGRect) -> ZoomAnimation? {
        guard let window, window.isVisible, let view = deviceView, let surface = lastSurface,
              let center = deviceCenterOnScreen, let screen = Self.image(of: surface) else { return nil }
        let toSize = view.size(forQuarterTurns: 0, scale: scale), fromSize = view.size(forQuarterTurns: 0, scale: view.liveScale)
        // Enough pixels for the larger of the two sizes.
        let backing = window.backingScaleFactor * max(1, fromSize.width / toSize.width)
        guard let picture = FoldAnimation.picture(skin: skin, screen: screen, screenTurns: lastRotation, size: toSize,
                                                  scale: backing) else { return nil }
        let shown = view.size(forQuarterTurns: deviceTurns, scale: scale)
        let landed = CGPoint(x: (box.midX - shown.width / 2).rounded() + shown.width / 2,
                             y: box.minY + DeviceShellView.bottomRoom + shown.height / 2)
        return ZoomAnimation(picture: picture, backing: backing, turns: deviceTurns, from: (center, fromSize),
                             to: (landed, toSize), duration: Self.zoomDuration, over: window)
    }

    private static let zoomDuration: TimeInterval = 0.3

    /// Whether `zoom` would change the window, for the menu.
    func canZoom(_ zoom: DeviceZoom) -> Bool {
        guard let window, let view = deviceView else { return false }
        let screen = window.screen ?? NSScreen.main
        switch zoom {
        case .physical: return physicalScale(on: screen) != nil
        case .larger: return view.scale < fitScale(turns: deviceTurns, in: screen?.visibleFrame.size ?? .zero) - 0.0001
        case .smaller: return view.scale > minScale + 0.0001
        case .actualPixels, .fit: return true
        }
    }

    /// A corner drag: the device keeps its proportions and the opposite corner stays where it is.
    private func resize(_ phase: ResizeHandle.Phase) {
        guard let window, let view = deviceView else { return }
        let screen = window.screen ?? NSScreen.main
        switch phase {
        case let .began(corner):
            let frame = window.box
            resizing = (corner,
                        CGPoint(x: corner.isLeft ? frame.minX : frame.maxX, y: corner.isTop ? frame.maxY : frame.minY),
                        CGPoint(x: corner.isLeft ? frame.maxX : frame.minX, y: corner.isTop ? frame.minY : frame.maxY),
                        view.liveScale)
        case let .changed(point):
            guard let (corner, start, anchor, startScale) = resizing else { return }
            let visible = screen?.visibleFrame ?? .infinite
            let skinSize = view.skinSize(forQuarterTurns: deviceTurns)
            // How far the corner moved outwards, per axis. The device grows by the part of that along its own
            // diagonal, so it changes smoothly from the size it had, whichever way the pointer goes; the
            // window's minimum width does not get in the way as it would measuring from the fixed corner.
            let dx = (point.x - start.x) * (corner.isLeft ? -1 : 1)
            let dy = (point.y - start.y) * (corner.isTop ? 1 : -1)
            let diagonal = skinSize.width * skinSize.width + skinSize.height * skinSize.height
            var scale = startScale + (dx * skinSize.width + dy * skinSize.height) / diagonal
            // As large as fits between the fixed corner and the screen's edges.
            let room = CGSize(width: corner.isLeft ? anchor.x - visible.minX : visible.maxX - anchor.x,
                              height: corner.isTop ? visible.maxY - anchor.y : anchor.y - visible.minY)
            let largest = fitScale(turns: deviceTurns, in: room)
            scale = snapped(min(max(scale, minScale), max(largest, minScale)), largest: largest, on: screen)
            view.setLiveScale(scale)
            let box = DeviceShellView.boxSize(device: view.size(forQuarterTurns: deviceTurns, scale: scale), sideRoom: sideRoom)
            let frame = CGRect(x: corner.isLeft ? anchor.x - box.width : anchor.x, y: corner.isTop ? anchor.y : anchor.y - box.height,
                               width: box.width, height: box.height)
            if frame != window.box { window.setBox(frame, display: true) }
            chrome?.showResizeReadout(readout(scale, on: screen))
        case .ended:
            guard resizing != nil else { return }
            resizing = nil
            chrome?.showResizeReadout(nil)
            preferredScale = view.liveScale
            commitSize()
        }
    }

    /// After a drag, maybe onto another screen: the preferred size if it fits there, else as large as fits.
    private func windowMoved() {
        guard let window, let view = deviceView else { return }
        let screen = window.screen ?? NSScreen.main
        let scale = shownScale(turns: deviceTurns, on: screen)
        if abs(scale - view.scale) > 0.0001 {
            view.setLiveScale(scale)
            let box = DeviceShellView.boxSize(device: view.size(forQuarterTurns: deviceTurns, scale: scale), sideRoom: sideRoom)
            let old = window.box
            let frame = CGRect(x: old.minX, y: old.maxY - box.height, width: box.width, height: box.height)
            window.setBox(DeviceWindow.fitted(frame, on: screen), display: true)
        }
        commitSize()
    }

    /// Once the size has settled: sharp layers at the new size, and frames streamed at its pixel size.
    /// The square the screen is streamed in, in pixels: a square because the emulator fits the upright picture
    /// into it, so one stream serves both orientations. For a foldable it fits either display at the chosen
    /// size, so folding never asks for a new stream: asking while the emulator switches displays has crashed
    /// it (writing frames past the end of the shared buffer).
    private var wantedStreamSide: Int {
        guard let view = deviceView else { return 0 }
        let shown = max(view.displayPixelSize.width, view.displayPixelSize.height)
        guard let closedSkin else { return Int(shown) }
        // At the chosen size, which a fold does not change though either display may be shown smaller to fit.
        let pixelsPerSkinPixel = max(view.scale, preferredScale) * (window?.backingScaleFactor ?? 2)
        let displays = [openSkin, closedSkin].map { max($0.display.width, $0.display.height) * pixelsPerSkinPixel }
        // Whole pixels, with one to spare for the display grown to the pixel grid.
        return Int(max(shown, (displays.max() ?? 0).rounded(.up) + 1))
    }

    private func commitSize() {
        guard let view = deviceView else { return }
        view.commitScale()
        shell?.needsLayout = true
        window?.invalidateShadow()
        savePlacement()
        let side = wantedStreamSide
        if side != streamSide, streamTask != nil, let client {
            Log.debug("display is now \(side) px; requesting frames at that size")
            startStream(client: client)
        }
    }

    /// Snaps to the one-to-one, physical and fit sizes within a few points of the pointer.
    private func snapped(_ scale: CGFloat, largest: CGFloat, on screen: NSScreen?) -> CGFloat {
        let height = deviceView?.skinSize(forQuarterTurns: deviceTurns).height ?? 0
        let candidates = [pixelScale(on: screen), physicalScale(on: screen), largest].compactMap { $0 }
        return candidates.first { abs($0 - scale) * height < 6 && $0 <= largest && $0 >= minScale } ?? scale
    }

    /// "52 % · 666 × 1486": the size relative to one-to-one pixels, and the preset's name or the display's
    /// size in screen pixels.
    private func readout(_ scale: CGFloat, on screen: NSScreen?) -> String {
        let percent = "\(Int((scale / pixelScale(on: screen) * 100).rounded()))%"
        let close = { (other: CGFloat?) in other.map { abs($0 - scale) < 0.0005 } ?? false }
        if close(pixelScale(on: screen)) { return percent + " · 像素一比一" }
        if close(physicalScale(on: screen)) { return percent + " · 物理尺寸" }
        if let screen, close(fitScale(turns: deviceTurns, in: screen.visibleFrame.size)) { return percent + " · 适合屏幕" }
        let backing = screen?.backingScaleFactor ?? 2
        let width = Int((skin.display.width * scale * backing).rounded()), height = Int((skin.display.height * scale * backing).rounded())
        return percent + " · \(width) × \(height)"
    }

    /// The scale to show with the device at `turns`: the preferred one, unless it does not fit `screen`.
    private func shownScale(turns: Int, on screen: NSScreen?) -> CGFloat {
        guard let visible = screen?.visibleFrame else { return preferredScale }
        return max(min(preferredScale, fitScale(turns: turns, in: visible.size)), minScale)
    }

    /// The largest scale at which the window, with the device at `turns`, fits in `area`.
    private func fitScale(turns: Int, in area: CGSize) -> CGFloat {
        let size = turns % 2 == 0 ? skin.size : CGSize(width: skin.size.height, height: skin.size.width)
        let rooms = DeviceShellView.topRoom + DeviceShellView.bottomRoom
        return min((area.height - rooms) / size.height, (area.width - 2 * sideRoom) / size.width)
    }

    /// Room either side of the device: a foldable's posture rail.
    private var sideRoom: CGFloat {
        closedSkin != nil ? DeviceShellView.sideRoom : 0
    }

    /// The device's long side is never shorter than 360 points.
    private var minScale: CGFloat { 360 / max(skin.size.width, skin.size.height) }

    /// Device pixels per skin pixel: skins may draw the display at another size than the device's. `hw.lcd.*`
    /// describes the open display, so a foldable's closed skin is measured by the open one.
    private var devicePixelsPerSkinPixel: CGFloat {
        guard let width = avd.config["hw.lcd.width"].flatMap(Double.init), openSkin.display.width > 0 else { return 1 }
        return CGFloat(width) / openSkin.display.width
    }

    private func pixelScale(on screen: NSScreen?) -> CGFloat {
        devicePixelsPerSkinPixel / (screen?.backingScaleFactor ?? 2)
    }

    /// From the AVD's density (dots per inch) and the screen's size in millimetres; nil if either is unknown.
    private func physicalScale(on screen: NSScreen?) -> CGFloat? {
        guard let screen, let density = avd.config["hw.lcd.density"].flatMap(Double.init), density > 0,
              let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else { return nil }
        let millimetres = CGDisplayScreenSize(display).width
        guard millimetres > 0 else { return nil }
        let pointsPerInch = screen.frame.width / (millimetres / 25.4)
        return devicePixelsPerSkinPixel / CGFloat(density) * pointsPerInch
    }

    private var placementKey: String { "deviceWindow.\(avd.id)" }

    /// Remembers the chosen size, the device's turn and where the box's top-left corner is, for the next launch.
    private func savePlacement() {
        guard let frame = window?.box else { return }
        UserDefaults.standard.set(["scale": Double(preferredScale), "x": Double(frame.minX), "top": Double(frame.maxY), "turns": deviceTurns], forKey: placementKey)
    }

    // MARK: - Emulator

    /// Makes the gRPC client and the queue device input goes through. `waitForBoot` opens its connection,
    /// once the emulator listens.
    private func makeClient(token: String? = nil) throws -> EmulatorClient {
        let client = try EmulatorClient(port: grpcPort, token: token)
        self.client = client
        let (stream, continuation) = AsyncStream<@Sendable () async -> Void>.makeStream()
        input = continuation
        tasks.append(Task.detached {
            for await send in stream { await send() }
        })
        return client
    }

    private func attach(_ running: RunningEmulator) throws {
        let client = try makeClient(token: running.grpcToken)
        let watch = DispatchSource.makeProcessSource(identifier: running.pid, eventMask: .exit, queue: .main)
        watch.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.emulatorExited() } }
        watch.resume()
        exitWatch = watch
        // The process may have gone before the watch started.
        if kill(running.pid, 0) != 0 && errno == ESRCH { emulatorExited() }
        Log.info("attached to \(avd.id) (pid \(running.pid)) on gRPC port \(grpcPort)")
        startClipboardAndControls(client: client, choosesAudio: false, usesMicrophone: false)
        waitForBoot(client: client)
    }

    private func startEmulator(coldBoot: Bool, extraArguments: [String]) throws {
        let client = try makeClient()

        // Without a window the emulator's "auto" GPU mode falls back to software rendering (~20 fps), so the
        // host GPU is used unless the AVD asks for software rendering.
        let software = ["swiftshader_indirect", "swiftshader", "swangle", "swangle_indirect", "lavapipe"]
        let gpu = software.contains(avd.config["hw.gpu.mode"] ?? "") ? "swiftshader_indirect" : "host"
        // The emulator's own sound output can deadlock it (see `DeviceAudio`), so this app plays the sound,
        // unless the arguments passed along already say what to do with it. Only the emulator's own audio
        // reaches the Mac's microphone, so a device that uses it runs with that, and takes the risk.
        let audioOptions: Set<String> = ["-audio", "-no-audio", "-noaudio"]
        let choosesAudio = !extraArguments.contains(where: audioOptions.contains)
        let usesMicrophone = choosesAudio && Self.usesMicrophone(avd)
        if choosesAudio && !usesMicrophone { audio = DeviceAudio() }
        let audioArguments = !choosesAudio ? [] : usesMicrophone ? ["-audio", "coreaudio", "-allow-host-audio"] : ["-audio", "none"]
        let emulator = EmulatorProcess(avdName: avd.id, grpcPort: grpcPort, gpu: gpu,
                                       extraArguments: (coldBoot ? ["-no-snapshot-load"] : []) + audioArguments + extraArguments)
        emulator.onExit = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.emulatorExited() } }
        }
        let logFile = emulatorLog
        try emulator.start(logFile: logFile)
        self.emulator = emulator
        Log.info("launched emulator for \(avd.id) on gRPC port \(grpcPort), log: \(logFile.path)")
        startClipboardAndControls(client: client, choosesAudio: choosesAudio, usesMicrophone: usesMicrophone)
        waitForBoot(client: client)
    }

    private func startClipboardAndControls(client: EmulatorClient, choosesAudio: Bool, usesMicrophone: Bool) {
        let clipboard = ClipboardSync(client: client)
        self.clipboard = clipboard
        let controls = DeviceControls(client: client, avd: avd, clipboardSync: clipboard.isEnabled)
        controls.onClipboardSync = { [weak clipboard] on in clipboard?.isEnabled = on }
        controls.serial = { [weak self] in self?.serial }
        if choosesAudio {
            controls.usesMicrophone = usesMicrophone
            controls.restartForMicrophone = { [weak self] on in
                guard let self else { return }
                UserDefaults.standard.set(on, forKey: Self.microphoneKey(self.avd))
                self.onRestart?()
            }
        }
        chrome?.controls = controls
    }

    /// Starts the streams once the gRPC endpoint answers, and marks the device running once it has booted.
    private func waitForBoot(client: EmulatorClient) {
        tasks.append(Task { [weak self] in
            do {
                try await client.waitUntilListening(timeout: .seconds(120))
                guard let self, self.state == .booting else { return }
                self.tasks.append(Task.detached {
                    do { try await client.run() } catch { Log.error("gRPC connections ended: \(error)") }
                })
                try await client.waitUntilReachable(timeout: .seconds(120)) { booted in
                    Log.info("gRPC endpoint reachable, guest booted: \(booted)")
                }
                self.startStream(client: client)
                self.followPosture(client: client)
                self.playAudio(client: client)
                while await !client.isBooted() {
                    try await Task.pause(for: .seconds(1))
                }
                Log.info("\(self.avd.id) booted")
                guard self.state == .booting else { return }
                self.state = .running
                self.chrome?.setReady(true)
                self.remote?.setReady(true)
                self.clipboard?.start()
            } catch is CancellationError {
            } catch {
                self?.fail(error)
            }
        })
    }

    private func emulatorExited() {
        guard state != .stopped else { return }
        if state != .stopping { Log.info("emulator for \(avd.id) exited") }
        // An emulator this app started that goes before it has booted could not start: say why.
        // Said before the window goes: closing the last one may quit the app.
        if state == .booting, emulator != nil {
            let reason = startFailure()
            Log.error("\(avd.id): \(reason)")
            let alert = NSAlert()
            alert.messageText = "“\(avd.name)”没能启动"
            alert.informativeText = reason
            alert.runModal()
        }
        tearDown()
    }

    /// Why the emulator gave up, from its log: the last line it marked fatal or an error, else the last one
    /// that is not its own running commentary (QEMU's complaints come unmarked), else its last line.
    private func startFailure() -> String {
        let lines = ((try? String(contentsOf: emulatorLog, encoding: .utf8)) ?? "")
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let chatter = ["INFO", "WARNING", "DEBUG", "VERBOSE"]
        let line = lines.last { $0.hasPrefix("FATAL") || $0.hasPrefix("ERROR") }
            ?? lines.last { line in !chatter.contains { line.hasPrefix($0) } }
            ?? lines.last
        // "FATAL        | message" → "message"
        let message = line.map { $0.split(separator: "|", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? $0 }
        return (message.map { "模拟器启动后就退出了：\($0)" } ?? "模拟器启动后就退出了。") + "\n\n日志：\(emulatorLog.path)"
    }

    private var emulatorLog: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("emulator-shell-\(avd.id).log")
    }

    private func tearDown() {
        guard state != .stopped else { return }
        exitWatch?.cancel()
        exitWatch = nil
        physical?.stream.removeSinks(AnyHashable(ObjectIdentifier(self)))
        heldFrames = []
        stopRecording()
        tasks.forEach { $0.cancel() }
        streamTask?.cancel()
        postureTask?.cancel()
        screenOnWatch?.stop()
        audioTask?.cancel()
        audio?.stop()
        input?.finish()
        clipboard?.stop()
        client?.shutdown()
        chrome?.close()
        closeRemote()
        shell?.stopTracking()
        window?.orderOut(nil)
        window?.close()
        sharedFrames = nil
        lastSurface = nil
        state = .stopped
    }

    /// (Re)opens the screen stream at the display's current pixel size; a new stream starts with the current frame.
    private func startStream(client: EmulatorClient) {
        let side = wantedStreamSide
        streamSide = side
        streamTask?.cancel()
        streamTask = Task { [weak self] in
            do {
                try await self?.streamScreen(client: client, side: side)
            } catch {
                if !Task.isCancelled, self?.state == .booting || self?.state == .running { self?.fail(error) }
            }
        }
    }

    private func streamScreen(client: EmulatorClient, side: Int) async throws {
        // EMULATOR_SHELL_GRPC_FRAMES=1 keeps pixels in the gRPC messages, for comparing the two transports.
        if sharedFrames.map({ $0.size < side * side * 4 }) ?? true,
           ProcessInfo.processInfo.environment["EMULATOR_SHELL_GRPC_FRAMES"] != "1" {
            // A larger window needs a larger buffer. The stream being replaced may still be using the old one,
            // which it keeps alive until it ends, so the new one gets its own file. Another Emulator Shell showing
            // the same device has its own too.
            let pid = ProcessInfo.processInfo.processIdentifier
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("emulator-shell-\(avd.id)-\(pid)-\(side).frames")
            sharedFrames = try SharedFrameBuffer(url: url, size: side * side * 4)
        }
        Log.info("streaming frames via \(sharedFrames.map { $0.handle } ?? "gRPC messages")")

        let counter = FrameCounter()
        let pool = SurfacePool()
        let recorder = recorder
        try await client.streamScreen(width: side, height: side, shared: sharedFrames) { [weak self] frame in
            counter.noteShape(frame)
            recorder.append(frame)
            let surface = pool.write(frame)
            counter.tick(frame, shown: surface != nil)
            guard let surface else { return }
            let rotation = frame.rotation, folded = frame.folded
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // A foldable's frames of the other state, which keep coming for a moment after its posture
                    // changes, do not belong in the skin it now shows.
                    guard self.closedSkin == nil || folded == self.isClosed else { return }
                    self.lastSurface = surface
                    self.lastRotation = rotation
                    self.deviceView?.show(frame: surface, rotation: rotation)
                    self.showLiveFold(folded: folded)
                    self.holdTurn(reported: rotation)
                    self.deviceTurned(to: rotation)
                }
            }
        }
    }

    private func enqueue(_ send: @escaping @Sendable (EmulatorClient) async -> Void) {
        guard let client else { return }
        input?.yield { await send(client) }
    }

    private func sendKey(_ key: String, pressed: Bool) {
        Log.debug("key \(key) \(pressed ? "down" : "up")")
        if let physical {
            if let code = AndroidKey.code(for: key) { physical.stream.injectKey(code, action: pressed ? .down : .up) }
            return
        }
        if let code = TvRemotePanel.adbCode(key) {
            // A key the emulator cannot send goes through adb, as one press when released.
            guard !pressed, let serial else { return }
            Task {
                do {
                    _ = try await Adb.shell("input keyevent \(code)", serial: serial)
                } catch {
                    Log.error("\(avd.id): key \(code): \(error)")
                }
            }
            return
        }
        enqueue { await $0.sendKey(key, type: pressed ? .keydown : .keyup) }
    }

    private func perform(_ action: DeviceChrome.Action) {
        switch action {
        case .close: close()
        case .minimize: window?.miniaturize(nil)
        case .screenshot: takeScreenshot()
        case .rotateLeft: rotate(by: 1)
        case .rotateRight: rotate(by: -1)
        case .toggleFold: toggleFold()
        case .toggleRemote: TvRemote.isShown.toggle()
        case .record:
            if let physical { physical.store?.toggleRecording(physical.id) } else { toggleRecording() }
        case .sendClipboard:
            guard let physical, let store = physical.store else { break }
            SendTextPrompt.show(deviceName: avd.name, in: nil) { [weak self] text in
                store.sendToClipboard(text, id: physical.id) { error in
                    self?.showToast(error ?? "已添加到设备的剪贴板", url: nil)
                }
            }
        case let .posture(posture): enqueue { _ = try? await $0.setPosture(posture) }
        }
    }

    /// Whether `command` applies to this device: folding only to a foldable with a closed skin.
    func isAvailable(_ command: DeviceCommand) -> Bool {
        switch command {
        case .action(.toggleFold): return closedSkin != nil
        case .action(.toggleRemote): return isTv
        // A phone turns when it is turned.
        case .action(.rotateLeft), .action(.rotateRight): return physical == nil
        case .action(.sendClipboard): return physical != nil
        default: return true
        }
    }

    /// Folds an open foldable shut or opens a closed one; the posture notification then plays the animation.
    private func toggleFold() {
        guard closedSkin != nil, !folding else { return }
        let posture: PostureValue = isClosed ? .postureOpened : .postureClosed
        enqueue { _ = try? await $0.setPosture(posture) }
    }

    // MARK: - Rotation

    /// Asks the emulator to turn the device; the shell follows once frames report the new orientation.
    private func rotate(by turns: Int) {
        turn(to: deviceTurns + turns)
    }

    /// Asks the emulator to hold the device at `turns` counterclockwise quarter turns.
    /// `reopensIfSilent` reopens the screen stream when no frame reports the turn soon; not while folding,
    /// when the emulator is switching displays.
    private func turn(to turns: Int, reopensIfSilent: Bool = true) {
        let target = (turns % 4 + 4) % 4
        let degrees: [Float] = [0, 90, 180, -90]
        Log.debug("rotate to \(degrees[target])°")
        enqueue { await $0.setRotation(degrees: degrees[target]) }
        // A screen that does not redraw (a portrait-only app) sends no frame to report the new orientation.
        guard reopensIfSilent else { return }
        Task { [weak self] in
            try? await Task.pause(for: .milliseconds(400))
            guard let self, self.deviceTurns != target, let client = self.client else { return }
            Log.debug("no frame at the new orientation yet; reopening the screen stream")
            self.startStream(client: client)
        }
    }

    /// Turns the window with the device. A device that no longer fits the screen is shown smaller until it
    /// fits again at the preferred size.
    private func deviceTurned(to turns: Int) {
        // While folding the animation shows the device; the live view takes the turn once it is done.
        guard turns != deviceTurns, !folding, heldTurns == nil, let view = deviceView else { return }
        deviceTurns = turns
        // Turned, it may be shown at another size to fit; the turn animates that too.
        view.setQuarterTurns(turns, scale: shownScale(turns: turns, on: window?.screen ?? NSScreen.main), animated: true)
        reshapeWindow(animate: true)
    }

    /// Fits the window around the device as it is now held and drawn, keeping its centre where it was.
    private func reshapeWindow(animate: Bool) {
        guard let window, let view = deviceView else { return }
        let screen = window.screen ?? NSScreen.main
        let scale = shownScale(turns: deviceTurns, on: screen)
        if scale != view.scale {
            view.setLiveScale(scale)
            view.commitScale()
        }
        let box = DeviceShellView.boxSize(device: view.size(forQuarterTurns: deviceTurns), sideRoom: sideRoom)
        let old = window.box
        let frame = CGRect(x: (old.midX - box.width / 2).rounded(), y: (old.midY - box.height / 2).rounded(),
                           width: box.width, height: box.height)
        let fitted = DeviceWindow.fitted(frame, on: screen)
        shell?.needsLayout = true
        if animate {
            // Along with the device's turn, ending with it.
            window.setBox(fitted, duration: DeviceView.turnDuration, completion: { [weak self] in self?.commitSize() })
        } else {
            window.setBox(fitted, display: true)
            commitSize()
        }
    }

    // MARK: - Folding

    /// The emulator reads touch coordinates in the open display's pixels and scales them to the display the guest
    /// shows, so a closed foldable's points on its outer display are scaled up to that size first.
    private func touchPoint(_ point: CGPoint) -> CGPoint {
        guard skin.display.size != openSkin.display.size else { return point }
        return CGPoint(x: (point.x * openSkin.display.width / skin.display.width).rounded(.down),
                       y: (point.y * openSkin.display.height / skin.display.height).rounded(.down))
    }

    /// The emulator holds a book-style foldable on its side while open, unlike the closed one: after a cold boot it
    /// reports a turn of 3. Folding keeps the turn, as a real device stays in the hand, so a foldable is held
    /// as its window was last (upright the first time) from its first frame on, and the open and closed
    /// device stay the same way up. Turns the frames report meanwhile are not followed, so the window does not
    /// turn there and back.
    private func holdTurn(reported: Int) {
        guard let turns = heldTurns else { return }
        guard let since = holdingSince else {
            holdingSince = Date()
            if reported != turns {
                Log.debug("foldable reported turn \(reported); holding it at \(turns)")
                turn(to: turns, reopensIfSilent: false)
            } else {
                heldTurns = nil
            }
            return
        }
        if reported == turns || Date().timeIntervalSince(since) > 5 { heldTurns = nil }
    }

    /// Follows the posture of a foldable, whether set from the "More" panel, the console or a snapshot.
    private func followPosture(client: EmulatorClient) {
        guard avd.config["hw.sensor.hinge"] == "yes" else { return }
        postureTask?.cancel()
        postureTask = Task { [weak self] in
            do {
                try await client.streamPosture { posture in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.postureChanged(to: posture) } }
                }
            } catch {
                if !Task.isCancelled { Log.error("posture notifications ended: \(error)") }
            }
        }
        // Android keeps a display it switches to off until the windows on it have drawn, and logs when it
        // turns it on; the emulator streams what it draws meanwhile, which a real device never shows.
        screenOnWatch?.stop()
        let avdId = avd.id
        screenOnWatch = GuestLogWatch(serial: { RunningEmulator.scan()[avdId]?.serial }, pattern: "Unblocked screen on") { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.screenTurnedOn() } }
        }
    }

    /// While folding, notes that Android has turned the display entered on, and what it showed then.
    private func screenTurnedOn() {
        guard folding, screenOn == nil, let surface = lastSurface else { return }
        Log.debug("display turned on")
        screenOn = (Date(), Self.signature(of: surface))
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleTime) { [weak self] in
            guard let self else { return }
            self.showLiveFold(folded: self.isClosed)
        }
    }

    /// How long after Android turns a display on its windows may still be redrawing at the new size.
    private static let settleTime: TimeInterval = 0.5
    /// How long after a fold to light up the display entered when the log has not said it turned on.
    private static let unannouncedTime: TimeInterval = 1.2

    /// Whether a frame of the display entered shows what Android lit it up with, not one of the frames it
    /// draws while it switches displays: the old layout stretched, then the wallpaper alone while the windows
    /// redraw. Android turns the display on when they report drawn, which is often a moment before their new
    /// layout comes through; so the frame must also differ from the one shown then, or come a while after.
    private func liveFrameSettled(_ surface: IOSurface) -> Bool {
        guard let started = foldStartedAt else { return true }
        guard let screenOn else { return Date().timeIntervalSince(started) > Self.unannouncedTime }
        return Date().timeIntervalSince(screenOn.at) >= Self.settleTime
            || Self.differs(Self.signature(of: surface), screenOn.signature)
    }

    /// Whether the device uses the Mac's microphone, which it hears only through the emulator's own audio.
    static func usesMicrophone(_ avd: Avd) -> Bool {
        UserDefaults.standard.bool(forKey: microphoneKey(avd))
    }

    private static func microphoneKey(_ avd: Avd) -> String { "microphone.\(avd.id)" }

    private func playAudio(client: EmulatorClient) {
        guard let audio else { return }
        audioTask?.cancel()
        let recorder = recorder
        audioTask = Task.detached {
            do {
                try await client.streamAudio(sampleRate: DeviceAudio.sampleRate) { samples in
                    audio.play(samples)
                    recorder.appendAudio(samples)
                }
            } catch {
                if !Task.isCancelled { Log.error("audio stream ended: \(error)") }
            }
        }
    }

    /// A closed foldable shows its outer display, so the window switches to that skin, animated like a book
    /// closing. The device stays held as it is (see `holdTurn`), so the two states are the same way up.
    private func postureChanged(to posture: PostureValue) {
        Log.debug("posture \(posture)")
        chrome?.controls?.posture = posture
        chrome?.showPosture(posture)
        guard let closedSkin, let view = deviceView else { return }
        let closed = posture == .postureClosed
        if !closed { halfOpen = posture == .postureHalfOpened }
        guard closed != isClosed else {
            // Open and half open show the same display: only the half left of the hinge turns. While folding
            // the animation's end takes it on.
            if !closed, !folding { view.setFold(openAngle, hinge: openSkin.display.midX, animated: state == .running) }
            return
        }
        let angle = closed ? view.foldAngle : openAngle
        isClosed = closed
        let entering = closed ? closedSkin : openSkin
        skin = entering
        // Played for a change one sees happen, not for the posture a quick boot comes back in.
        guard state == .running, let window, window.isVisible, let surface = lastSurface, let center = deviceCenterOnScreen else {
            view.setSkin(entering)
            if !closed { view.setFold(openAngle, hinge: openSkin.display.midX, animated: false) }
            reshapeWindow(animate: false)
            return
        }
        // The closed device lies exactly over the open one's right half: their outlines share the top and the
        // outer edge.
        let geometry = FoldAnimation.Geometry(open: view.size(forQuarterTurns: 0, skin: openSkin, scale: view.scale),
                                              closed: view.size(forQuarterTurns: 0, skin: closedSkin, scale: view.scale),
                                              hinge: openSkin.display.midX * view.scale,
                                              closedOrigin: CGPoint(x: (openSkin.body.maxX - closedSkin.body.maxX) * view.scale,
                                                                    y: (openSkin.body.minY - closedSkin.body.minY) * view.scale))
        // The state entered is shown as large as it fits, which may differ from the state left; the animation
        // grows or shrinks to it while it folds.
        let growth = shownScale(turns: deviceTurns, on: window.screen) / view.scale
        // The closed device folds where the left half lands and unfolds where it is; it moves if the window
        // for the state entered, which follows the device, would not fit the screen there.
        let offset = geometry.offset(turns: deviceTurns)
        let finalSize = view.size(forQuarterTurns: deviceTurns, skin: entering, scale: view.scale * growth)
        let closedFrom = closed ? CGPoint(x: center.x + offset.x, y: center.y + offset.y) : center
        let closedTo: CGPoint
        let finalCenter: CGPoint
        if closed {
            finalCenter = fittedCenter(device: finalSize, center: closedFrom, on: window.screen)
            closedTo = finalCenter
        } else {
            // Unfolded at the new size, the open device's centre is that much further from the closed one's.
            let grown = CGPoint(x: offset.x * growth, y: offset.y * growth)
            let unmoved = unfoldsTo.flatMap { abs($0.closed.x - center.x) < 2 && abs($0.closed.y - center.y) < 2 ? $0.open : nil }
            finalCenter = fittedCenter(device: finalSize, center: unmoved ?? CGPoint(x: center.x - grown.x, y: center.y - grown.y),
                                       on: window.screen)
            closedTo = CGPoint(x: finalCenter.x + grown.x, y: finalCenter.y + grown.y)
        }
        // The window ends on whole points; the animation ends exactly where the live view then shows the device,
        // which is centred across the box, `bottomRoom` above its bottom.
        let finalBox = boxFrame(device: finalSize, center: finalCenter, on: window.screen)
        let landed = CGPoint(x: finalBox.minX + finalSize.width / 2, y: finalBox.minY + DeviceShellView.bottomRoom + finalSize.height / 2)
        let closedEnd = closed ? landed : CGPoint(x: landed.x + (closedTo.x - finalCenter.x), y: landed.y + (closedTo.y - finalCenter.y))

        // The pictures take a while to draw, which would hold up the window's resizing (driven from this thread)
        // behind the fold (driven by the render server); so they are drawn elsewhere, and both start together
        // once they are ready. Meanwhile the live view keeps its last frame rather than the next state's.
        view.freezesFrames = true
        folding = true
        foldStartedAt = Date()
        screenOn = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.unannouncedTime) { [weak self] in
            guard let self else { return }
            self.showLiveFold(folded: self.isClosed)
        }
        foldID += 1
        let id = foldID, turns = deviceTurns, leavingTurns = lastRotation
        let scale = window.backingScaleFactor * max(1, growth)
        pictureScale = scale
        let openSkin = openSkin
        IOSurfaceIncrementUseCount(surface)
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let drawing = Date()
            defer { Log.debug("fold pictures drawn in \(Int(Date().timeIntervalSince(drawing) * 1000)) ms") }
            let leaving = Self.image(of: surface)
            IOSurfaceDecrementUseCount(surface)
            // The display entered is dark, as a real one is until it turns on, until its first live frame
            // lights it up: a frame from the last time it was on would show what the device showed then.
            let openPicture = FoldAnimation.picture(skin: openSkin, screen: closed ? leaving : nil, screenTurns: leavingTurns,
                                                    size: geometry.open, scale: scale)
            let closedPicture = FoldAnimation.picture(skin: closedSkin, screen: closed ? nil : leaving, screenTurns: leavingTurns,
                                                      size: geometry.closed, scale: scale)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.foldID == id, let view = self.deviceView, let window = self.window else { return }
                    view.setSkin(entering)
                    view.freezesFrames = false
                    guard let openPicture, let closedPicture else {
                        self.folding = false
                        self.reshapeWindow(animate: false)
                        return
                    }
                    view.isHidden = true
                    self.foldAnimation?.finish()
                    var animation: FoldAnimation?
                    animation = FoldAnimation(closing: closed, geometry: geometry, open: openPicture, closed: closedPicture,
                                              openAngle: angle, closedCenter: (closedFrom, closedEnd), growth: growth, turns: turns,
                                              over: window) { [weak self] in
                        guard let self, let animation, self.foldAnimation === animation else { return }
                        let end = { [weak self] in
                            guard let self, self.foldAnimation === animation else { return }
                            self.foldEndWaiting = nil
                            self.foldAnimation = nil
                            self.folding = false
                            self.foldStartedAt = nil
                            self.screenOn = nil
                            self.foldEnded(turns: turns, center: landed, angle: closed ? 0 : angle)
                            self.unfoldsTo = closed ? self.deviceCenterOnScreen.map { ($0, center) } : nil
                            animation.finish()
                        }
                        // The display entered lights up in the animation's last picture, which stays until it has
                        // (or a little while, for a device that goes to sleep as it folds), so that the live view
                        // takes over from a lit display.
                        if animation.showsLiveTarget {
                            end()
                        } else {
                            self.foldEndWaiting = end
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                if !animation.hasLiveTarget { end() }
                            }
                        }
                    }
                    self.foldAnimation = animation
                    // The window, and with it the bars, takes the new state's size along with the fold.
                    if let animation { window.setBox(finalBox, duration: FoldAnimation.foldDuration, start: animation.start) }
                }
            }
        }
    }

    /// Whether a frame is all but black, as the first ones of a display the emulator has just switched to are.
    nonisolated private static func isBlank(_ surface: IOSurface) -> Bool {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let base = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
        let width = surface.width, height = surface.height, row = surface.bytesPerRow
        // An 8 × 8 grid of samples is plenty: the status bar alone has bright pixels.
        for y in stride(from: height / 16, to: height, by: max(1, height / 8)) {
            for x in stride(from: width / 16, to: width, by: max(1, width / 8)) {
                let pixel = base + y * row + x * 4
                if pixel[0] > 12 || pixel[1] > 12 || pixel[2] > 12 { return false }
            }
        }
        return true
    }

    /// A 32 × 32 grid of a frame's colours, to tell one picture from another.
    private static func signature(of surface: IOSurface) -> [UInt8] {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let base = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
        let width = surface.width, height = surface.height, row = surface.bytesPerRow
        var samples: [UInt8] = []
        samples.reserveCapacity(32 * 32 * 3)
        for j in 0..<32 {
            for i in 0..<32 {
                let pixel = base + (height * (2 * j + 1) / 64) * row + (width * (2 * i + 1) / 64) * 4
                samples += [pixel[0], pixel[1], pixel[2]]
            }
        }
        return samples
    }

    /// Whether two signatures show different pictures: a few percent of the grid changed, as the icons
    /// coming onto a bare wallpaper do, not just the clock.
    private static func differs(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return true }
        var changed = 0
        for k in stride(from: 0, to: a.count, by: 3)
        where (0..<3).contains(where: { abs(Int(a[k + $0]) - Int(b[k + $0])) > 24 }) {
            changed += 1
        }
        return changed > a.count / 3 / 50
    }

    /// A frame as an image, for the fold animation's pictures; on any thread.
    nonisolated private static func image(of surface: IOSurface) -> CGImage? {
        let image = CIImage(ioSurface: surface)
        return imageContext.createCGImage(image, from: image.extent)
    }

    nonisolated private static let imageContext = CIContext(options: [.cacheIntermediates: false])

    /// Shows the live device again where and as the animation left it: held at the turn the emulator was asked
    /// for, which frames confirm shortly if they have not yet.
    private func foldEnded(turns: Int, center: CGPoint, angle: CGFloat) {
        guard let view = deviceView else { return }
        window?.stopBoxAnimation()
        if turns != deviceTurns {
            deviceTurns = turns
            view.setQuarterTurns(turns, animated: false)
        }
        placeDevice(center: center)
        // Open as the animation left it, then as the posture is now, which may have changed meanwhile.
        if !isClosed {
            view.setFold(angle, hinge: openSkin.display.midX, animated: false)
            if openAngle != angle { view.setFold(openAngle, hinge: openSkin.display.midX, animated: true) }
        }
        view.isHidden = false
        if lastRotation != deviceTurns { deviceTurned(to: lastRotation) }
    }

    /// Where a device of `device` points centred at `center` ends up once its window is kept on `screen`.
    private func fittedCenter(device: CGSize, center: CGPoint, on screen: NSScreen?) -> CGPoint {
        let box = DeviceShellView.boxSize(device: device, sideRoom: sideRoom)
        let frame = CGRect(x: center.x - box.width / 2, y: center.y - device.height / 2 - DeviceShellView.bottomRoom,
                           width: box.width, height: box.height)
        let fitted = DeviceWindow.fitted(frame, on: screen)
        return CGPoint(x: center.x + fitted.minX - frame.minX, y: center.y + fitted.minY - frame.minY)
    }

    /// While folding, and after until the animation ends, the first settled live frame of the state being
    /// entered lights up its dark display in the animation; drawn elsewhere, like the pictures, so the
    /// window's resizing is not held up.
    private func showLiveFold(folded: Bool) {
        guard let animation = foldAnimation, !animation.hasLiveTarget, !liveTargetDrawing, animation.closing == folded,
              let surface = lastSurface, !Self.isBlank(surface), liveFrameSettled(surface), let view = deviceView else { return }
        liveTargetDrawing = true
        let skin = folded ? closedSkin ?? openSkin : openSkin
        let size = view.size(forQuarterTurns: 0, skin: skin, scale: view.scale)
        let scale = pictureScale, turns = lastRotation
        IOSurfaceIncrementUseCount(surface)
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let screen = Self.image(of: surface)
            IOSurfaceDecrementUseCount(surface)
            let picture = screen.flatMap { FoldAnimation.picture(skin: skin, screen: $0, screenTurns: turns, size: size, scale: scale)?.screen }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.liveTargetDrawing = false
                    guard let picture, let current = self?.foldAnimation, current === animation else { return }
                    animation.showLiveTarget(picture) { self?.foldEndWaiting?() }
                }
            }
        }
    }

    /// The device's centre on screen.
    private var deviceCenterOnScreen: CGPoint? {
        guard let window, let shell else { return nil }
        let frame = window.convertToScreen(shell.convert(shell.deviceFrame, to: nil))
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    /// Moves and sizes the window so the device's centre is at `center` (screen coordinates), keeping it on screen.
    private func placeDevice(center: CGPoint) {
        guard let window, let view = deviceView else { return }
        let screen = window.screen ?? NSScreen.main
        let scale = shownScale(turns: deviceTurns, on: screen)
        if scale != view.scale {
            view.setLiveScale(scale)
            view.commitScale()
        }
        window.setBox(boxFrame(device: view.size(forQuarterTurns: deviceTurns), center: center, on: screen), display: true)
        shell?.needsLayout = true
        commitSize()
    }

    /// The box for a device of `device` points centred at `center`, kept on `screen`.
    private func boxFrame(device: CGSize, center: CGPoint, on screen: NSScreen?) -> CGRect {
        let box = DeviceShellView.boxSize(device: device, sideRoom: sideRoom)
        // The device sits `bottomRoom` above the box's bottom edge, centred across it.
        let frame = CGRect(x: (center.x - box.width / 2).rounded(), y: (center.y - device.height / 2 - DeviceShellView.bottomRoom).rounded(),
                           width: box.width, height: box.height)
        return DeviceWindow.fitted(frame, on: screen)
    }

    // MARK: - Screenshot

    private func takeScreenshot() {
        if let physical {
            deviceView?.flash()
            physical.store?.screenshot(physical.id) { [weak self] result in
                switch result {
                case let .success(url): self?.showToast("截图已存到桌面", url: url)
                case let .failure(error): self?.showToast("截图失败：\(error.localizedDescription)", url: nil)
                }
            }
            return
        }
        guard let client else { return }
        deviceView?.flash()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH.mm.ss"
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
        let url = desktop.appendingPathComponent("\(avd.id)_\(formatter.string(from: Date())).png")
        Task { [weak self] in
            do {
                try await client.screenshotPNG().write(to: url)
                Log.info("screenshot saved to \(url.path)")
                self?.chrome?.showToast("截图已存到桌面") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            } catch {
                Log.error("screenshot failed: \(error)")
            }
        }
    }

    // MARK: - Recording

    /// Starts or stops recording the device's screen, with its sound when this app plays it, to an MP4 on
    /// the Desktop. The video is as large as the frames the window is shown (on a Retina screen, its pixels).
    private func toggleRecording() {
        if recordingSince != nil {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        guard client != nil, state == .booting || state == .running else { return }
        let url = ScreenRecorder.desktopURL(name: avd.id, extension: "mp4")
        recorder.start(url: url, withAudio: audio != nil, folded: closedSkin == nil ? nil : isClosed)
        if let lastSurface { recorder.append(lastSurface) }
        recordingSince = Date()
        chrome?.setRecording(since: recordingSince)
        Log.info("recording \(avd.id) to \(url.path)")
    }

    /// Stops the recording, if one runs, and says where the file went once it is complete.
    private func stopRecording() {
        guard let box = recorder.stop() else { return }
        recordingSince = nil
        chrome?.setRecording(since: nil)
        savingRecording = Task { [weak self] in
            let saved = await box.finish()
            Log.info(saved ? "recording saved to \(box.url.path)" : "recording had no frames; nothing saved")
            self?.showToast(saved ? "录屏已存到桌面，点按在访达中显示" : "录屏没有内容，没有保存", url: saved ? box.url : nil)
        }
    }

    // MARK: - Physical device

    /// Shows the stream's frames, plays its sound and offers its options in the "More" popover.
    private func connect(to stream: ScrcpyStream) {
        guard let physical else { return }
        physical.stream = stream
        let key = AnyHashable(ObjectIdentifier(self))
        stream.addFrameSink(key) { [weak self] frame, _ in
            // Core Video buffers are safe to hand between threads.
            nonisolated(unsafe) let frame = frame
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.showPhysicalFrame(frame) } }
        }
        let player = audio ?? DeviceAudio()
        audio = player
        stream.addAudioSink(key) { samples, _ in player.play(samples) }
        if let store = physical.store {
            let controls = physical.controls ?? PhysicalControls(id: physical.id, name: avd.name, info: physical.info,
                                                                  isWireless: physical.isWireless, store: store)
            physical.controls = controls
            chrome?.panel = { AnyView(PhysicalMorePanel(controls: controls)) }
        }
        let view = deviceView
        view?.onScroll = { [weak self] point, dx, dy, precise in
            guard let self, let video = self.videoPoint(point) else { return }
            // A trackpad reports points, a wheel lines; scrcpy wants wheel ticks.
            let factor = precise ? 0.08 : 1
            self.physical?.stream.injectScroll(at: video, horizontal: -dx * factor, vertical: dy * factor)
        }
        view?.onPaste = { [weak self] in
            guard let text = NSPasteboard.general.string(forType: .string) else { return }
            self?.physical?.stream.setClipboard(text, paste: true)
        }
        view?.onDropFiles = { [weak self] urls in
            guard let physical = self?.physical else { return }
            physical.store?.send(urls, to: physical.id)
            self?.showToast(Adb.sendingMessage(urls), url: nil)
        }
        physicalStreamChanged(stream.state)
    }

    /// The store started a new stream for this window (the device came back over another connection).
    func physicalStreamReplaced(_ stream: ScrcpyStream) {
        physical?.stream.removeSinks(AnyHashable(ObjectIdentifier(self)))
        connect(to: stream)
    }

    func physicalStreamChanged(_ streamState: ScrcpyStream.State) {
        switch streamState {
        case .connecting:
            if lastSurface != nil { chrome?.showOverlay("正在重新连接…") }
        case .streaming:
            chrome?.showOverlay(nil)
            chrome?.setReady(true)
            if state == .booting { state = .running }
        case let .ended(message):
            guard state != .stopped else { return }
            let device = physical?.store?.device(physical?.id ?? "")
            let reconnects = device?.wasDisconnected == true
                ? "在设备管理器里点“重新连接”，会自动继续。" : "重新插上数据线，或回到同一个 Wi-Fi，会自动继续。"
            chrome?.showOverlay(message == nil || device?.isOnline == false
                                ? "设备已断开\n\(reconnects)" : "投屏中断了\n\(message ?? "")")
        }
    }

    func physicalVideoSizeChanged(_ size: CGSize) {
        Log.debug("video is now \(Int(size.width)) × \(Int(size.height))")
        physical?.rotationChecked = false
    }

    func physicalAudioChanged(_ available: Bool) {
        physical?.controls?.audioAvailable = available
    }

    /// The device refused an input event: the window says what to turn on, from now on at each touch.
    func physicalInputRefused() {
        guard let physical else { return }
        physical.inputBlocked = true
        physical.lastInputWarning = .distantPast
        warnIfInputBlocked()
    }

    func setRecording(since start: Date?) {
        chrome?.setRecording(since: start)
    }

    /// Files dropped on an emulator: APKs are installed, other files go to its Download folder.
    private func sendFiles(_ urls: [URL]) {
        guard state == .running, let serial else {
            return showToast("设备启动完成后才能安装或传文件", url: nil)
        }
        showToast(Adb.sendingMessage(urls), url: nil)
        let name = avd.name
        Task { @MainActor [weak self] in
            let (text, failures) = await Adb.send(urls, serial: serial)
            self?.showToast(text, url: nil)
            guard !failures.isEmpty else { return }
            let alert = NSAlert()
            alert.messageText = "有文件没能传到“\(name)”"
            alert.informativeText = failures.joined(separator: "\n")
            if let window = self?.window { alert.beginSheetModal(for: window, completionHandler: nil) } else { alert.runModal() }
        }
    }

    func showToast(_ text: String, url: URL?) {
        chrome?.showToast(text) {
            if let url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
    }

    /// A decoded frame, upright as the device shows it. Its shape tells whether the device is held the way
    /// its display is long or across; which way round it is held, adb tells.
    private func showPhysicalFrame(_ frame: CVPixelBuffer) {
        guard state != .stopped, let view = deviceView, let surface = CVPixelBufferGetIOSurface(frame)?.takeUnretainedValue() else { return }
        heldFrames.append(frame)
        if heldFrames.count > 3 { heldFrames.removeFirst() }
        let width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame)
        let natural = openSkin.display.size
        let across = width != height && (width > height) != (natural.width > natural.height)
        var turns = deviceTurns
        if across != (turns % 2 == 1) {
            turns = across ? 1 : 0
            refinePhysicalRotation(across: across)
        } else if physical?.rotationChecked == false {
            // A window opened the way it was last held, or a new session: which way round is not known yet.
            refinePhysicalRotation(across: across)
        }
        lastSurface = surface
        lastRotation = turns
        view.show(frame: surface, rotation: turns)
        deviceTurned(to: turns)
    }

    /// Asks the device which way round it is held (90° or 270°, upright or upside down), which the frames'
    /// shape does not say.
    private func refinePhysicalRotation(across: Bool) {
        guard let physical else { return }
        physical.rotationChecked = true
        let serial = physical.stream.serial
        Task { [weak self] in
            // The main display's viewport (newer Android), or the touchscreen's orientation (older).
            let command = "dumpsys input | grep -E 'displayId=0,|SurfaceOrientation' | grep -m1 -o -E 'orientation=[0-3]|SurfaceOrientation: [0-3]'"
            guard let output = try? await Adb.shell(command, serial: serial),
                  let range = output.range(of: #"(SurfaceOrientation: |orientation=)([0-3])"#, options: .regularExpression),
                  let turns = output[range].last?.wholeNumberValue else { return }
            guard let self, (turns % 2 == 1) == across, self.lastRotation % 2 == turns % 2, self.lastRotation != turns else { return }
            Log.debug("device reports rotation \(turns)")
            self.lastRotation = turns
            if let surface = self.lastSurface { self.deviceView?.show(frame: surface, rotation: turns) }
            self.deviceTurned(to: turns)
        }
    }

    private func physicalTouch(_ point: CGPoint, pressed: Bool) {
        guard let physical, let video = videoPoint(point) else { return }
        let stream = physical.stream
        let action: ScrcpyStream.TouchAction = !pressed ? .up : physical.touching ? .move : .down
        if action != .move { Log.debug("touch \(action) at \(Int(video.x)),\(Int(video.y)) of \(stream.videoSize)") }
        if action == .down { warnIfInputBlocked() }
        // ⌥-drag pinches: a second finger mirrors the first about the screen's centre.
        if action == .down { physical.pinching = NSEvent.modifierFlags.contains(.option) }
        physical.touching = pressed
        stream.injectTouch(action, at: video)
        if physical.pinching {
            let size = stream.videoSize
            stream.injectTouch(action, pointer: ScrcpyStream.virtualFingerPointer,
                               at: CGPoint(x: size.width - 1 - video.x, y: size.height - 1 - video.y))
        }
    }

    /// A point on the display in its natural orientation's pixels (as the view reports touches), in the pixels
    /// of the video as the device now shows it.
    private func videoPoint(_ point: CGPoint) -> CGPoint? {
        guard let video = physical?.stream.videoSize, video.width > 0 else { return nil }
        let w = openSkin.display.width, h = openSkin.display.height
        let logical: CGPoint
        let size: CGSize
        switch (lastRotation % 4 + 4) % 4 {
        case 1: (logical, size) = (CGPoint(x: point.y, y: w - point.x), CGSize(width: h, height: w))
        case 2: (logical, size) = (CGPoint(x: w - point.x, y: h - point.y), CGSize(width: w, height: h))
        case 3: (logical, size) = (CGPoint(x: h - point.y, y: point.x), CGSize(width: h, height: w))
        default: (logical, size) = (point, CGSize(width: w, height: h))
        }
        return CGPoint(x: min(max(logical.x * video.width / size.width, 0), video.width - 1),
                       y: min(max(logical.y * video.height / size.height, 0), video.height - 1))
    }

    /// On a Xiaomi device whose developer options block input from adb, says what to turn on; it is read
    /// again each time, so the warning stops once the setting is on (MIUI; HyperOS 2 does not set it).
    private func warnIfInputBlocked() {
        guard let physical, physical.inputBlocked, Date().timeIntervalSince(physical.lastInputWarning) > 8 else { return }
        physical.lastInputWarning = Date()
        let serial = physical.stream.serial
        Task { [weak self] in
            let value = try? await Adb.shell("getprop persist.security.adbinput", serial: serial)
            guard let self, let physical = self.physical else { return }
            if value?.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
                physical.inputBlocked = false
            } else {
                self.chrome?.showToast("这台手机不接受电脑的操作：在开发者选项里打开“USB 调试（安全设置）”") {}
            }
        }
    }

    private func physicalKey(_ output: KeyMapping.Output) {
        warnIfInputBlocked()
        switch output {
        case let .key(key):
            if let code = AndroidKey.code(for: key) { tapKey(code) } else { type(key) }
        case let .text(text):
            type(text)
        }
    }

    /// Text the device's keyboard can type goes as keys; anything else (Chinese, emoji) is pasted.
    private func type(_ text: String) {
        guard let stream = physical?.stream else { return }
        if text.allSatisfy(\.isASCII) { stream.injectText(text) } else { stream.setClipboard(text, paste: true) }
    }

    private func tapKey(_ code: Int32) {
        physical?.stream.injectKey(code, action: .down)
        physical?.stream.injectKey(code, action: .up)
    }

    private func fail(_ error: Error) {
        Log.error("\(avd.id): \(error)")
        let alert = NSAlert()
        alert.messageText = "“\(avd.name)”出错了"
        alert.informativeText = "\(error)"
        alert.runModal()
        close()
    }
}

/// What a physical device's window needs of its stream and of the store that owns it.
@MainActor
final class PhysicalLink {
    let id: String
    var stream: ScrcpyStream
    weak var store: PhysicalDeviceStore?
    let info: DeviceInfo
    let isWireless: Bool
    var controls: PhysicalControls?
    /// The device refuses input from adb (see `DeviceInfo.inputBlocked`), and when that was last said.
    var inputBlocked: Bool
    var lastInputWarning = Date.distantPast
    /// A finger is down on the screen; with ⌥ held as it went down, a pinch.
    var touching = false
    var pinching = false
    /// Whether the device was asked which way round it is held since the video last changed size.
    var rotationChecked = false

    init(id: String, stream: ScrcpyStream, store: PhysicalDeviceStore, info: DeviceInfo, isWireless: Bool) {
        self.id = id
        self.stream = stream
        self.store = store
        self.info = info
        self.isWireless = isWireless
        inputBlocked = info.inputBlocked || store.inputRefused.contains(id)
    }
}

/// A running device's latest frame as the device manager's preview shows it.
struct DeviceThumbnail {
    /// Upright for the viewer, like the frames.
    let screen: CGImage
    /// Counterclockwise quarter turns the device is held at.
    let quarterTurns: Int
    /// The skin shown instead of the AVD's own, e.g. a foldable's closed one.
    let skinFolder: URL?
}

/// A menu item that runs a closure, for menus whose items are built from data.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, keyEquivalent: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: keyEquivalent)
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func run() { handler() }
}

/// Logs the frame rate every few seconds so streaming throughput is visible in the terminal.
private final class FrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    /// Frames the emulator produced but never sent, judging by gaps in `seq`.
    private var skipped = 0
    /// Frames received while every surface was still on screen.
    private var dropped = 0
    private var lastSeq: UInt32?
    private var windowStart = Date()
    private var lastShape: (width: Int, height: Int, rotation: Int)?

    /// Logs each change of the frames' size or reported rotation.
    func noteShape(_ frame: RawFrame) {
        lock.lock()
        defer { lock.unlock() }
        let shape = (width: frame.width, height: frame.height, rotation: frame.rotation)
        guard lastShape.map({ $0 != shape }) ?? true else { return }
        lastShape = shape
        Log.debug("frames now \(frame.width)x\(frame.height), rotation \(frame.rotation)")
    }

    func tick(_ frame: RawFrame, shown: Bool) {
        lock.lock()
        defer { lock.unlock() }
        frames += 1
        if let lastSeq, frame.seq > lastSeq + 1 { skipped += Int(frame.seq - lastSeq - 1) }
        lastSeq = frame.seq
        if !shown { dropped += 1 }
        let elapsed = Date().timeIntervalSince(windowStart)
        if elapsed >= 5 {
            let latency = Date().timeIntervalSince1970 * 1000 - Double(frame.timestampUs) / 1000
            Log.debug(String(
                format: "%.1f fps at %dx%d, %d skipped by emulator, %d dropped, latency %.0f ms",
                Double(frames) / elapsed, frame.width, frame.height, skipped, dropped, latency
            ))
            frames = 0
            skipped = 0
            dropped = 0
            windowStart = Date()
        }
    }
}
