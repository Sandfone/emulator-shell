// GTK and libadwaita for Swift, which sees neither macros nor functions with variable arguments.
#pragma once
#include <adwaita.h>
#include <gio/gio.h>
#include <glib-unix.h>
#include <string.h>
#include <unistd.h>

typedef void (*EsCallback)(gpointer object, gpointer data);

static inline void es_connect(gpointer object, const char *signal, GCallback callback, gpointer data, GClosureNotify destroy) {
    g_signal_connect_data(object, signal, callback, data, destroy, 0);
}

static inline GtkWidget *es_widget(gpointer object) { return GTK_WIDGET(object); }
static inline GtkWindow *es_window(gpointer object) { return GTK_WINDOW(object); }
static inline GtkBox *es_box(gpointer object) { return GTK_BOX(object); }
static inline GtkButton *es_button(gpointer object) { return GTK_BUTTON(object); }
static inline GtkLabel *es_label(gpointer object) { return GTK_LABEL(object); }
static inline GtkEditable *es_editable(gpointer object) { return GTK_EDITABLE(object); }
static inline GtkListBox *es_list(gpointer object) { return GTK_LIST_BOX(object); }
static inline GtkListBoxRow *es_row(gpointer object) { return GTK_LIST_BOX_ROW(object); }
static inline GtkScrolledWindow *es_scrolled(gpointer object) { return GTK_SCROLLED_WINDOW(object); }
static inline GApplication *es_application(gpointer object) { return G_APPLICATION(object); }
/// `launcher`: only hands a command to the app that runs already.
static inline GApplicationFlags es_application_flags(gboolean launcher) {
    return launcher ? G_APPLICATION_HANDLES_COMMAND_LINE | G_APPLICATION_IS_LAUNCHER : G_APPLICATION_HANDLES_COMMAND_LINE;
}
static inline GApplicationCommandLine *es_command_line(gpointer object) { return G_APPLICATION_COMMAND_LINE(object); }
/// Tells the one who gave the command, and has it end as failed.
static inline void es_command_line_fail(gpointer line, const char *why) {
    g_application_command_line_printerr(G_APPLICATION_COMMAND_LINE(line), "%s\n", why);
    g_application_command_line_set_exit_status(G_APPLICATION_COMMAND_LINE(line), 1);
}
static inline GtkApplication *es_gtk_application(gpointer object) { return GTK_APPLICATION(object); }
static inline AdwApplicationWindow *es_adw_window(gpointer object) { return ADW_APPLICATION_WINDOW(object); }
static inline AdwToolbarView *es_toolbar(gpointer object) { return ADW_TOOLBAR_VIEW(object); }
static inline AdwHeaderBar *es_header(gpointer object) { return ADW_HEADER_BAR(object); }
static inline AdwActionRow *es_action_row(gpointer object) { return ADW_ACTION_ROW(object); }
static inline AdwPreferencesRow *es_preferences_row(gpointer object) { return ADW_PREFERENCES_ROW(object); }
static inline AdwPreferencesGroup *es_group(gpointer object) { return ADW_PREFERENCES_GROUP(object); }
static inline AdwSwitchRow *es_switch_row(gpointer object) { return ADW_SWITCH_ROW(object); }
static inline AdwDialog *es_dialog(gpointer object) { return ADW_DIALOG(object); }
static inline AdwAlertDialog *es_alert(gpointer object) { return ADW_ALERT_DIALOG(object); }

// libdispatch's main queue, which Swift's main actor runs on, served from GLib's main loop: the handle is an eventfd
// that is readable while there is work. swift-corelibs-foundation does the same for its run loop.
extern int _dispatch_get_main_queue_handle_4CF(void);
extern void _dispatch_main_queue_callback_4CF(void *message);

static inline gboolean es_drain_main_queue(gint fd, GIOCondition condition, gpointer data) {
    // The count stays until it is read, and the loop would come back at once. Before the work, which may add more.
    guint64 count;
    (void)!read(fd, &count, sizeof count);
    _dispatch_main_queue_callback_4CF(0);
    return G_SOURCE_CONTINUE;
}
static inline void es_serve_main_queue(void) {
    g_unix_fd_add(_dispatch_get_main_queue_handle_4CF(), G_IO_IN, es_drain_main_queue, 0);
}

static inline AdwEntryRow *es_entry_row(gpointer object) { return ADW_ENTRY_ROW(object); }
static inline AdwComboRow *es_combo_row(gpointer object) { return ADW_COMBO_ROW(object); }
static inline AdwSpinRow *es_spin_row(gpointer object) { return ADW_SPIN_ROW(object); }
static inline GListModel *es_list_model(gpointer object) { return G_LIST_MODEL(object); }

// Avahi, the system's DNS-SD, over D-Bus.

#define ES_AVAHI "org.freedesktop.Avahi"

/// Makes this computer found; returns the entry group's path (to be freed), or NULL.
static inline char *es_avahi_publish(GDBusConnection *bus, const char *name, const char *type, guint16 port,
                                     const char *const *txt, GError **error) {
    GVariant *reply = g_dbus_connection_call_sync(bus, ES_AVAHI, "/", ES_AVAHI ".Server", "EntryGroupNew", NULL,
                                                  G_VARIANT_TYPE("(o)"), G_DBUS_CALL_FLAGS_NONE, 3000, NULL, error);
    if (!reply) return NULL;
    char *path;
    g_variant_get(reply, "(o)", &path);
    g_variant_unref(reply);
    GVariantBuilder records;
    g_variant_builder_init(&records, G_VARIANT_TYPE("aay"));
    for (; *txt; txt++) g_variant_builder_add_value(&records, g_variant_new_fixed_array(G_VARIANT_TYPE_BYTE, *txt, strlen(*txt), 1));
    reply = g_dbus_connection_call_sync(bus, ES_AVAHI, path, ES_AVAHI ".EntryGroup", "AddService",
                                        g_variant_new("(iiussssqaay)", -1, -1, 0u, name, type, "", "", port, &records),
                                        NULL, G_DBUS_CALL_FLAGS_NONE, 3000, NULL, error);
    if (reply) {
        g_variant_unref(reply);
        reply = g_dbus_connection_call_sync(bus, ES_AVAHI, path, ES_AVAHI ".EntryGroup", "Commit", NULL, NULL,
                                            G_DBUS_CALL_FLAGS_NONE, 3000, NULL, error);
    }
    if (reply) { g_variant_unref(reply); return path; }
    g_free(path);
    return NULL;
}

