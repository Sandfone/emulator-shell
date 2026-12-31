import CGtk
import Foundation

/// Where the form's emulator is to be: here or on another computer.
@MainActor
struct FormPlace {
    struct Kind { let id: String, name: String, category: DeviceCategory }

    let title: (_ isEdit: Bool) -> String
    let kinds: () -> [Kind]
    let images: () -> [SystemImage]
    let category: (AvdForm) -> DeviceCategory
    let setKind: (String, inout AvdForm) -> Void
    let nameError: (AvdForm) -> String?
    let imageProblem: (AvdForm, DeviceCategory) -> String?
    let isBusy: () -> Bool
    let isUsable: () -> Bool
    let gpu: String
    /// Only the computer the emulator runs on has cameras to offer.
    let cameras: Bool
    let skin: ((String) -> DeviceType?)?
    let submit: (AvdForm, @escaping @MainActor () -> Void) -> Void
    let showImages: () -> Void
}

/// Creates an emulator or changes one.
@MainActor
final class FormDialog {
    private let place: FormPlace
    private var form: AvdForm
    private let dialog: Widget
    private let preview = es_picture_new()!
    private let problem = Gtk.label("", "error", wraps: true)
    private let busy = adw_spinner_new()!
    private var save: Widget!
    private var name: Widget!, image: Widget!, landscape: Widget!
    /// The images offered, as listed.
    private var offered: [SystemImage] = []
    private var offeredFor: DeviceCategory?
    /// The kind whose picture is shown.
    private var shownKind: String?
    /// While fields are filled from here, not by the user.
    private var filling = false

    init(_ form: AvdForm, _ place: FormPlace, over window: Widget) {
        self.form = form
        self.place = place
        let content = Gtk.vertical(18)
        dialog = Gtk.dialog(place.title(form.isEdit), width: 660, height: 640, Gtk.scrolled(content))
        build(content)
        Gtk.on(dialog, "closed") { [self] in _ = self }
        Gtk.present(dialog, over: window)
        Gtk.follow(dialog) { [weak self] in self?.refresh() }
    }

