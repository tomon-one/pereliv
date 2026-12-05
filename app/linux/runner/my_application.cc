#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif
#ifdef GDK_WINDOWING_WAYLAND
#include <gdk/gdkwayland.h>
#endif

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GtkWindow* window;
  FlMethodChannel* window_channel;
  // Полоса заголовка своя (рисует окно), рамки системы нет
  gboolean own_bar;
  gboolean maximized;
  // Размер обычного, не развёрнутого окна — его помнить
  gint width, height;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Последнее нажатие кнопки мыши: по нему просят композитор тащить окно.
static GdkEvent* last_press = nullptr;

static void keep_press(GdkEvent* event, gpointer) {
  if (event->type == GDK_BUTTON_PRESS) {
    if (last_press != nullptr) gdk_event_free(last_press);
    last_press = gdk_event_copy(event);
  }
  gtk_main_do_event(event);
}

// Тащит композитор, отпускание до окна не дойдёт — сказать его самим,
// иначе Flutter считает кнопку зажатой
static void release_press() {
  GdkEvent* up = gdk_event_copy(last_press);
  up->type = GDK_BUTTON_RELEASE;
  up->button.send_event = TRUE;
  gtk_main_do_event(up);
  gdk_event_free(up);
}

static void window_call(FlMethodChannel* channel, FlMethodCall* call,
                        gpointer data) {
  MyApplication* self = MY_APPLICATION(data);
  GtkWindow* window = self->window;
  const gchar* name = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  g_autoptr(FlValue) result = nullptr;
  if (g_strcmp0(name, "start") == 0) {
    // [ширина, высота, развернуть] — до показа окна
    if (fl_value_get_type(args) == FL_VALUE_TYPE_LIST &&
        fl_value_get_length(args) == 3) {
      gint w = (gint)fl_value_get_float(fl_value_get_list_value(args, 0));
      gint h = (gint)fl_value_get_float(fl_value_get_list_value(args, 1));
      if (w >= 240 && h >= 150) gtk_window_resize(window, w, h);
      if (fl_value_get_bool(fl_value_get_list_value(args, 2))) {
        gtk_window_maximize(window);
      }
    }
    result = fl_value_new_bool(self->own_bar);
  } else if (g_strcmp0(name, "geometry") == 0) {
    result = fl_value_new_list();
    fl_value_append_take(result, fl_value_new_int(self->width));
    fl_value_append_take(result, fl_value_new_int(self->height));
    fl_value_append_take(result, fl_value_new_int(self->maximized ? 1 : 0));
  } else if (g_strcmp0(name, "move") == 0 && last_press != nullptr) {
    GdkEventButton* b = &last_press->button;
    gtk_window_begin_move_drag(window, b->button, (gint)b->x_root,
                               (gint)b->y_root, b->time);
    release_press();
  } else if (g_strcmp0(name, "resize") == 0 && last_press != nullptr &&
             fl_value_get_type(args) == FL_VALUE_TYPE_INT) {
    gint64 edge = fl_value_get_int(args);
    if (edge >= GDK_WINDOW_EDGE_NORTH_WEST &&
        edge <= GDK_WINDOW_EDGE_SOUTH_EAST) {
      GdkEventButton* b = &last_press->button;
      gtk_window_begin_resize_drag(window, (GdkWindowEdge)edge, b->button,
                                   (gint)b->x_root, (gint)b->y_root, b->time);
      release_press();
    }
  } else if (g_strcmp0(name, "minimize") == 0) {
    gtk_window_iconify(window);
  } else if (g_strcmp0(name, "maximize") == 0) {
    if (gtk_window_is_maximized(window)) {
      gtk_window_unmaximize(window);
    } else {
      gtk_window_maximize(window);
    }
  }
  g_autoptr(FlMethodResponse) response =
      FL_METHOD_RESPONSE(fl_method_success_response_new(result));
  fl_method_call_respond(call, response, nullptr);
}

static gboolean window_state_cb(GtkWidget*, GdkEventWindowState* event,
                                gpointer data) {
  MyApplication* self = MY_APPLICATION(data);
  gboolean now =
      (event->new_window_state & GDK_WINDOW_STATE_MAXIMIZED) != 0;
  if (now != self->maximized) {
    self->maximized = now;
    fl_method_channel_invoke_method(self->window_channel, "maximized",
                                    fl_value_new_bool(now), nullptr, nullptr,
                                    nullptr);
  }
  return FALSE;
}

