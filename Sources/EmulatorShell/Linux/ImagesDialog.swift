import CGtk
import Foundation
import Observation

/// The system images on a computer, and those it can download.
@MainActor
final class ImagesDialog {
    struct Place {
        let title: String
        let images: () -> [SystemImage]
        let isLoading: () -> Bool
        /// 0...1 while an image is being downloaded.
        let progress: (SystemImage) -> Double?
        let detail: (SystemImage) -> [String]
        let download: (SystemImage) -> Void
        var cancel: ((SystemImage) -> Void)?
        /// nil for images that cannot be deleted from here.
        var delete: ((SystemImage) -> Void)?
        var canDelete: (SystemImage) -> Bool = { _ in false }
        let isUsable: () -> Bool
        /// Whether to offer listing the images of other processors.
        let platforms: Bool
        let hint: String
    }

    @Observable
    final class Filter {
        var family: ImageFamily?
        var preview = false
        var all = false
    }

    private let place: Place
    private let filter = Filter()
    private let list = gtk_list_box_new()!
    private let dialog: Widget
    /// What is listed, so that only a change of it makes the rows anew.
    private var listed: [SystemImage]?

    init(_ place: Place, over window: Widget) {
        self.place = place
        let spinner = adw_spinner_new()!
        let families: [ImageFamily] = [.phone, .wear, .tv, .auto]
        let filter = self.filter
        let model = Gtk.strings(["全部类别"] + families.map(\.title))
        let family = gtk_drop_down_new(es_list_model(model), nil)!
        Gtk.on(family, "notify::selected", argument: { _ in
            let index = Int(gtk_drop_down_get_selected(es_drop_down(family)))
            filter.family = index == 0 ? nil : families[min(index, families.count) - 1]
        })
        func check(_ title: String, _ path: ReferenceWritableKeyPath<Filter, Bool>) -> Widget {
            let check = gtk_check_button_new_with_label(title)!
            Gtk.on(check, "toggled") { filter[keyPath: path] = gtk_check_button_get_active(es_check(check)) != 0 }
            return check
        }
        let bar = Gtk.horizontal(12, [family] + (place.platforms ? [check("显示全部平台的镜像", \.all)] : []) + [check("显示预览版和 Canary", \.preview), spinner])
        gtk_widget_add_css_class(list, "boxed-list")
        gtk_list_box_set_selection_mode(es_list(list), GTK_SELECTION_NONE)
        gtk_widget_set_valign(list, GTK_ALIGN_START)
        Gtk.margins(list, 2)
        let content = Gtk.vertical(12, [bar, Gtk.scrolled(list), Gtk.label(place.hint, "caption", "dim-label", wraps: true)])
        Gtk.margins(content, 18)
        dialog = Gtk.dialog(place.title, width: 760, height: 620, content)
        Gtk.on(dialog, "closed") { [self] in _ = self }
        Gtk.present(dialog, over: window)
        Gtk.follow(dialog) { [weak self] in self?.fill() }
        Gtk.follow(dialog) { gtk_widget_set_visible(spinner, place.isLoading() ? 1 : 0) }
    }

    private func fill() {
        let images = place.images().filter {
            (filter.family == nil || $0.family == filter.family) && (filter.preview || !$0.isPreview) && $0.family != .other
                && (!place.platforms || filter.all || $0.runsOnThisMac)
        }
        guard images != listed else { return }
        listed = images
        gtk_list_box_remove_all(es_list(list))
        for image in images {
            let row = Gtk.row(image.apiLabel), end = Gtk.horizontal(8)
            gtk_widget_set_valign(end, GTK_ALIGN_CENTER)
            adw_action_row_add_suffix(es_action_row(row), end)
            gtk_list_box_append(es_list(list), row)
            Gtk.follow(row) { [weak self] in self?.update(row, end, image) }
        }
        if images.isEmpty { gtk_list_box_append(es_list(list), Gtk.row(place.isLoading() ? "正在获取可下载列表…" : "没有符合条件的镜像")) }
    }

    private func update(_ row: Widget, _ end: Widget, _ image: SystemImage) {
        let place = self.place, progress = place.progress(image)
        adw_action_row_set_subtitle(es_action_row(row), ([image.kindLabel] + (filter.all ? [image.platformLabel] : []) + place.detail(image)).joined(separator: " · "))
        Gtk.empty(end)
        func add(_ widget: Widget) { gtk_box_append(es_box(end), widget) }
        if let progress {
            let bar = gtk_progress_bar_new()!
            gtk_progress_bar_set_fraction(es_progress(bar), min(max(progress, 0), 1))
            gtk_widget_set_valign(bar, GTK_ALIGN_CENTER)
            gtk_widget_set_size_request(bar, 110, -1)
            add(bar)
            add(Gtk.label("\(Int(progress * 100))%", "caption", "numeric"))
            if let cancel = place.cancel { add(Gtk.button("取消", "flat") { cancel(image) }) }
            return
        }
        switch image.status {
        case .installed: if let delete = place.delete { add(Gtk.button("删除…", "flat", enabled: place.canDelete(image)) { delete(image) }) }
        case .broken: add(Gtk.button("重新下载", enabled: place.isUsable()) { place.download(image) })
        case .available: add(Gtk.button("下载", enabled: place.isUsable()) { place.download(image) })
        }
    }
}

extension MainWindow {
    func showImages() {
        guard manager.sdkInstalled else { return manager.errorMessage = "还没有 Android SDK，不能下载系统镜像。" }
        let manager = self.manager
        manager.refreshAvailableImages()
        manager.measureSizes()
        _ = ImagesDialog(.init(
            title: "系统镜像", images: { manager.images }, isLoading: { manager.loadingAvailableImages }, progress: { manager.downloads[$0.id] },
            detail: { image in
                switch image.status {
                case .installed:
                    ["已安装"] + [manager.imageSizes[image.id].map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }, manager.isInUse(image) ? "使用中" : nil].compactMap { $0 }
                case .broken: ["安装不完整"]
                case .available: image.runsOnThisMac ? [] : ["\(HostPlatform.computer)运行不了"]
                }
            },
            download: { manager.download($0) }, cancel: { manager.cancelDownload($0) },
            delete: { [weak self] image in
                self?.confirm("删除 \(image.apiLabel) · \(image.kindLabel)？", "以后需要时可以重新下载。", "删除") { manager.uninstall(image) }
            },
            canDelete: { !manager.isInUse($0) && !manager.busy.contains($0.id) },
            isUsable: { true }, platforms: true,
            hint: "正被模拟器使用的镜像不能删除。SDK 位置：\(Sdk.displayPath(Sdk.root)) · 本机：\(HostPlatform.chip)"), over: window)
    }

    func showImages(on link: PeerLink) {
        link.loadCatalog(refresh: true)
        _ = ImagesDialog(.init(
            title: "“\(link.known.name)”上的系统镜像", images: { link.images }, isLoading: { link.loadingCatalog },
            progress: { image in link.remote.downloads.first { $0.package == image.id }?.progress },
            detail: { $0.status == .installed ? ["已下载"] : [] }, download: { link.download($0.id) },
            isUsable: { link.state == .online }, platforms: false,
            hint: "镜像下载到那台电脑上，不占用这台电脑的空间。"), over: window)
    }
}
