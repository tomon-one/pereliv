// Copyright 2021 Sony Corporation. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef FLUTTER_WINDOW_
#define FLUTTER_WINDOW_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <functional>
#include <memory>
#include <string>
#include <vector>

class FlutterWindow {
 public:
  explicit FlutterWindow(
      const flutter::FlutterViewController::ViewProperties view_properties,
      const flutter::DartProject project);
  ~FlutterWindow() = default;

  // Prevent copying.
  FlutterWindow(FlutterWindow const&) = delete;
  FlutterWindow& operator=(FlutterWindow const&) = delete;

  bool OnCreate();
  void OnDestroy();
  // Cloudless: |between| зовётся на каждом обороте цикла (тут помпуется шина D-Bus), |between_fd| — её дескриптор (-1 — нечего ждать).
  void Run(const std::function<void()>& between = {},
           const std::function<int()>& between_fd = {});

  void Activate(const std::string& token);

  void Open(const std::vector<std::string>& paths);

  int ExitCode();

 private:
  // Канал pereliv/window — как у GTK-запускателя (lib/window.dart).
  void ListenToCaption();

  void TellMaximized();
  bool maximized_ = false;

  flutter::FlutterViewController::ViewProperties view_properties_;
  flutter::DartProject project_;
  std::unique_ptr<flutter::FlutterViewController> flutter_view_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      caption_channel_;
};

#endif  // FLUTTER_WINDOW_
