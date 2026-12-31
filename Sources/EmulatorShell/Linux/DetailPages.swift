import CGtk
import Foundation

// What the right side shows for an emulator or a computer, and what can be done with it.

extension MainWindow {
    // MARK: - This computer's emulators

    func detail(_ avd: Avd) -> [Widget] {
        let status = manager.status(of: avd), landscape = manager.category(of: avd).isLandscape
        let preview = preview(avd, landscape ? CGSize(width: 250, height: 170) : CGSize(width: 120, height: 250), running: { if case .external = status { true } else { false } }())

        let problem = manager.bootProblems[avd.id]
        var text = [Gtk.vertical(3, [Gtk.label(avd.name, "title-1", wraps: true), Gtk.label(manager.headline(of: avd), "dim-label", wraps: true)]),
                    Gtk.state(sentence(avd, status), Self.colour(status, problem) ?? "dim-label")]
        if let problem { text.append(Gtk.notice(problem)) }
        var buttons: [Widget] = []
        switch status {
        case .stopped: buttons.append(Gtk.button("启动", "suggested-action") { [weak self] in self?.start(avd) })
        case .booting: buttons.append(Gtk.button("正在启动…", "suggested-action", enabled: false) {})
        case .stopping:
            buttons += [Gtk.button("正在停止…", enabled: false) {}, Gtk.button("强制结束…") { [weak self] in self?.askToForceStop(avd) }]
        case .running, .external:
            buttons += [Gtk.button("显示窗口", "suggested-action") { [weak self] in self?.open(avd) }, Gtk.button("停止") { [weak self] in self?.manager.stop(avd) }]
        }
        buttons.append(Gtk.button("编辑…", enabled: status.isStopped) { [weak self] in self?.edit(avd) })
        buttons.append(Gtk.menuButton("view-more-symbolic", "更多操作", actions(avd, start: false)))
        text.append(Gtk.horizontal(8, buttons))
        if let note = manager.note { text.append(Gtk.label(note, "dim-label", wraps: true)) }
        let column = Gtk.vertical(10, text)
        gtk_widget_set_valign(column, GTK_ALIGN_CENTER)
        gtk_widget_set_hexpand(column, 1)
        return [Gtk.horizontal(26, [preview, column]),
                Gtk.columns([Gtk.facts("设备", manager.deviceRows(of: avd)), Gtk.facts("系统", manager.systemRows(of: avd))],
                            [Gtk.facts("硬件", manager.hardwareRows(of: avd)), Gtk.facts("存储", manager.storageRows(of: avd))])]
    }

    private func sentence(_ avd: Avd, _ status: DeviceManager.Status) -> String {
        switch status {
        case .stopped: manager.hasSnapshot(avd) ? "已停止 · 有快速启动快照" : "已停止"
        case .booting: "正在启动…"
        case .stopping: "正在停止，正在保存快照…"
        case let .running(serial), let .external(serial): "运行中" + (serial.map { " · \($0)" } ?? "")
        }
    }

    private func preview(_ avd: Avd, _ box: CGSize, running: Bool) -> Widget {
        let manager = self.manager
        let screenshot: @MainActor () async -> Texture? = { await manager.running(avd.id)?.screenshot() }
        return preview(box, load: { SkinStore.shared.loadAll(avd, then: $0) }, window: "local:\(avd.id)", screenshot: running ? screenshot : nil)
    }

