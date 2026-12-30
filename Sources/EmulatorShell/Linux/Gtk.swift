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
}
