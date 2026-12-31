import CGtk
import Foundation
import Observation

/// What a device window's "more" panel shows, besides what `DeviceControls` reads from an emulator.
@MainActor
@Observable
final class PanelState {
    enum Page: String { case location = "位置", network = "网络", battery = "电池", phone = "来电与短信", brightness = "亮度", snapshots = "快照", posture = "折叠姿态", text = "发送文字" }
    var page: Page?
    var controls: DeviceControls?
    var options = ScrcpyStream.Options()
    var screenOff = false
    /// Whether the device's picture is there.
    var ready = false
}

/// The panel behind a device window's "more" button: tiles, and a page behind most of them.
@MainActor
enum MorePanel {
    static func button(for window: DeviceWindow) -> Widget {
        let box = Gtk.vertical(10), state = window.panel
        gtk_widget_set_size_request(box, 330, -1)
        Gtk.margins(box, 6)
        var opened: Widget?
        let button = es_popover_button("view-more-symbolic", "更多功能", box, &opened)!, popover = opened!
        Gtk.on(popover, "show") { [weak window] in
            window?.panelOpen = true
            state.options = window?.options ?? .init()
            state.controls?.message = nil
            if let controls = state.controls { Task { await controls.refresh() } }
        }
        Gtk.on(popover, "closed") { [weak window] in
            window?.panelOpen = false
            state.page = nil
            // GTK gives the focus to the button, where the device would get no keys.
            DispatchQueue.main.async { MainActor.assumeIsolated { window?.focusScreen() } }
        }
        Gtk.follow(box) { [weak window] in
            let page = state.page, controls = state.controls
            // Not from here: what the page reads while it is built would have it built again with every change.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let window else { return }
                    Gtk.empty(box)
                    for widget in Panel(window: window, state: state, popover: popover).content(page, controls) { gtk_box_append(es_box(box), widget) }
                }
            }
        }
        return button
    }

    static let css = """
        .es-tile { padding: 8px 2px; border-radius: 12px; }
        .es-tile image { padding: 9px; border-radius: 99px; background: alpha(currentColor, 0.08); }
        .es-tile.on image { background: @accent_bg_color; color: @accent_fg_color; }
        window.es-device { background: none; box-shadow: none; }
        .es-cover { color: white; }
        .es-bar { background: alpha(@popover_bg_color, 0.94); color: @popover_fg_color; box-shadow: 0 0 0 1px alpha(black, 0.12), 0 2px 8px alpha(black, 0.18); }
        .es-bar button { min-width: 32px; min-height: 32px; padding: 0; }
        .es-title { border-radius: 14px; padding: 0 6px 0 14px; opacity: 0; transform: translateY(-6px); transition: opacity 140ms ease-out, transform 140ms ease-out; }
        .es-title.shown { opacity: 1; transform: none; }
        .es-pill { border-radius: 22px; padding: 4px; }
        .es-pill button { min-width: 36px; min-height: 36px; border-radius: 18px; }
        window.es-device:backdrop .es-pill { opacity: 0.6; }
        .es-pill button.on { background: @accent_bg_color; color: @accent_fg_color; }
        .es-note { border-radius: 16px; padding: 0 14px; font-weight: 600; font-feature-settings: "tnum"; }
        .es-note.error { color: @error_color; }
        """
}

@MainActor
private struct Panel {
    let window: DeviceWindow
    let state: PanelState
    let popover: Widget

    func content(_ page: PanelState.Page?, _ controls: DeviceControls?) -> [Widget] {
        var widgets: [Widget]
        if let page {
            let back = gtk_button_new_from_icon_name("go-previous-symbolic")!
            gtk_widget_add_css_class(back, "flat")
            gtk_widget_set_tooltip_text(back, "返回")
            Gtk.on(back, "clicked") { state.page = nil }
            let body = Gtk.vertical(10, page == .text ? textPage() : controls.map { self.page(page, $0) } ?? [])
            if let controls { Gtk.follow(body) { gtk_widget_set_sensitive(body, controls.busy ? 0 : 1) } }
            widgets = [Gtk.horizontal(6, [back, Gtk.label(page.rawValue, "heading")]), body]
        } else {
            let name = Gtk.label(window.name, "caption", "dim-label")
            gtk_widget_set_hexpand(name, 1)
            gtk_label_set_xalign(es_label(name), 1)
            widgets = [Gtk.horizontal(8, [Gtk.label("更多功能", "heading"), name]), tiles(controls), quality(), hint()]
        }
        if let controls {
            let message = Gtk.label("", "caption", wraps: true)
            Gtk.follow(message) {
                gtk_label_set_text(es_label(message), controls.message?.text ?? "")
                gtk_widget_set_visible(message, controls.message == nil ? 0 : 1)
                if controls.message?.isError == true { gtk_widget_add_css_class(message, "error") } else { gtk_widget_remove_css_class(message, "error") }
            }
            widgets.append(message)
        }
        return widgets
    }

