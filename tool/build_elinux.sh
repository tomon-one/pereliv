#!/usr/bin/env bash
# Сборка «Перелива» под Linux БЕЗ GTK — запускатель app/elinux (встраиватель
# Sony, кадровые отметки Wayland), перенесён из Cloudless.
#   tool/build_elinux.sh            — собрать приложение и запускатель
#   tool/build_elinux.sh --no-app   — только запускатель, приложение уже собрано
#Зачем — app/elinux/main.cc. Снаружи нужны встраиватель Sony с правкой из tool/elinux (нет — скачается)
#и движок с открытым API (libflutter_engine.so) того же коммита Flutter, что ~/SDK/flutter: tool/flutter-engine/build.sh.
#Пути: ELINUX_EMBEDDER, ELINUX_ENGINE.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
app="$root/app"
export PATH="$HOME/SDK/flutter/bin:$PATH"
embedder="${ELINUX_EMBEDDER:-$HOME/SDK/elinux/flutter-embedded-linux}"
engine_root="$("$root/tool/flutter-engine/build.sh" --root)"
engine="${ELINUX_ENGINE:-$engine_root/flutter/engine/src/out/host_release_vsync/libflutter_engine.so}"

if [[ ! -d "$embedder" ]]; then
  echo '>>> Встраиватель...'
  git clone https://github.com/sony/flutter-embedded-linux.git "$embedder"
  git -C "$embedder" checkout -q "$(cat "$root/tool/elinux/embedder.commit")"
  git -C "$embedder" apply "$root/tool/elinux/embedder.patch"
fi
[[ -f "$engine" ]] || { echo "Движка нет: $engine — tool/flutter-engine/build.sh" >&2; exit 1; }

if [[ "${1:-}" != --no-app ]]; then
  "$root/tool/build_engine.sh" linux
  rm -rf "$app/build/flutter_assets"
  # Не из домашней папки: её путь иначе вшивается в libapp.so (R1)
  (cd "$app" && "$root/tool/neutral_path.sh" flutter build linux --release)
fi
gtk="$app/build/linux/x64/release/bundle"
[[ -f "$gtk/lib/libapp.so" && -f "$gtk/lib/libpereliv_engine.so" ]] || { echo "Сборки приложения нет: $gtk" >&2; exit 1; }

echo '>>> Запускатель...'
# CMake встраивателя ищет движок строго в своей папке build/
mkdir -p "$embedder/build"
cp "$engine" "$embedder/build/libflutter_engine.so"
runner="$app/build/elinux/runner"
mkdir -p "$runner"
# Частичная перерисовка выключена: у Cloudless с ней мигала своя полоса заголовка
cmake -S "$embedder" -B "$runner" \
  -DUSER_PROJECT_PATH="$app/elinux" \
  -DENABLE_VSYNC=ON \
  -DUSE_DIRTY_REGION_MANAGEMENT=${PERELIV_DIRTY:-OFF} \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_EXE_LINKER_FLAGS="-Wl,-rpath,\$ORIGIN/lib" \
  > "$runner.cmake.log" 2>&1 || { tail -20 "$runner.cmake.log"; exit 1; }
nice cmake --build "$runner" -j"$(nproc)" > "$runner.build.log" 2>&1 || { tail -30 "$runner.build.log"; exit 1; }

echo '>>> Bundle...'
out="$app/build/elinux/bundle"
rm -rf "$out"
mkdir -p "$out/lib"
cp -r "$gtk/data" "$out/data"
# Плагины GTK не везём: этот встраиватель их не грузит (выбор файлов — портал,
# ссылки — xdg-open, перетаскивание — в самом встраивателе); libdartjni — для Android
cp "$gtk/lib/libapp.so" "$gtk/lib/libpereliv_engine.so" "$out/lib/"
cp "$engine" "$out/lib/libflutter_engine.so"
cp "$runner/pereliv" "$out/pereliv"
echo "Собрано: $out ($(du -sm "$out" | cut -f1) МБ)"
