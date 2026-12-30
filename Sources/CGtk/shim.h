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

/// Takes `bytes` over (from g_malloc). NULL if GTK cannot show it.
static inline GdkTexture *es_i420_texture(void *bytes, gsize size, int width, int height, gsize luma, gsize chroma,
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
    g_bytes_unref(data);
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
static inline void es_toast(gpointer overlay, const char *text) {
    adw_toast_overlay_dismiss_all(ADW_TOAST_OVERLAY(overlay));
    AdwToast *toast = adw_toast_new("");
    adw_toast_set_use_markup(toast, FALSE);
    adw_toast_set_title(toast, text);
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
