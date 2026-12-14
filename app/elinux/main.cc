// SPDX-FileCopyrightText: 2021 Sony Corporation
// SPDX-FileCopyrightText: 2026 Tomon
// SPDX-License-Identifier: GPL-3.0-or-later AND BSD-3-Clause
// Основа — пример flutter-wayland-client встраивателя Sony (BSD-3-Clause, текст — LICENSE рядом).

// Запускатель «Перелива» под Linux без GTK — перенесён из Cloudless.
// Зачем, когда есть linux/: штатный встраиватель (GTK3) гонит кадры от таймера 60 Гц и рисует окно на чужом столе.
// Встраиватель Sony — свой клиент Wayland с кадровыми отметками композитора: кадры в такт монитору,
// а невидимому окну отметок не шлют — оно не рисует, видеокарта стоит.
// Что решено:
// - окно украшает плеер (lib/window.dart); рамку системы возвращает PERELIV_SYSTEM_DECOR=1;
// - vsync включён всегда — ради него всё затевалось;
// - bundle рядом с исполняемым файлом: data/, lib/, pereliv;
// - имя на Wayland — ru.pereliv.pereliv (ярлык, значок, правила Hyprland);
// - плеер один: второй запуск поднимает окно первого и отдаёт файлы (one_only.h).

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <climits>
#include <cstdio>
#include <cstdlib>
#include <csignal>
#include <fstream>
#include <initializer_list>
#include <iterator>
#include <malloc.h>
#include <string>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <vector>

#include <systemd/sd-bus.h>

#include "flutter_embedder_options.h"
#include "flutter_window.h"
#include "one_only.h"

namespace {

std::string BesideExecutable() {
  char path[PATH_MAX];
  ssize_t got = readlink("/proc/self/exe", path, sizeof(path) - 1);
  if (got <= 0) return ".";
  path[got] = '\0';
  std::string full(path);
  auto cut = full.find_last_of('/');
  return cut == std::string::npos ? "." : full.substr(0, cut);
}

// Папка данных, как у Dart (lib/data.dart): рядом с плеером, если там «портативный.txt», иначе системная (XDG_DATA_HOME/ru.pereliv.pereliv).
std::string DataHome() {
  const char* image = std::getenv("APPIMAGE");
  std::string beside = BesideExecutable();
  if (image && *image) {
    const std::string full(image);
    const auto cut = full.find_last_of('/');
    if (cut != std::string::npos) beside = cut == 0 ? "/" : full.substr(0, cut);
  }
  if (std::ifstream(beside + "/портативный.txt").good()) return beside + "/данные";
  const char* xdg = std::getenv("XDG_DATA_HOME");
  if (xdg && *xdg) return std::string(xdg) + "/ru.pereliv.pereliv";
  const char* home = std::getenv("HOME");
  return std::string(home ? home : ".") + "/.local/share/ru.pereliv.pereliv";
}

int JsonNumber(const std::string& json, const std::string& key) {
  const auto at = json.find("\"" + key + "\":");
  if (at == std::string::npos) return 0;
  return std::atoi(json.c_str() + at + key.size() + 3);
}

// Размер окна из облика (lib/look.dart); нет или неразумный — умолчание.
void ReadWindowSize(int* width, int* height) {
  std::string json;
  try {
    std::ifstream file(DataHome() + "/look.json");
    json.assign(std::istreambuf_iterator<char>(file), std::istreambuf_iterator<char>());
  } catch (const std::exception&) {
  }
  const int w = JsonNumber(json, "width"), h = JsonNumber(json, "height");
  if (w >= 240 && h >= 150 && w <= 16384 && h <= 16384) {
    *width = w;
    *height = h;
  }
}

// Чем рисовать (lib/look.dart): «impeller» — флагом движка, иначе Skia. Флаги снаружи (FLUTTER_ENGINE_SWITCHES) главнее.
void ChooseRenderer() {
  if (std::getenv("FLUTTER_ENGINE_SWITCHES")) return;
  std::string json;
  try {
    std::ifstream file(DataHome() + "/look.json");
    json.assign(std::istreambuf_iterator<char>(file), std::istreambuf_iterator<char>());
  } catch (const std::exception&) {
  }
  setenv("FLUTTER_ENGINE_SWITCHES", "1", 1);
  if (json.find("\"renderer\":\"impeller\"") != std::string::npos) {
    setenv("FLUTTER_ENGINE_SWITCH_1", "enable-impeller=true", 1);
  } else {
    // Flutter отводит под кэш Skia до 12 буферов размером с окно. Верхняя граница — 12 МиБ.
    setenv("FLUTTER_ENGINE_SWITCH_1", "resource-cache-max-bytes-threshold=12582912", 1);
  }
}

const char* Title() {
  for (const char* name : {"LC_ALL", "LC_MESSAGES", "LANG"}) {
    const char* value = std::getenv(name);
    if (value && *value) {
      return std::string(value).rfind("ru", 0) == 0 ? "Перелив" : "Pereliv";
    }
  }
  return "Pereliv";
}

// Масштаб текста системы (GNOME «Крупный текст»: org.gnome.desktop.interface text-scaling-factor) —
// через портал настроек: без GTK встраиватель его не знает. Нет портала или ключа — 1.
double SystemTextScale() {
  sd_bus* bus = nullptr;
  if (sd_bus_open_user(&bus) < 0) return 1.0;
  // Портал не ответил за полсекунды — запуск не ждёт
  sd_bus_set_method_call_timeout(bus, 500 * 1000);
  double factor = 1.0;
  // ReadOne (портал 2+) отдаёт v с числом; старый Read — v, а в нём ещё v
  for (const char* method : {"ReadOne", "Read"}) {
    sd_bus_error error = SD_BUS_ERROR_NULL;
    sd_bus_message* reply = nullptr;
    int result = sd_bus_call_method(bus, "org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop",
                                    "org.freedesktop.portal.Settings", method, &error, &reply, "ss",
                                    "org.gnome.desktop.interface", "text-scaling-factor");
    if (result >= 0) {
      char type = 0;
      const char* contents = nullptr;
      while (sd_bus_message_peek_type(reply, &type, &contents) > 0 && type == 'v' &&
             sd_bus_message_enter_container(reply, 'v', contents) >= 0) {
      }
      double value = 0;
      if (sd_bus_message_read(reply, "d", &value) > 0 && value >= 0.5 && value <= 3.0) factor = value;
    }
    sd_bus_message_unref(reply);
    sd_bus_error_free(&error);
    if (result >= 0) break;
  }
  sd_bus_flush_close_unref(bus);
  return factor;
}

// Без сокета Wayland встраиватель падает (SIGSEGV), а нужен отказ с причиной.
bool WaylandReachable() {
  // Готовое соединение от композитора: сокета по имени может и не быть
  if (std::getenv("WAYLAND_SOCKET") != nullptr) {
    return true;
  }
  const char* name = std::getenv("WAYLAND_DISPLAY");
  std::string path = name != nullptr && *name != '\0' ? name : "wayland-0";
  if (path[0] != '/') {
    const char* run = std::getenv("XDG_RUNTIME_DIR");
    if (run == nullptr || *run == '\0') {
      return false;
    }
    path = std::string(run) + "/" + path;
  }
  sockaddr_un address = {};
  address.sun_family = AF_UNIX;
  if (path.size() >= sizeof(address.sun_path)) {
    return false;
  }
  path.copy(address.sun_path, path.size());
  const int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) {
    return false;
  }
  const bool ok = connect(fd, reinterpret_cast<sockaddr*>(&address),
                          sizeof(address)) == 0;
  close(fd);
  return ok;
}