    /// The device's frame, with what is on its screen while it runs: from its window if it has one.
    func preview(_ box: CGSize, load: (@escaping @MainActor ([DeviceSkin]) -> Void) -> Void, window id: String,
                 screenshot: (@MainActor () async -> Texture?)?) -> Widget {
        let picture = es_picture_new()!, alive = Gtk.alive(picture)
        gtk_widget_set_focusable(picture, 0)
        gtk_widget_set_hexpand(picture, 0)
        gtk_widget_set_vexpand(picture, 0)
        gtk_widget_set_size_request(picture, Int32(box.width), Int32(box.height))
        if screenshot == nil { thumbnails[id] = nil }
        // Twice as many pixels as asked for, for displays with small ones.
        let side = 2 * max(box.width, box.height)
        var frames: [DeviceSkin] = []
        func show(_ skin: DeviceSkin) {
            guard alive.is else { return }
            // A foldable's other frame comes later.
            frames.append(skin)
            guard frames.count == 1 else { return }
            @MainActor func draw(_ screen: Texture?) {
                let skin = screen.flatMap { frames.fitting(CGSize(width: $0.width, height: $0.height)) } ?? skin
                // Upright devices wider than high are turned, and the other way round.
                let turned = screen.map { ($0.width > $0.height) != (skin.display.width > skin.display.height) } ?? false
                let paintable = skin.paintable(screen: screen, turns: turned ? 1 : 0, within: box)
                gtk_picture_set_paintable(es_picture(picture), paintable)
                g_object_unref(UnsafeMutableRawPointer(paintable))
            }
            // The page is made anew with every change; it goes on with the picture it had.
            draw(thumbnails[id])
            guard let screenshot else { return }
            Task { [weak self] in
                while alive.is {
                    let shown = self?.mirror(of: id)?.screen
                    if let screen = shown == nil ? await screenshot() : shown {
                        let small = await Task.detached { screen.reduced(to: side) }.value
                        guard alive.is else { return }
                        self?.thumbnails[id] = small
                        draw(small)
                    }
                    try? await Task.pause(for: .seconds(shown == nil ? 4 : 1))
                }
            }
        }
        var loaded = 0
        load { all in
            for skin in all.dropFirst(loaded) { SkinStore.shared.reduce(skin, to: side, then: show) }
            loaded = all.count
        }
        return picture
    }

    func actions(_ avd: Avd, start: Bool) -> [Gtk.Item?] {
        let status = manager.status(of: avd), stopped = status.isStopped
        var items: [Gtk.Item?] = []
        if start {
            items.append(stopped ? .init("启动") { [weak self] in self?.start(avd) } : .init("停止", enabled: status != .stopping) { [weak self] in self?.manager.stop(avd) })
            if !stopped { items.append(.init("显示窗口") { [weak self] in self?.open(avd) }) }
        }
        items.append(.init("冷启动", enabled: stopped) { [weak self] in self?.start(avd, coldBoot: true) })
        if start { items.append(.init("编辑…", enabled: stopped) { [weak self] in self?.edit(avd) }) }
        items.append(.init("复制") { [weak self] in self?.duplicate(avd) })
        items.append(.init("在文件管理器中显示") { [weak self] in if let self { es_show_folder(self.window, avd.folder.path) } })
        items.append(nil)
        if !stopped { items.append(.init("强制结束…") { [weak self] in self?.askToForceStop(avd) }) }
        items.append(.init("擦除数据…", enabled: stopped) { [weak self] in
            self?.confirm("擦除“\(avd.name)”的数据？", Self.wipeWarning, "擦除") { self?.manager.wipe(avd) }
        })
        items.append(.init("删除…", enabled: stopped && !manager.busy.contains(avd.id)) { [weak self] in
            self?.confirm("删除“\(avd.name)”？", Self.deleteWarning, "删除") { self?.manager.delete(avd) }
        })
        return items
    }

    static let wipeWarning = "已安装的应用、账号和快照都会被清除，相当于恢复出厂设置。"
    static let deleteWarning = "它的数据和快照会一起删除，无法撤销。系统镜像会保留。"

    private func askToForceStop(_ avd: Avd) {
        confirm("强制结束“\(avd.name)”？", DeviceManager.forceStopWarning, "强制结束") { [weak self] in self?.manager.forceStop(avd) }
    }

    func duplicate(_ avd: Avd) {
        let form = manager.copyForm(of: avd)
        Task {
            do { if let id = try await manager.save(form) { choice.tag = id } } catch { manager.errorMessage = error.localizedDescription }
        }
    }

    // MARK: - Other computers