static inline void es_avahi_withdraw(GDBusConnection *bus, const char *path) {
    g_dbus_connection_call(bus, ES_AVAHI, path, ES_AVAHI ".EntryGroup", "Free", NULL, NULL, G_DBUS_CALL_FLAGS_NONE, 3000, NULL, NULL, NULL);
}

/// A service on one network came or went.
typedef void (*EsServiceCallback)(gboolean added, int interface, int protocol, const char *name, const char *type,
                                  const char *domain, gpointer data);
typedef struct { EsServiceCallback callback; gpointer data; } EsBrowse;

static inline void es_avahi_browser_signal(GDBusConnection *bus, const char *sender, const char *path, const char *interface,
                                           const char *signal, GVariant *values, gpointer data) {
    EsBrowse *browse = (EsBrowse *)data;
    gboolean added = g_str_equal(signal, "ItemNew");
    if (!added && !g_str_equal(signal, "ItemRemove")) return;
    int index, protocol; guint32 flags; const char *name, *type, *domain;
    g_variant_get(values, "(ii&s&s&su)", &index, &protocol, &name, &type, &domain, &flags);
    browse->callback(added, index, protocol, name, type, domain, browse->data);
}

/// Watches for services until `es_avahi_stop_browsing`. The signals are subscribed to first, or the first would be missed.
static inline guint es_avahi_browse(GDBusConnection *bus, const char *type, EsServiceCallback callback, gpointer data, GError **error) {
    EsBrowse *browse = g_new(EsBrowse, 1);
    browse->callback = callback;
    browse->data = data;
    guint subscription = g_dbus_connection_signal_subscribe(bus, ES_AVAHI, ES_AVAHI ".ServiceBrowser", NULL, NULL, NULL,
                                                            G_DBUS_SIGNAL_FLAGS_NONE, es_avahi_browser_signal, browse, g_free);
    GVariant *reply = g_dbus_connection_call_sync(bus, ES_AVAHI, "/", ES_AVAHI ".Server", "ServiceBrowserNew",
                                                  g_variant_new("(iissu)", -1, 0, type, "", 0u), G_VARIANT_TYPE("(o)"),
                                                  G_DBUS_CALL_FLAGS_NONE, 3000, NULL, error);
    if (!reply) { g_dbus_connection_signal_unsubscribe(bus, subscription); return 0; }
    g_variant_unref(reply);
    return subscription;
}

/// Where a service is; `address` is NULL if it did not answer. `txt` ends with NULL.
typedef void (*EsResolveCallback)(const char *address, guint16 port, const char *const *txt, gpointer data);
typedef struct { EsResolveCallback callback; gpointer data; } EsResolve;

static inline void es_avahi_resolved(GObject *bus, GAsyncResult *result, gpointer data) {
    EsResolve *resolve = (EsResolve *)data;
    GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(bus), result, NULL);
    if (reply) {
        GVariant *address = g_variant_get_child_value(reply, 7), *port = g_variant_get_child_value(reply, 8);
        GVariant *records = g_variant_get_child_value(reply, 9);
        gsize count = g_variant_n_children(records);
        char **txt = g_new0(char *, count + 1);
        for (gsize i = 0; i < count; i++) {
            GVariant *record = g_variant_get_child_value(records, i);
            gsize length;
            const char *bytes = (const char *)g_variant_get_fixed_array(record, &length, 1);
            txt[i] = g_strndup(bytes, length);
            g_variant_unref(record);
        }
        resolve->callback(g_variant_get_string(address, NULL), g_variant_get_uint16(port), (const char *const *)txt, resolve->data);
        g_strfreev(txt);
        g_variant_unref(address); g_variant_unref(port); g_variant_unref(records); g_variant_unref(reply);
    } else {
        resolve->callback(NULL, 0, NULL, resolve->data);
    }
    g_free(resolve);
}

static inline void es_avahi_resolve(GDBusConnection *bus, int interface, int protocol, const char *name, const char *type,
                                    const char *domain, EsResolveCallback callback, gpointer data) {
    EsResolve *resolve = g_new(EsResolve, 1);
    resolve->callback = callback;
    resolve->data = data;
    g_dbus_connection_call(bus, ES_AVAHI, "/", ES_AVAHI ".Server", "ResolveService",
                           g_variant_new("(iisssiu)", interface, protocol, name, type, domain, 0, 0u), NULL,
                           G_DBUS_CALL_FLAGS_NONE, 15000, NULL, es_avahi_resolved, resolve);
}

static inline void es_clamp_set_child(gpointer clamp, GtkWidget *child) { adw_clamp_set_child(ADW_CLAMP(clamp), child); }
static inline void es_title_set(gpointer title, const char *text, const char *subtitle) {
    adw_window_title_set_title(ADW_WINDOW_TITLE(title), text);
    adw_window_title_set_subtitle(ADW_WINDOW_TITLE(title), subtitle);
}
static inline void es_split_set(gpointer split, AdwNavigationPage *sidebar, AdwNavigationPage *content) {
    adw_navigation_split_view_set_sidebar(ADW_NAVIGATION_SPLIT_VIEW(split), sidebar);
    adw_navigation_split_view_set_content(ADW_NAVIGATION_SPLIT_VIEW(split), content);
}
static inline void es_entry_set_placeholder(gpointer entry, const char *text) { gtk_entry_set_placeholder_text(GTK_ENTRY(entry), text); }
// The text is shown as it is: names come from other computers and are not markup.
static inline GtkWidget *es_alert_new(const char *heading, const char *body) {
    AdwDialog *dialog = adw_alert_dialog_new(NULL, NULL);
    adw_alert_dialog_set_heading(ADW_ALERT_DIALOG(dialog), heading);
    adw_alert_dialog_set_body(ADW_ALERT_DIALOG(dialog), body);
    return GTK_WIDGET(dialog);
}
static inline void es_alert_add(gpointer dialog, const char *id, const char *label) {
    adw_alert_dialog_add_response(ADW_ALERT_DIALOG(dialog), id, label);
}

// A mirrored device's window.

