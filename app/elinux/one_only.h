// SPDX-FileCopyrightText: 2026 Tomon
// SPDX-License-Identifier: GPL-3.0-or-later

// Плеер в системе один: второй запуск не заводит второго, а передаёт просьбу первому и уходит
// (два плеера на одну папку пишут в один журнал и настройки).
// Вместо мьютекса — имя ru.pereliv.Runner на сессионной шине D-Bus; второй запуск зовёт у первого Show (с файлами — Open: жетон и пути).
// Жетон xdg-activation нужен, иначе композитор Wayland вправе лишь пометить окно «просит внимания»;
// плеер сам зовёт Show по MPRIS Raise с пустым жетоном — окно просит его у композитора само.
// sd-bus — из libsystemd, она на любой Fedora, встраиватель Sony с ней собирается.
// Шину помпует цикл окна, Show идёт в его потоке: замки не нужны.

#ifndef PERELIV_ELINUX_ONE_ONLY_H_
#define PERELIV_ELINUX_ONE_ONLY_H_

#include <systemd/sd-bus.h>

#include <functional>
#include <string>
#include <vector>

// Заголовок целиком, а не `struct sd_bus_error;` наперёд: в systemd до 250
// (Ubuntu 22.04) это безымянная структура под typedef, и объявление
// наперёд с ней не сходится — запускатель для AppImage не собирался

namespace pereliv {

// Имя, объект и интерфейс на шине: меняются только вместе с Dart-стороной.
constexpr char kRunnerName[] = "ru.pereliv.Runner";
constexpr char kRunnerPath[] = "/ru/pereliv/Runner";
constexpr char kRunnerInterface[] = "ru.pereliv.Runner";

class OneOnly {
 public:
  OneOnly() = default;
  ~OneOnly();

  OneOnly(const OneOnly&) = delete;
  OneOnly& operator=(const OneOnly&) = delete;

  // Занимает имя на шине. Ложь — плеер уже работает, просьба ему передана, пора уходить.
  // Шины нет — правда: работаем без ограды. [paths] — файлы запуска, уходят первому плееру.
  bool Claim(const std::vector<std::string>& paths = {});

  void Pump();

  // Дескриптор шины для цикла окна; -1 — шины нет.
  int Fd() const;

  std::function<void(const std::string& token)> on_show;

  // Второй запуск принёс файлы (lib/opening.dart). Жетон может быть пустым.
  std::function<void(const std::string& token,
                     const std::vector<std::string>& paths)>
      on_open;

  static int ShowCalled(sd_bus_message* message, void* userdata,
                        sd_bus_error* error);
  static int OpenCalled(sd_bus_message* message, void* userdata,
                        sd_bus_error* error);

 private:
  void TellRunningOne(const std::vector<std::string>& paths);

  // Шина ушла (перезапуск сессионной шины): соединение закрыть, имя и объект завести заново.
  void Drop();
  void Reconnect();
  bool Register();

  bool lost_ = false;
  uint64_t retry_at_ = 0;

  sd_bus* bus_ = nullptr;
  // Шины нет — замок-файл вместо имени: второй полный плеер на той же памяти хуже, чем отказ.
  int lock_fd_ = -1;
  bool LockAlone();
  sd_bus_slot* slot_ = nullptr;
};

}  // namespace pereliv

#endif  // PERELIV_ELINUX_ONE_ONLY_H_