    private func build(_ content: Widget) {
        let kinds = place.kinds()
        name = Gtk.entry("名称", form.name) { [weak self] text in
            guard let self, !self.filling, text != self.form.name else { return }
            self.form.name = text
            self.form.nameTouched = true
            self.refresh()
        }
        let kind: Widget
        if form.isEdit {
            kind = Gtk.row("设备类型", end: [Gtk.label(kinds.first { $0.id == form.deviceTypeId }?.name ?? form.deviceTypeId, "dim-label")])
        } else {
            let sorted = DeviceCategory.allCases.flatMap { category in kinds.filter { $0.category == category } }
            kind = Gtk.choice("设备类型", sorted.map { $0.category == .phone ? $0.name : "\($0.name)（\($0.category.title)）" },
                              sorted.firstIndex { $0.id == form.deviceTypeId } ?? 0, searches: true) { [weak self] index in
                guard let self, self.form.deviceTypeId != sorted[index].id else { return }
                self.place.setKind(sorted[index].id, &self.form)
                self.filling = true
                gtk_editable_set_text(es_editable(self.name), self.form.name)
                adw_combo_row_set_selected(es_combo_row(self.landscape), self.form.landscape ? 1 : 0)
                self.filling = false
                self.refresh()
            }
        }
        image = Gtk.choice("系统镜像", [], 0) { [weak self] index in
            guard let self, !self.filling, self.offered.indices.contains(index) else { return }
            self.form.imageId = self.offered[index].id
            self.refresh()
        }
        let more = Gtk.row("下载其他系统镜像…", end: [gtk_image_new_from_icon_name("go-next-symbolic")])
        gtk_list_box_row_set_activatable(es_row(more), 1)
        Gtk.on(more, "activated") { [weak self] in self?.place.showImages() }

        let advanced = adw_expander_row_new()!
        adw_preferences_row_set_title(es_preferences_row(advanced), "高级设置")
        landscape = Gtk.choice("初始方向", ["竖屏", "横屏"], form.landscape ? 1 : 0) { [weak self] in self?.form.landscape = $0 == 1 }
        func number(_ title: String, _ path: WritableKeyPath<AvdForm, String>, enabled: Bool = true) -> Widget {
            Gtk.entry(title, form[keyPath: path], enabled: enabled) { [weak self] in
                self?.form[keyPath: path] = $0.trimmingCharacters(in: .whitespaces)
                self?.refresh()
            }
        }
        func camera(_ title: String, _ path: WritableKeyPath<AvdForm, String>, _ options: [(String, String)]) -> Widget {
            Gtk.choice(title, options.map(\.1), options.firstIndex { $0.0 == form[keyPath: path] } ?? 0) { [weak self] in self?.form[keyPath: path] = options[$0].0 }
        }
        let rows = [
            number("内存（MB）", \.ramMB), number("内部存储（GB）", \.dataGB), number("SD 卡（MB）", \.sdMB, enabled: !form.isEdit),
            Gtk.choice("图形", [place.gpu, "软件渲染"], form.hostGpu ? 0 : 1) { [weak self] in self?.form.hostGpu = $0 == 0 },
            Gtk.choice("启动方式", ["快速启动（保存快照）", "每次冷启动"], form.coldBoot ? 1 : 0) { [weak self] in self?.form.coldBoot = $0 == 1 },
        ] + (place.cameras ? [
            camera("后置摄像头", \.cameraBack, [("virtualscene", "虚拟场景"), ("emulated", "模拟"), ("webcam0", HostPlatform.camera), ("none", "无")]),
            camera("前置摄像头", \.cameraFront, [("emulated", "模拟"), ("webcam0", HostPlatform.camera), ("none", "无")]),
        ] : []) + [landscape!]
        for row in rows { adw_expander_row_add_row(es_expander_row(advanced), row) }

        let fields = Gtk.vertical(12, [Gtk.group("", [name, kind, image, more]), Gtk.group("", [advanced]), problem])
        gtk_widget_set_hexpand(fields, 1)
        if place.skin == nil {
            gtk_box_append(es_box(content), fields)
        } else {
            gtk_widget_set_size_request(preview, 120, 250)
            gtk_widget_set_hexpand(preview, 0)
            gtk_widget_set_focusable(preview, 0)
            gtk_widget_set_valign(preview, GTK_ALIGN_START)
            gtk_box_append(es_box(content), Gtk.horizontal(22, [preview, fields]))
        }
        save = Gtk.button(form.isEdit ? "保存" : "创建", "suggested-action") { [weak self] in
            guard let self else { return }
            self.place.submit(self.form) { [weak self] in if let self { adw_dialog_force_close(es_dialog(self.dialog)) } }
        }
        let bar = Gtk.horizontal(8, [busy, save])
        gtk_widget_set_halign(bar, GTK_ALIGN_END)
        gtk_box_append(es_box(content), bar)
        Gtk.margins(content, 22)
    }

    /// The chosen image after the list of them was open: the first one that fits, if there was none.
    private func refresh() {
        let category = place.category(form)
        let fitting = place.images().filter { $0.family == category.family && $0.status != .available && $0.runsOnThisMac }
        if fitting != offered || category != offeredFor {
            if !fitting.contains(where: { $0.id == form.imageId }) {
                form.imageId = (fitting.first { !$0.isPreview && $0.status == .installed } ?? fitting.first)?.id
            }
            (offered, offeredFor) = (fitting, category)
            filling = true
            Gtk.choose(image, fitting.isEmpty ? ["没有已安装的\(category.title)镜像"]
                : fitting.map { "\($0.apiLabel) · \($0.kindLabel)" + ($0.status == .broken ? "（安装不完整）" : "") }, fitting.firstIndex { $0.id == form.imageId } ?? 0)
            filling = false
        } else if let index = fitting.firstIndex(where: { $0.id == form.imageId }), index != Int(adw_combo_row_get_selected(es_combo_row(image))) {
            adw_combo_row_set_selected(es_combo_row(image), guint(index))
        }
        let numbers = [form.ramMB, form.dataGB, form.sdMB].allSatisfy { UInt32($0) != nil }
        let why = place.nameError(form) ?? place.imageProblem(form, category) ?? (numbers ? nil : "内存和存储要填数字。")
        gtk_label_set_text(es_label(problem), why ?? "")
        gtk_widget_set_visible(problem, why == nil ? 0 : 1)
        gtk_widget_set_sensitive(save, why == nil && !place.isBusy() && place.isUsable() ? 1 : 0)
        gtk_widget_set_visible(busy, place.isBusy() ? 1 : 0)
        guard let skin = place.skin, shownKind != form.deviceTypeId else { return }
        shownKind = form.deviceTypeId
        SkinStore.shared.load(skin(form.deviceTypeId), landscape: category.isLandscape) { [weak self, kind = form.deviceTypeId] skin in
            guard let self, self.shownKind == kind else { return }
            let paintable = skin.paintable(screen: nil, within: CGSize(width: 120, height: 250))
            gtk_picture_set_paintable(es_picture(self.preview), paintable)
            g_object_unref(UnsafeMutableRawPointer(paintable))
        }
    }
}

