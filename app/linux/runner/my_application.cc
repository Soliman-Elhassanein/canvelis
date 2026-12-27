#include "my_application.h"

#include <cairo.h>
#include <cstdint>
#include <cstring>
#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <cerrno>
#include <gdk/gdkx.h>
#include <unistd.h>
#endif

#include "flutter/generated_plugin_registrant.h"
#include "vello_texture.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  FlView* view;
  FlMethodChannel* recorder_channel;
  GDBusConnection* system_bus;
  guint lock_watch;
  guint sleep_watch;
  FlMethodChannel* window_channel;
  FlMethodChannel* cursor_channel;
  FlMethodChannel* clipboard_channel;
  FlMethodChannel* accessibility_channel;
  VelloTextureChannel* vello_texture;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

static void view_destroy_cb(GtkWidget* widget, gpointer user_data) {
  MY_APPLICATION(user_data)->view = nullptr;
}

static void window_state_changed(GtkWindow* window, GParamSpec*, gpointer data) {
  auto* self = MY_APPLICATION(data);
  if (self->window_channel == nullptr || self->view == nullptr) return;
  g_autoptr(FlValue) maximized = fl_value_new_bool(gtk_window_is_maximized(window));
  fl_method_channel_invoke_method(self->window_channel, "maximized", maximized,
                                  nullptr, nullptr, nullptr);
}