    func detail(_ link: PeerLink) -> [Widget] {
        let icon = gtk_image_new_from_icon_name("network-server-symbolic")!
        gtk_image_set_pixel_size(es_image(icon), 48)
        let status = switch link.state {
        case .connecting: "正在连接…"
        case .failed: "未连接，会自动重试"
        case .online: "已连接"
        }
        var widgets = [Gtk.horizontal(16, [icon, Gtk.vertical(4, [Gtk.label(link.known.name, "title-1", wraps: true), Gtk.state(status, link.colour)])])]
        if case let .failed(why) = link.state { widgets.append(Gtk.notice(why)) }
        let online = link.state == .online, usable = online && link.remote.problem.isEmpty
        if online, !usable { widgets.append(Gtk.notice(link.remote.problem)) }
        widgets.append(Gtk.horizontal(8, (online ? [
            Gtk.button("新建模拟器", "suggested-action", enabled: usable) { [weak self] in self?.newAvd(on: link) },
            Gtk.button("系统镜像…", enabled: usable) { [weak self] in self?.showImages(on: link) },
        ] : [Gtk.button("重新连接", enabled: link.state != .connecting) { link.reconnect() }]) + [
            Gtk.button("取消配对…") { [weak self] in self?.askToForget(link) },
        ]))
        if online {
            func bytes(_ count: UInt64, _ style: ByteCountFormatter.CountStyle) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: style) }
            widgets.append(Gtk.facts("电脑", [
                ("系统", link.platform.title), ("地址", link.known.addresses.first ?? "—"), ("处理器", "\(link.remote.cpuCount) 核"),
                ("内存", bytes(link.remote.memoryBytes, .memory)), ("可用空间", bytes(link.remote.freeDiskBytes, .file)),
                ("模拟器", link.avds.isEmpty ? "还没有" : "\(link.avds.count) 个，\(link.avds.filter { $0.state != .stopped }.count) 个在运行"),
            ]))
        }
        return widgets
    }

    func actions(_ link: PeerLink) -> [Gtk.Item?] {
        let online = link.state == .online
        return [.init("新建模拟器…", enabled: online) { [weak self] in self?.newAvd(on: link) },
                .init("系统镜像…", enabled: online) { [weak self] in self?.showImages(on: link) }, nil,
                .init("重新连接") { link.reconnect() }, .init("取消配对…") { [weak self] in self?.askToForget(link) }]
    }

    private func askToForget(_ link: PeerLink) {
        confirm("取消和“\(link.known.name)”的配对？", "双方都不能再使用对方的模拟器。那台电脑上的模拟器和数据都会保留。", "取消配对") { [weak self] in
            self?.peers.forget(link.known.id)
        }
    }

    func detail(_ avd: PeerAvd, _ link: PeerLink) -> [Widget] {
        let online = link.state == .online, idle = online && avd.state == .stopped && !link.busy.contains(avd.id), connected = isConnected(avd, link)
        let icon = gtk_image_new_from_icon_name(avd.deviceCategory.icon)!
        gtk_image_set_pixel_size(es_image(icon), 56)
        let doing = switch avd.state {
        case .booting: "正在“\(link.known.name)”上启动…"
        case .running: !avd.failure.isEmpty ? "已启动，但是无法使用" : connected ? "已连接 · 在“\(link.known.name)”上运行" : "已启动，正在连接 adb…"
        case .stopping: "正在停止…"
        default: "已停止 · 在“\(link.known.name)”上运行，不占用这台电脑"
        }
        let status = !online ? "“\(link.known.name)”没有连接" : link.busy.contains(avd.id) ? "正在处理…" : doing
        var widgets = [Gtk.horizontal(16, [icon, Gtk.vertical(4, [Gtk.label(avd.name, "title-1", wraps: true),
                                                                 Gtk.state(status, !online || avd.state == .stopped ? "dim-label" : connected ? "success" : "warning")])])]
        if case let .failed(why) = link.state { widgets.append(Gtk.notice(why)) }
        if !avd.failure.isEmpty, idle || avd.state == .running { widgets.append(Gtk.notice(avd.failure)) }
        var buttons: [Widget] = []
        if avd.state == .stopped || !online {
            buttons.append(Gtk.button("启动", "suggested-action", enabled: idle && link.remote.problem.isEmpty) { [weak self] in self?.start(avd, link) })
            buttons.append(Gtk.button("编辑…", enabled: idle) { [weak self] in self?.edit(avd, on: link) })
        } else {
            buttons.append(Gtk.button("投屏", "suggested-action", enabled: avd.state != .stopping) { [weak self] in self?.mirror(avd, link) })
            buttons.append(Gtk.button("停止", enabled: avd.state != .stopping) { link.stop(avd) })
        }
        buttons.append(Gtk.menuButton("view-more-symbolic", "更多操作", actions(avd, link)))
        widgets.append(Gtk.horizontal(8, buttons))
        var rows = [("电脑", link.known.name), ("系统", avd.api.isEmpty ? "系统镜像缺失" : avd.api), ("架构", avd.abi.isEmpty ? "—" : avd.abi),
                    ("分辨率", avd.width == 0 ? "—" : "\(avd.width) × \(avd.height)"), ("内存", "\(avd.form.ramMb) MB"),
                    ("占用空间", avd.sizeBytes == 0 ? "—" : ByteCountFormatter.string(fromByteCount: Int64(clamping: avd.sizeBytes), countStyle: .file))]
        if connected, let serial = manager.phones.serial(ofRemote: link.deviceId(avd.id)) { rows.append(("adb 地址", serial)) }
        widgets.append(Gtk.facts("模拟器", rows))
        return widgets
    }

    func actions(_ avd: PeerAvd, _ link: PeerLink) -> [Gtk.Item?] {
        let online = link.state == .online, stopped = avd.state == .stopped && online && !link.busy.contains(avd.id)
        let first: [Gtk.Item?] = avd.state == .stopped
            ? [.init("启动", enabled: stopped) { [weak self] in self?.start(avd, link) }, .init("冷启动", enabled: stopped) { [weak self] in self?.start(avd, link, coldBoot: true) }]
            : [.init("投屏", enabled: online && avd.state != .stopping) { [weak self] in self?.mirror(avd, link) },
               .init("停止", enabled: online && avd.state != .stopping) { link.stop(avd) }]
        return first + [nil, .init("编辑…", enabled: stopped) { [weak self] in self?.edit(avd, on: link) },
                        .init("擦除数据…", enabled: stopped) { [weak self] in
                            self?.confirm("擦除“\(link.known.name)”上“\(avd.name)”的数据？", Self.wipeWarning, "擦除") { link.wipe(avd) }
                        },
                        .init("删除…", enabled: stopped) { [weak self] in
                            self?.confirm("删除“\(link.known.name)”上的“\(avd.name)”？", Self.deleteWarning, "删除") { link.delete(avd) }
                        }]
    }
}

