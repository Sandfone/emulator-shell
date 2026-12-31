import CGtk
import Foundation

// Getting an Android SDK, and choosing among several.

extension MainWindow {
    /// What the right side shows while there is no SDK, and while one is being installed.
    func onboarding() -> [Widget] {
        switch manager.installer.phase {
        case .installing: return installing()
        case .failed: return failed()
        case .idle, .done:
            if case .found = manager.java { return missing() }
            return javaMissing()
        }
    }

    private func heading(_ icon: String, _ title: String, _ text: String) -> Widget {
        let image = gtk_image_new_from_icon_name(icon)!
        gtk_image_set_pixel_size(es_image(image), 56)
        gtk_widget_add_css_class(image, "dim-label")
        return Gtk.vertical(10, [image, Gtk.label(title, "title-1", centered: true), Gtk.label(text, "dim-label", wraps: true, centered: true)])
    }

    private func pill(_ title: String, _ classes: String..., run: @escaping @MainActor () -> Void) -> Widget {
        let button = Gtk.button(title, "pill", action: run)
        for name in classes { gtk_widget_add_css_class(button, name) }
        gtk_widget_set_halign(button, GTK_ALIGN_CENTER)
        return button
    }

    private func line(_ widgets: [Widget]) -> Widget {
        let line = Gtk.horizontal(8, widgets)
        gtk_widget_set_halign(line, GTK_ALIGN_CENTER)
        return line
    }

    private func missing() -> [Widget] {
        let installer = manager.installer
        // Not from here: it changes what this page follows.
        DispatchQueue.main.async { MainActor.assumeIsolated { installer.loadManifest() } }
        var widgets = [heading("folder-download-symbolic", "没有检测到 Android SDK",
                               "Emulator Shell 要用 Android SDK 里的模拟器和 adb 运行设备，在 \(Sdk.displayPath(Sdk.defaultRoot)) 没有找到它。只用其他电脑上的模拟器时不需要它，但要有 adb。")]
        if let error = manager.sdkFolderError { widgets.append(Gtk.notice(error)) }
        widgets += [components(), location(installer.remainingBytes.map { "共 \(SdkInstaller.size($0))" })]
        if let error = installer.manifestError { widgets.append(Gtk.label("读不到下载列表：\(error)", "error", wraps: true)) }
        widgets.append(pill("下载并安装", "suggested-action") { installer.install() })
        let license = Gtk.button("Android SDK 许可协议", "flat") { [weak self] in self?.showLicense() }
        widgets.append(line([Gtk.label("点击即表示同意", "dim-label"), license]))
        widgets.append(otherwise())
        return widgets
    }

    private func installing() -> [Widget] {
        let installer = manager.installer, step = installer.step, bar = gtk_progress_bar_new()!
        gtk_progress_bar_set_fraction(es_progress(bar), installer.overallProgress)
        return [heading("folder-download-symbolic", "正在下载 Android SDK", "装好后会自动打开设备列表。下载期间可以继续用别的应用，但请不要退出 Emulator Shell。"),
                Gtk.vertical(6, [Gtk.label("第 \(step.current) 步，共 \(step.total) 步 · \(Int(installer.overallProgress * 100))%", "caption"), bar]),
                components(), location(nil), pill("取消") { installer.cancel() }]
    }

    private func failed() -> [Widget] {
        let installer = manager.installer
        return [heading("dialog-warning-symbolic", "Android SDK 没有装完", "已经装好的组件会保留，重试时只下载剩下的。"), components(),
                location(installer.remainingBytes.map { "还需 \(SdkInstaller.size($0))" }), pill("重试", "suggested-action") { installer.install() }, otherwise()]
    }

    private func components() -> Widget {
        Gtk.group("", manager.installer.components.map { component in
            let end: Widget
            switch component.status {
            case .installed:
                end = gtk_image_new_from_icon_name("object-select-symbolic")
                gtk_widget_add_css_class(end, "success")
            case .failed:
                end = gtk_image_new_from_icon_name("dialog-warning-symbolic")
                gtk_widget_add_css_class(end, "error")
            case .installing, .downloading: end = adw_spinner_new()
            case .pending: end = gtk_image_new_from_icon_name("package-x-generic-symbolic")
            }
            return Gtk.row(component.title, subtitle: component.progressText, end: [end])
        })
    }

    private func location(_ trailing: String?) -> Widget {
        Gtk.label((["安装到 \(Sdk.displayPath(manager.installer.target))"] + [trailing].compactMap { $0 }).joined(separator: " · "), "caption", "dim-label", centered: true)
    }

    private func otherwise() -> Widget {
        line([Gtk.label("已经有 SDK？", "dim-label"), Gtk.button("选择 SDK 文件夹…", "flat") { [weak self] in self?.chooseSdk() },
              Gtk.button("重新检测", "flat") { [weak self] in self?.manager.refreshEnvironment() }])
    }

    /// The SDK's tools need Java to be downloaded with and to create devices.
    private func javaMissing() -> [Widget] {
        var title = "需要先安装 Java", found = "没有找到"
        if case let .tooOld(_, version) = manager.java { (title, found) = ("Java 版本太旧", "只找到 Java \(version)") }
        var widgets = [heading("application-x-executable-symbolic", title,
                               "没有检测到 Android SDK。SDK 的工具要用 Java \(Java.minimumVersion) 或更高版本，\(HostPlatform.computer)上\(found)。")]
        if let error = manager.javaFolderError { widgets.append(Gtk.notice(error)) }
        widgets += [Gtk.label("在终端里安装 Java，装好后点“重新检测”：", wraps: true), copyable("sudo apt install openjdk-21-jre-headless"),
                    line([Gtk.button("重新检测", "suggested-action") { [weak self] in self?.manager.refreshEnvironment() },
                          Gtk.button("选择 Java 位置…") { [weak self] in
                              guard let self else { return }
                              Gtk.chooseFolder(over: self.window, "选择 Java 17 或更高版本的文件夹") { [weak self] in self?.manager.takeJava($0) }
                          }])]
        if let error = manager.sdkFolderError { widgets.append(Gtk.notice(error)) }
        widgets.append(line([Gtk.label("已经有 SDK？", "dim-label"), Gtk.button("选择 SDK 文件夹…", "flat") { [weak self] in self?.chooseSdk() }]))
        return widgets
    }