extension MainWindow {
    func newAvd() {
        guard manager.sdkInstalled else { return manager.errorMessage = "还没有 Android SDK，不能新建模拟器。" }
        showForm(manager.newForm())
    }

    func edit(_ avd: Avd) { showForm(manager.editForm(for: avd)) }

    private func showForm(_ form: AvdForm) {
        let manager = self.manager
        _ = FormDialog(form, FormPlace(
            title: { $0 ? "编辑模拟器" : "新建模拟器" },
            kinds: { manager.deviceTypes.map { .init(id: $0.id, name: $0.name, category: $0.category) } },
            images: { manager.images },
            category: { form in
                if let type = manager.deviceTypes.first(where: { $0.id == form.deviceTypeId }) { return type.category }
                if case let .edit(id) = form.mode, let avd = manager.avds.first(where: { $0.id == id }) { return manager.category(of: avd) }
                return .phone
            },
            setKind: { id, form in manager.setType(id, in: &form) },
            nameError: { manager.nameError($0) },
            imageProblem: { manager.imageProblem($0, category: $1) },
            isBusy: { manager.busy.contains("form") }, isUsable: { true },
            gpu: "主机 GPU（推荐）", cameras: true,
            skin: { id in manager.deviceTypes.first { $0.id == id } },
            submit: { [weak self] form, done in
                manager.busy.insert("form")
                Task {
                    defer { manager.busy.remove("form") }
                    do {
                        if let id = try await manager.save(form) { self?.choice.tag = id }
                        done()
                    } catch { manager.errorMessage = error.localizedDescription }
                }
            },
            showImages: { [weak self] in self?.showImages() }), over: window)
    }

    func newAvd(on link: PeerLink) { showForm(nil, on: link) }

    func edit(_ avd: PeerAvd, on link: PeerLink) {
        var form = AvdForm(avd.form)
        form.mode = .edit(avd.id)
        form.nameTouched = true
        showForm(form, on: link)
    }

    private func showForm(_ given: AvdForm?, on link: PeerLink) {
        guard !link.catalog.deviceTypes.isEmpty else {
            // Asked for once connected, and again here; it takes the other computer a moment.
            link.loadCatalog()
            Task { [weak self] in
                for _ in 0..<100 where link.catalog.deviceTypes.isEmpty { try? await Task.pause(for: .milliseconds(200)) }
                if link.catalog.deviceTypes.isEmpty { self?.manager.errorMessage = "没有读到“\(link.known.name)”的设备类型，请稍后再试。" } else { self?.showForm(given, on: link) }
            }
            return
        }
        var form = given ?? AvdForm()
        if given == nil {
            let types = link.catalog.deviceTypes
            let type = types.first { $0.id == form.deviceTypeId } ?? types.first { $0.category == DeviceCategory.phone.rawValue } ?? types[0]
            link.setType(type.id, in: &form)
        }
        _ = FormDialog(form, FormPlace(
            title: { $0 ? "编辑“\(link.known.name)”上的模拟器" : "在“\(link.known.name)”上新建模拟器" },
            kinds: { link.catalog.deviceTypes.map { .init(id: $0.id, name: $0.name, category: DeviceCategory(rawValue: $0.category) ?? .phone) } },
            // What fits its processor, not this one's.
            images: { link.images },
            category: { form in
                if let category = link.category(ofType: form.deviceTypeId) { return category }
                if case let .edit(id) = form.mode, let avd = link.avds.first(where: { $0.id == id }) { return avd.deviceCategory }
                return .phone
            },
            setKind: { link.setType($0, in: &$1) },
            nameError: { form in
                if form.name.trimmingCharacters(in: .whitespaces).isEmpty { return "请输入名称。" }
                if !form.isEdit, link.avds.contains(where: { $0.id == Avd.id(for: form.name) }) { return "那台电脑上已经有同名的模拟器。" }
                return nil
            },
            imageProblem: { form, _ in link.images.first { $0.id == form.imageId }?.status == .installed ? nil : "请选择已下载的系统镜像。" },
            isBusy: { link.busy.contains("form") }, isUsable: { link.state == .online },
            gpu: "那台电脑的 GPU（推荐）", cameras: false, skin: nil,
            submit: { link.submit($0, then: $1) },
            showImages: { [weak self] in self?.showImages(on: link) }), over: window)
    }
}