    // MARK: - Tiles

    private struct Tile {
        let icon: String, title: String
        let status: @MainActor () -> String
        var on: @MainActor () -> Bool = { false }
        var enabled = true
        let run: @MainActor () -> Void
    }

    private func tiles(_ controls: DeviceControls?) -> Widget {
        var tiles: [Tile] = []
        func onOff(_ on: Bool) -> String { on ? "已开启" : "已关闭" }
        func open(_ page: PanelState.Page) -> @MainActor () -> Void { { controls?.message = nil; state.page = page } }
        let sound = Tile(icon: "audio-volume-high-symbolic", title: "声音",
                         status: { !window.canPlaySound ? "需要 Android 11" : state.options.audio ? "在电脑上播放" : window.isPhysical ? "手机自己播放" : "已关闭" },
                         on: { window.canPlaySound && state.options.audio }, enabled: window.canPlaySound) { window.change { $0.audio.toggle() } }
        let files = Tile(icon: "document-send-symbolic", title: "传文件", status: { "APK 或文件" }) {
            gtk_popover_popdown(es_popover(popover))
            window.chooseFiles()
        }
        let text = Tile(icon: "insert-text-symbolic", title: "发送文字", status: { "到剪贴板" }, run: open(.text))
        if let controls {
            tiles = [
                Tile(icon: "mark-location-symbolic", title: "位置", status: { controls.loaded ? controls.locationSummary : "…" }, run: open(.location)),
                Tile(icon: "network-wireless-symbolic", title: "网络", status: { controls.network.summary },
                     on: { controls.network.loaded && controls.network.speed != "full" }, run: open(.network)),
                Tile(icon: "battery-symbolic", title: "电池", status: { controls.loaded ? controls.batterySummary : "…" }, run: open(.battery)),
                Tile(icon: "edit-paste-symbolic", title: "剪贴板同步", status: { onOff(controls.clipboardSync) }, on: { controls.clipboardSync }) {
                    controls.clipboardSync.toggle()
                },
                Tile(icon: "call-start-symbolic", title: "来电与短信", status: { "模拟" }, run: open(.phone)),
                Tile(icon: "auth-fingerprint-symbolic", title: "指纹", status: { "轻触一次" }) { Task { await controls.touchFingerprint() } },
                Tile(icon: "audio-input-microphone-symbolic", title: "麦克风", status: { controls.usesMicrophone ? "使用电脑麦克风" : "已关闭" },
                     on: { controls.usesMicrophone }) { askToRestart(controls) },
                Tile(icon: "display-brightness-symbolic", title: "亮度", status: { controls.loaded ? controls.brightnessSummary : "…" }, run: open(.brightness)),
                Tile(icon: "document-open-recent-symbolic", title: "快照", status: { controls.loaded ? "\(controls.snapshots.count) 个" : "…" }, run: open(.snapshots)),
                Tile(icon: "view-dual-symbolic", title: "折叠姿态", status: { controls.isFoldable ? controls.posture.name : "此设备不支持" },
                     enabled: controls.isFoldable, run: open(.posture)),
                sound, files,
            ]
        } else {
            tiles = [sound]
            if window.isPhysical {
                tiles.append(Tile(icon: "phone-symbolic", title: "熄灭手机屏幕", status: { state.screenOff ? "已熄灭" : "亮着" }, on: { state.screenOff }) {
                    window.setScreenOff(!state.screenOff)
                })
            }
            tiles += [
                Tile(icon: "display-brightness-symbolic", title: "保持唤醒", status: { state.options.stayAwake ? "投屏时不锁屏" : "已关闭" }, on: { state.options.stayAwake }) {
                    window.change { $0.stayAwake.toggle() }
                },
                Tile(icon: "edit-paste-symbolic", title: "剪贴板同步", status: { onOff(state.options.clipboardSync) }, on: { state.options.clipboardSync }) {
                    window.change { $0.clipboardSync.toggle() }
                },
                Tile(icon: "input-touchpad-symbolic", title: "显示触摸点", status: { onOff(state.options.showTouches) }, on: { state.options.showTouches }) {
                    window.change { $0.showTouches.toggle() }
                },
                text, files,
            ]
        }
        let grid = gtk_grid_new()!
        gtk_grid_set_column_homogeneous(es_grid(grid), 1)
        for (index, tile) in tiles.enumerated() { gtk_grid_attach(es_grid(grid), widget(tile), Int32(index % 3), Int32(index / 3), 1, 1) }
        return grid
    }