/// Takes `bytes` over (from g_malloc) and leaves a reference to them in `kept`. NULL if GTK cannot show it.
static inline GdkTexture *es_i420_texture(void *bytes, gsize size, GBytes **kept, int width, int height, gsize luma, gsize chroma,
                                          gsize u, gsize v, guint matrix, gboolean full) {
    // Made once for each kind of video, of which there are four.
    static GdkColorState *states[2][2];
    static GMutex lock;
    g_mutex_lock(&lock);
    GdkColorState **state = &states[matrix == 1][full != 0];
    if (!*state) {
        GdkCicpParams *params = gdk_cicp_params_new();
        gdk_cicp_params_set_color_primaries(params, 1);
        gdk_cicp_params_set_transfer_function(params, 13);
        gdk_cicp_params_set_matrix_coefficients(params, matrix);
        gdk_cicp_params_set_range(params, full ? GDK_CICP_RANGE_FULL : GDK_CICP_RANGE_NARROW);
        *state = gdk_cicp_params_build_color_state(params, NULL);
        g_object_unref(params);
    }
    g_mutex_unlock(&lock);
    GBytes *data = g_bytes_new_take(bytes, size);
    GdkMemoryTextureBuilder *builder = gdk_memory_texture_builder_new();
    gdk_memory_texture_builder_set_bytes(builder, data);
    gdk_memory_texture_builder_set_width(builder, width);
    gdk_memory_texture_builder_set_height(builder, height);
    gdk_memory_texture_builder_set_format(builder, GDK_MEMORY_G8_B8_R8_420);
    gdk_memory_texture_builder_set_stride_for_plane(builder, 0, luma);
    gdk_memory_texture_builder_set_stride_for_plane(builder, 1, chroma);
    gdk_memory_texture_builder_set_stride_for_plane(builder, 2, chroma);
    gdk_memory_texture_builder_set_offset(builder, 1, u);
    gdk_memory_texture_builder_set_offset(builder, 2, v);
    if (*state) gdk_memory_texture_builder_set_color_state(builder, *state);
    GdkTexture *texture = gdk_memory_texture_builder_build(builder);
    g_object_unref(builder);
    *kept = data;
    return texture;
}

static inline GtkWidget *es_picture_new(void) {
    GtkWidget *picture = gtk_picture_new();
    gtk_picture_set_content_fit(GTK_PICTURE(picture), GTK_CONTENT_FIT_CONTAIN);
    gtk_picture_set_can_shrink(GTK_PICTURE(picture), TRUE);
    gtk_widget_set_hexpand(picture, TRUE);
    gtk_widget_set_vexpand(picture, TRUE);
    gtk_widget_set_focusable(picture, TRUE);
    return picture;
}
static inline void es_picture_show(gpointer picture, GdkTexture *texture) {
    gtk_picture_set_paintable(GTK_PICTURE(picture), texture ? GDK_PAINTABLE(texture) : NULL);
}
static inline void es_overlay_set(gpointer overlay, GtkWidget *child, GtkWidget *above) {
    gtk_overlay_set_child(GTK_OVERLAY(overlay), child);
    gtk_overlay_add_overlay(GTK_OVERLAY(overlay), above);
}
static inline void es_toast_set_child(gpointer overlay, GtkWidget *child) { adw_toast_overlay_set_child(ADW_TOAST_OVERLAY(overlay), child); }
/// Instead of the one shown, or how it went would wait until "installing…" has had its time.
static inline AdwToast *es_toast_new(const char *text, const char *button) {
    AdwToast *toast = adw_toast_new("");
    adw_toast_set_use_markup(toast, FALSE);
    adw_toast_set_title(toast, text);
    if (button) adw_toast_set_button_label(toast, button);
    return toast;
}
static inline void es_toast(gpointer overlay, AdwToast *toast) {
    adw_toast_overlay_dismiss_all(ADW_TOAST_OVERLAY(overlay));
    adw_toast_overlay_add_toast(ADW_TOAST_OVERLAY(overlay), toast);
}

/// The part of the screen the widget's window is on, in the same units as widgets.
static inline GdkRectangle es_screen(GtkWidget *widget) {
    GdkRectangle area = { 0, 0, 1280, 800 };
    GdkDisplay *display = gtk_widget_get_display(widget);
    GtkNative *native = gtk_widget_get_native(widget);
    GdkSurface *surface = native ? gtk_native_get_surface(native) : NULL;
    GdkMonitor *monitor = surface ? gdk_display_get_monitor_at_surface(display, surface) : NULL;
    if (monitor) { gdk_monitor_get_geometry(monitor, &area); return area; }
    monitor = (GdkMonitor *)g_list_model_get_item(gdk_display_get_monitors(display), 0);
    if (monitor) { gdk_monitor_get_geometry(monitor, &area); g_object_unref(monitor); }
    return area;
}

/// What the mouse, the keyboard and dropped files do on a widget. Positions are the widget's.
typedef struct {
    void (*touch)(int phase, double x, double y, gboolean control, gpointer data);  // 0 down, 1 up, 2 moved
    void (*button)(guint button, gpointer data);                                    // any but the first
    void (*scroll)(double x, double y, double dx, double dy, gboolean wheel, gpointer data);
    gboolean (*key)(guint key, gboolean shift, gboolean control, gpointer data);    // TRUE if it was used
    void (*text)(const char *text, gpointer data);
    void (*drop)(const char *const *paths, gpointer data);
    gpointer data;
    double x, y;
} EsInput;

