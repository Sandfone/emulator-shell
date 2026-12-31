import CGtk
import Foundation

// Phones and tablets over USB or Wi-Fi: what the right side shows for them, and pairing.

extension MainWindow {
    func detail(_ device: PhysicalDevice) -> [Widget] {
        let phones = manager.phones, id = device.id, busy = phones.busy.contains(id)
        func centred(_ widget: Widget) -> Widget { gtk_widget_set_halign(widget, GTK_ALIGN_CENTER); return widget }
        func reconnect(_ classes: String...) -> Widget {
            let button = Gtk.button("重新连接", enabled: !busy) { phones.reconnect(id) }
            for name in classes { gtk_widget_add_css_class(button, name) }
            return button
        }
        switch device.state {
        case .online: return online(device)
        case .unauthorized:
            return [Gtk.blank("phone-symbolic", "在手机上允许 USB 调试",
                              "手机上应该弹出了“允许 USB 调试吗？”。勾选“一律允许使用这台计算机进行调试”，再点“允许”。允许后这里会自动显示设备。", [
                                  Gtk.group("没看到弹窗？", [Gtk.row("先解锁手机，弹窗只在解锁时出现"), Gtk.row("拔下数据线再插上"),
                                                        Gtk.row("开发者选项里点“撤消 USB 调试授权”，然后重插")]),
                                  reconnect("pill"), Gtk.label("序列号 \(device.serials.first ?? "") · \(device.link)", "caption", "dim-label", centered: true),
                              ])]
        case .connecting:
            return [Gtk.blank("phone-symbolic", "正在连接…", "正在读取“\(device.name)”的信息。", [adw_spinner_new()!])]
        case .noPermissions:
            let command = "sudo apt install android-sdk-platform-tools-common"
            return [Gtk.blank("changes-prevent-symbolic", "没有访问这个 USB 设备的权限",
                              "Linux 默认不让普通程序访问手机。在终端里安装设备权限规则，再拔下数据线重新插上。", [
                                  copyable(command), Gtk.label("序列号 \(device.serials.first ?? "")", "caption", "dim-label", centered: true),
                              ])]
        case .offline:
            var buttons = [Gtk.button("重新连接", "suggested-action", enabled: !busy && (device.isWireless || !device.serials.isEmpty)) { phones.reconnect(id) }]
            if device.isWireless { buttons.append(Gtk.button("忘记此设备…", enabled: !busy) { [weak self] in self?.askToForget(device) }) }
            let seen = device.lastSeen.map { "离线 · 上次在 \($0.text())" } ?? "离线"
            return [Gtk.vertical(10, [Gtk.label(device.name, "title-1", wraps: true), Gtk.state(seen, "dim-label"),
                                      Gtk.label(device.offlineReason, wraps: true), Gtk.horizontal(8, buttons)]),
                    Gtk.facts("连接", [("上次地址", device.address ?? device.service ?? "—"),
                                       ("配对时间", device.pairedAt.map { $0.text(time: false) } ?? "—")])]
        }
    }

    private func online(_ device: PhysicalDevice) -> [Widget] {
        let id = device.id, info = device.info ?? DeviceInfo(), open = mirror(of: id)
        var state = ["已连接", device.link]
        if let serial = device.serial { state.append(serial) }
        let recording = open?.isRecording == true
        var text = [Gtk.vertical(3, [Gtk.label(device.name, "title-1", wraps: true), Gtk.label(device.headline, "dim-label", wraps: true)]),
                    Gtk.state(state.joined(separator: " · "), "success")]
        text.append(Gtk.horizontal(8, [
            Gtk.button(open == nil ? "投屏" : "显示窗口", "suggested-action") { [weak self] in self?.mirror(device) },
            Gtk.button("截图") { [weak self] in self?.screenshot(device) },
            Gtk.button(recording ? "停止录屏" : "录屏") { [weak self] in self?.mirror(device).toggleRecording() },
            Gtk.button("发送文字…") { [weak self] in self?.askForText(device) },
            Gtk.menuButton("view-more-symbolic", "更多操作", actions(device, start: false)),
        ]))
        text.append(Gtk.label("截图存到“图片”文件夹，录屏存到“视频”文件夹。录屏时会打开投屏窗口。", "caption", "dim-label", wraps: true))
        if info.inputBlocked {
            text.append(Gtk.notice("投屏时能看不能点：这台手机的开发者选项里还没打开“USB 调试（安全设置）”，系统会拒绝来自电脑的点按和输入。截图和录屏不受影响。"))
        }
        let column = Gtk.vertical(10, text)
        gtk_widget_set_valign(column, GTK_ALIGN_CENTER)
        gtk_widget_set_hexpand(column, 1)
        return [Gtk.horizontal(26, [preview(device, info), column]),
                Gtk.columns([Gtk.facts("设备", device.deviceRows), Gtk.facts("系统", device.systemRows)],
                            [Gtk.facts("硬件", device.hardwareRows), Gtk.facts("连接", device.connectionRows)])]
    }