static gboolean configure_cb(GtkWidget* widget, GdkEvent*, gpointer data) {
  MyApplication* self = MY_APPLICATION(data);
  if (!gtk_window_is_maximized(GTK_WINDOW(widget))) {
    gtk_window_get_size(GTK_WINDOW(widget), &self->width, &self->height);
  }
  return FALSE;
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  // Плеер в системе один: второй запуск приходит сюда же — поднять окно
  GList* windows = gtk_application_get_windows(GTK_APPLICATION(application));
  if (windows != nullptr) {
    gtk_window_present(GTK_WINDOW(windows->data));
    return;
  }
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->window = window;

  // Своя полоса заголовка — на Wayland; PERELIV_SYSTEM_DECOR=1 возвращает
  // системную. Под X11 окно тащить нечем, кроме рамки системы
  self->own_bar = FALSE;
#ifdef GDK_WINDOWING_WAYLAND
  self->own_bar = GDK_IS_WAYLAND_DISPLAY(gdk_display_get_default()) &&
                  g_strcmp0(g_getenv("PERELIV_SYSTEM_DECOR"), "1") != 0;
#endif

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  // Название по языку системы: русский — «Перелив», иначе — «Pereliv» (lib/version.dart)
  const gchar* const* langs = g_get_language_names();
  const gchar* title = g_str_has_prefix(langs[0], "ru") ? "Перелив" : "Pereliv";
  if (self->own_bar) {
    gtk_window_set_decorated(window, FALSE);
    gtk_window_set_title(window, title);
  } else if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, title);
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, title);
  }

  gtk_window_set_default_size(window, 1280, 720);
  self->width = 1280;
  self->height = 720;
  g_signal_connect(window, "window-state-event", G_CALLBACK(window_state_cb),
                   self);
  g_signal_connect(window, "configure-event", G_CALLBACK(configure_cb), self);
  // Мельче мини-вид уже не уместить
  gtk_widget_set_size_request(GTK_WIDGET(window), 240, 150);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Канал окна — до запуска Dart: он спросит его первым делом
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->window_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "pereliv/window", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->window_channel, window_call,
                                            self, nullptr);
  gdk_event_handler_set(keep_press, nullptr, nullptr);

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));
#ifdef GDK_WINDOWING_WAYLAND
  // Без этого KWin рисует поверх своей полосы свою рамку: окно без
  // украшений GTK не говорит композитору, что рамка — его дело
  if (self->own_bar) {
    gdk_wayland_window_announce_csd(
        gtk_widget_get_window(GTK_WIDGET(window)));
  }
#endif

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Отдаёт файлы запущенному плееру: MPRIS OpenUri на сессионной шине.
static void open_in_running(char** paths) {
  g_autoptr(GDBusConnection) bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  if (bus == nullptr) return;
  for (char** path = paths; path != nullptr && *path != nullptr; path++) {
    g_autoptr(GFile) file = g_file_new_for_commandline_arg(*path);
    g_autofree char* uri = g_file_get_uri(file);
    g_autoptr(GVariant) reply = g_dbus_connection_call_sync(
        bus, "org.mpris.MediaPlayer2.pereliv", "/org/mpris/MediaPlayer2",
        "org.mpris.MediaPlayer2.Player", "OpenUri", g_variant_new("(s)", uri),
        nullptr, G_DBUS_CALL_FLAGS_NONE, 5000, nullptr, nullptr);
    // Ответ не нужен: интерес в том, что вызов дошёл, а не в его содержимом.
    (void)reply;
  }
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  // Плеер уже запущен, а нас позвали с файлами («открыть с помощью»):
  // отдать их ему через MPRIS (OpenUri), окно поднимет activate ниже
  if (g_application_get_is_remote(application)) {
    open_in_running(self->dart_entrypoint_arguments);
  }
  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  g_clear_object(&self->window_channel);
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

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  // G_APPLICATION_DEFAULT_FLAGS есть только с GLib 2.74, а планка — Ubuntu 22.04 (GLib 2.72).
#if GLIB_CHECK_VERSION(2, 74, 0)
  const GApplicationFlags flags = G_APPLICATION_DEFAULT_FLAGS;
#else
  const GApplicationFlags flags = G_APPLICATION_FLAGS_NONE;
#endif

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     flags, nullptr));
}
