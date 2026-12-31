import CGtk
import Foundation
import Observation

/// The little of GTK this app needs, in Swift. Widgets are plain GTK pointers, owned by their parents.
typealias Widget = UnsafeMutablePointer<GtkWidget>

@MainActor
enum Gtk {
    private final class Action {
        let run: @MainActor (UnsafeMutableRawPointer) -> Void
        init(_ run: @escaping @MainActor (UnsafeMutableRawPointer) -> Void) { self.run = run }
    }

    /// Runs `action` with the signal's first argument after the object, or the object if it has none. Only for signals
    /// of one such argument at most and without a return value.
    static func on(_ object: UnsafeMutableRawPointer, _ signal: String, _ action: @escaping @MainActor () -> Void) {
        let callback: @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Void = { object, data in
            let action = Unmanaged<Action>.fromOpaque(data).takeUnretainedValue()
            MainActor.assumeIsolated { action.run(object) }
        }
        es_connect(object, signal, unsafeBitCast(callback, to: GCallback.self), box { _ in action() }, release)
    }

    /// For signals and property notifications with one argument, which is handed over.
    static func on(_ object: UnsafeMutableRawPointer, _ signal: String, argument action: @escaping @MainActor (UnsafeMutableRawPointer?) -> Void) {
        let callback: @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer?, UnsafeMutableRawPointer) -> Void = { object, argument, data in
            let action = Unmanaged<Argument>.fromOpaque(data).takeUnretainedValue()
            MainActor.assumeIsolated { action.run(argument) }
        }
        es_connect(object, signal, unsafeBitCast(callback, to: GCallback.self),
                   Unmanaged.passRetained(Argument(action)).toOpaque(), { data, _ in Unmanaged<Argument>.fromOpaque(data!).release() })
    }

    private final class Argument {
        let run: @MainActor (UnsafeMutableRawPointer?) -> Void
        init(_ run: @escaping @MainActor (UnsafeMutableRawPointer?) -> Void) { self.run = run }
    }

    private static func box(_ run: @escaping @MainActor (UnsafeMutableRawPointer) -> Void) -> UnsafeMutableRawPointer {
        Unmanaged.passRetained(Action(run)).toOpaque()
    }
    private static let release: GClosureNotify = { data, _ in Unmanaged<Action>.fromOpaque(data!).release() }

    // MARK: - Widgets

    static func vertical(_ spacing: Int32 = 12, _ children: [Widget] = []) -> Widget { stack(GTK_ORIENTATION_VERTICAL, spacing, children) }
    static func horizontal(_ spacing: Int32 = 8, _ children: [Widget] = []) -> Widget { stack(GTK_ORIENTATION_HORIZONTAL, spacing, children) }

    private static func stack(_ orientation: GtkOrientation, _ spacing: Int32, _ children: [Widget]) -> Widget {
        let box = gtk_box_new(orientation, spacing)!
        for child in children { gtk_box_append(es_box(box), child) }
        return box
    }

    static func label(_ text: String, _ classes: String..., wraps: Bool = false, selectable: Bool = false, centered: Bool = false) -> Widget {
        let label = gtk_label_new(text)!
        for name in classes { gtk_widget_add_css_class(label, name) }
        gtk_label_set_xalign(es_label(label), centered ? 0.5 : 0)
        gtk_label_set_wrap(es_label(label), wraps ? 1 : 0)
        if centered { gtk_label_set_justify(es_label(label), GTK_JUSTIFY_CENTER) }
        if !wraps { gtk_label_set_ellipsize(es_label(label), PANGO_ELLIPSIZE_END) }
        gtk_label_set_selectable(es_label(label), selectable ? 1 : 0)
        return label
    }

    static func button(_ title: String, _ classes: String..., enabled: Bool = true, action: @escaping @MainActor () -> Void) -> Widget {
        let button = gtk_button_new_with_label(title)!
        for name in classes { gtk_widget_add_css_class(button, name) }
        gtk_widget_set_sensitive(button, enabled ? 1 : 0)
        on(button, "clicked", action)
        return button
    }

    static func margins(_ widget: Widget, _ size: Int32) {
        gtk_widget_set_margin_start(widget, size)
        gtk_widget_set_margin_end(widget, size)
        gtk_widget_set_margin_top(widget, size)
        gtk_widget_set_margin_bottom(widget, size)
    }

    static func scrolled(_ child: Widget) -> Widget {
        let scrolled = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_policy(es_scrolled(scrolled), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_child(es_scrolled(scrolled), child)
        gtk_widget_set_vexpand(scrolled, 1)
        return scrolled
    }

    static func empty(_ box: Widget) {
        while let child = gtk_widget_get_first_child(box) { gtk_box_remove(es_box(box), child) }
    }

    /// A row with a title and, below or at its end, a value.
    static func row(_ title: String, subtitle: String = "", end: [Widget] = []) -> Widget {
        let row = adw_action_row_new()!
        adw_preferences_row_set_use_markup(es_preferences_row(row), 0)
        adw_preferences_row_set_title(es_preferences_row(row), title)
        if !subtitle.isEmpty { adw_action_row_set_subtitle(es_action_row(row), subtitle) }
        for widget in end {
            gtk_widget_set_valign(widget, GTK_ALIGN_CENTER)
            adw_action_row_add_suffix(es_action_row(row), widget)
        }
        return row
    }

    static func group(_ title: String, _ rows: [Widget]) -> Widget {
        let group = adw_preferences_group_new()!
        if !title.isEmpty { adw_preferences_group_set_title(es_group(group), title) }
        for row in rows { adw_preferences_group_add(es_group(group), row) }
        return group
    }

    static func strings(_ list: [String]) -> UnsafeMutableRawPointer {
        let model = gtk_string_list_new(nil)!
        for text in list { gtk_string_list_append(model, text) }
        return UnsafeMutableRawPointer(model)
    }

    static func text(_ editable: UnsafeMutableRawPointer) -> String { String(cString: gtk_editable_get_text(es_editable(editable))) }

    // MARK: - Following the state

    /// Runs `body` now and again after anything observable it read has changed.
    static func follow(_ body: @escaping @MainActor () -> Void) {
        withObservationTracking(body) { DispatchQueue.main.async { MainActor.assumeIsolated { follow(body) } } }
    }

    /// The same, for as long as `widget` is there.
    static func follow(_ widget: Widget, _ body: @escaping @MainActor () -> Void) { follow(alive(widget), body) }
    private static func follow(_ alive: Alive, _ body: @escaping @MainActor () -> Void) {
        guard alive.is else { return }
        withObservationTracking(body) { DispatchQueue.main.async { MainActor.assumeIsolated { follow(alive, body) } } }
    }

    /// Whether a widget is still there, for what outlasts it.
    @MainActor
    final class Alive {
        fileprivate(set) var `is` = true
    }
    static func alive(_ widget: Widget) -> Alive {
        let alive = Alive()
        on(widget, "destroy") { alive.is = false }
        return alive
    }

    // MARK: - Menus

    /// nil is a line between items.
    struct Item {
        let title: String
        var enabled = true
        let run: @MainActor () -> Void
        init(_ title: String, enabled: Bool = true, run: @escaping @MainActor () -> Void) { (self.title, self.enabled, self.run) = (title, enabled, run) }
    }

    private static func menu(_ items: [Item?]) -> (menu: UnsafeMutableRawPointer, actions: UnsafeMutableRawPointer) {
        let menu = g_menu_new()!, actions = g_simple_action_group_new()!
        var section = g_menu_new()!
        func close() {
            g_menu_append_section(menu, nil, es_menu_model(UnsafeMutableRawPointer(section)))
            g_object_unref(UnsafeMutableRawPointer(section))
        }
        let callback: @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer?, UnsafeMutableRawPointer) -> Void = { object, _, data in
            let action = Unmanaged<Action>.fromOpaque(data).takeUnretainedValue()
            MainActor.assumeIsolated { action.run(object) }
        }
        for (index, item) in items.enumerated() {
            guard let item else { close(); section = g_menu_new(); continue }
            g_menu_append(section, item.title, "m.a\(index)")
            es_menu_add(UnsafeMutableRawPointer(actions), "a\(index)", item.enabled ? 1 : 0, unsafeBitCast(callback, to: GCallback.self),
                        box { _ in item.run() }, release)
        }
        close()
        return (UnsafeMutableRawPointer(menu), UnsafeMutableRawPointer(actions))
    }

    static func menuButton(_ icon: String = "view-more-symbolic", _ tooltip: String, _ items: [Item?]) -> Widget {
        let (menu, actions) = menu(items), button = es_menu_button(menu, icon, tooltip)!
        es_menu_use(button, actions)
        g_object_unref(menu)
        g_object_unref(actions)
        return button
    }

    /// Opens a menu where `widget` is clicked with the right button. `parent` is what the menu belongs to.
    static func contextMenu(_ widget: Widget, in parent: Widget, _ items: @escaping @MainActor () -> [Item?]) {
        final class Click {
            let run: @MainActor (Double, Double) -> Void
            init(_ run: @escaping @MainActor (Double, Double) -> Void) { self.run = run }
        }
        let click = Click { x, y in
            var (x, y) = (x, y)
            guard es_translate(widget, parent, &x, &y) != 0 else { return }
            let (menu, actions) = menu(items())
            es_menu_popup(menu, actions, parent, x, y)
            g_object_unref(menu)
            g_object_unref(actions)
        }
        es_on_right_click(widget, { x, y, data in
            nonisolated(unsafe) let data = data
            MainActor.assumeIsolated { Unmanaged<Click>.fromOpaque(data!).takeUnretainedValue().run(x, y) }
        }, Unmanaged.passRetained(click).toOpaque(), { Unmanaged<Click>.fromOpaque($0!).release() })
    }

    // MARK: - Dialogs and forms

    /// A dialog with `child` below its title bar; `width` is what it would like.
    static func dialog(_ title: String, width: Int32, height: Int32 = -1, start: [Widget] = [], end: [Widget] = [], _ child: Widget) -> Widget {
        let view = adw_toolbar_view_new()!, header = adw_header_bar_new()!
        for widget in start { adw_header_bar_pack_start(es_header(header), widget) }
        for widget in end { adw_header_bar_pack_end(es_header(header), widget) }
        adw_toolbar_view_add_top_bar(es_toolbar(view), header)
        adw_toolbar_view_set_content(es_toolbar(view), child)
        let dialog = es_widget(UnsafeMutableRawPointer(adw_dialog_new()))!
        adw_dialog_set_title(es_dialog(dialog), title)
        adw_dialog_set_child(es_dialog(dialog), view)
        adw_dialog_set_content_width(es_dialog(dialog), width)
        if height > 0 { adw_dialog_set_content_height(es_dialog(dialog), height) }
        return dialog
    }

    private final class Chosen {
        let run: @MainActor ([URL]) -> Void
        init(_ run: @escaping @MainActor ([URL]) -> Void) { self.run = run }
    }
    private static let chosen: EsFilesCallback = { paths, data in
        let chosen = Unmanaged<Chosen>.fromOpaque(data!).takeRetainedValue()
        var urls: [URL] = []
        while let path = paths![urls.count] { urls.append(URL(fileURLWithPath: String(cString: path))) }
        let picked = urls
        MainActor.assumeIsolated { if !picked.isEmpty { chosen.run(picked) } }
    }

    static func chooseFiles(over window: Widget, _ title: String, _ accept: String, then done: @escaping @MainActor ([URL]) -> Void) {
        es_choose_files(window, title, accept, chosen, Unmanaged.passRetained(Chosen(done)).toOpaque())
    }

    static func chooseFolder(over window: Widget, _ title: String, then done: @escaping @MainActor (URL) -> Void) {
        es_choose_folder(window, title, chosen, Unmanaged.passRetained(Chosen { done($0[0]) }).toOpaque())
    }

    /// Several lines to write in, and what is written there.
    static func textBox() -> (widget: Widget, text: @MainActor () -> String) {
        let view = gtk_text_view_new()!
        gtk_text_view_set_wrap_mode(es_text_view(view), GTK_WRAP_WORD_CHAR)
        gtk_widget_add_css_class(view, "card")
        gtk_text_view_set_top_margin(es_text_view(view), 8)
        gtk_text_view_set_left_margin(es_text_view(view), 8)
        let scrolled = scrolled(view)
        gtk_widget_set_size_request(scrolled, -1, 120)
        return (scrolled, {
            guard let raw = es_text_view_text(view) else { return "" }
            defer { g_free(raw) }
            return String(cString: raw)
        })
    }

    static func present(_ dialog: Widget, over window: Widget) {
        // It would remember what had the focus, which may be gone by the time it closes.
        gtk_window_set_focus(es_window(window), nil)
        adw_dialog_present(es_dialog(dialog), window)
    }

    static func entry(_ title: String, _ text: String, enabled: Bool = true, changed: @escaping @MainActor (String) -> Void) -> Widget {
        let row = adw_entry_row_new()!
        adw_preferences_row_set_title(es_preferences_row(row), title)
        gtk_editable_set_text(es_editable(row), text)
        gtk_widget_set_sensitive(row, enabled ? 1 : 0)
        on(row, "changed") { changed(Gtk.text(row)) }
        return row
    }

    static func choice(_ title: String, _ options: [String], _ selected: Int, searches: Bool = false, chosen: @escaping @MainActor (Int) -> Void) -> Widget {
        let row = adw_combo_row_new()!
        adw_preferences_row_set_title(es_preferences_row(row), title)
        if searches { es_combo_searches(row) }
        choose(row, options, selected)
        on(row, "notify::selected", argument: { _ in
            let index = Int(adw_combo_row_get_selected(es_combo_row(row)))
            if index < Int(g_list_model_get_n_items(adw_combo_row_get_model(es_combo_row(row)))) { chosen(index) }
        })
        return row
    }

    static func choose(_ row: Widget, _ options: [String], _ selected: Int) {
        let model = strings(options)
        adw_combo_row_set_model(es_combo_row(row), es_list_model(model))
        g_object_unref(model)
        adw_combo_row_set_selected(es_combo_row(row), guint(selected))
    }

    /// Chooses without an effect when it is so already.
    static func select(_ row: Widget, _ index: Int) {
        if adw_combo_row_get_selected(es_combo_row(row)) != guint(index) { adw_combo_row_set_selected(es_combo_row(row), guint(index)) }
    }

    static func toggle(_ title: String, _ subtitle: String = "", _ on: Bool, changed: @escaping @MainActor (Bool) -> Void) -> Widget {
        let row = adw_switch_row_new()!
        adw_preferences_row_set_title(es_preferences_row(row), title)
        if !subtitle.isEmpty { adw_action_row_set_subtitle(es_action_row(row), subtitle) }
        adw_switch_row_set_active(es_switch_row(row), on ? 1 : 0)
        Gtk.on(row, "notify::active", argument: { _ in changed(adw_switch_row_get_active(es_switch_row(row)) != 0) })
        return row
    }

    /// Names on the left, what they are on the right.
    static func facts(_ title: String, _ rows: [(String, String)]) -> Widget {
        let group = group(title, rows.map { name, value in
            let text = label(value, "dim-label", selectable: true)
            gtk_label_set_ellipsize(es_label(text), PANGO_ELLIPSIZE_MIDDLE)
            gtk_label_set_xalign(es_label(text), 1)
            gtk_label_set_max_width_chars(es_label(text), 34)
            gtk_widget_set_tooltip_text(text, value)
            return row(name, end: [text])
        })
        gtk_widget_set_hexpand(group, 1)
        gtk_widget_set_valign(group, GTK_ALIGN_START)
        return group
    }

    /// Two columns of equal width.
    static func columns(_ left: [Widget], _ right: [Widget]) -> Widget {
        let grid = gtk_grid_new()!
        gtk_grid_set_column_homogeneous(es_grid(grid), 1)
        gtk_grid_set_column_spacing(es_grid(grid), 20)
        for (column, widgets) in [left, right].enumerated() {
            let box = vertical(18, widgets)
            gtk_widget_set_valign(box, GTK_ALIGN_START)
            gtk_grid_attach(es_grid(grid), box, Int32(column), 0, 1, 1)
        }
        return grid
    }

    /// A coloured dot and what it means.
    static func state(_ text: String, _ colour: String) -> Widget {
        horizontal(7, [label("●", colour), label(text, wraps: true)])
    }

    static func notice(_ text: String) -> Widget {
        let icon = gtk_image_new_from_icon_name("dialog-warning-symbolic")!, label = label(text, wraps: true, selectable: true)
        gtk_widget_add_css_class(icon, "warning")
        gtk_widget_set_valign(icon, GTK_ALIGN_START)
        gtk_widget_set_hexpand(label, 1)
        return horizontal(8, [icon, label])
    }
}

extension Date {
    /// In the language of the app: Foundation does not follow the desktop's here.
    func text(time: Bool = true) -> String {
        formatted(Date.FormatStyle(date: .abbreviated, time: time ? .shortened : .omitted, locale: Locale(identifier: "zh_CN")))
    }
}