static void window_method_call_cb(FlMethodChannel*, FlMethodCall* call,
                                  gpointer data) {
  auto* self = MY_APPLICATION(data);
  if (self->view == nullptr) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  auto* window = GTK_WINDOW(gtk_widget_get_toplevel(GTK_WIDGET(self->view)));
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  if (g_str_equal(method, "integrate") && fl_value_get_type(args) == FL_VALUE_TYPE_BOOL) {
    const gboolean integrated = fl_value_get_bool(args);
    gtk_widget_set_visible(gtk_window_get_titlebar(window), !integrated);
    if (integrated) window_state_changed(window, nullptr, self);
  } else if (g_str_equal(method, "icon") &&
             fl_value_get_type(args) == FL_VALUE_TYPE_UINT8_LIST &&
             fl_value_get_length(args) == 128 * 128 * 4) {
    g_autoptr(GBytes) bytes = g_bytes_new(fl_value_get_uint8_list(args), fl_value_get_length(args));
    g_autoptr(GdkPixbuf) icon = gdk_pixbuf_new_from_bytes(
        bytes, GDK_COLORSPACE_RGB, TRUE, 8, 128, 128, 128 * 4);
    gtk_window_set_icon(window, icon);
  } else if (g_str_equal(method, "move")) {
    auto* display = gtk_widget_get_display(GTK_WIDGET(window));
    auto* pointer = gdk_seat_get_pointer(gdk_display_get_default_seat(display));
    if (pointer != nullptr) {
      gint x, y;
      gdk_device_get_position(pointer, nullptr, &x, &y);
      gtk_window_begin_move_drag(window, 1, x, y, GDK_CURRENT_TIME);
    }
  } else if (g_str_equal(method, "minimize")) {
    gtk_window_iconify(window);
  } else if (g_str_equal(method, "maximize")) {
    if (gtk_window_is_maximized(window)) {
      gtk_window_unmaximize(window);
    } else {
      gtk_window_maximize(window);
    }
  } else if (g_str_equal(method, "close")) {
    gtk_window_close(window);
  } else {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  fl_method_call_respond_success(call, nullptr, nullptr);
}

static gboolean apply_image_cursor(GdkWindow* window, FlValue* args) {
  if (window == nullptr || args == nullptr ||
      fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    return FALSE;
  }

  FlValue* bytes_val = fl_value_lookup_string(args, "bytes");
  FlValue* width_val = fl_value_lookup_string(args, "width");
  FlValue* height_val = fl_value_lookup_string(args, "height");
  FlValue* hot_x_val = fl_value_lookup_string(args, "hotX");
  FlValue* hot_y_val = fl_value_lookup_string(args, "hotY");
  FlValue* scale_val = fl_value_lookup_string(args, "scale");
  if (bytes_val == nullptr || width_val == nullptr || height_val == nullptr ||
      hot_x_val == nullptr || hot_y_val == nullptr || scale_val == nullptr) {
    return FALSE;
  }
  if (fl_value_get_type(bytes_val) != FL_VALUE_TYPE_UINT8_LIST ||
      fl_value_get_type(width_val) != FL_VALUE_TYPE_INT ||
      fl_value_get_type(height_val) != FL_VALUE_TYPE_INT ||
      fl_value_get_type(hot_x_val) != FL_VALUE_TYPE_FLOAT ||
      fl_value_get_type(hot_y_val) != FL_VALUE_TYPE_FLOAT ||
      fl_value_get_type(scale_val) != FL_VALUE_TYPE_FLOAT) {
    return FALSE;
  }

  const int64_t width = fl_value_get_int(width_val);
  const int64_t height = fl_value_get_int(height_val);
  if (width < 1 || width > 256 || height < 1 || height > 256) {
    return FALSE;
  }
  const size_t expected_bytes =
      static_cast<size_t>(width) * static_cast<size_t>(height) * 4;
  if (fl_value_get_length(bytes_val) != expected_bytes) {
    return FALSE;
  }

  const double hot_x = fl_value_get_float(hot_x_val);
  const double hot_y = fl_value_get_float(hot_y_val);
  const double scale = fl_value_get_float(scale_val);
  if (!(scale >= 1.0 && scale <= 8.0)) {
    return FALSE;
  }

  cairo_surface_t* surface = cairo_image_surface_create(
      CAIRO_FORMAT_ARGB32, static_cast<int>(width), static_cast<int>(height));
  if (cairo_surface_status(surface) != CAIRO_STATUS_SUCCESS) {
    cairo_surface_destroy(surface);
    return FALSE;
  }

  cairo_surface_flush(surface);
  const uint8_t* src = fl_value_get_uint8_list(bytes_val);
  unsigned char* dst_data = cairo_image_surface_get_data(surface);
  const int stride = cairo_image_surface_get_stride(surface);
  for (int y = 0; y < static_cast<int>(height); ++y) {
    uint32_t* dst = reinterpret_cast<uint32_t*>(dst_data + y * stride);
    const uint8_t* row =
        src + static_cast<size_t>(y) * static_cast<size_t>(width) * 4;
    for (int x = 0; x < static_cast<int>(width); ++x) {
      const uint32_t r = row[x * 4 + 0];
      const uint32_t g = row[x * 4 + 1];
      const uint32_t b = row[x * 4 + 2];
      const uint32_t a = row[x * 4 + 3];
      const uint32_t pr = (r * a + 127) / 255;
      const uint32_t pg = (g * a + 127) / 255;
      const uint32_t pb = (b * a + 127) / 255;
      dst[x] = (a << 24) | (pr << 16) | (pg << 8) | pb;
    }
  }
  cairo_surface_mark_dirty(surface);
  cairo_surface_set_device_scale(surface, scale, scale);

  GdkCursor* cursor = gdk_cursor_new_from_surface(
      gdk_window_get_display(window), surface, hot_x, hot_y);
  cairo_surface_destroy(surface);
  if (cursor == nullptr) {
    return FALSE;
  }

  gdk_window_set_cursor(window, cursor);
  g_object_unref(cursor);
  return TRUE;
}

static void cursor_method_call_cb(FlMethodChannel* channel,
                                  FlMethodCall* method_call,
                                  gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  GdkWindow* window = nullptr;
  if (self->view != nullptr) {
    GtkWidget* toplevel = gtk_widget_get_toplevel(GTK_WIDGET(self->view));
    if (toplevel != nullptr) {
      window = gtk_widget_get_window(toplevel);
    }
  }

  if (std::strcmp(method, "resetCursor") == 0) {
    if (window != nullptr) {
      gdk_window_set_cursor(window, nullptr);
    }
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    return;
  }

  if (std::strcmp(method, "setImageCursor") == 0) {
    const gboolean applied =
        apply_image_cursor(window, fl_method_call_get_args(method_call));
    g_autoptr(FlValue) result = fl_value_new_bool(applied);
    fl_method_call_respond_success(method_call, result, nullptr);
    return;
  }

  fl_method_call_respond_not_implemented(method_call, nullptr);
}

static void clipboard_targets_cb(GtkClipboard*, GdkAtom* atoms, gint count,
                                 gpointer user_data) {
  g_autoptr(FlMethodCall) call = FL_METHOD_CALL(user_data);
  g_autoptr(FlValue) formats = fl_value_new_list();
  for (gint i = 0; atoms != nullptr && i < count; ++i) {
    g_autofree gchar* name = gdk_atom_name(atoms[i]);
    if (name != nullptr) {
      fl_value_append_take(formats, fl_value_new_string(name));
    }
  }
  fl_method_call_respond_success(call, formats, nullptr);
}

static void accessibility_method_call_cb(FlMethodChannel*, FlMethodCall* call,
                                         gpointer user_data) {
  if (std::strcmp(fl_method_call_get_name(call), "announce") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }

  MyApplication* self = MY_APPLICATION(user_data);
  FlValue* message = fl_method_call_get_args(call);
  bool emitted = false;
  if (self->view != nullptr && message != nullptr &&
      fl_value_get_type(message) == FL_VALUE_TYPE_STRING) {
    AtkObject* accessible = gtk_widget_get_accessible(GTK_WIDGET(self->view));
    if (g_signal_lookup("announcement", G_OBJECT_TYPE(accessible)) != 0) {
      g_signal_emit_by_name(accessible, "announcement", fl_value_get_string(message));
      emitted = true;
    }
  }
  g_autoptr(FlValue) result = fl_value_new_bool(emitted);
  fl_method_call_respond_success(call, result, nullptr);
}

static void clipboard_method_call_cb(FlMethodChannel*, FlMethodCall* call,
                                     gpointer user_data) {
  const gchar* method = fl_method_call_get_name(call);
  MyApplication* self = MY_APPLICATION(user_data);
  if (std::strcmp(method, "isAvailable") == 0) {
    g_autoptr(FlValue) available = fl_value_new_bool(self->view != nullptr);
    fl_method_call_respond_success(call, available, nullptr);
    return;
  }
  GdkDisplay* display = self->view == nullptr
                            ? nullptr
                            : gtk_widget_get_display(GTK_WIDGET(self->view));
  if (std::strcmp(method, "selectText") == 0) {
    FlValue* text = fl_method_call_get_args(call);
    if (display != nullptr && text != nullptr &&
        fl_value_get_type(text) == FL_VALUE_TYPE_STRING) {
      gtk_clipboard_set_text(
          gtk_clipboard_get_for_display(display, GDK_SELECTION_PRIMARY),
          fl_value_get_string(text), -1);
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  if (std::strcmp(method, "availableFormats") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }

  GtkClipboard* clipboard = display == nullptr
                                ? nullptr
                                : gtk_clipboard_get_for_display(
                                      display, GDK_SELECTION_CLIPBOARD);
  if (clipboard == nullptr) {
    g_autoptr(FlValue) formats = fl_value_new_list();
    fl_method_call_respond_success(call, formats, nullptr);
    return;
  }

  gtk_clipboard_request_targets(clipboard, clipboard_targets_cb,
                                g_object_ref(call));
}

static void interrupt_recorder(GDBusConnection*, const gchar*, const gchar*,
                               const gchar*, const gchar* signal, GVariant* args,
                               gpointer data) {
  auto* self = MY_APPLICATION(data);
  if (g_str_equal(signal, "PrepareForSleep")) {
    gboolean sleeping;
    g_variant_get(args, "(b)", &sleeping);
    if (!sleeping) return;
  }
  if (self->view != nullptr && self->recorder_channel != nullptr) {
    fl_method_channel_invoke_method(self->recorder_channel, "stop", nullptr,
                                    nullptr, nullptr, nullptr);
  }
}

static void watch_session(GObject*, GAsyncResult* result, gpointer data) {
  auto* self = MY_APPLICATION(data);
  self->system_bus = g_bus_get_finish(result, nullptr);
  if (self->system_bus != nullptr) {
    self->lock_watch = g_dbus_connection_signal_subscribe(
        self->system_bus, "org.freedesktop.login1", "org.freedesktop.login1.Session",
        "Lock", nullptr, nullptr, G_DBUS_SIGNAL_FLAGS_NONE, interrupt_recorder,
        self, nullptr);
    self->sleep_watch = g_dbus_connection_signal_subscribe(
        self->system_bus, "org.freedesktop.login1", "org.freedesktop.login1.Manager",
        "PrepareForSleep", nullptr, nullptr, G_DBUS_SIGNAL_FLAGS_NONE,
        interrupt_recorder, self, nullptr);
  }
  g_object_unref(self);
}

static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  gtk_window_set_title(window, "Canvelis");
  GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
  gtk_header_bar_set_title(header_bar, "Canvelis");
  gtk_header_bar_set_show_close_button(header_bar, TRUE);
  gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  g_signal_connect(window, "notify::is-maximized", G_CALLBACK(window_state_changed), self);

  gtk_window_set_default_size(window, 1280, 720);

  g_autofree gchar* exe = g_file_read_link("/proc/self/exe", nullptr);
  if (exe != nullptr) {
    g_autofree gchar* dir = g_path_get_dirname(exe);
    g_autofree gchar* icon = g_build_filename(dir, "data", "canvelis.png", nullptr);
    gtk_window_set_icon_from_file(window, icon, nullptr);
  }
  gtk_window_set_default_icon_name("canvelis");

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  self->view = view;
  g_signal_connect(view, "destroy", G_CALLBACK(view_destroy_cb), self);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_clear_object(&self->recorder_channel);
  self->recorder_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "canvelis/recorder", FL_METHOD_CODEC(codec));
  if (!self->system_bus) {
    g_bus_get(G_BUS_TYPE_SYSTEM, nullptr, watch_session, g_object_ref(self));
  }
  g_clear_object(&self->window_channel);
  self->window_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "canvelis/window", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->window_channel, window_method_call_cb, self, nullptr);

  g_clear_object(&self->cursor_channel);
  self->cursor_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "canvelis/cursor", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->cursor_channel, cursor_method_call_cb, self, nullptr);

  g_clear_object(&self->clipboard_channel);
  self->clipboard_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "canvelis/clipboard", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->clipboard_channel, clipboard_method_call_cb, self, nullptr);

  g_clear_object(&self->accessibility_channel);
  self->accessibility_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "canvelis/accessibility", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->accessibility_channel, accessibility_method_call_cb, self, nullptr);

  vello_texture_channel_free(self->vello_texture);
  self->vello_texture = vello_texture_channel_new(view);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