extension PeerLink {
    var brief: String {
        switch state {
        case .connecting: "正在连接…"
        case .failed: "未连接"
        case .online: remote.problem.isEmpty ? "已连接" : "需要处理"
        }
    }
    var colour: String {
        switch state {
        case .connecting: "warning"
        case .failed: "dim-label"
        case .online: remote.problem.isEmpty ? "success" : "warning"
        }
    }

    /// What an emulator is doing, for its row; nil when it is stopped.
    func activity(_ avd: PeerAvd) -> String? {
        guard state == .online else { return "电脑未连接" }
        if busy.contains(avd.id) { return "正在处理…" }
        switch avd.state {
        case .booting: return "正在启动…"
        case .running: return avd.failure.isEmpty ? "正在连接…" : "无法使用"
        case .stopping: return "正在停止…"
        default: return avd.failure.isEmpty ? nil : "启动失败"
        }
    }
}

extension RunningEmulator {
    /// What is on its screen, upright.
    func screenshot() async -> Texture? {
        guard let grpcPort, !usesJwt, let client = try? EmulatorClient(port: grpcPort, token: grpcToken) else { return nil }
        let connection = Task { try await client.run() }
        defer { client.shutdown(); connection.cancel() }
        guard let png = try? await client.screenshotPNG() else { return nil }
        return png.withUnsafeBytes { es_texture_decode($0.baseAddress, gsize($0.count)) }.map(Texture.init(taking:))
    }
}