static inline void es_drag(GtkGestureDrag *drag, int phase, double x, double y, EsInput *in) {
    double startX = 0, startY = 0;
    gtk_gesture_drag_get_start_point(drag, &startX, &startY);
    gboolean control = (gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(drag)) & GDK_CONTROL_MASK) != 0;
    in->x = startX + x;
    in->y = startY + y;
    in->touch(phase, in->x, in->y, control, in->data);
}
static inline void es_drag_begin(GtkGestureDrag *drag, double x, double y, gpointer in) {
    gtk_widget_grab_focus(gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(drag)));
    es_drag(drag, 0, 0, 0, (EsInput *)in);
}
static inline void es_drag_update(GtkGestureDrag *drag, double x, double y, gpointer in) { es_drag(drag, 2, x, y, (EsInput *)in); }
static inline void es_drag_end(GtkGestureDrag *drag, double x, double y, gpointer in) { es_drag(drag, 1, x, y, (EsInput *)in); }
static inline void es_pressed(GtkGestureClick *click, int count, double x, double y, gpointer in) {
    guint button = gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(click));
    if (button != GDK_BUTTON_PRIMARY) ((EsInput *)in)->button(button, ((EsInput *)in)->data);
}
static inline void es_moved(GtkEventControllerMotion *motion, double x, double y, gpointer in) {
    ((EsInput *)in)->x = x;
    ((EsInput *)in)->y = y;
}
static inline gboolean es_scrolled_by(GtkEventControllerScroll *scroll, double dx, double dy, gpointer data) {
    EsInput *in = (EsInput *)data;
    in->scroll(in->x, in->y, dx, dy, gtk_event_controller_scroll_get_unit(scroll) == GDK_SCROLL_UNIT_WHEEL, in->data);
    return TRUE;
}
static inline gboolean es_key_pressed(GtkEventControllerKey *keys, guint key, guint code, GdkModifierType state, gpointer in) {
    return ((EsInput *)in)->key(key, (state & GDK_SHIFT_MASK) != 0, (state & GDK_CONTROL_MASK) != 0, ((EsInput *)in)->data);
}
static inline void es_committed(GtkIMContext *context, const char *text, gpointer in) { ((EsInput *)in)->text(text, ((EsInput *)in)->data); }
static inline gboolean es_dropped(GtkDropTarget *target, const GValue *value, double x, double y, gpointer in) {
    GSList *files = gdk_file_list_get_files((GdkFileList *)g_value_get_boxed(value));
    GPtrArray *paths = g_ptr_array_new_with_free_func(g_free);
    for (GSList *file = files; file; file = file->next) {
        char *path = g_file_get_path(G_FILE(file->data));
        if (path) g_ptr_array_add(paths, path);
    }
    g_slist_free(files);
    gboolean any = paths->len > 0;
    g_ptr_array_add(paths, NULL);
    if (any) ((EsInput *)in)->drop((const char *const *)paths->pdata, ((EsInput *)in)->data);
    g_ptr_array_unref(paths);
    return any;
}

/// `callbacks` is copied, and gone with the widget.
static inline void es_watch_input(GtkWidget *widget, EsInput callbacks) {
    EsInput *in = g_new(EsInput, 1);
    *in = callbacks;
    g_object_set_data_full(G_OBJECT(widget), "es-input", in, g_free);

    GtkGesture *drag = gtk_gesture_drag_new();
    g_signal_connect(drag, "drag-begin", G_CALLBACK(es_drag_begin), in);
    g_signal_connect(drag, "drag-update", G_CALLBACK(es_drag_update), in);
    g_signal_connect(drag, "drag-end", G_CALLBACK(es_drag_end), in);
    gtk_widget_add_controller(widget, GTK_EVENT_CONTROLLER(drag));
    g_object_set_data(G_OBJECT(widget), "es-drag", drag);

    GtkGesture *click = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(click), 0);
    g_signal_connect(click, "pressed", G_CALLBACK(es_pressed), in);
    gtk_widget_add_controller(widget, GTK_EVENT_CONTROLLER(click));

    GtkEventController *motion = gtk_event_controller_motion_new();
    g_signal_connect(motion, "motion", G_CALLBACK(es_moved), in);
    gtk_widget_add_controller(widget, motion);

    GtkEventController *scroll = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
    g_signal_connect(scroll, "scroll", G_CALLBACK(es_scrolled_by), in);
    gtk_widget_add_controller(widget, scroll);

    // What is typed comes through the input method, so Chinese works; keys it does not use come by themselves.
    GtkEventController *keys = gtk_event_controller_key_new();
    GtkIMContext *method = gtk_im_multicontext_new();
    gtk_im_context_set_client_widget(method, widget);
    gtk_im_context_set_use_preedit(method, FALSE);
    g_signal_connect(method, "commit", G_CALLBACK(es_committed), in);
    gtk_event_controller_key_set_im_context(GTK_EVENT_CONTROLLER_KEY(keys), method);
    g_object_unref(method);
    g_signal_connect(keys, "key-pressed", G_CALLBACK(es_key_pressed), in);
    gtk_widget_add_controller(widget, keys);

    GtkDropTarget *drop = gtk_drop_target_new(GDK_TYPE_FILE_LIST, GDK_ACTION_COPY);
    g_signal_connect(drop, "drop", G_CALLBACK(es_dropped), in);
    gtk_widget_add_controller(widget, GTK_EVENT_CONTROLLER(drop));
}

typedef void (*EsTextCallback)(const char *text, gpointer data);
typedef struct { EsTextCallback callback; gpointer data; } EsPaste;
static inline void es_clipboard_done(GObject *clipboard, GAsyncResult *result, gpointer data) {
    EsPaste *paste = (EsPaste *)data;
    char *text = gdk_clipboard_read_text_finish(GDK_CLIPBOARD(clipboard), result, NULL);
    paste->callback(text, paste->data);
    g_free(text);
    g_free(paste);
}
/// Always calls back, with NULL when there is no text.
static inline void es_clipboard_read(GtkWidget *widget, EsTextCallback callback, gpointer data) {
    EsPaste *paste = g_new(EsPaste, 1);
    paste->callback = callback;
    paste->data = data;
    gdk_clipboard_read_text_async(gtk_widget_get_clipboard(widget), NULL, es_clipboard_done, paste);
}
static inline void es_clipboard_write(GtkWidget *widget, const char *text) { gdk_clipboard_set_text(gtk_widget_get_clipboard(widget), text); }

// Menus.

static inline GMenuModel *es_menu_model(gpointer object) { return G_MENU_MODEL(object); }
static inline void es_menu_add(gpointer group, const char *name, gboolean enabled, GCallback callback, gpointer data, GClosureNotify destroy) {
    GSimpleAction *action = g_simple_action_new(name, NULL);
    g_simple_action_set_enabled(action, enabled);
    g_signal_connect_data(action, "activate", callback, data, destroy, 0);
    g_action_map_add_action(G_ACTION_MAP(group), G_ACTION(action));
    g_object_unref(action);
}
static inline void es_menu_use(GtkWidget *widget, gpointer group) { gtk_widget_insert_action_group(widget, "m", G_ACTION_GROUP(group)); }
static inline GtkWidget *es_menu_button(gpointer menu, const char *icon, const char *tooltip) {
    GtkWidget *button = gtk_menu_button_new();
    gtk_menu_button_set_icon_name(GTK_MENU_BUTTON(button), icon);
    gtk_menu_button_set_menu_model(GTK_MENU_BUTTON(button), G_MENU_MODEL(menu));
    gtk_widget_set_tooltip_text(button, tooltip);
    return button;
}

