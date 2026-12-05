// Copyright 2021 Sony Corporation. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
// «Перелив»: перенесено из Cloudless (elinux/), канал окна — свой.

#include "flutter_window.h"

#include <chrono>

#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"

namespace {

// Край окна по GdkWindowEdge (так зовёт lib/window.dart) → маска xdg_toplevel: верх 1, низ 2, лево 4, право 8;
// 0 — левый верхний угол … 7 — правый нижний.
uint32_t EdgeMask(int32_t gdk_edge) {
  constexpr uint32_t kTop = 1, kBottom = 2, kLeft = 4, kRight = 8;
  switch (gdk_edge) {
    case 0: return kTop | kLeft;
    case 1: return kTop;
    case 2: return kTop | kRight;
    case 3: return kLeft;
    case 4: return kRight;
    case 5: return kBottom | kLeft;
    case 6: return kBottom;
    case 7: return kBottom | kRight;
    default: return 0;
  }
}

}  // namespace

FlutterWindow::FlutterWindow(
    const flutter::FlutterViewController::ViewProperties view_properties,
    const flutter::DartProject project)
    : view_properties_(view_properties), project_(project) {}

bool FlutterWindow::OnCreate() {
  flutter_view_controller_ = std::make_unique<flutter::FlutterViewController>(
      view_properties_, project_);

  // Ensure that basic setup of the controller was successful.
  if (!flutter_view_controller_->engine() ||
      !flutter_view_controller_->view()) {
    return false;
  }

  // Register Flutter plugins.
  RegisterPlugins(flutter_view_controller_->engine());
  ListenToCaption();

  return true;
}

// Канал и методы — те же, что у GTK-запускателя (linux/runner) и lib/window.dart.
void FlutterWindow::ListenToCaption() {
  caption_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_view_controller_->engine()->messenger(), "pereliv/window",
          &flutter::StandardMethodCodec::GetInstance());
  caption_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        auto* view = flutter_view_controller_->view();
        const std::string& name = call.method_name();
        if (name == "start") {
          // [ширина, высота, развернуть]: размер уже взят из look.json (main.cc), здесь — только развёрнутость
          const auto* args =
              std::get_if<flutter::EncodableList>(call.arguments());
          if (args && args->size() == 3) {
            const auto* max = std::get_if<bool>(&(*args)[2]);
            if (max && *max != view->IsMaximized()) view->SetMaximized(*max);
          }
          result->Success(
              flutter::EncodableValue(!view_properties_.use_window_decoration));
        } else if (name == "geometry") {
          // Размер обычного окна Dart берёт сам (0 — «не знаю»)
          result->Success(flutter::EncodableValue(flutter::EncodableList{
              flutter::EncodableValue(0), flutter::EncodableValue(0),
              flutter::EncodableValue(view->IsMaximized() ? 1 : 0)}));
        } else if (name == "move") {
          view->StartMove();
          result->Success();
        } else if (name == "resize") {
          const auto* edge = std::get_if<int32_t>(call.arguments());
          const uint32_t mask = edge ? EdgeMask(*edge) : 0;
          if (mask != 0) view->StartResize(mask);
          result->Success();
        } else if (name == "maximize") {
          view->SetMaximized(!view->IsMaximized());
          result->Success();
        } else if (name == "minimize") {
          view->Minimize();
          result->Success();
        } else if (name == "activationToken") {
          // Жетон для окна другой программы («Показать в папке»): иначе GNOME открывает её позади плеера (D33V-3)
          std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>> reply(std::move(result));
          view->RequestActivationToken(
              [reply](const std::string& token) { reply->Success(flutter::EncodableValue(token)); });
        } else {
          result->NotImplemented();
        }
      });
}

void FlutterWindow::OnDestroy() { flutter_view_controller_ = nullptr; }

void FlutterWindow::Activate(const std::string& token) {
  if (flutter_view_controller_ && flutter_view_controller_->view()) {
    flutter_view_controller_->view()->Activate(token);
  }
}

void FlutterWindow::Open(const std::vector<std::string>& paths) {
  if (!caption_channel_ || paths.empty()) return;
  flutter::EncodableList list;
  for (const auto& path : paths) list.emplace_back(path);
  caption_channel_->InvokeMethod(
      "open", std::make_unique<flutter::EncodableValue>(std::move(list)));
}

int FlutterWindow::ExitCode() {
  if (flutter_view_controller_ && flutter_view_controller_->view()) {
    return flutter_view_controller_->view()->GetExitCode();
  }
  return 0;
}

// Развёрнутость сменилась — сказать Dart: у встраивателя нет такого события, а цикл просыпается на configure.
void FlutterWindow::TellMaximized() {
  const bool now = flutter_view_controller_->view()->IsMaximized();
  if (now == maximized_) return;
  maximized_ = now;
  caption_channel_->InvokeMethod(
      "maximized", std::make_unique<flutter::EncodableValue>(now));
}

void FlutterWindow::Run(const std::function<void()>& between,
                        const std::function<int()>& between_fd) {
  // Цикл по событиям, а не по часам: у Sony он просыпался каждый кадр (200 раз в секунду, и у скрытого окна),
  // а нажатие ждало следующего оборота. Здесь poll на трёх дескрипторах (Wayland, eventfd задач движка, D-Bus) до ближайшего срока.
  // Пробуждение сбрасывается ДО разбора очереди: иначе задача, положенная между разбором и сбросом, ждала бы чужого события.
  auto* engine = flutter_view_controller_->engine();
  auto* view = flutter_view_controller_->view();
  maximized_ = view->IsMaximized();
  int fds[] = {engine->WakeFd(), -1};
  while (true) {
    if (between) between();
    fds[1] = between_fd ? between_fd() : -1;
    engine->ClearWake();
    // Nanoseconds until the next scheduled engine task, or max if none.
    const auto until = engine->ProcessMessages();
    const int64_t timeout =
        until == std::chrono::nanoseconds::max()
            ? -1
            : std::max<int64_t>(0, until.count());
    if (!view->WaitAndDispatch(timeout, fds, 2)) {
      break;
    }
    TellMaximized();
  }
}