    private func widget(_ tile: Tile) -> Widget {
        let icon = gtk_image_new_from_icon_name(tile.icon)!, status = Gtk.label("", "caption", "dim-label", centered: true)
        gtk_widget_set_halign(icon, GTK_ALIGN_CENTER)
        gtk_label_set_max_width_chars(es_label(status), 12)
        let button = gtk_button_new()!
        gtk_button_set_child(es_button(button), Gtk.vertical(3, [icon, Gtk.label(tile.title, centered: true), status]))
        gtk_widget_add_css_class(button, "flat")
        gtk_widget_add_css_class(button, "es-tile")
        gtk_widget_set_sensitive(button, tile.enabled ? 1 : 0)
        Gtk.on(button, "clicked", tile.run)
        Gtk.follow(button) {
            gtk_label_set_text(es_label(status), tile.status())
            if tile.on() { gtk_widget_add_css_class(button, "on") } else { gtk_widget_remove_css_class(button, "on") }
        }
        return button
    }

    private func askToRestart(_ controls: DeviceControls) {
        let on = !controls.usesMicrophone
        gtk_popover_popdown(es_popover(popover))
        window.confirm(on ? "打开麦克风需要重启设备" : "关闭麦克风需要重启设备",
                       on ? "设备会保存当前状态后重新启动。麦克风开着时，声音改由模拟器自己播放。" : "设备会保存当前状态后重新启动，之后声音由 Emulator Shell 播放。",
                       on ? "重启并打开" : "重启并关闭") { controls.restartForMicrophone?(on) }
    }

    /// The video's long side at most, and its bit rate.
    private static let qualities: [(name: String, maxSize: Int, bitRate: Int)] = [("流畅", 1280, 4_000_000), ("均衡", 1920, 8_000_000), ("原始", 0, 16_000_000)]

    private func quality() -> Widget {
        let options = state.options
        let row = Gtk.choice("画质", Self.qualities.map { "\($0.name) · \($0.maxSize == 0 ? "原始分辨率" : "最长边 \($0.maxSize)")" },
                             Self.qualities.firstIndex { $0.maxSize == options.maxSize } ?? 1) { index in
            let quality = Self.qualities[index]
            if state.options.maxSize != quality.maxSize { window.change { ($0.maxSize, $0.bitRate) = (quality.maxSize, quality.bitRate) } }
        }
        return Gtk.group("", [row])
    }

    private func hint() -> Widget {
        Gtk.label("把 APK 拖到设备上即安装，其他文件存到设备的“下载”文件夹。按住 Ctrl 拖动是双指缩放。", "caption", "dim-label", wraps: true)
    }

    // MARK: - Pages

    private func textPage() -> [Widget] {
        let (box, text) = Gtk.textBox()
        return [Gtk.label("发送后在设备上长按输入框粘贴。", "caption", "dim-label", wraps: true), box, trailing([Gtk.button("发送", "suggested-action") {
            let text = text()
            guard !text.isEmpty else { return }
            gtk_popover_popdown(es_popover(popover))
            window.sendText(text)
        }])]
    }

    private func trailing(_ buttons: [Widget]) -> Widget {
        let box = Gtk.horizontal(8, buttons)
        gtk_widget_set_halign(box, GTK_ALIGN_END)
        return box
    }