/// Calls back on a right click, with where it was.
typedef void (*EsPointCallback)(double x, double y, gpointer data);
typedef struct { EsPointCallback callback; gpointer data; GDestroyNotify destroy; } EsPoint;
static inline void es_right_pressed(GtkGestureClick *click, int count, double x, double y, gpointer data) {
    gtk_gesture_set_state(GTK_GESTURE(click), GTK_EVENT_SEQUENCE_CLAIMED);
    ((EsPoint *)data)->callback(x, y, ((EsPoint *)data)->data);
}
static inline void es_point_free(gpointer data, GClosure *closure) {
    ((EsPoint *)data)->destroy(((EsPoint *)data)->data);
    g_free(data);
}
static inline void es_on_right_click(GtkWidget *widget, EsPointCallback callback, gpointer data, GDestroyNotify destroy) {
    EsPoint *point = g_new(EsPoint, 1);
    *point = (EsPoint){ callback, data, destroy };
    GtkGesture *click = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(click), GDK_BUTTON_SECONDARY);
    g_signal_connect_data(click, "pressed", G_CALLBACK(es_right_pressed), point, es_point_free, 0);
    gtk_widget_add_controller(widget, GTK_EVENT_CONTROLLER(click));
}
static inline gboolean es_unparent(gpointer widget) { gtk_widget_unparent(GTK_WIDGET(widget)); g_object_unref(widget); return G_SOURCE_REMOVE; }
// After the chosen item has run: it is told of only once the menu has closed.
static inline void es_menu_closed(GtkPopover *popover, gpointer data) { g_idle_add(es_unparent, g_object_ref(popover)); }
/// `parent` stays as long as its window, unlike a list's rows, which may be replaced while the menu is open.
static inline void es_menu_popup(gpointer menu, gpointer group, GtkWidget *parent, double x, double y) {
    GtkWidget *popover = gtk_popover_menu_new_from_model(G_MENU_MODEL(menu));
    es_menu_use(popover, group);
    gtk_widget_set_parent(popover, parent);
    gtk_widget_set_halign(popover, GTK_ALIGN_START);
    gtk_popover_set_has_arrow(GTK_POPOVER(popover), FALSE);
    GdkRectangle at = { (int)x, (int)y, 1, 1 };
    gtk_popover_set_pointing_to(GTK_POPOVER(popover), &at);
    g_signal_connect(popover, "closed", G_CALLBACK(es_menu_closed), NULL);
    gtk_popover_popup(GTK_POPOVER(popover));
}
static inline gboolean es_translate(GtkWidget *from, GtkWidget *to, double *x, double *y) {
    graphene_point_t point = GRAPHENE_POINT_INIT((float)*x, (float)*y), result;
    if (!gtk_widget_compute_point(from, to, &point, &result)) return FALSE;
    *x = result.x;
    *y = result.y;
    return TRUE;
}

// Forms and lists.

static inline AdwExpanderRow *es_expander_row(gpointer object) { return ADW_EXPANDER_ROW(object); }
static inline GtkToggleButton *es_toggle(gpointer object) { return GTK_TOGGLE_BUTTON(object); }
static inline GtkCheckButton *es_check(gpointer object) { return GTK_CHECK_BUTTON(object); }
static inline GtkProgressBar *es_progress(gpointer object) { return GTK_PROGRESS_BAR(object); }
static inline GtkDropDown *es_drop_down(gpointer object) { return GTK_DROP_DOWN(object); }
static inline GtkGrid *es_grid(gpointer object) { return GTK_GRID(object); }
static inline GtkImage *es_image(gpointer object) { return GTK_IMAGE(object); }
static inline GtkPicture *es_picture(gpointer object) { return GTK_PICTURE(object); }
/// Typing in the open list finds an entry.
static inline void es_combo_searches(gpointer row) {
    adw_combo_row_set_expression(ADW_COMBO_ROW(row), gtk_property_expression_new(GTK_TYPE_STRING_OBJECT, NULL, "string"));
    adw_combo_row_set_search_match_mode(ADW_COMBO_ROW(row), GTK_STRING_FILTER_MATCH_MODE_SUBSTRING);
    adw_combo_row_set_enable_search(ADW_COMBO_ROW(row), TRUE);
}
static inline void es_clamp_width(gpointer clamp, int width) { adw_clamp_set_maximum_size(ADW_CLAMP(clamp), width); }
static inline void es_show_folder(gpointer window, const char *path) {
    GFile *file = g_file_new_for_path(path);
    GtkFileLauncher *launcher = gtk_file_launcher_new(file);
    gtk_file_launcher_open_containing_folder(launcher, GTK_WINDOW(window), NULL, NULL, NULL);
    g_object_unref(launcher);
    g_object_unref(file);
}

// A device's picture: its frame with the screen in it.

/// NULL if it cannot be decoded.
static inline GdkTexture *es_texture_load(const char *path) { return gdk_texture_new_from_filename(path, NULL); }
static inline GdkTexture *es_texture_decode(const void *bytes, gsize size) {
    GBytes *data = g_bytes_new(bytes, size);
    GdkTexture *texture = gdk_texture_new_from_bytes(data, NULL);
    g_bytes_unref(data);
    return texture;
}
/// Premultiplied RGBA8, four bytes a pixel, without gaps between the rows.
static inline void es_texture_pixels(GdkTexture *texture, guint8 *pixels) {
    GdkTextureDownloader *downloader = gdk_texture_downloader_new(texture);
    gdk_texture_downloader_set_format(downloader, GDK_MEMORY_R8G8B8A8_PREMULTIPLIED);
    gdk_texture_downloader_download_into(downloader, pixels, (gsize)gdk_texture_get_width(texture) * 4);
    gdk_texture_downloader_free(downloader);
}
static inline GdkTexture *es_texture_new(const guint8 *pixels, int width, int height) {
    GBytes *data = g_bytes_new(pixels, (gsize)width * height * 4);
    GdkTexture *texture = gdk_memory_texture_new(width, height, GDK_MEMORY_R8G8B8A8_PREMULTIPLIED, data, (gsize)width * 4);
    g_bytes_unref(data);
    return texture;
}

