import CGtk
import Foundation
import Observation

/// The device manager: this computer's emulators and those of other computers on the left, the chosen one on the right.
@MainActor
final class MainWindow {
    let manager: DeviceManager
    var peers: PeerStore { manager.peers }
    let window: Widget
    private let application: UnsafeMutablePointer<AdwApplication>
    /// The devices shown, by their ids.
    private var mirrors: [String: DeviceWindow] = [:]
    /// What was last seen of the devices' screens.
    var thumbnails: [String: Texture] = [:]
    private let toasts = adw_toast_overlay_new()!
    private let sidebar = gtk_list_box_new()!
    private let content = Gtk.vertical(22)
    private let title = adw_window_title_new("", "")!

    /// Observed, as what is shown is followed for the chosen row only.
    @Observable
    final class Choice {
        /// An AVD's id, a computer's tag, or a device's id.
        var tag: String? { didSet { now = tag } }
        /// The same, for what need not run again when it changes.
        @ObservationIgnored private(set) var now: String?
        var filter = ""
    }
    let choice = Choice()

    /// Which devices have a window, and which are recorded.
    @Observable
    final class Shown {
        var windows: Set<String> = []
        var recording: Set<String> = []
        /// The emulators that commands started, by AVD.
        var launched: [String: Launch] = [:]
    }
    let shown = Shown()
    /// The AVDs that commands found running and only showed.
    var visited: Set<String> = []
    /// How many commands wait for an emulator to stop first.
    var waiting = 0
    static let phoneHelp = "phone-help"
    /// The sidebar's rows, in order; nil for headings.
    private var rows: [String?] = []
    private var question: Widget?
    private var pairingDialog: (dialog: Widget, box: Widget)?

