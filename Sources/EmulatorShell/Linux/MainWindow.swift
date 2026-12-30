import CGtk
import Foundation
import Observation

@MainActor
final class MainWindow {
    fileprivate enum Page: Equatable { case here, peer(PeerID), nearby(PeerID) }

    private let manager: DeviceManager
    private var peers: PeerStore { manager.peers }
    private let application: UnsafeMutablePointer<AdwApplication>
    private let window: Widget
    /// The devices shown, by their ids.
    private var mirrors: [String: DeviceWindow] = [:]
    private let sidebar = gtk_list_box_new()!
    private let content = Gtk.vertical(18)
    private let title = adw_window_title_new("", "")!
    /// Observed, as what is shown is followed for the chosen page only.
    @Observable
    final class Selection { fileprivate var page = Page.here }
    private let selection = Selection()
    private var page: Page {
        get { selection.page }
        set { if newValue != selection.page { selection.page = newValue } }
    }
    /// The sidebar's rows, in order.
    private var pages: [Page] = []
    private var question: Widget?
    private var pairingDialog: (dialog: Widget, box: Widget)?

    init(application: UnsafeMutablePointer<AdwApplication>, manager: DeviceManager) {
        self.manager = manager
        self.application = application
        window = adw_application_window_new(es_gtk_application(application))!
        gtk_window_set_title(es_window(window), "Emulator Shell")
        gtk_window_set_default_size(es_window(window), 960, 640)
        build()
        // The devices' windows go with it; the emulators stay.
        Gtk.on(window, "destroy") { App.shared.quit() }
        Gtk.follow { [weak self] in self?.fillSidebar() }
        Gtk.follow { [weak self] in self?.fillContent() }
        Gtk.follow { [weak self] in self?.showPairing() }
        Gtk.follow { [weak self] in self?.showError() }
        peers.onIncoming = { [weak self] in self?.ask($0) }
    }

    func present() { gtk_window_present(es_window(window)) }

    private func build() {
        gtk_widget_add_css_class(sidebar, "navigation-sidebar")
        Gtk.on(sidebar, "row-activated", argument: { [weak self] row in
            guard let self, let row else { return }
            let index = Int(gtk_list_box_row_get_index(es_row(row)))
            guard self.pages.indices.contains(index) else { return }
            self.page = self.pages[index]
        })
        let left = adw_toolbar_view_new()!
        let leftHeader = adw_header_bar_new()!
        adw_header_bar_set_title_widget(es_header(leftHeader), adw_window_title_new("Emulator Shell", ""))
        let add = gtk_button_new_from_icon_name("list-add-symbolic")!
        gtk_widget_set_tooltip_text(add, "用地址添加电脑")
        Gtk.on(add, "clicked") { [weak self] in self?.askForAddress() }
        adw_header_bar_pack_start(es_header(leftHeader), add)
        adw_toolbar_view_add_top_bar(es_toolbar(left), leftHeader)
        adw_toolbar_view_set_content(es_toolbar(left), Gtk.scrolled(sidebar))

        let right = adw_toolbar_view_new()!
        let rightHeader = adw_header_bar_new()!
        adw_header_bar_set_title_widget(es_header(rightHeader), title)
        adw_toolbar_view_add_top_bar(es_toolbar(right), rightHeader)
        Gtk.margins(content, 24)
        let clamp = adw_clamp_new()!
        es_clamp_set_child(clamp, content)
        adw_toolbar_view_set_content(es_toolbar(right), Gtk.scrolled(clamp))

        let split = adw_navigation_split_view_new()!
        es_split_set(split, adw_navigation_page_new(left, "电脑"), adw_navigation_page_new(right, "模拟器"))
        adw_application_window_set_content(es_adw_window(window), split)
    }

    // MARK: - Sidebar