// Строгая проверка UTF-8: без лишних длин, суррогатов и кодов выше U+10FFFF.
bool ValidUtf8(const std::string& text) {
  const auto* p = reinterpret_cast<const unsigned char*>(text.data());
  const auto* end = p + text.size();
  while (p < end) {
    const unsigned char c = *p;
    int more = 0;
    uint32_t code = 0;
    if (c < 0x80) {
      ++p;
      continue;
    } else if (c >= 0xC2 && c <= 0xDF) {
      more = 1;
      code = c & 0x1F;
    } else if (c >= 0xE0 && c <= 0xEF) {
      more = 2;
      code = c & 0x0F;
    } else if (c >= 0xF0 && c <= 0xF4) {
      more = 3;
      code = c & 0x07;
    } else {
      return false;
    }
    if (end - p <= more) return false;
    for (int i = 1; i <= more; i++) {
      if ((p[i] & 0xC0) != 0x80) return false;
      code = (code << 6) | (p[i] & 0x3F);
    }
    if ((more == 2 && (code < 0x800 || (code >= 0xD800 && code <= 0xDFFF))) ||
        (more == 3 && (code < 0x10000 || code > 0x10FFFF))) {
      return false;
    }
    p += more + 1;
  }
  return true;
}

}  // namespace

int main(int argc, char** argv) {
  // Кучи malloc — две, а не по одной на поток: десятки арен держали лишние сотни МБ.
  mallopt(M_ARENA_MAX, 2);
  // Крупные куски — отдельными отображениями, порог не плавает; обрезка верхушки арены — с двух мегабайт.
  mallopt(M_MMAP_THRESHOLD, 1 << 20);
  mallopt(M_TRIM_THRESHOLD, 2 << 20);
  // Буфер обмена отдаётся в трубу; закрыли раньше — не падать от SIGPIPE
  signal(SIGPIPE, SIG_IGN);

  // Файлы запуска («Открыть с помощью») — отдельно от ключей встраивателя: он не знает доводов без дефиса.
  std::vector<std::string> paths;
  std::vector<char*> keys;
  for (int i = 0; i < argc; i++) {
    const std::string arg(argv[i]);
    const std::string before = i > 1 ? std::string(argv[i - 1]) : "";
    // Значение короткого ключа (-b папка, -w 1300) — ключу, а не нам
    const bool value = before.size() == 2 && before[0] == '-' &&
                       before[1] != '-';
    if (i == 0 || arg.empty() || arg[0] == '-' || value) {
      keys.push_back(argv[i]);
      continue;
    }
    // Имя не в UTF-8 (архив из cp1251) Dart не примет: движок не стартовал бы вовсе, а процесс держал бы имя
    // на шине — следующий запуск уходил бы к нему молча. Такой файл пропустить и сказать
    if (!ValidUtf8(arg)) {
      std::fprintf(stderr, "Перелив: имя файла не в UTF-8, не открыть: %s\n", arg.c_str());
      continue;
    }
    if (arg[0] != '/' && arg.find("://") == std::string::npos) {
      char here[PATH_MAX];
      paths.push_back(getcwd(here, sizeof(here)) ? std::string(here) + "/" + arg
                                                 : arg);
    } else {
      paths.push_back(arg);
    }
  }

  FlutterEmbedderOptions options;
  if (!options.Parse(static_cast<int>(keys.size()), keys.data())) {
    return 0;
  }

  if (!WaylandReachable()) {
    std::fprintf(stderr,
                 "Перелив: сессии Wayland нет (WAYLAND_DISPLAY, XDG_RUNTIME_DIR) "
                 "— окну негде открыться. На X11 — запускатель на GTK.\n");
    return 1;
  }

  pereliv::OneOnly one;
  if (!one.Claim(paths)) {
    return 0;
  }

  std::string bundle_path = options.BundlePath();
  if (bundle_path.empty() || bundle_path == "./bundle") {
    bundle_path = BesideExecutable();
  }
  ChooseRenderer();
  const std::wstring fl_path(bundle_path.begin(), bundle_path.end());
  flutter::DartProject project(fl_path);
  project.set_dart_entrypoint_arguments(paths);

  flutter::FlutterViewController::ViewProperties view_properties = {};
  int width = 1280;
  int height = 720;
  ReadWindowSize(&width, &height);
  view_properties.width = width;
  view_properties.height = height;
  view_properties.view_mode = options.WindowViewMode();
  view_properties.view_rotation = options.WindowRotation();
  view_properties.title = Title();
  view_properties.app_id = "ru.pereliv.pereliv";
  view_properties.use_mouse_cursor = options.IsUseMouseCursor();
  view_properties.use_onscreen_keyboard = options.IsUseOnscreenKeyboard();
  const char* system_decor = std::getenv("PERELIV_SYSTEM_DECOR");
  view_properties.use_window_decoration =
      system_decor != nullptr && std::string(system_decor) == "1";
  // Полей под тень нет: края для растягивания плеер рисует внутри окна
  view_properties.margin_dip = 0;
  view_properties.grab_dip = 0;
  // Ключ -x сильнее; без него — масштаб текста системы
  bool own_scale = false;
  for (const char* key : keys) {
    const std::string k(key);
    if (k == "-x" || k.rfind("--text-scaling-factor", 0) == 0) own_scale = true;
  }
  view_properties.text_scale_factor = own_scale ? options.TextScaleFactor() : SystemTextScale();
  view_properties.enable_high_contrast = options.EnableHighContrast();
  view_properties.force_scale_factor = options.IsForceScaleFactor();
  view_properties.scale_factor = options.ScaleFactor();
  view_properties.enable_vsync = true;

  FlutterWindow window(view_properties, project);
  if (!window.OnCreate()) {
    return 1;
  }
  one.on_show = [&window](const std::string& token) { window.Activate(token); };
  one.on_open = [&window](const std::string& token,
                          const std::vector<std::string>& opened) {
    window.Activate(token);
    window.Open(opened);
  };
  // Дескриптор шины — каждый оборот заново: после перезапуска шины соединение новое
  window.Run([&one] { one.Pump(); }, [&one] { return one.Fd(); });
  // Сперва движок выключается сам (дожидаясь потока рисования), потом
  // процесс уходит, не разбирая ВМ Dart под фоновыми изолятами (Cloudless,
  // аудит А-411: SIGSEGV на выходе).
  const int code = window.ExitCode();
  window.OnDestroy();
  std::fflush(nullptr);
  _exit(code);
}