#ifdef GDK_WINDOWING_X11
  if (GDK_IS_X11_DISPLAY(gdk_display_get_default()) &&
      g_getenv("FLUTTER_LINUX_RENDERER") == nullptr) {
    g_auto(GStrv) environment = g_get_environ();
    environment = g_environ_setenv(environment, "FLUTTER_LINUX_RENDERER",
                                   "software", FALSE);
    execve("/proc/self/exe", *arguments, environment);
    g_warning("Could not select the X11 software renderer: %s", g_strerror(errno));
  }
#endif

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

static void my_application_startup(GApplication* application) {

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

static void my_application_shutdown(GApplication* application) {

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  if (self->system_bus) {
    g_dbus_connection_signal_unsubscribe(self->system_bus, self->lock_watch);
    g_dbus_connection_signal_unsubscribe(self->system_bus, self->sleep_watch);
    g_clear_object(&self->system_bus);
  }
  g_clear_object(&self->recorder_channel);
  if (self->window_channel != nullptr) {
    fl_method_channel_set_method_call_handler(self->window_channel, nullptr,
                                              nullptr, nullptr);
    g_clear_object(&self->window_channel);
  }
  if (self->cursor_channel != nullptr) {
    fl_method_channel_set_method_call_handler(self->cursor_channel, nullptr,
                                              nullptr, nullptr);
    g_clear_object(&self->cursor_channel);
  }
  if (self->clipboard_channel != nullptr) {
    fl_method_channel_set_method_call_handler(self->clipboard_channel, nullptr,
                                              nullptr, nullptr);
    g_clear_object(&self->clipboard_channel);
  }
  if (self->accessibility_channel != nullptr) {
    fl_method_channel_set_method_call_handler(self->accessibility_channel, nullptr,
                                              nullptr, nullptr);
    g_clear_object(&self->accessibility_channel);
  }
  g_clear_pointer(&self->vello_texture, vello_texture_channel_free);
  self->view = nullptr;
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {
  self->view = nullptr;
  self->cursor_channel = nullptr;
  self->clipboard_channel = nullptr;
  self->vello_texture = nullptr;
}

MyApplication* my_application_new() {
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