    private func fillSidebar() {
        gtk_list_box_remove_all(es_list(sidebar))
        pages = []
        func add(_ page: Page, icon: String, name: String, detail: String) {
            let text = Gtk.vertical(2, [Gtk.label(name), Gtk.label(detail, "caption", "dim-label")])
            let row = Gtk.horizontal(12, [gtk_image_new_from_icon_name(icon), text])
            Gtk.margins(row, 6)
            gtk_list_box_append(es_list(sidebar), row)
            pages.append(page)
        }
        add(.here, icon: "computer-symbolic", name: peers.computerName, detail: "这台电脑")
        for link in peers.links { add(.peer(link.known.id), icon: "network-server-symbolic", name: link.known.name, detail: Self.state(of: link)) }
        for peer in peers.nearby { add(.nearby(peer.id), icon: "network-wireless-symbolic", name: peer.name, detail: "在附近，还没有配对") }
        if !pages.contains(page) {
            // Just paired with: the same computer, on its new page.
            if case let .nearby(id) = page, pages.contains(.peer(id)) { page = .peer(id) } else { page = .here }
        }
        if let index = pages.firstIndex(of: page) {
            gtk_list_box_select_row(es_list(sidebar), gtk_list_box_get_row_at_index(es_list(sidebar), Int32(index)))
        }
    }

    private static func state(of link: PeerLink) -> String {
        switch link.state {
        case .online: "\(link.platform.title) · 已连接"
        case .connecting: "正在连接…"
        case let .failed(why): why
        }
    }

    // MARK: - Content

    private func fillContent() {
        Gtk.empty(content)
        func add(_ widget: Widget) { gtk_box_append(es_box(content), widget) }
        func head(_ name: String, _ detail: String) { es_title_set(title, name, detail) }
        switch page {
        case .here:
            head(peers.computerName, "这台电脑")
            add(sharing())
            if !manager.sdkInstalled {
                add(Gtk.label("没有找到 Android SDK。请设置 ANDROID_HOME，或者把 SDK 装在 \(Sdk.displayPath(Sdk.defaultRoot))。", wraps: true))
            }
            add(Gtk.group("模拟器", manager.avds.isEmpty ? [Gtk.row("还没有模拟器")] : manager.avds.map(localRow)))
        case let .peer(id):
            guard let link = peers.links.first(where: { $0.known.id == id }) else { return }
            head(link.known.name, Self.state(of: link))
            if case let .failed(why) = link.state {
                add(Gtk.label(why, wraps: true))
                add(Gtk.button("重新连接") { link.reconnect() })
            }
            if !link.remote.problem.isEmpty { add(Gtk.label(link.remote.problem, wraps: true)) }
            add(Gtk.group("模拟器", link.avds.isEmpty ? [Gtk.row(link.state == .online ? "还没有模拟器" : "连接后显示")] : link.avds.map { remoteRow($0, link) }))
            add(Gtk.horizontal(8, [
                Gtk.button("新建模拟器…", "suggested-action", enabled: link.state == .online) { [weak self] in self?.create(on: link) },
                Gtk.button("取消配对…", "destructive-action") { [weak self] in
                    self?.confirm("取消与“\(link.known.name)”的配对？", "之后要重新核对数字才能再连接。", "取消配对") { self?.peers.forget(id) }
                },
            ]))
        case let .nearby(id):
            guard let peer = peers.nearby.first(where: { $0.id == id }) else { return }
            head(peer.name, "在附近")
            add(Gtk.label("配对后可以在这里新建、启动和停止那台电脑上的模拟器，adb 也会自动连上。", wraps: true))
            let pair = Gtk.button("配对…", "suggested-action", "pill") { [weak self] in self?.peers.pair(with: peer) }
            gtk_widget_set_halign(pair, GTK_ALIGN_START)
            add(pair)
        }
    }