/// The device as it is held, `turns` quarters counterclockwise; `screen` is upright for whoever looks, or NULL when it
/// is dark. `clip` is opaque where the screen shows. With `within`, the picture is made to fit into that.
static inline GdkPaintable *es_device_paintable(GdkTexture *frame, GdkTexture *clip, double width, double height,
                                                double x, double y, double w, double h, GdkTexture *screen, int turns,
                                                const graphene_size_t *within) {
    // Not for the video: every picture would need its smaller copies made.
    GskScalingFilter filter = within ? GSK_SCALING_FILTER_TRILINEAR : GSK_SCALING_FILTER_LINEAR;
    GtkSnapshot *snapshot = gtk_snapshot_new();
    gboolean sideways = turns % 2 != 0;
    graphene_size_t size = GRAPHENE_SIZE_INIT((float)(sideways ? height : width), (float)(sideways ? width : height));
    graphene_size_t full = size;
    if (within) {
        float scale = MIN(within->width / size.width, within->height / size.height);
        gtk_snapshot_scale(snapshot, scale, scale);
        size = GRAPHENE_SIZE_INIT(size.width * scale, size.height * scale);
    }
    gtk_snapshot_translate(snapshot, &GRAPHENE_POINT_INIT(full.width / 2, full.height / 2));
    gtk_snapshot_rotate(snapshot, -90.0f * turns);
    gtk_snapshot_translate(snapshot, &GRAPHENE_POINT_INIT((float)(-width / 2), (float)(-height / 2)));

    graphene_rect_t display = GRAPHENE_RECT_INIT((float)x, (float)y, (float)w, (float)h);
    gtk_snapshot_push_mask(snapshot, GSK_MASK_MODE_ALPHA);
    gtk_snapshot_append_scaled_texture(snapshot, clip, GSK_SCALING_FILTER_TRILINEAR, &display);
    gtk_snapshot_pop(snapshot);
    gtk_snapshot_append_color(snapshot, &(GdkRGBA){ 0.04f, 0.04f, 0.04f, 1 }, &display);
    if (screen) {
        gtk_snapshot_save(snapshot);
        gtk_snapshot_translate(snapshot, &GRAPHENE_POINT_INIT((float)(x + w / 2), (float)(y + h / 2)));
        gtk_snapshot_rotate(snapshot, 90.0f * turns);
        float across = (float)(sideways ? h : w), down = (float)(sideways ? w : h);
        gtk_snapshot_append_scaled_texture(snapshot, screen, filter, &GRAPHENE_RECT_INIT(-across / 2, -down / 2, across, down));
        gtk_snapshot_restore(snapshot);
    }
    gtk_snapshot_pop(snapshot);
    gtk_snapshot_append_scaled_texture(snapshot, frame, GSK_SCALING_FILTER_TRILINEAR, &GRAPHENE_RECT_INIT(0, 0, (float)width, (float)height));
    return gtk_snapshot_free_to_paintable(snapshot, &size);
}
static inline GtkSearchEntry *es_search(gpointer object) { return GTK_SEARCH_ENTRY(object); }
/// The icon and text of a button, put there when first asked for.
static inline AdwButtonContent *es_button_content(gpointer button) {
    GtkWidget *content = gtk_button_get_child(GTK_BUTTON(button));
    if (!content) gtk_button_set_child(GTK_BUTTON(button), content = adw_button_content_new());
    return ADW_BUTTON_CONTENT(content);
}
static inline void es_status_page_set(gpointer page, const char *icon, const char *title, const char *text, GtkWidget *child) {
    adw_status_page_set_icon_name(ADW_STATUS_PAGE(page), icon);
    adw_status_page_set_title(ADW_STATUS_PAGE(page), title);
    char *escaped = g_markup_escape_text(text, -1);
    adw_status_page_set_description(ADW_STATUS_PAGE(page), escaped);
    g_free(escaped);
    if (child) adw_status_page_set_child(ADW_STATUS_PAGE(page), child);
}

static inline void es_picture_paint(gpointer picture, GdkPaintable *paintable) { gtk_picture_set_paintable(GTK_PICTURE(picture), paintable); }
/// For GStreamer's objects too, whose headers are not needed.
static inline void es_set_string(gpointer object, const char *name, const char *value) { g_object_set(object, name, value, NULL); }
static inline void es_add_css(const char *css) {
    GtkCssProvider *provider = gtk_css_provider_new();
    gtk_css_provider_load_from_string(provider, css);
    gtk_style_context_add_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(provider), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    g_object_unref(provider);
}
/// A button that opens `child` in a popover, which is returned in `popover`.
static inline GtkWidget *es_popover_button(const char *icon, const char *tooltip, GtkWidget *child, GtkWidget **popover) {
    GtkWidget *button = gtk_menu_button_new();
    *popover = gtk_popover_new();
    gtk_popover_set_child(GTK_POPOVER(*popover), child);
    gtk_menu_button_set_icon_name(GTK_MENU_BUTTON(button), icon);
    gtk_menu_button_set_popover(GTK_MENU_BUTTON(button), *popover);
    gtk_widget_set_tooltip_text(button, tooltip);
    return button;
}
static inline GtkRange *es_range(gpointer object) { return GTK_RANGE(object); }
static inline GtkPopover *es_popover(gpointer object) { return GTK_POPOVER(object); }
static inline GtkTextView *es_text_view(gpointer object) { return GTK_TEXT_VIEW(object); }
static inline char *es_text_view_text(gpointer view) {
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(view));
    GtkTextIter start, end;
    gtk_text_buffer_get_bounds(buffer, &start, &end);
    return gtk_text_buffer_get_text(buffer, &start, &end, FALSE);
}
static inline gpointer es_clipboard(GtkWidget *widget) { return gtk_widget_get_clipboard(widget); }

