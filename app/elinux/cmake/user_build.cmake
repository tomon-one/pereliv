cmake_minimum_required(VERSION 3.10)
set(TARGET pereliv)
set(USER_APP_SRCS
  ${USER_PROJECT_PATH}/flutter/generated_plugin_registrant.cc
  ${USER_PROJECT_PATH}/flutter_window.cc
  ${USER_PROJECT_PATH}/main.cc
  ${USER_PROJECT_PATH}/one_only.cc
)
# Имя на шине D-Bus (плеер в системе один) — через sd-bus из libsystemd.
find_package(PkgConfig REQUIRED)
pkg_check_modules(PERELIV_SYSTEMD REQUIRED libsystemd)
set(USER_APP_INCLUDE_DIRS
  src/client_wrapper/include
  src/flutter/shell/platform/common/client_wrapper
  src/flutter/shell/platform/common/client_wrapper/include
  src/flutter/shell/platform/common/client_wrapper/include/flutter
  src/flutter/shell/platform/common/public
  src/flutter/shell/platform/linux_embedded/public
  ${USER_PROJECT_PATH}
  ${PERELIV_SYSTEMD_INCLUDE_DIRS}
)
set(USER_APP_LIBRARIES ${PERELIV_SYSTEMD_LIBRARIES})