    private func chooseSdk() {
        Gtk.chooseFolder(over: window, "选择 Android SDK 所在的文件夹（含有 emulator、platform-tools 的那个）") { [weak self] in self?.manager.takeSdkFolder($0) }
    }

    private func showLicense() {
        let installer = manager.installer
        installer.loadManifest()
        // Not selectable: with the focus it would open selected, at its end.
        let text = Gtk.label("", wraps: true)
        Gtk.margins(text, 18)
        Gtk.present(Gtk.dialog("Android SDK 许可协议", width: 640, height: 540, Gtk.scrolled(text)), over: window)
        Gtk.follow(text) { gtk_label_set_text(es_label(text), installer.licenseText ?? installer.manifestError.map { "读不到许可协议：\($0)" } ?? "正在读取…") }
    }

    /// Every SDK on this computer, to switch between them or add one.
    func showSdks() {
        let content = Gtk.vertical(14), window = self.window, manager = self.manager
        Gtk.margins(content, 24)
        let dialog = Gtk.dialog("Android SDK", width: 640, content)
        var selection: SdkFolder?
        let use = Gtk.button("使用这份 SDK", "suggested-action") {
            if let selection { manager.useSdk(selection.url) }
            _ = adw_dialog_close(es_dialog(dialog))
        }
        let list = Gtk.vertical(0), problem = Gtk.label("", "error", wraps: true)
        gtk_widget_set_visible(problem, 0)
        func choose(_ folder: SdkFolder) {
            selection = folder
            gtk_widget_set_sensitive(use, folder.id == Sdk.root.standardizedFileURL.path && Sdk.isInstalled ? 0 : 1)
        }
        func scan(_ wanted: String) {
            let folders = SdkFolder.scan(), chosen = folders.first { $0.id == wanted && $0.isSdk } ?? folders.first(where: \.isSdk)
            Gtk.empty(list)
            gtk_widget_set_sensitive(use, 0)
            var first: Widget?
            gtk_box_append(es_box(list), folders.isEmpty ? Gtk.label("\(HostPlatform.computer)上没有找到 SDK", "dim-label") : Gtk.group("", folders.map { folder in
                let check = gtk_check_button_new()!
                if let first { gtk_check_button_set_group(es_check(check), es_check(first)) } else { first = check }
                Gtk.on(check, "toggled") { if gtk_check_button_get_active(es_check(check)) != 0 { choose(folder) } }
                if folder == chosen { gtk_check_button_set_active(es_check(check), 1) }
                let tags = (folder.id == Sdk.root.standardizedFileURL.path && Sdk.isInstalled ? ["正在使用"] : []) + folder.tags
                let row = Gtk.row(([Sdk.displayPath(folder.url)] + tags).joined(separator: " · "),
                                  subtitle: [folder.summary, folder.missing ?? ""].filter { !$0.isEmpty }.joined(separator: " · "), end: [check])
                gtk_widget_set_sensitive(row, folder.isSdk ? 1 : 0)
                adw_action_row_set_activatable_widget(es_action_row(row), check)
                return row
            }))
        }
        let add = Gtk.button("添加文件夹…", "flat") {
            Gtk.chooseFolder(over: window, "选择 Android SDK 所在的文件夹") { picked in
                let sdk = SdkFolder.sdk(in: picked)
                gtk_label_set_text(es_label(problem), sdk == nil ? SdkFolder.refusal(picked) : "")
                gtk_widget_set_visible(problem, sdk == nil ? 1 : 0)
                if let sdk { SdkFolder.remember(sdk); scan(sdk.standardizedFileURL.path) }
            }
        }
        let show = Gtk.button("在文件管理器中显示", "flat") { if let selection { es_show_folder(window, selection.url.path) } }
        let again = Gtk.button("重新查找", "flat") { scan(selection?.id ?? "") }
        gtk_widget_set_halign(use, GTK_ALIGN_END)
        for widget in [Gtk.label("启动模拟器、运行 adb、新建设备都用选中的这份 SDK。", "dim-label", wraps: true), list, problem, Gtk.horizontal(4, [add, show, again]),
                       Gtk.label("切换后，正在运行的设备不受影响，下次启动时用新的 SDK。模拟器列表来自 \(Sdk.displayPath(Sdk.avdHome))，各份 SDK 共用；用到的系统镜像不在新 SDK 里的设备会标出来。",
                                 "caption", "dim-label", wraps: true), use] { gtk_box_append(es_box(content), widget) }
        scan(Sdk.root.standardizedFileURL.path)
        Gtk.present(dialog, over: window)
    }
}

/// Used by the shared installer: what stood where a part goes is not lost.
func moveToTrash(_ url: URL) throws {
    let file = g_file_new_for_path(url.path)
    defer { g_object_unref(UnsafeMutableRawPointer(file)) }
    var error: UnsafeMutablePointer<GError>?
    guard g_file_trash(file, nil, &error) == 0 else { return }
    defer { g_clear_error(&error) }
    throw ShellError(error.map { String(cString: $0.pointee.message) } ?? "不能移到回收站")
}
