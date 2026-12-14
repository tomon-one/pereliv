#!/usr/bin/env bash
# Свой движок Flutter для Перелива на Linux: тот же коммит, что ~/SDK/flutter, плюс
# сигнал кадра по частоте монитора (часть flutter/flutter#192342: fl_display_monitor, fl_engine).
set -euo pipefail
# Папка сборки: PERELIV_ENGINE_ROOT, иначе ~/.cache/pereliv-engine; десятки гигабайт — можно ссылкой на другой диск
ROOT="${PERELIV_ENGINE_ROOT:-$HOME/.cache/pereliv-engine}"
if [[ "${1:-}" == --root ]]; then
  echo "$ROOT"
  exit 0
fi
# uv из depot_tools старше системного: /etc/uv/uv.toml Fedora (system-certs) он не понимает и падает,
# а окружение (UV_NO_CONFIG) vpython вычищает. Сборке — пустая /etc/uv, система не меняется
if [[ -f /etc/uv/uv.toml && -z "${PERELIV_HIDE_UV:-}" ]]; then
  exec env PERELIV_HIDE_UV=1 bwrap --dev-bind / / --tmpfs /etc/uv -- "$0" "$@"
fi
mkdir -p "$ROOT"
COMMIT=$(git -C "$HOME/SDK/flutter" rev-parse HEAD)
PATCH="$(cd "$(dirname "$0")" && pwd)/vsync.patch"
HEAP="$(dirname "$PATCH")/heap.patch"
cd "$ROOT"
export PATH="$ROOT/depot_tools:$PATH"
export DEPOT_TOOLS_UPDATE=0

[[ -d depot_tools ]] || git clone --depth 1 https://chromium.googlesource.com/chromium/tools/depot_tools.git
# Без самообновления depot_tools не готовит себе python и ninja — сделать вручную
[[ -f depot_tools/python3_bin_reldir.txt ]] || depot_tools/ensure_bootstrap || true
if [[ ! -d flutter/.git ]]; then
  git clone "$HOME/SDK/flutter" flutter
  git -C flutter remote set-url origin https://github.com/flutter/flutter.git
fi
# Новый Flutter: коммита в копии ещё нет — взять из ~/SDK/flutter
git -C flutter cat-file -e "$COMMIT^{commit}" 2>/dev/null || git -C flutter fetch -q "$HOME/SDK/flutter" "$COMMIT"
# Правка vsync стоит поверх прежнего коммита: снять, на новом она встанет заново ниже
if [[ "$(git -C flutter rev-parse HEAD)" != "$COMMIT" ]]; then
  if git -C flutter apply --reverse --check "$HEAP" 2>/dev/null; then
    git -C flutter apply --reverse "$HEAP"
  fi
  git -C flutter checkout -q -- engine/src/flutter/shell/platform/linux
fi
git -C flutter checkout -q "$COMMIT"
cp flutter/engine/scripts/standard.gclient flutter/.gclient
(cd flutter && nice gclient sync -D --no-history)

cd flutter
if ! git diff --quiet -- engine/src/flutter/shell/platform/linux; then
  echo "правка уже стоит"
else
  git apply "$PATCH"
fi
# На x64 полупространство молодых объектов Dart по умолчанию до 16 МиБ.
# Для прокрутки библиотеки достаточно 8 МиБ. Общий размер кучи не ограничиваем.
if ! git apply --reverse --check "$HEAP" 2>/dev/null; then
  git apply "$HEAP"
fi
cd engine/src
nice ./flutter/tools/gn --runtime-mode release --no-goma --no-rbe --target-dir host_release_vsync
nice ninja -C out/host_release_vsync flutter/shell/platform/linux:flutter_linux_gtk flutter/shell/platform/embedder:flutter_engine
ls -la out/host_release_vsync/libflutter_linux_gtk.so out/host_release_vsync/libflutter_engine.so
echo ГОТОВО