typedef void (*EsFilesCallback)(const char *const *paths, gpointer data);
typedef struct { EsFilesCallback callback; gpointer data; } EsFiles;
static inline void es_files_chosen(GObject *dialog, GAsyncResult *result, gpointer data) {
    EsFiles *files = (EsFiles *)data;
    GListModel *list = gtk_file_dialog_open_multiple_finish(GTK_FILE_DIALOG(dialog), result, NULL);
    GPtrArray *paths = g_ptr_array_new_with_free_func(g_free);
    for (guint i = 0; list && i < g_list_model_get_n_items(list); i++) {
        GFile *file = G_FILE(g_list_model_get_item(list, i));
        char *path = g_file_get_path(file);
        if (path) g_ptr_array_add(paths, path);
        g_object_unref(file);
    }
    if (list) g_object_unref(list);
    g_ptr_array_add(paths, NULL);
    files->callback((const char *const *)paths->pdata, files->data);
    g_ptr_array_unref(paths);
    g_free(files);
}
/// Always calls back, without paths when none was chosen.
static inline void es_choose_files(gpointer window, const char *title, const char *accept, EsFilesCallback callback, gpointer data) {
    EsFiles *files = g_new(EsFiles, 1);
    files->callback = callback;
    files->data = data;
    GtkFileDialog *dialog = gtk_file_dialog_new();
    gtk_file_dialog_set_title(dialog, title);
    gtk_file_dialog_set_accept_label(dialog, accept);
    gtk_file_dialog_open_multiple(dialog, GTK_WINDOW(window), NULL, es_files_chosen, files);
    g_object_unref(dialog);
}
static inline void es_folder_chosen(GObject *dialog, GAsyncResult *result, gpointer data) {
    EsFiles *files = (EsFiles *)data;
    GFile *file = gtk_file_dialog_select_folder_finish(GTK_FILE_DIALOG(dialog), result, NULL);
    char *path = file ? g_file_get_path(file) : NULL;
    const char *paths[] = { path, NULL };
    files->callback(paths, files->data);
    g_free(path);
    if (file) g_object_unref(file);
    g_free(files);
}
/// The same for one folder.
static inline void es_choose_folder(gpointer window, const char *title, EsFilesCallback callback, gpointer data) {
    EsFiles *files = g_new(EsFiles, 1);
    files->callback = callback;
    files->data = data;
    GtkFileDialog *dialog = gtk_file_dialog_new();
    gtk_file_dialog_set_title(dialog, title);
    gtk_file_dialog_select_folder(dialog, GTK_WINDOW(window), NULL, es_folder_chosen, files);
    g_object_unref(dialog);
}

// A window without a frame or a background, whose parts are placed by hand.

typedef void (*EsPlace)(GtkWidget *child, int width, int height, GdkRectangle *place, gpointer data);
typedef void (*EsPointer)(double x, double y, gboolean inside, gpointer data);

static inline gboolean es_place_child(GtkOverlay *overlay, GtkWidget *child, GdkRectangle *place, gpointer data) {
    EsPlace callback = (EsPlace)g_object_get_data(G_OBJECT(overlay), "es-place");
    callback(child, gtk_widget_get_width(GTK_WIDGET(overlay)), gtk_widget_get_height(GTK_WIDGET(overlay)), place, data);
    // GTK complains about nothing at all, as while the device is not known yet.
    place->width = MAX(place->width, 1);
    place->height = MAX(place->height, 1);
    return TRUE;
}
/// `callback` says where each child goes; the first one fills everything and gives the least size.
static inline void es_overlay_place(gpointer overlay, EsPlace callback, gpointer data) {
    g_object_set_data(G_OBJECT(overlay), "es-place", (gpointer)callback);
    g_signal_connect(overlay, "get-child-position", G_CALLBACK(es_place_child), data);
}
static inline void es_overlay_add(gpointer overlay, GtkWidget *child) { gtk_overlay_add_overlay(GTK_OVERLAY(overlay), child); }

static inline void es_pointer_in(GtkEventControllerMotion *motion, double x, double y, gpointer data) {
    ((EsPointer)g_object_get_data(G_OBJECT(motion), "es-pointer"))(x, y, TRUE, data);
}
static inline void es_pointer_out(GtkEventControllerMotion *motion, gpointer data) {
    ((EsPointer)g_object_get_data(G_OBJECT(motion), "es-pointer"))(0, 0, FALSE, data);
}
static inline void es_on_pointer(GtkWidget *widget, EsPointer callback, gpointer data) {
    GtkEventController *motion = gtk_event_controller_motion_new();
    gtk_event_controller_set_propagation_phase(motion, GTK_PHASE_CAPTURE);
    g_object_set_data(G_OBJECT(motion), "es-pointer", (gpointer)callback);
    g_signal_connect(motion, "enter", G_CALLBACK(es_pointer_in), data);
    g_signal_connect(motion, "motion", G_CALLBACK(es_pointer_in), data);
    g_signal_connect(motion, "leave", G_CALLBACK(es_pointer_out), data);
    gtk_widget_add_controller(widget, motion);
}

/// Everywhere else clicks go to what is behind the window.
static inline void es_take_input(GtkWidget *window, const GdkRectangle *places, int count) {
    GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(window));
    if (!surface) return;
    double x = 0, y = 0;
    gtk_native_get_surface_transform(GTK_NATIVE(window), &x, &y);
    cairo_region_t *region = cairo_region_create_rectangles(places, count);
    cairo_region_translate(region, (int)x, (int)y);
    gdk_surface_set_input_region(surface, region);
    cairo_region_destroy(region);
}