    private func preview(_ device: PhysicalDevice, _ info: DeviceInfo) -> Widget {
        let id = device.id, box = info.isLandscapeNatural ? CGSize(width: 250, height: 170) : CGSize(width: 120, height: 250)
        let size = CGSize(width: max(info.width, 1), height: max(info.height, 1)), phones = manager.phones
        let picture = preview(box, load: { done in SkinStore.shared.load(size) { done([$0]) } }, window: id) {
            guard let serial = phones.device(id)?.serial, let png = try? await Adb.screenshotPNG(serial: serial) else { return nil }
            return png.withUnsafeBytes { es_texture_decode($0.baseAddress, gsize($0.count)) }.map(Texture.init(taking:))
        }
        // The battery and free space change; they are read again now and then while shown.
        let alive = Gtk.alive(picture)
        Task {
            try? await Task.pause(for: .seconds(30))
            while alive.is {
                await phones.refreshInfo(id)
                try? await Task.pause(for: .seconds(30))
            }
        }
        return picture
    }

    func actions(_ device: PhysicalDevice, start: Bool) -> [Gtk.Item?] {
        let phones = manager.phones, id = device.id, free = !phones.busy.contains(id)
        var items: [Gtk.Item?] = []
        if device.isOnline {
            if start {
                items += [.init(mirror(of: id) == nil ? "投屏" : "显示投屏窗口") { [weak self] in self?.mirror(device) },
                          .init("截图") { [weak self] in self?.screenshot(device) },
                          .init("发送文字到剪贴板…") { [weak self] in self?.askForText(device) }, nil]
            }
            if !device.isWireless { items.append(.init("切换为无线连接", enabled: free) { phones.switchToWireless(id) }) }
            items.append(.init("安装 APK 或传文件…") { [weak self] in self?.chooseFiles(for: device) })
            items.append(nil)
            if !device.wirelessSerials.isEmpty {
                items.append(.init(device.isWireless ? "断开连接" : "断开 Wi-Fi 连接", enabled: free) { phones.disconnect(id) })
            }
            items.append(.init("重启设备…") { [weak self] in
                self?.confirm("重启“\(device.name)”？", "设备上正在做的事会中断。", "重启") { phones.reboot(id) }
            })
        } else { items.append(.init("重新连接", enabled: free) { phones.reconnect(id) }) }
        if device.isWireless || device.pairedAt != nil {
            items.append(.init("忘记此设备…", enabled: free) { [weak self] in self?.askToForget(device) })
        }
        return items
    }

    private func askToForget(_ device: PhysicalDevice) {
        confirm("忘记“\(device.name)”？", device.forgetWarning, "忘记") { [weak self] in self?.manager.phones.forget(device.id) }
    }

    // MARK: - What it can do without its window