    private func page(_ page: PanelState.Page, _ controls: DeviceControls) -> [Widget] {
        switch page {
        case .location:
            let places = DeviceControls.places
            func current() -> Int { places.firstIndex { controls.locationSummary == $0.name }.map { $0 + 1 } ?? 0 }
            let choice = Gtk.choice("常用地点", ["—"] + places.map(\.name), current()) { index in
                if index > 0, index != current() { Task { await controls.setLocation(places[index - 1]) } }
            }
            Gtk.follow(choice) { Gtk.select(choice, current()) }
            return [Gtk.group("", [choice, field("纬度", { controls.latitude }) { controls.latitude = $0 }, field("经度", { controls.longitude }) { controls.longitude = $0 }]),
                    trailing([Gtk.button("设置位置", "suggested-action") { Task { await controls.applyLocation() } }])]
        case .battery:
            let chargers: [(String, BatteryCharger)] = [("未充电", .none), ("交流电", .ac), ("USB", .usb), ("无线", .wireless)]
            func current() -> Int { chargers.firstIndex { $0.1 == controls.charger } ?? 0 }
            let choice = Gtk.choice("充电", chargers.map(\.0), current()) { index in
                guard chargers[index].1 != controls.charger else { return }
                controls.charger = chargers[index].1
                Task { await controls.applyBattery() }
            }
            Gtk.follow(choice) { Gtk.select(choice, current()) }
            return [slider("电量", 100, { controls.batteryLevel }, { "\(Int(controls.batteryLevel))%" }, { controls.batteryLevel = $0 }) { await controls.applyBattery() },
                    Gtk.group("", [choice])]
        case .brightness:
            return [slider("亮度", 255, { controls.brightness }, { controls.brightnessSummary }, { controls.brightness = $0 }) { await controls.applyBrightness() }]
        case .phone:
            func call(_ title: String, _ operation: PhoneOperation) -> Widget { Gtk.button(title) { Task { await controls.phone(operation) } } }
            let send = Gtk.button("发送到设备", "suggested-action") { Task { await controls.receiveSms() } }
            Gtk.follow(send) { gtk_widget_set_sensitive(send, controls.smsText.isEmpty ? 0 : 1) }
            return [Gtk.group("", [field("号码", { controls.phoneNumber }) { controls.phoneNumber = $0 }]),
                    Gtk.horizontal(6, [call("来电", .initCall), call("对方接听", .acceptCall), call("挂断", .disconnectCall)]),
                    Gtk.horizontal(6, [call("保持", .placeCallOnHold), call("恢复", .takeCallOffHold)]),
                    Gtk.group("", [field("短信内容", { controls.smsText }) { controls.smsText = $0 }]), trailing([send])]
        case .network: return network(controls)
        case .snapshots: return snapshots(controls)
        case .posture:
            func current() -> Int { controls.postures.firstIndex(of: controls.posture) ?? 0 }
            let choice = Gtk.choice("姿态", controls.postures.map(\.name), current()) { index in
                if controls.postures[index] != controls.posture { Task { await controls.setPosture(controls.postures[index]) } }
            }
            Gtk.follow(choice) { Gtk.select(choice, current()) }
            return [Gtk.group("", [choice])]
        case .text: return []
        }
    }

    private func network(_ controls: DeviceControls) -> [Widget] {
        let now = Gtk.label("", "caption", "dim-label", wraps: true)
        Gtk.follow(now) {
            let network = controls.network
            gtk_label_set_text(es_label(now), "当前：" + (!network.loaded ? "正在读取…" : network.airplane ? "飞行模式" : network.transport?.rawValue ?? "未连接"))
        }
        func toggle(_ title: String, _ value: @escaping @MainActor () -> Bool?, _ set: @escaping @MainActor (Bool) async -> Void) -> Widget {
            let row = Gtk.toggle(title, "", value() ?? false) { on in if on != value() { Task { await set(on) } } }
            Gtk.follow(row) {
                gtk_widget_set_visible(row, value() == nil ? 0 : 1)
                adw_switch_row_set_active(es_switch_row(row), value() == true ? 1 : 0)
            }
            return row
        }
        func profiles(_ title: String, _ list: [NetworkStatus.Profile], _ value: @escaping @MainActor () -> String?, _ set: @escaping @MainActor (String) async -> Void) -> Widget {
            func current() -> Int { list.firstIndex { $0.id == value() } ?? 0 }
            let row = Gtk.choice(title, list.map(\.name), current()) { index in if list[index].id != value() { Task { await set(list[index].id) } } }
            Gtk.follow(row) {
                Gtk.select(row, current())
                adw_action_row_set_subtitle(es_action_row(row), value() == nil ? "自定义" : list[current()].detail)
            }
            return row
        }
        Task { await controls.refreshNetwork() }
        return [now, Gtk.group("", [toggle("飞行模式", { controls.network.airplane }) { await controls.setAirplaneMode($0) },
                                    toggle("Wi‑Fi", { controls.network.wifi }) { await controls.setWifi($0) },
                                    toggle("移动数据", { controls.network.mobileData }) { await controls.setMobileData($0) },
                                    toggle("以太网", { controls.network.ethernet }) { await controls.setEthernet($0) }]),
                Gtk.group("", [profiles("速度", NetworkStatus.speeds, { controls.network.speed }) { await controls.setNetworkSpeed($0) },
                               profiles("延迟", NetworkStatus.delays, { controls.network.delay }) { await controls.setNetworkDelay($0) }]),
                Gtk.label("速度和延迟由模拟器施加在设备的整条网络上，设备里看不出变化。", "caption", "dim-label", wraps: true)]
    }

