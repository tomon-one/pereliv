#!/usr/bin/env bash
# Окно и библиотека лежат рядом, без установки в систему.
set -euo pipefail
cd "$(dirname "$0")/.."
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/../.local/target/blik-linux}"
out="$CARGO_TARGET_DIR/release"
rust="${BLIK_RUST:-$out}"
if [[ -z ${BLIK_RUST:-} ]]; then
    features=()
    if [[ -n ${ZVELL_SOURCE_DIR:-} ]]; then features=(--features zvell); fi
    cargo build --lib --release --no-default-features --locked -j "${CARGO_BUILD_JOBS:-3}" "${features[@]}"
fi
if [[ -n ${QT_INCLUDE_DIR:-} ]]; then
    # Системный Qt собран с libstdc++. У встроенного в SDK libc++ другой формат QMap.
    qt=(-isystem "$QT_INCLUDE_DIR" -isystem "$QT_INCLUDE_DIR/QtCore" -isystem "$QT_INCLUDE_DIR/QtGui"
        -isystem "$QT_INCLUDE_DIR/QtWidgets" -isystem "$QT_INCLUDE_DIR/QtDBus" -isystem "$QT_INCLUDE_DIR/QtNetwork"
        -l:libQt6Widgets.so.6 -l:libQt6Gui.so.6 -l:libQt6DBus.so.6 -l:libQt6Network.so.6 -l:libQt6Core.so.6)
    if [[ ${CXX:-c++} == *clang* ]]; then qt+=(-stdlib=libstdc++); fi
else
    flags=$(pkg-config --cflags --libs Qt6Widgets Qt6DBus Qt6Network)
    read -ra qt <<< "$flags"
fi
exe="$out/pereliv-blik"
if [[ -n ${QT_LIB_DIR:-} ]]; then
    qt+=("-L$QT_LIB_DIR" "-Wl,-rpath-link,$QT_LIB_DIR" '-Wl,--disable-new-dtags,-rpath,$ORIGIN/../lib:/usr/lib64:/usr/lib/x86_64-linux-gnu:$ORIGIN/../fonts-fallback')
    # Qt из manylinux ищет свои зависимости по RUNPATH. Прямые зависимости
    # окна сохраняют приоритет системных шрифтов и запасной путь из AppImage.
    qt+=(-Wl,--push-state,--no-as-needed -l:libfontconfig.so.1 -l:libfreetype.so.6 -Wl,--pop-state)
    exe="$out/pereliv-blik-portable"
fi
"${CXX:-c++}" -fPIC -std=c++17 -Wall -Wextra -O2 -s "-ffile-prefix-map=${PWD%/*}=/src" linux/main.cpp "${qt[@]}" \
    -L"$rust" -lpereliv_session -Wl,-rpath,'$ORIGIN' -o "$exe"