    private func screenshot(_ device: PhysicalDevice) {
        guard let serial = device.serial else { return }
        Task { [weak self] in
            do { self?.manager.phones.toast = .init(text: "截图已保存", url: try await ScreenRecorder.screenshot(device.name, serial: serial)) } catch {
                self?.manager.phones.toast = .init(text: "截图失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    private func chooseFiles(for device: PhysicalDevice) {
        Gtk.chooseFiles(over: window, DeviceWindow.filesTitle, "传到设备") { [weak self] urls in
            guard let phones = self?.manager.phones, let serial = phones.device(device.id)?.serial else { return }
            phones.toast = .init(text: Adb.sendingMessage(urls))
            Task {
                let (summary, failures) = await Adb.send(urls, serial: serial)
                phones.toast = failures.isEmpty ? .init(text: summary) : .init(text: failures.joined(separator: "\n"), isError: true)
            }
        }
    }

    private func askForText(_ device: PhysicalDevice) {
        let (box, text) = Gtk.textBox()
        alert("发送文字到“\(device.name)”的剪贴板", "发送时会打开投屏窗口。发送后在设备上长按输入框粘贴。",
              [("close", "取消", ADW_RESPONSE_DEFAULT), ("yes", "发送", ADW_RESPONSE_SUGGESTED)], extra: box) { [weak self] answer in
            let text = text()
            if answer == "yes", !text.isEmpty { self?.mirror(device).sendText(text) }
        }
    }

    /// Without adb there are no phones; this offers to install it.
    func adbMissing() -> [Widget] {
        let phones = manager.phones
        var widgets: [Widget] = []
        if let progress = phones.installProgress {
            let bar = gtk_progress_bar_new()!
            gtk_progress_bar_set_fraction(es_progress(bar), progress)
            gtk_widget_set_size_request(bar, 260, -1)
            widgets.append(bar)
        } else { widgets.append(Gtk.button("安装 Platform-Tools", "suggested-action", "pill") { phones.installPlatformTools() }) }
        return [Gtk.blank("utilities-terminal-symbolic", "需要 Android SDK Platform-Tools", "发现和操作物理设备要用到其中的 adb。它会装到现在的 SDK 里，大约 10 MB。", widgets)]
    }

    /// A command to run in a terminal, with a button that copies it.
    func copyable(_ command: String) -> Widget {
        let text = Gtk.label(command, "monospace", selectable: true)
        gtk_widget_set_hexpand(text, 1)
        let window = self.window
        return Gtk.group("", [Gtk.row("", end: [text, Gtk.button("复制") { es_clipboard_write(window, command) }])])
    }

    func showPhonePairing() { _ = PhonePairingDialog(phones: manager.phones, over: window) }
}

/// Pairs a phone over Wi-Fi, with a QR code or the code it shows.
@MainActor
final class PhonePairingDialog {
    private let model: PairingModel
    private let dialog: Widget
    private let body = Gtk.vertical(14)

    init(phones: PhysicalDeviceStore, over window: Widget) {
        let model = PairingModel(phones: phones)
        self.model = model
        let content = Gtk.vertical(18)
        Gtk.margins(content, 24)
        dialog = Gtk.dialog("通过 Wi-Fi 配对设备", width: 640, content)
        let qr = gtk_toggle_button_new_with_label("二维码")!, code = gtk_toggle_button_new_with_label("配对码")!
        gtk_toggle_button_set_group(es_toggle(code), es_toggle(qr))
        gtk_toggle_button_set_active(es_toggle(qr), 1)
        Gtk.on(qr, "toggled") { model.mode = gtk_toggle_button_get_active(es_toggle(qr)) != 0 ? .qr : .code }
        let modes = Gtk.horizontal(0, [qr, code])
        gtk_widget_add_css_class(modes, "linked")
        gtk_widget_set_halign(modes, GTK_ALIGN_CENTER)
        gtk_widget_set_size_request(body, -1, 290)
        let problem = Gtk.label("", "caption", "warning", wraps: true)
        for widget in [modes, body, problem] { gtk_box_append(es_box(content), widget) }
        Gtk.on(dialog, "closed") { [self] in self.model.stop() }
        Gtk.present(dialog, over: window)
        Gtk.follow(dialog) {
            gtk_widget_set_sensitive(modes, model.phase == .pairing ? 0 : 1)
            gtk_label_set_text(es_label(problem), model.mdnsProblem ?? "")
            gtk_widget_set_visible(problem, model.mdnsProblem == nil ? 0 : 1)
        }
        Gtk.follow(dialog) { [weak self] in
            let mode = model.mode, phase = model.phase
            // Not from here: the page reads more, and would lose its text field's focus with every change.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.fill(mode, phase) } }
        }
        model.start()
    }

    private func fill(_ mode: PairingModel.Mode, _ phase: PairingModel.Phase) {
        Gtk.empty(body)
        let widgets: [Widget]
        switch phase {
        case .waiting, .pairing: widgets = mode == .qr ? [qrPage(phase == .pairing)] : codePage(phase == .pairing)
        case let .paired(host):
            widgets = [Gtk.blank("object-select-symbolic", "已配对", "设备（\(host)）稍后会出现在左栏的“物理设备”里。之后回到同一网络会自动连上，不用再配对。",
                                 [Gtk.button("完成", "suggested-action", "pill") { [dialog] in _ = adw_dialog_close(es_dialog(dialog)) }])]
        case let .failed(message):
            widgets = [Gtk.blank("dialog-warning-symbolic", "配对没有成功", message, [Gtk.button("再试一次", "pill") { [model] in model.retry() }])]
        }
        for widget in widgets { gtk_box_append(es_box(body), widget) }
    }

    private func waiting(_ text: String) -> Widget {
        let line = Gtk.horizontal(8, [adw_spinner_new()!, Gtk.label(text, "dim-label")])
        gtk_widget_set_halign(line, GTK_ALIGN_CENTER)
        return line
    }

    private func qrPage(_ pairing: Bool) -> Widget {
        let left = Gtk.vertical(12)
        if let code = QrCode(model.qrText) {
            let picture = es_picture_new()!
            let texture = code.texture
            // Else it could be gone before the picture has it.
            withExtendedLifetime(texture) { es_picture_paint(picture, texture.pointer) }
            gtk_widget_set_size_request(picture, 246, 246)
            gtk_widget_set_tooltip_text(picture, "配对二维码")
            gtk_box_append(es_box(left), picture)
        }
        gtk_box_append(es_box(left), waiting(pairing ? "正在配对…" : "正在等待手机扫码…"))
        let right = Gtk.vertical(12, [
            Gtk.label("1. 手机和\(HostPlatform.computer)连同一个 Wi-Fi", wraps: true),
            Gtk.label("2. 手机上打开 设置 › 系统 › 开发者选项 › 无线调试", wraps: true),
            Gtk.label("3. 点“使用二维码配对设备”，扫左边的码", wraps: true),
            Gtk.label("需要 Android 11 及以上。配对成功后设备出现在左栏，之后回到同一网络会自动连上。", "dim-label", wraps: true),
            Gtk.label("已经插着线？在设备的更多操作菜单里选“切换为无线连接”，任何 Android 版本都行。", "dim-label", wraps: true),
        ])
        gtk_widget_set_valign(right, GTK_ALIGN_CENTER)
        gtk_widget_set_hexpand(right, 1)
        return Gtk.horizontal(28, [left, right])
    }

    private func codePage(_ pairing: Bool) -> [Widget] {
        let model = self.model, list = Gtk.vertical(0)
        Gtk.follow(list) { [weak self] in
            guard let self else { return }
            Gtk.empty(list)
            guard !model.pairingServices.isEmpty else { return gtk_box_append(es_box(list), self.waiting("正在局域网里寻找显示配对码的设备…")) }
            var first: Widget?
            gtk_box_append(es_box(list), Gtk.group("", model.pairingServices.map { service in
                let check = gtk_check_button_new()!
                if let first { gtk_check_button_set_group(es_check(check), es_check(first)) } else { first = check }
                gtk_check_button_set_active(es_check(check), model.selected == service ? 1 : 0)
                Gtk.on(check, "toggled") { if gtk_check_button_get_active(es_check(check)) != 0, model.selected != service { model.selected = service } }
                return Gtk.row(service.name, subtitle: "\(service.host) · 正在显示配对码", end: [check])
            }))
        }
        let pair = Gtk.button(pairing ? "正在配对…" : "配对", "suggested-action") { model.pairWithCode() }
        Gtk.follow(pair) { gtk_widget_set_sensitive(pair, model.selected != nil && model.code.count == 6 && model.phase != .pairing ? 1 : 0) }
        var entry: Widget!
        entry = Gtk.entry("6 位配对码", model.code) { text in
            let digits = String(text.filter(\.isNumber).prefix(6))
            model.code = digits
            // Not while it is telling of its change.
            if digits != text { DispatchQueue.main.async { MainActor.assumeIsolated { gtk_editable_set_text(es_editable(entry), digits); gtk_editable_set_position(es_editable(entry), -1) } } }
        }
        Gtk.on(entry, "entry-activated") { model.pairWithCode() }
        gtk_widget_set_halign(pair, GTK_ALIGN_END)
        return [Gtk.label("1. 手机上打开 开发者选项 › 无线调试 › 使用配对码配对设备", wraps: true),
                Gtk.label("2. 手机会出现在下面，选中它，输入手机上显示的 6 位配对码", wraps: true), list, Gtk.group("", [entry]), pair]
    }
}

extension QrCode {
    /// Black on white, with the margin scanners need.
    var texture: Texture {
        let scale = 6, margin = 4, side = (Self.size + 2 * margin) * scale
        var picture = RGBABuffer(width: side, height: side)
        for y in 0..<side {
            for x in 0..<side {
                let (column, row) = (x / scale - margin, y / scale - margin)
                let dark = modules.indices.contains(row) && modules[row].indices.contains(column) && modules[row][column]
                picture.set(x, y, dark ? 0 : 255)
            }
        }
        return picture.texture()
    }
}
