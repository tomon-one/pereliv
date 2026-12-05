// SPDX-FileCopyrightText: 2026 Tomon
// SPDX-License-Identifier: GPL-3.0-or-later

#include "one_only.h"

#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>

#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <ctime>
// fprintf, не std::cerr: <iostream> у GCC 13+ тянет
// GLIBCXX_3.4.32, и GTK-запускатель, собранный на новой системе, не прошёл
// бы планку AppImage (GCC 12)
#include <cstdio>

namespace pereliv {

namespace {

// Первому плееру на ответ — три секунды. Он повис — второй всё равно
// уходит: два плеера на одну папку хуже, чем ни одного.
constexpr uint64_t kAnswerWaitMicros = 3 * 1000 * 1000;

const sd_bus_vtable kVtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("Show", "s", "", OneOnly::ShowCalled,
                  SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Open", "sas", "", OneOnly::OpenCalled,
                  SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_VTABLE_END,
};

}  // namespace

OneOnly::~OneOnly() {
  if (lock_fd_ >= 0) close(lock_fd_);
  if (slot_) sd_bus_slot_unref(slot_);
  if (bus_) {
    // Имя отпускать не надо: с закрытием соединения оно уходит само.
    sd_bus_flush_close_unref(bus_);
  }
}

bool OneOnly::Claim(const std::vector<std::string>& paths) {
  int result = sd_bus_open_user(&bus_);
  if (result < 0) {
    std::fprintf(stderr, "Перелив: сессионной шины нет (%s), ограда от второго запуска — замком-файлом\n",
                 strerror(-result));
    bus_ = nullptr;
    return LockAlone();
  }

  result = sd_bus_add_object_vtable(bus_, &slot_, kRunnerPath,
                                    kRunnerInterface, kVtable, this);
  if (result < 0) {
    std::fprintf(stderr, "Перелив: объект на шине не завёлся (%s), ограда — замком-файлом\n", strerror(-result));
    return LockAlone();
  }

  result = sd_bus_request_name(bus_, kRunnerName, 0);
  if (result >= 0) {
    // Замок держит и плеер с шиной: второй, запущенный без шины, иначе его бы не увидел
    return LockAlone();
  }
  if (result != -EEXIST) {
    std::fprintf(stderr, "Перелив: имя на шине не взялось (%s), ограда от второго запуска — замком-файлом\n",
                 strerror(-result));
    return LockAlone();
  }

  TellRunningOne(paths);
  return false;
}

bool OneOnly::LockAlone() {
  const char* runtime = std::getenv("XDG_RUNTIME_DIR");
  const std::string dir = runtime && *runtime ? runtime : "/tmp";
  const std::string path = dir + "/pereliv-" + std::to_string(getuid()) + ".lock";
  lock_fd_ = open(path.c_str(), O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
  // Замка не завести — работать без ограды, как раньше: не запуститься было бы хуже
  if (lock_fd_ < 0) return true;
  if (flock(lock_fd_, LOCK_EX | LOCK_NB) == 0) return true;
  std::fprintf(stderr, "Перелив: плеер уже работает, а шины нет — передать ему просьбу нечем, второй не запускается\n");
  close(lock_fd_);
  lock_fd_ = -1;
  return false;
}

void OneOnly::TellRunningOne(const std::vector<std::string>& paths) {
  // Жетон от запустившего (панель задач, меню); из терминала его нет — пустая строка.
  const char* token = std::getenv("XDG_ACTIVATION_TOKEN");
  sd_bus_set_method_call_timeout(bus_, kAnswerWaitMicros);
  sd_bus_error error = SD_BUS_ERROR_NULL;
  sd_bus_message* reply = nullptr;
  int result = -1;
  if (!paths.empty()) {
    // Open — с файлами; старый плеер его не знает: тогда хотя бы Show
    sd_bus_message* call = nullptr;
    result = sd_bus_message_new_method_call(bus_, &call, kRunnerName,
                                            kRunnerPath, kRunnerInterface,
                                            "Open");
    if (result >= 0) result = sd_bus_message_append(call, "s", token ? token : "");
    if (result >= 0) result = sd_bus_message_open_container(call, 'a', "s");
    for (const auto& path : paths) {
      if (result >= 0) result = sd_bus_message_append(call, "s", path.c_str());
    }
    if (result >= 0) result = sd_bus_message_close_container(call);
    if (result >= 0) {
      result = sd_bus_call(bus_, call, kAnswerWaitMicros, &error, &reply);
    }
    sd_bus_message_unref(call);
    if (result >= 0) {
      sd_bus_message_unref(reply);
      return;
    }
    std::fprintf(stderr,
                 "Перелив: плеер уже работает, но файлы не принял (%s) — "
                 "просим хотя бы показать окно\n",
                 error.message ? error.message : strerror(-result));
    sd_bus_message_unref(reply);
    reply = nullptr;
    sd_bus_error_free(&error);
    error = SD_BUS_ERROR_NULL;
  }
  result = sd_bus_call_method(bus_, kRunnerName, kRunnerPath,
                              kRunnerInterface, "Show", &error, &reply, "s",
                              token ? token : "");
  if (result < 0) {
    std::fprintf(stderr,
                 "Перелив: плеер уже работает, но просьбу показать окно "
                 "не принял: %s\n",
                 error.message ? error.message : strerror(-result));
  }
  sd_bus_message_unref(reply);
  sd_bus_error_free(&error);
}

int OneOnly::Fd() const { return bus_ ? sd_bus_get_fd(bus_) : -1; }

void OneOnly::Pump() {
  if (!bus_) {
    if (lost_) Reconnect();
    return;
  }
  int result;
  while ((result = sd_bus_process(bus_, nullptr)) > 0) {
  }
  // Соединение порвано: мёртвый дескриптор в poll будил бы цикл окна без конца, а имени на шине не стало бы
  if (result < 0 && result != -EINTR) {
    std::fprintf(stderr, "Перелив: сессионная шина ушла (%s), подключение заново\n", strerror(-result));
    Drop();
    Reconnect();
  }
}

void OneOnly::Drop() {
  if (slot_) sd_bus_slot_unref(slot_);
  slot_ = nullptr;
  if (bus_) sd_bus_close_unref(bus_);
  bus_ = nullptr;
  lost_ = true;
}

void OneOnly::Reconnect() {
  timespec ts{};
  clock_gettime(CLOCK_MONOTONIC, &ts);
  const uint64_t now = static_cast<uint64_t>(ts.tv_sec) * 1000000 + ts.tv_nsec / 1000;
  // Шина ещё не поднялась — пробовать не чаще раза в 2 с, на очередном пробуждении окна
  if (now < retry_at_) return;
  retry_at_ = now + 2 * 1000 * 1000;
  if (sd_bus_open_user(&bus_) < 0) {
    bus_ = nullptr;
    return;
  }
  if (!Register()) {
    Drop();
    return;
  }
  const int result = sd_bus_request_name(bus_, kRunnerName, 0);
  if (result < 0) {
    // Имя занял другой плеер, пока шины не было: держать соединение без имени незачем
    std::fprintf(stderr, "Перелив: имя на шине после переподключения не взялось (%s)\n", strerror(-result));
  }
  lost_ = false;
}

bool OneOnly::Register() {
  return sd_bus_add_object_vtable(bus_, &slot_, kRunnerPath, kRunnerInterface, kVtable, this) >= 0;
}

int OneOnly::ShowCalled(sd_bus_message* m, void* userdata,
                        sd_bus_error* /*error*/) {
  auto self = static_cast<OneOnly*>(userdata);
  const char* token = nullptr;
  int result = sd_bus_message_read(m, "s", &token);
  if (result < 0) return result;
  self->on_show(token ? token : "");
  return sd_bus_reply_method_return(m, "");
}

namespace {

// Есть ли ещё на шине тот, кто прислал вызов. Не узнали — считать, что есть.
bool SenderAlive(sd_bus_message* m) {
  const char* sender = sd_bus_message_get_sender(m);
  if (!sender) return true;
  sd_bus_error error = SD_BUS_ERROR_NULL;
  sd_bus_message* reply = nullptr;
  int alive = 1;
  int result = sd_bus_call_method(sd_bus_message_get_bus(m), "org.freedesktop.DBus", "/org/freedesktop/DBus",
                                  "org.freedesktop.DBus", "NameHasOwner", &error, &reply, "s", sender);
  if (result >= 0) sd_bus_message_read(reply, "b", &alive);
  sd_bus_message_unref(reply);
  sd_bus_error_free(&error);
  return alive != 0;
}

}  // namespace

int OneOnly::OpenCalled(sd_bus_message* m, void* userdata,
                        sd_bus_error* /*error*/) {
  auto self = static_cast<OneOnly*>(userdata);
  const char* token = nullptr;
  int result = sd_bus_message_read(m, "s", &token);
  if (result < 0) return result;
  const std::string kept = token ? token : "";
  std::vector<std::string> paths;
  result = sd_bus_message_enter_container(m, 'a', "s");
  if (result < 0) return result;
  const char* path = nullptr;
  while ((result = sd_bus_message_read(m, "s", &path)) > 0) {
    paths.emplace_back(path);
  }
  if (result < 0) return result;
  result = sd_bus_message_exit_container(m);
  if (result < 0) return result;
  // Позвавший уже ушёл: этот плеер висел дольше его ожидания, человеку сказано
  // «файлы не принял». Очередь шины отдала вызов только сейчас — не играть сам
  // через минуты после того, как человек махнул рукой
  if (!SenderAlive(m)) return sd_bus_reply_method_return(m, "");
  self->on_open(kept, paths);
  return sd_bus_reply_method_return(m, "");
}

}  // namespace pereliv
