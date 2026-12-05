#!/usr/bin/env bash
# Собирает движок звука и кладёт его туда, откуда его берёт сборка окна.
#   tool/build_engine.sh          — Linux и Android
#   tool/build_engine.sh linux    — только Linux
#   tool/build_engine.sh android  — только Android (arm64)
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
what="${1:-all}"
export PATH="$HOME/.cargo/bin:$PATH"
# Домашний путь сборщика (имя учётной записи) не попадает в двоичный файл
export RUSTFLAGS="${RUSTFLAGS:-} --remap-path-prefix=$HOME=~"
cd "$root/engine"
target="$(cargo metadata --format-version 1 --no-deps | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"

if [[ "$what" == all || "$what" == linux ]]; then
  cargo build --release
  install -D "$target/release/libpereliv_engine.so" \
    "$root/app/linux/engine/libpereliv_engine.so"
fi

if [[ "$what" == all || "$what" == android ]]; then
  : "${ANDROID_NDK_HOME:=$(find "$HOME/Android/Sdk/ndk" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -V | tail -1)}"
  [[ -n "$ANDROID_NDK_HOME" ]] || { echo "Нет Android NDK: ANDROID_NDK_HOME или ~/Android/Sdk/ndk/<версия>" >&2; exit 1; }
  export ANDROID_NDK_HOME
  # 26 — Android 8.0: с него есть AAudio, выход звука движка.
  cargo ndk -t arm64-v8a --platform 26 build --release
  install -D "$target/aarch64-linux-android/release/libpereliv_engine.so" \
    "$root/app/android/app/src/main/jniLibs/arm64-v8a/libpereliv_engine.so"
fi