    private func snapshots(_ controls: DeviceControls) -> [Widget] {
        let list = Gtk.vertical(0)
        Gtk.follow(list) {
            Gtk.empty(list)
            guard !controls.snapshots.isEmpty else { return gtk_box_append(es_box(list), Gtk.label("还没有快照。", "dim-label")) }
            gtk_box_append(es_box(list), Gtk.group("", controls.snapshots.map { snapshot in
                var details: [String] = []
                if let created = snapshot.created { details.append(created.text()) }
                details.append(ByteCountFormatter.string(fromByteCount: snapshot.size, countStyle: .file))
                if !snapshot.isCompatible { details.append("与当前设备不兼容") }
                let delete = gtk_button_new_from_icon_name("user-trash-symbolic")!
                gtk_widget_add_css_class(delete, "flat")
                gtk_widget_set_tooltip_text(delete, "删除快照")
                Gtk.on(delete, "clicked") {
                    gtk_popover_popdown(es_popover(popover))
                    window.confirm("删除快照“\(snapshot.name)”？", "删除后不能恢复。", "删除") { Task { await controls.deleteSnapshot(snapshot) } }
                }
                return Gtk.row(snapshot.name + (snapshot.isLoaded ? "（当前）" : ""), subtitle: details.joined(separator: " · "),
                               end: [Gtk.button("恢复", enabled: snapshot.isCompatible) { Task { await controls.loadSnapshot(snapshot) } }, delete])
            }))
        }
        let scrolled = Gtk.scrolled(list)
        gtk_scrolled_window_set_propagate_natural_height(es_scrolled(scrolled), 1)
        gtk_scrolled_window_set_max_content_height(es_scrolled(scrolled), 260)
        let busy = Gtk.label("正在处理快照，可能需要十几秒…", "caption", "dim-label")
        Gtk.follow(busy) { gtk_widget_set_visible(busy, controls.busy ? 1 : 0) }
        return [scrolled, Gtk.group("", [field("新快照名称（可不填）", { controls.newSnapshotName }) { controls.newSnapshotName = $0 }]),
                trailing([Gtk.button("保存当前状态", "suggested-action") { Task { await controls.saveSnapshot() } }]), busy]
    }

    // MARK: - Parts

    /// A text field that follows its value when that changes otherwise.
    private func field(_ title: String, _ value: @escaping @MainActor () -> String, _ set: @escaping @MainActor (String) -> Void) -> Widget {
        let row = Gtk.entry(title, value()) { if $0 != value() { set($0) } }
        Gtk.follow(row) { if Gtk.text(row) != value() { gtk_editable_set_text(es_editable(row), value()) } }
        return row
    }

    /// `settled` runs once the slider has rested for a moment.
    private func slider(_ title: String, _ most: Double, _ value: @escaping @MainActor () -> Double, _ text: @escaping @MainActor () -> String,
                        _ set: @escaping @MainActor (Double) -> Void, settled: @escaping @MainActor () async -> Void) -> Widget {
        let scale = gtk_scale_new_with_range(GTK_ORIENTATION_HORIZONTAL, 0, most, 1)!, label = Gtk.label("", "numeric")
        gtk_widget_set_hexpand(scale, 1)
        gtk_widget_set_size_request(label, 44, -1)
        var changes = 0
        Gtk.on(scale, "value-changed") {
            let new = gtk_range_get_value(es_range(scale)).rounded()
            guard new != value().rounded() else { return }
            set(new)
            changes += 1
            let now = changes
            Task {
                try? await Task.pause(for: .milliseconds(300))
                if now == changes { await settled() }
            }
        }
        Gtk.follow(scale) { gtk_range_set_value(es_range(scale), value()) }
        Gtk.follow(label) { gtk_label_set_text(es_label(label), text()) }
        return Gtk.horizontal(8, [Gtk.label(title), scale, label])
    }
}

extension PostureValue {
    var name: String {
        switch self {
        case .postureClosed: "合上"
        case .postureHalfOpened: "半开"
        case .postureOpened: "展开"
        case .postureFlipped: "翻转"
        case .postureTent: "帐篷"
        default: "未知"
        }
    }
}