    init(application: UnsafeMutablePointer<AdwApplication>, manager: DeviceManager) {
        self.manager = manager
        self.application = application
        window = adw_application_window_new(es_gtk_application(application))!
        gtk_window_set_title(es_window(window), "Emulator Shell")
        gtk_window_set_default_size(es_window(window), 1120, 720)
        gtk_widget_set_size_request(window, 820, 480)
        build()
        // Closed, it takes the app and the devices' windows with it, and the emulators stay; but the app remains for
        // devices that commands opened.
        gtk_window_set_hide_on_close(es_window(window), 1)
        Gtk.on(window, "hide") { App.shared.quitIfUnused() }
        Gtk.follow { [weak self] in self?.followLaunches() }
        Gtk.follow { [weak self] in self?.fillSidebar() }
        Gtk.follow { [weak self] in if let self { self.select(self.choice.tag) } }
        Gtk.follow { [weak self] in self?.fillContent() }
        Gtk.follow { [weak self] in self?.showPairing() }
        Gtk.follow { [weak self] in self?.showError() }
        Gtk.follow { [weak self] in
            guard let self, let toast = self.manager.phones.toast else { return }
            Self.show(toast.text, toast.url, in: self.toasts, over: self.window)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.manager.phones.toast = nil } }
        }
        // The user may have installed or moved an SDK or Java meanwhile.
        Gtk.on(window, "notify::is-active", argument: { [weak self] _ in
            if let self, gtk_window_is_active(es_window(self.window)) != 0 { self.manager.refreshEnvironment() }
        })
        manager.phones.onCloseSession = { [weak self] in self?.mirrors[$0]?.dismiss() }
        peers.onIncoming = { [weak self] in self?.ask($0) }
    }

    func present() { gtk_window_present(es_window(window)) }
    var isPresented: Bool { gtk_widget_get_visible(window) != 0 }

    private func build() {
        gtk_widget_add_css_class(sidebar, "navigation-sidebar")
        Gtk.on(sidebar, "row-selected", argument: { [weak self] row in
            guard let self, let row else { return }
            let index = Int(gtk_list_box_row_get_index(es_row(row)))
            guard self.rows.indices.contains(index), let tag = self.rows[index], tag != self.choice.tag else { return }
            self.manager.note = nil
            self.choice.tag = tag
        })
        let left = adw_toolbar_view_new()!, leftHeader = adw_header_bar_new()!
        adw_header_bar_set_title_widget(es_header(leftHeader), adw_window_title_new("Emulator Shell", ""))
        let add = gtk_button_new_from_icon_name("list-add-symbolic")!
        gtk_widget_set_tooltip_text(add, "新建模拟器")
        Gtk.on(add, "clicked") { [weak self] in self?.newAvd() }
        adw_header_bar_pack_start(es_header(leftHeader), add)
        adw_header_bar_pack_end(es_header(leftHeader), Gtk.menuButton("open-menu-symbolic", "菜单", [
            .init("通过 Wi-Fi 配对手机…") { [weak self] in self?.showPhonePairing() }, .init("Android SDK…") { [weak self] in self?.showSdks() },
            .init("让 Android Studio 等工具使用 Emulator Shell…") { [weak self] in self?.showForwarder() },
        ]))
        adw_toolbar_view_add_top_bar(es_toolbar(left), leftHeader)
        adw_toolbar_view_set_content(es_toolbar(left), Gtk.scrolled(sidebar))
        let filter = gtk_search_entry_new()!
        gtk_search_entry_set_placeholder_text(es_search(filter), "筛选")
        Gtk.margins(filter, 6)
        gtk_widget_set_hexpand(filter, 1)
        Gtk.on(filter, "search-changed") { [weak self] in self?.choice.filter = Gtk.text(filter).trimmingCharacters(in: .whitespaces) }
        adw_toolbar_view_add_bottom_bar(es_toolbar(left), filter)

        let right = adw_toolbar_view_new()!, rightHeader = adw_header_bar_new()!
        adw_header_bar_set_title_widget(es_header(rightHeader), title)
        for (icon, name, run) in [
            ("folder-download-symbolic", "系统镜像", { $0.showImages() }), ("network-server-symbolic", "其他电脑", { $0.showPeers() }),
            ("network-wireless-symbolic", "Wi-Fi 配对", { $0.showPhonePairing() }),
        ] as [(String, String, (MainWindow) -> Void)] {
            let button = gtk_button_new()!
            adw_button_content_set_icon_name(es_button_content(button), icon)
            adw_button_content_set_label(es_button_content(button), name)
            Gtk.on(button, "clicked") { [weak self] in if let self { run(self) } }
            adw_header_bar_pack_end(es_header(rightHeader), button)
        }
        adw_toolbar_view_add_top_bar(es_toolbar(right), rightHeader)
        Gtk.margins(content, 28)
        let clamp = adw_clamp_new()!
        es_clamp_width(clamp, 900)
        es_clamp_set_child(clamp, content)
        adw_toolbar_view_set_content(es_toolbar(right), Gtk.scrolled(clamp))

        let split = adw_navigation_split_view_new()!
        es_split_set(split, adw_navigation_page_new(left, "设备"), adw_navigation_page_new(right, "详情"))
        es_toast_set_child(toasts, split)
        adw_application_window_set_content(es_adw_window(window), toasts)
    }

    // MARK: - Sidebar

    private func fillSidebar() {
        gtk_list_box_remove_all(es_list(sidebar))
        rows = []
        func matches(_ name: String) -> Bool { choice.filter.isEmpty || name.localizedCaseInsensitiveContains(choice.filter) }
        func heading(_ text: String) {
            let label = Gtk.label(text, "caption-heading", "dim-label"), row = gtk_list_box_row_new()!
            gtk_widget_set_margin_top(label, 8)
            gtk_list_box_row_set_child(es_row(row), label)
            gtk_list_box_row_set_selectable(es_row(row), 0)
            gtk_list_box_row_set_activatable(es_row(row), 0)
            gtk_list_box_append(es_list(sidebar), row)
            rows.append(nil)
        }
        func add(_ tag: String, _ icon: String, _ name: String, _ detail: String, dot: String?, _ menu: @escaping @MainActor () -> [Gtk.Item?]) {
            let text = Gtk.vertical(2, [Gtk.label(name)] + (detail.isEmpty ? [] : [Gtk.label(detail, "caption", "dim-label")]))
            gtk_widget_set_hexpand(text, 1)
            let line = Gtk.horizontal(12, [gtk_image_new_from_icon_name(icon), text] + (dot.map { [Gtk.label("●", "caption", $0)] } ?? []))
            gtk_widget_set_margin_top(line, 4)
            gtk_widget_set_margin_bottom(line, 4)
            // Not in the list itself: GTK would empty a list with an open menu forever.
            Gtk.contextMenu(line, in: gtk_widget_get_parent(sidebar)!, menu)
            gtk_list_box_append(es_list(sidebar), line)
            rows.append(tag)
        }
        let phones = manager.phones.ownDevices.filter { matches($0.name) }
        if !phones.isEmpty || !manager.phones.adbInstalled { heading("物理设备") }
        for phone in phones {
            let recording = shown.recording.contains(phone.id)
            add(phone.id, phone.info?.isTablet == true ? "tablet-symbolic" : "phone-symbolic", phone.name, recording ? "正在录屏" : phone.brief,
                dot: recording ? "error" : phone.state == .online ? "success" : phone.state == .offline ? nil : "warning") { [weak self] in self?.actions(phone, start: true) ?? [] }
        }
        if !manager.phones.adbInstalled {
            add(Self.phoneHelp, "phone-symbolic", "连接 Android 设备…", manager.showsOnboarding ? "需要 Android SDK" : "需要安装 Platform-Tools", dot: nil) { [] }
        }
        for category in DeviceCategory.allCases {
            let avds = manager.avds.filter { manager.category(of: $0) == category && matches($0.name) }
            if !avds.isEmpty { heading(category.title) }
            for avd in avds {
                let status = manager.status(of: avd)
                add(avd.id, category.icon, avd.name, Self.brief(status) ?? manager.image(of: avd)?.apiLabel ?? "系统镜像缺失", dot: Self.colour(status, manager.bootProblems[avd.id])) {
                    [weak self] in self?.actions(avd, start: true) ?? []
                }
            }
        }
        for link in peers.links {
            heading(link.known.name)
            add(link.tag, "network-server-symbolic", link.brief, "", dot: link.colour) { [weak self] in self?.actions(link) ?? [] }
            for avd in link.avds where matches(avd.name) {
                let connected = isConnected(avd, link)
                add(link.deviceId(avd.id), avd.deviceCategory.icon, avd.name, connected ? "已连接" : link.activity(avd) ?? (avd.api.isEmpty ? "已停止" : avd.api),
                    dot: link.state != .online || avd.state == .stopped ? nil : connected ? "success" : "warning") { [weak self] in self?.actions(avd, link) ?? [] }
            }
        }
        if choice.now == nil || !(rows.contains(choice.now) || !choice.filter.isEmpty) {
            let first = manager.phones.ownDevices.first?.id ?? (manager.avds.isEmpty ? nil : rows.first { $0 != nil && $0 != Self.phoneHelp } ?? nil)
            if choice.now != first { choice.tag = first }
        }
        select(choice.now)
    }

    private func select(_ tag: String?) {
        guard tag != nil, let index = rows.firstIndex(of: tag), let row = gtk_list_box_get_row_at_index(es_list(sidebar), Int32(index)),
              gtk_list_box_get_selected_row(es_list(sidebar)) != row else { return }
        gtk_list_box_select_row(es_list(sidebar), row)
    }

    static func brief(_ status: DeviceManager.Status) -> String? {
        switch status {
        case .stopped: nil
        case .booting: "正在启动…"
        case .stopping: "正在停止…"
        case .running, .external: "正在运行"
        }
    }

    static func colour(_ status: DeviceManager.Status, _ problem: String?) -> String? {
        switch status {
        case .stopped: nil
        case .booting, .stopping: "warning"
        case .running, .external: problem == nil ? "success" : "warning"
        }
    }

    func isConnected(_ avd: PeerAvd, _ link: PeerLink) -> Bool {
        guard link.state == .online, avd.state == .running, let serial = manager.phones.serial(ofRemote: link.deviceId(avd.id)) else { return false }
        return manager.phones.adbState(of: serial) == "device"
    }

    // MARK: - Content

    private func fillContent() {
        Gtk.empty(content)
        let (heading, widgets) = page()
        es_title_set(title, heading, "")
        for widget in widgets { gtk_box_append(es_box(content), widget) }
    }

    private func page() -> (String, [Widget]) {
        if let link = peers.link(tag: choice.tag) { return (link.known.name, detail(link)) }
        if let (link, avd) = peers.emulator(tag: choice.tag) { return (avd.name, detail(avd, link)) }
        if manager.showsOnboarding { return ("Android SDK", onboarding()) }
        if let phone = manager.phones.ownDevices.first(where: { $0.id == choice.tag }) {
            _ = (shown.windows, shown.recording)
            return (phone.name, detail(phone))
        }
        if choice.tag == Self.phoneHelp { return ("物理设备", adbMissing()) }
        if let avd = manager.avds.first(where: { $0.id == choice.tag }) { return (avd.name, detail(avd)) }
        guard manager.avds.isEmpty else { return ("设备", [Gtk.blank("phone-symbolic", "选择一个模拟器查看详情", "", [])]) }
        return ("设备", [Gtk.blank("phone-symbolic", "还没有模拟器", "新建一个模拟器，选择设备类型和系统镜像即可开始。",
                                  [Gtk.button("新建模拟器", "suggested-action", "pill") { [weak self] in self?.newAvd() }])])
    }

    // MARK: - Devices' windows

    func start(_ avd: Avd, coldBoot: Bool = false) {
        if manager.start(avd, coldBoot: coldBoot) { mirror(avd) }
    }

    /// Shows a running emulator, or says that it hangs.
    func open(_ avd: Avd) {
        guard let emulator = manager.running(avd.id) else { return mirror(avd) }
        Task { [weak self] in
            guard await emulator.isStuck() else { return self?.mirror(avd) ?? () }
            self?.confirm("“\(avd.name)”没有响应", DeviceManager.stuckWarning, "强制结束") { self?.manager.forceStop(avd) }
        }
    }

    func start(_ avd: PeerAvd, _ link: PeerLink, coldBoot: Bool = false) {
        link.start(avd, coldBoot: coldBoot)
        mirror(avd, link)
    }

    func mirror(_ avd: Avd) {
        let manager = self.manager
        show(MirrorTarget(id: "local:\(avd.id)", name: avd.name,
                          phase: {
                              switch manager.status(of: avd) {
                              case .stopping: .stopping
                              case .running, .external: .running
                              case .booting: .starting
                              case .stopped: manager.isRestarting(avd.id) ? .starting : .stopped
                              }
                          },
                          serial: { manager.running(avd.id)?.serial }, problem: { manager.bootProblems[avd.id] },
                          frames: { SkinStore.shared.loadAll(avd, then: $0) }, category: manager.category(of: avd),
                          emulator: LocalEmulator(avd, running: { manager.running(avd.id) }, restart: { manager.restart(avd) },
                                                  ownSound: { manager.choosesAudio(avd.id) })))
    }

    func mirror(_ avd: PeerAvd, _ link: PeerLink) {
        let phones = manager.phones, id = link.deviceId(avd.id)
        func now() -> PeerAvd? { link.avds.first { $0.id == avd.id } }
        show(MirrorTarget(id: id, name: "\(avd.name) · \(link.known.name)", phase: {
            guard link.state == .online else { return .unreachable }
            return switch now()?.state {
            case .booting: .starting
            case .running: .running
            case .stopping: .stopping
            default: .stopped
            }
        }, serial: { phones.serial(ofRemote: id) }, problem: { now().flatMap { $0.failure.isEmpty ? nil : $0.failure } }, frames: { done in
            SkinStore.shared.loadAll(avd.model.avd(id: id, name: avd.name), then: done)
        }, category: avd.deviceCategory))
    }

    @discardableResult
    func mirror(_ device: PhysicalDevice) -> DeviceWindow {
        let phones = manager.phones, id = device.id, info = device.info ?? DeviceInfo()
        let size = CGSize(width: max(info.width, 1), height: max(info.height, 1))
        return show(MirrorTarget(id: id, name: device.name, phase: {
            switch phones.device(id)?.state {
            case .online: .running
            case .connecting, .unauthorized: .starting
            default: .unreachable
            }
        }, serial: { phones.device(id)?.serial }, problem: { phones.device(id)?.state == .unauthorized ? "请在手机上允许 USB 调试。" : nil },
           frames: { done in SkinStore.shared.load(size) { done([$0]) } }, category: info.isTablet ? .tablet : .phone, physical: true))
    }

    @discardableResult
    private func show(_ target: MirrorTarget) -> DeviceWindow {
        if let open = mirrors[target.id] { open.present(); return open }
        let id = target.id
        let mirror = DeviceWindow(application: application, target: target, phones: manager.phones) { [weak self] in
            self?.mirrors[id] = nil
            self?.shown.windows.remove(id)
            self?.left(id)
        }
        mirror.onRecording = { [weak self] in if $0 { self?.shown.recording.insert(id) } else { self?.shown.recording.remove(id) } }
        mirrors[id] = mirror
        shown.windows.insert(id)
        mirror.present()
        return mirror
    }

    /// Tells of something done, with a button that shows the file it made.
    @discardableResult
    static func show(_ text: String, _ file: URL?, in overlay: Widget, over window: Widget) -> UnsafeMutableRawPointer? {
        guard let toast = es_toast_new(text, file == nil ? nil : "打开所在文件夹") else { return nil }
        if let file {
            let alive = Gtk.alive(window)
            Gtk.on(UnsafeMutableRawPointer(toast), "button-clicked") { if alive.is { es_show_folder(window, file.path) } }
        }
        es_toast(overlay, toast)
        return UnsafeMutableRawPointer(toast)
    }

    func finishRecordings() { mirrors.values.forEach { $0.finishRecording() } }

    /// The window of a device, if it has one.
    func mirror(of id: String) -> DeviceWindow? { mirrors[id] }

    // MARK: - Dialogs

    @discardableResult
    func alert(_ heading: String, _ body: String, _ answers: [(id: String, title: String, look: AdwResponseAppearance)],
               extra: Widget? = nil, then done: @escaping @MainActor (String) -> Void) -> Widget {
        // Only a device a command opened may be there.
        if !isPresented { present() }
        return Self.alert(over: window, heading, body, answers, extra: extra, then: done)
    }

    @discardableResult
    static func alert(over window: Widget, _ heading: String, _ body: String, _ answers: [(id: String, title: String, look: AdwResponseAppearance)],
                      extra: Widget? = nil, then done: @escaping @MainActor (String) -> Void) -> Widget {
        let dialog = es_alert_new(heading, body)!
        for answer in answers {
            es_alert_add(dialog, answer.id, answer.title)
            adw_alert_dialog_set_response_appearance(es_alert(dialog), answer.id, answer.look)
        }
        adw_alert_dialog_set_close_response(es_alert(dialog), "close")
        if let extra { adw_alert_dialog_set_extra_child(es_alert(dialog), extra) }
        Gtk.on(dialog, "response", argument: { answer in
            done(answer.map { String(cString: $0.assumingMemoryBound(to: CChar.self)) } ?? "close")
        })
        Gtk.present(dialog, over: window)
        return dialog
    }

    func confirm(_ heading: String, _ body: String, _ action: String, then run: @escaping @MainActor () -> Void) {
        alert(heading, body, [("close", "取消", ADW_RESPONSE_DEFAULT), ("yes", action, ADW_RESPONSE_DESTRUCTIVE)]) { if $0 == "yes" { run() } }
    }

    private func showError() {
        guard let message = manager.errorMessage else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.manager.errorMessage = nil } }
        alert("操作没有完成", message, [("close", "好", ADW_RESPONSE_DEFAULT)]) { _ in }
    }

    /// Another computer asks to pair with this one.
    private func ask(_ request: PeerPairingRequest?) {
        if let question { self.question = nil; adw_dialog_force_close(es_dialog(question)) }
        guard let request else { return }
        present()
        question = alert("“\(request.name)”想和这台电脑配对",
                         "只在那台电脑上显示同一组数字时才允许。允许后，它可以新建、启动、操作和删除这台电脑上的模拟器。",
                         [("close", "不允许", ADW_RESPONSE_DEFAULT), ("yes", "允许", ADW_RESPONSE_SUGGESTED)],
                         extra: Gtk.label(Self.spaced(request.digits), "title-1", "numeric", centered: true)) { [weak self] answer in
            // Closed from here because the question is gone, not answered.
            guard let self, self.question != nil, self.peers.incoming == request else { return }
            self.question = nil
            if answer == "yes" { self.peers.settle(true) } else { self.peers.refuse() }
        }
    }

    private static func spaced(_ digits: String) -> String { "\(digits.prefix(3)) \(digits.dropFirst(3))" }

    /// Pairing from this side, from connecting to the answer.
    private func showPairing() {
        guard let pairing = peers.pairing else {
            if let open = pairingDialog { pairingDialog = nil; adw_dialog_force_close(es_dialog(open.dialog)) }
            return
        }
        let box = pairingDialog?.box ?? Gtk.vertical(12)
        Gtk.empty(box)
        switch pairing.step {
        case .connecting: gtk_box_append(es_box(box), Gtk.label("正在连接…", centered: true))
        case let .comparing(digits):
            gtk_box_append(es_box(box), Gtk.label(Self.spaced(digits), "title-1", "numeric", centered: true))
            gtk_box_append(es_box(box), Gtk.label("那台电脑上会显示同样的数字。核对一致后，在那边点“允许”。配对后，双方都可以使用对方共享的模拟器。", wraps: true, centered: true))
        case let .failed(why): gtk_box_append(es_box(box), Gtk.label(why, wraps: true, centered: true))
        }
        guard pairingDialog == nil else { return }
        let dialog = alert("与“\(pairing.name)”配对", "", [("close", "取消", ADW_RESPONSE_DEFAULT)], extra: box) { [weak self] _ in
            guard let self, self.pairingDialog != nil else { return }
            self.pairingDialog = nil
            self.peers.cancelPairing()
        }
        pairingDialog = (dialog, box)
    }
}

extension DeviceCategory {
    var icon: String {
        switch self {
        case .phone, .fold: "phone-symbolic"
        case .tablet: "tablet-symbolic"
        case .wear: "clock-symbolic"
        case .tv: "tv-symbolic"
        case .auto: "mark-location-symbolic"
        case .desktop: "computer-symbolic"
        }
    }
}

extension Gtk {
    /// A page with nothing on it but why, and what to do.
    static func blank(_ icon: String, _ title: String, _ text: String, _ buttons: [Widget]) -> Widget {
        let page = adw_status_page_new()!
        es_status_page_set(page, icon, title, text, buttons.isEmpty ? nil : vertical(12, buttons.map { gtk_widget_set_halign($0, GTK_ALIGN_CENTER); return $0 }))
        gtk_widget_set_vexpand(page, 1)
        return page
    }
}
