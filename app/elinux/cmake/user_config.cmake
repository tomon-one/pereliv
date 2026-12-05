# Запускатель «Перелива» без GTK (перенесён из Cloudless): встраиватель Sony (flutter-embedded-linux),
# бэкенд Wayland. См. elinux/README.md — зачем он и чем отличается от linux/.
cmake_minimum_required(VERSION 3.10)
set(BACKEND_TYPE WAYLAND)
set(USE_GLES3 OFF)