    private func sharing() -> Widget {
        let row = adw_switch_row_new()!
        adw_preferences_row_set_title(es_preferences_row(row), "让其他电脑使用这台电脑的模拟器")
        let detail = if let problem = peers.serverProblem { problem }
            else if !peers.isShared { "打开后，附近的 Emulator Shell 能找到这台电脑。配对要在两边核对数字。" }
            else if let port = peers.serverPort { "正在共享，端口 \(port)" }
            else { "正在打开…" }
        adw_action_row_set_subtitle(es_action_row(row), detail)
        adw_switch_row_set_active(es_switch_row(row), peers.isShared ? 1 : 0)
        Gtk.on(row, "notify::active", argument: { [weak self] _ in self?.peers.isShared = adw_switch_row_get_active(es_switch_row(row)) != 0 })
        return Gtk.group("共享", [row])
    }

    private func localRow(_ avd: Avd) -> Widget {
        let running = manager.running(avd.id)
        let detail = [manager.image(of: avd)?.apiLabel, manager.sizes[avd.id].map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) },
                      running.map { $0.serial.map { "正在运行 · \($0)" } ?? "正在运行" }].compactMap { $0 }.joined(separator: " · ")
        let button = running != nil
            ? Gtk.button("停止") { [weak self] in self?.manager.stop(avd) }
            : Gtk.button("启动") { [weak self] in
                do {
                    try self?.manager.startWithoutWindow(avd, coldBoot: false) {}
                    self?.mirror(avd)
                } catch { self?.manager.errorMessage = error.localizedDescription }
            }
        let open = running.map { _ in Gtk.button("打开") { [weak self] in self?.mirror(avd) } }
        return Gtk.row(avd.name, subtitle: detail, end: [open, button].compactMap { $0 })
    }

    private func remoteRow(_ avd: PeerAvd, _ link: PeerLink) -> Widget {
        let serial = manager.phones.serial(ofRemote: link.deviceId(avd.id))
        let adb = serial.map { manager.phones.adbState(of: $0) == "device" ? "adb：\($0)" : "adb 正在连接" }
        let state: String? = switch avd.state {
        case .booting: "正在开机"
        case .running: "正在运行"
        case .stopping: "正在停止"
        default: nil
        }
        let detail = [avd.api, state, avd.state == .running && avd.failure.isEmpty ? adb : nil, avd.failure].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let usable = link.state == .online && !link.busy.contains(avd.id)
        var end: [Widget] = []
        if avd.state == .stopped {
            end.append(Gtk.button("启动", enabled: usable) { [weak self] in
                link.start(avd)
                self?.mirror(avd, link)
            })
            end.append(Gtk.button("删除…", "flat", enabled: usable) { [weak self] in
                self?.confirm("删除“\(avd.name)”？", "“\(link.known.name)”上这个模拟器的应用和数据会一起删除，无法恢复。", "删除") { link.delete(avd) }
            })
        } else {
            end.append(Gtk.button("打开", enabled: usable && avd.state != .stopping) { [weak self] in self?.mirror(avd, link) })
            end.append(Gtk.button("停止", enabled: usable && avd.state != .stopping) { link.stop(avd) })
        }
        return Gtk.row(avd.name, subtitle: detail, end: end)
    }

    // MARK: - Devices' windows

    private func mirror(_ avd: Avd) {
        let manager = self.manager
        show(MirrorTarget(id: "local:\(avd.id)", name: avd.name,
                          phase: { manager.running(avd.id) != nil ? .running : manager.isStarting(avd.id) ? .starting : .stopped },
                          serial: { manager.running(avd.id)?.serial }, problem: { nil }))
    }

    private func mirror(_ avd: PeerAvd, _ link: PeerLink) {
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
        }, serial: { phones.serial(ofRemote: id) }, problem: { now().flatMap { $0.failure.isEmpty ? nil : $0.failure } }))
    }

    private func show(_ target: MirrorTarget) {
        if let open = mirrors[target.id] { return open.present() }
        let mirror = DeviceWindow(application: application, target: target, phones: manager.phones) { [weak self] in self?.mirrors[target.id] = nil }
        mirrors[target.id] = mirror
        mirror.present()
    }

    // MARK: - Dialogs

    private func alert(_ heading: String, _ body: String, _ answers: [(id: String, title: String, look: AdwResponseAppearance)],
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
        adw_dialog_present(es_dialog(dialog), window)
        return dialog
    }

    private func confirm(_ heading: String, _ body: String, _ action: String, then run: @escaping @MainActor () -> Void) {
        _ = alert(heading, body, [("close", "取消", ADW_RESPONSE_DEFAULT), ("yes", action, ADW_RESPONSE_DESTRUCTIVE)]) { if $0 == "yes" { run() } }
    }

    private func showError() {
        guard let message = manager.errorMessage else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.manager.errorMessage = nil } }
        _ = alert("出了点问题", message, [("close", "好", ADW_RESPONSE_DEFAULT)]) { _ in }
    }

    /// Another computer asks to pair with this one.
    private func ask(_ request: PeerPairingRequest?) {
        if let question { self.question = nil; adw_dialog_force_close(es_dialog(question)) }
        guard let request else { return }
        present()
        question = alert("“\(request.name)”想使用这台电脑的模拟器", "请核对两台电脑上的数字，一样才允许。",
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
            gtk_box_append(es_box(box), Gtk.label("那台电脑上会显示同样的数字。核对一致后，在那边点“允许”。", wraps: true, centered: true))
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

    private func askForAddress() {
        let entry = gtk_entry_new()!
        es_entry_set_placeholder(entry, "192.168.1.20")
        _ = alert("用地址添加电脑", "那台电脑要先在 Emulator Shell 里打开共享。",
                  [("close", "取消", ADW_RESPONSE_DEFAULT), ("yes", "连接", ADW_RESPONSE_SUGGESTED)], extra: entry) { [weak self] in
            if $0 == "yes" { self?.peers.pair(address: Gtk.text(entry)) }
        }
    }

    private func create(on link: PeerLink) {
        var form = AvdForm()
        guard !link.catalog.deviceTypes.isEmpty else {
            link.loadCatalog()
            manager.errorMessage = "正在读取“\(link.known.name)”的设备类型，请过几秒再试。"
            return
        }
        let types = link.catalog.deviceTypes
        let start = types.firstIndex { $0.id == form.deviceTypeId } ?? 0
        link.setType(types[start].id, in: &form)
        let name = adw_entry_row_new()!
        adw_preferences_row_set_title(es_preferences_row(name), "名称")
        gtk_editable_set_text(es_editable(name), form.name)
        let device = adw_combo_row_new()!
        adw_preferences_row_set_title(es_preferences_row(device), "设备")
        adw_combo_row_set_model(es_combo_row(device), es_list_model(Gtk.strings(types.map(\.name))))
        adw_combo_row_set_selected(es_combo_row(device), guint(start))
        let image = adw_action_row_new()!
        adw_preferences_row_set_title(es_preferences_row(image), "系统镜像")
        func showImage() {
            let label = link.images.first { $0.id == form.imageId }?.apiLabel
            adw_action_row_set_subtitle(es_action_row(image), label ?? "那台电脑上没有这类设备可用的镜像")
        }
        showImage()
        Gtk.on(device, "notify::selected", argument: { _ in
            let index = Int(adw_combo_row_get_selected(es_combo_row(device)))
            guard types.indices.contains(index) else { return }
            form.nameTouched = Gtk.text(name) != form.name
            link.setType(types[index].id, in: &form)
            if !form.nameTouched { gtk_editable_set_text(es_editable(name), form.name) }
            showImage()
        })
        _ = alert("在“\(link.known.name)”上新建模拟器", "", [("close", "取消", ADW_RESPONSE_DEFAULT), ("yes", "新建", ADW_RESPONSE_SUGGESTED)],
                  extra: Gtk.group("", [name, device, image])) {
            guard $0 == "yes" else { return }
            form.name = Gtk.text(name)
            link.submit(form) {}
        }
    }
}