/// Hands a drag to the desktop, which moves the window, or resizes it at `edge` unless that is negative.
static inline void es_hand_over(GtkGesture *drag, int edge) {
    GtkWidget *widget = gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(drag));
    GtkNative *native = gtk_widget_get_native(widget);
    GdkSurface *surface = gtk_native_get_surface(native);
    double x = 0, y = 0, left = 0, top = 0;
    gtk_gesture_drag_get_start_point(GTK_GESTURE_DRAG(drag), &x, &y);
    graphene_point_t place = GRAPHENE_POINT_INIT((float)x, (float)y);
    if (!gtk_widget_compute_point(widget, GTK_WIDGET(native), &place, &place) || !GDK_IS_TOPLEVEL(surface)) return;
    gtk_native_get_surface_transform(native, &left, &top);
    GdkDevice *device = gtk_gesture_get_device(drag);
    int button = (int)gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(drag));
    guint32 time = gtk_event_controller_get_current_event_time(GTK_EVENT_CONTROLLER(drag));
    if (edge < 0) gdk_toplevel_begin_move(GDK_TOPLEVEL(surface), device, button, place.x + left, place.y + top, time);
    else gdk_toplevel_begin_resize(GDK_TOPLEVEL(surface), (GdkSurfaceEdge)edge, device, button, place.x + left, place.y + top, time);
    // The desktop has the pointer now; the button's release does not come here.
    gtk_event_controller_reset(GTK_EVENT_CONTROLLER(drag));
}
/// Moves the window with the drag `es_watch_input` is following on the widget.
static inline void es_move_window(GtkWidget *widget) { es_hand_over(GTK_GESTURE(g_object_get_data(G_OBJECT(widget), "es-drag")), -1); }

static inline void es_mover_dragged(GtkGestureDrag *drag, double x, double y, gpointer data) {
    if (x * x + y * y > 16) es_hand_over(GTK_GESTURE(drag), -1);
}
/// Dragging the widget, but not the buttons on it, moves the window.
static inline void es_drag_moves(GtkWidget *widget) {
    GtkGesture *drag = gtk_gesture_drag_new();
    g_signal_connect(drag, "drag-update", G_CALLBACK(es_mover_dragged), NULL);
    gtk_widget_add_controller(widget, GTK_EVENT_CONTROLLER(drag));
}

static inline void es_corner_pressed(GtkGestureDrag *drag, double x, double y, gpointer data) {
    int edge = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(drag), "es-edge"));
    ((void (*)(int, gpointer))g_object_get_data(G_OBJECT(drag), "es-begun"))(edge, data);
    es_hand_over(GTK_GESTURE(drag), edge);
}
/// Something unseen that resizes the window from a corner; `begun` is told so with the corner.
static inline GtkWidget *es_corner_new(GdkSurfaceEdge edge, const char *cursor, void (*begun)(int edge, gpointer data), gpointer data) {
    GtkWidget *corner = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gtk_widget_set_cursor_from_name(corner, cursor);
    GtkGesture *drag = gtk_gesture_drag_new();
    g_object_set_data(G_OBJECT(drag), "es-edge", GINT_TO_POINTER((int)edge));
    g_object_set_data(G_OBJECT(drag), "es-begun", (gpointer)begun);
    g_signal_connect(drag, "drag-begin", G_CALLBACK(es_corner_pressed), data);
    gtk_widget_add_controller(corner, GTK_EVENT_CONTROLLER(drag));
    return corner;
}

/// The window's buttons on the side the desktop has them, without the one that maximizes: a device has no use for it.
static inline void es_controls_layout(GtkSettings *settings, GParamSpec *property, gpointer controls) {
    char *layout = NULL;
    g_object_get(settings, "gtk-decoration-layout", &layout, NULL);
    char **sides = g_strsplit(layout ? layout : ":minimize,close", ":", 2);
    GString *kept = g_string_new("");
    for (int side = 0; side < 2; side++) {
        if (side) g_string_append_c(kept, ':');
        if (!sides[0] || (side && !sides[1])) continue;
        char **names = g_strsplit(sides[side], ",", -1);
        gboolean any = FALSE;
        for (char **name = names; *name; name++) {
            if (strcmp(*name, "minimize") && strcmp(*name, "close")) continue;
            if (any) g_string_append_c(kept, ',');
            g_string_append(kept, *name);
            any = TRUE;
        }
        g_strfreev(names);
    }
    gtk_window_controls_set_decoration_layout(GTK_WINDOW_CONTROLS(controls), kept->str);
    g_string_free(kept, TRUE);
    g_strfreev(sides);
    g_free(layout);
}
static inline GtkWidget *es_controls_new(GtkPackType side) {
    GtkWidget *controls = gtk_window_controls_new(side);
    GtkSettings *settings = gtk_settings_get_default();
    g_signal_connect_object(settings, "notify::gtk-decoration-layout", G_CALLBACK(es_controls_layout), controls, 0);
    es_controls_layout(settings, NULL, controls);
    return controls;
}

/// Shapes the icon theme does not have, in the colour of the text around them.
static inline void es_glyph_draw(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer kind) {
    GdkRGBA colour;
    gtk_widget_get_color(GTK_WIDGET(area), &colour);
    gdk_cairo_set_source_rgba(cr, &colour);
    cairo_set_line_width(cr, 1.5);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);
    cairo_translate(cr, width / 2.0, height / 2.0);
    switch (GPOINTER_TO_INT(kind)) {
    case 0:  // back
        cairo_move_to(cr, 4, -6); cairo_line_to(cr, -6, 0); cairo_line_to(cr, 4, 6); cairo_close_path(cr);
        break;
    case 1:  // home
        cairo_arc(cr, 0, 0, 6.25, 0, 2 * G_PI);
        break;
    case 2:  // recent apps
        cairo_rectangle(cr, -5.75, -5.75, 11.5, 11.5);
        break;
    case 3:  // unfolded
        cairo_rectangle(cr, -7.25, -5.75, 14.5, 11.5);
        cairo_move_to(cr, 0, -5.75); cairo_line_to(cr, 0, 5.75);
        break;
    case 4:  // folded
        cairo_rectangle(cr, -4, -6.25, 8, 12.5);
        break;
    default:  // half open
        cairo_move_to(cr, 0, -4); cairo_line_to(cr, -7, -6.5); cairo_line_to(cr, -7, 4); cairo_line_to(cr, 0, 6.5);
        cairo_line_to(cr, 7, 4); cairo_line_to(cr, 7, -6.5); cairo_close_path(cr);
        cairo_move_to(cr, 0, -4); cairo_line_to(cr, 0, 6.5);
    }
    cairo_stroke(cr);
}
static inline GtkWidget *es_glyph_new(int kind) {
    GtkWidget *area = gtk_drawing_area_new();
    gtk_drawing_area_set_content_width(GTK_DRAWING_AREA(area), 18);
    gtk_drawing_area_set_content_height(GTK_DRAWING_AREA(area), 18);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(area), es_glyph_draw, GINT_TO_POINTER(kind), NULL);
    return area;
}
