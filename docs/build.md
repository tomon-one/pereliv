# Сборка из исходников

## Текущие исходники

В «Луче» 0.3.0 приложения для Linux и Android используют общую библиотеку
из `app/` и звуковой движок из `engine/`. Для сборки нужны Rust с Cargo,
компиляторы C и C++17, GNU Make, tar с xz и gzip, sha256sum и стандартные
утилиты Linux. В CI используется Rust 1.101.0.

### Linux на Qt

Установите Clang, `pkg-config`, заголовки ALSA и Qt 6 (Core, Gui, Widgets,
DBus, Network). Для запуска с системной Qt выполните из корня репозитория

```bash
CXX=clang++ bash app/linux/build.sh
"${CARGO_TARGET_DIR:-.local/target/blik-linux}/release/pereliv-blik"
```

Для сборки под другую версию библиотек скрипт принимает `QT_INCLUDE_DIR`
и `QT_LIB_DIR`. Рецепт упаковки приведён в [разделе AppImage](#appimage).

### Встроенные декодеры и редакторы тегов

Сборка проверяет SHA-256 архивов [FFmpeg 8.1.4](https://ffmpeg.org/releases/ffmpeg-8.1.4.tar.xz)
и [TagLib 2.3.2](https://taglib.org/releases/taglib-2.3.2.tar.gz) в `engine/vendor/`.
Из FFmpeg используются демультиплексоры APE и ASF и декодеры APE и WMA.
Сеть и внешние протоколы отключены. TagLib записывает теги APEv2 и ASF.

[WavPack 5.9.0](https://github.com/dbry/WavPack/releases/tag/5.9.0) собирается из
`engine/vendor/wavpack`. SHA-256 архива `wavpack-5.9.0.tar.xz` —
`b5291bc4e6d69ebbd3da3800c5bf4a70f19bb92679b23e09b3b612c1e648d1ff`.
[Лицензия](../engine/vendor/wavpack/licenses/WavPack-BSD.txt) входит в AppImage и APK.
Устанавливать эти библиотеки на устройство отдельно не нужно.

#### Проверка гибридного WavPack

Установите консольные утилиты `ffmpeg` и `wavpack`. В Bash из корня репозитория
создайте две тестовые записи и запустите проверку.

```bash
export PERELIV_WV_TEST="$(mktemp -d)"
for bits in 16 24; do
    base="$PERELIV_WV_TEST/ramp$bits"
    ffmpeg -v error -f lavfi -i anoisesrc=r=44100:d=2:seed=42 -ac 2 -c:a "pcm_s${bits}le" "$base.wav"
    wavpack -b3 -c "$base.wav" -o "$base.wv"
done
cargo test --manifest-path engine/Cargo.toml --locked --lib hybrid_wavpack -- --ignored
```

Тест сравнивает звук из пары `.wv` и `.wvc` с исходным WAV до и после записи
тегов. Он также проверяет перемотку и неизменность файла коррекции.

### Сборка с ZVELL

[Декодер ZVELL 0.1.0-beta.1](../engine/vendor/zvell/README.md) под лицензией
Apache License 2.0 входит в сборки Linux и Android.

Чтобы проверить другую версию декодера, укажите в `ZVELL_SOURCE_DIR`
абсолютный путь к каталогу с `codec.c` и `zvell.h`. Нужны совместимый API,
формат ZVLG v6 и блок из 3968 кадров. [Поддерживаемые форматы](formats.md#поддерживаемые-аудиоформаты).

### Android на Kotlin

Сборка проверена с JDK 25, Gradle 9.9.4, Android SDK 37 и NDK 28.2.13676358.
Установите `cargo-ndk`. Для создания демонстрационных треков Gradle вызывает
системный `ffmpeg` с фильтрами `anullsrc`, `gradients` и кодировщиками FLAC и MJPEG.

Укажите в `ANDROID_HOME` путь к SDK, а в `ANDROID_NDK_HOME` — к NDK.
Для тестовой версии под Android 8.0 и новее (arm64) выполните из корня репозитория

```bash
rustup target add aarch64-linux-android
(cd app && cargo ndk --platform 26 -t arm64-v8a \
  -o ../.local/build/blik/jniLibs build --release --no-default-features --lib --locked)
gradle -p app/android -Pabi=arm64-v8a assembleRelease
```

Готовый APK находится в `.local/build/blik/android/outputs/apk/release/blik-release.apk`.
По умолчанию Gradle подписывает тестовый пакет `ru.pereliv.blik` отладочным ключом.
Его можно установить рядом с основной версией.

Для основной версии добавьте к команде Gradle `-Pupgrade=true`. Этот флаг выбирает
пакет `ru.pereliv.pereliv`, версию `pr-Луч.0.3.0` и номер сборки 9. Параметры подписи
Gradle читает из `~/.config/pereliv-sign/apk.properties`. Для обновления установленного
приложения нужен тот же ключ подписи.

### Тесты Rust

Выполните из корня репозитория. Для тестов с перекодированием нужна утилита
`ffmpeg`. [Версия для CI](../.github/workflows/ci.yml) поддерживает запись FLAC в CAF.

```bash
cargo test --manifest-path engine/Cargo.toml --locked --lib --bin pereliv-probe
cargo test --manifest-path app/Cargo.toml --no-default-features --locked --lib
```

## AppImage

### Запуск

Для `Pereliv-0.3.0-x86_64.AppImage` нужна glibc 2.35 или новее. Qt 6.12.1 уже входит в образ.
В минимальной системе Debian или Ubuntu установите `libgl1`, `libegl1`,
`libglib2.0-0`, `libgssapi-krb5-2`, `libbrotli1`, `libzstd1` и `libasound2`. В новых выпусках
пакеты GLib и ALSA называются `libglib2.0-0t64` и `libasound2t64`.
Для Wayland нужны системные EGL и Wayland, для X11 — XCB, `libxkbcommon0` и
`libxkbcommon-x11-0`. Fontconfig и FreeType плеер берёт из системы,
а при их отсутствии использует копии из образа.

Для обычного запуска нужен работающий FUSE и `fusermount` или `fusermount3`.
Если FUSE недоступен, запустите образ с распаковкой во временную папку
командой `./Pereliv-0.3.0-x86_64.AppImage --appimage-extract-and-run`.
Подробнее о запуске и распаковке см. [документацию AppImage](https://docs.appimage.org/user-guide/run-appimages.html).

### Подготовка SDK для упаковки

В Bash задайте абсолютные пути к исходникам плеера и двум каталогам SDK.
Из корня репозитория можно использовать значения по умолчанию.

```bash
export PERELIV="$PWD"
export BLIK_SDK="$PERELIV/.local/sdk/blik"
export BLIK_QT="$BLIK_SDK/qt-6.12.1"
mkdir -p "$BLIK_QT"
```

За основу возьмите библиотеки и плагины Qt из
[PySide6 Essentials 6.12.1](https://pypi.org/project/PySide6-Essentials/6.12.1/)
для `manylinux_2_34_x86_64`. Распакуйте `PySide6/Qt/lib/` и
`PySide6/Qt/plugins/` из wheel так, чтобы получились `$BLIK_QT/lib`
и `$BLIK_QT/plugins`. Python в образ не входит.
SHA-256 проверенного архива —
`a00502f8690532b30eb5a40fc2b9268cb43448c668030812f29b542c09f5cec2`.

Положите в каталог `BLIK_QT` файл `THIRD-PARTY.txt` с указанием источника
библиотек, текстами LGPL/GPL и уведомлениями из исходников
[Qt 6.12.1](https://download.qt.io/official_releases/qt/6.12/6.12.1/submodules/)
(qtbase, qtsvg, qtwayland, qtimageformats) и
[ICU 73.2](https://github.com/unicode-org/icu/tree/release-73-2).
Упаковщик объединяет этот файл с уведомлениями вспомогательных пакетов Debian
в `usr/share/licenses.txt` внутри образа.

Распакуйте пакеты Debian для amd64 в `BLIK_SDK` с сохранением путей и файлов
`usr/share/doc/*/copyright`. Упаковщику нужны `squashfs-tools`, `libfontconfig1`,
`libxcb-cursor0`, `libxcb-image0`, `libxcb-render-util0`, `libxcb-icccm4`,
`libxcb-util1`, `libxcb-keysyms1`, `libxcb-xkb1`, `libxcb-shape0` и `libxcb-render0`.

Упаковщик сверяет SHA-256 четырёх библиотек. Возьмите `libdbus-1-3` 1.14.10-1~deb12u2,
`libpng16-16` 1.6.39-2+deb12u6, `libbz2-1.0` 1.0.8-5+b1 из Debian 12, `libfreetype6`
2.13.3+dfsg-1+deb13u2 из Debian 13.
Проверяйте пакеты по подписанным индексам Debian. При обновлении версий
сверьте хеши и требования к glibc.
Резервная копия FreeType использует системную библиотеку Brotli.

### Исправления ICU и Qt

Замените `$BLIK_QT/lib/libicuuc.so.73`. Из каталога исходников
[ICU4C 73.2](https://github.com/unicode-org/icu/releases/tag/release-73-2)
примените [исправление ICU-23572](https://github.com/unicode-org/icu/commit/589ae9b8ee24409c0658d46c892830c5c2c89c52)
к общему модулю. Сохраните сведения об изменении в `THIRD-PARTY.txt`.
В окружении Ubuntu 22.04 из каталога `icu/` выполните

```bash
git apply -p2 --include='source/common/*' /path/to/ICU-23572.patch
mkdir -p build/lib
cd build
../source/configure --disable-static --disable-tests --disable-samples --disable-extras --disable-icuio --with-data-packaging=library
make -C stubdata
make -C common 'RPATHLDFLAGS=$(LD_RPATH)'
strip --strip-unneeded lib/libicuuc.so.73.2
install -m 755 lib/libicuuc.so.73.2 "$BLIK_QT/lib/libicuuc.so.73"
```

Замените QtGui и QtNetwork в том же каталоге. Упаковщик отклоняет исходные
библиотеки из wheel. Для сборки возьмите `qtbase-everywhere-src-6.12.1.tar.xz`
с SHA-256 `cd837bb9fd631e20439a04eaa0c2f252f19ad92fdf5adf10229d0fbc2fab2d53`.
Скачайте [исправления Qt 6.12](https://download.qt.io/official_releases/qt/6.12/)
для CVE-2026-124650, CVE-2026-124632 и CVE-2026-134946. Распакуйте zip для
124632. Укажите в `patches` абсолютный путь к каталогу с файлами diff.
Изменения для 134929 и 134930 уже есть в этом исходном коде.

Проверено в Ubuntu 22.04 с GCC 11, CMake 3.31.10, Ninja, Python 3 и pkg-config.
Нужны заголовки OpenGL и EGL, Vulkan, X11, XCB (включая cursor), xkbcommon
и xkbcommon-x11, GLib, D-Bus, FreeType, Fontconfig, zlib, OpenSSL и Kerberos.
Для моста доступности нужны `libatspi2.0-dev`, `libxtst-dev`, `libxi-dev` и
`libxfixes-dev`. Проверьте их командой `pkg-config --cflags --libs atspi-2`.
Из корня распакованного qtbase примените патчи к исходникам библиотек.
Первый патч 134946 содержит только тесты.

```bash
set -eu
for patch in "$patches/CVE-2026-124650-qtbase-6.12.diff" \
             "$patches"/CVE-2026-124632-qtbase-6.12-000{1,2}.diff \
             "$patches/CVE-2026-134946-qtbase-6.12-0002.diff"; do
    git apply --include='src/*' "$patch"
done
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/opt/qt \
    -DCMAKE_CXX_FLAGS_RELEASE="-O2 -DNDEBUG" -DCMAKE_C_FLAGS_RELEASE="-O2 -DNDEBUG" \
    -DOpenGL_GL_PREFERENCE=LEGACY -DFEATURE_accessibility_atspi_bridge=ON \
    -DQT_BUILD_TESTS=OFF -DQT_BUILD_EXAMPLES=OFF \
    -DFEATURE_{vulkan,gssapi,xcb,freetype,system_freetype,fontconfig,opengl_desktop,glib,dbus,openssl}=ON \
    -DFEATURE_{system_harfbuzz,system_png,system_jpeg,icu,printsupport,sql,testlib}=OFF
cmake --build build --target Gui Network --parallel 1
for module in Gui Network; do
    strip --strip-unneeded -o "$BLIK_QT/lib/libQt6$module.so.6" "build/lib/libQt6$module.so.6.12.1"
done
cat > build/rpath.cmake <<'CMAKE'
foreach(module Gui Network)
    file(RPATH_CHANGE FILE "$ENV{BLIK_QT}/lib/libQt6${module}.so.6"
         OLD_RPATH "${CMAKE_CURRENT_LIST_DIR}/lib:" NEW_RPATH "$ORIGIN")
endforeach()
CMAKE
BLIK_QT="$BLIK_QT" cmake -P build/rpath.cmake
```

Оставьте QtCore и плагины из wheel. Укажите источник QtGui, QtNetwork и
перечень патчей в `THIRD-PARTY.txt`.

### Сборка type2-runtime

Для упаковки нужна сборка [type2-runtime](https://github.com/AppImage/type2-runtime/tree/fedfad51acc2860b2916a1eef32ba4a500ff31ef)
с [проверкой записи](../app/linux/type2-write.patch). В чистой копии исходников
этой ревизии выполните команды ниже.
Скрипт проекта AppImage использует Docker и Alpine 3.21.

```bash
git apply "$PERELIV/app/linux/type2-write.patch"
echo fedfad51-pereliv-write-check > src/runtime/version
ARCH=x86_64 bash scripts/docker/build-with-docker.sh
install -m 755 runtime-x86_64 "$BLIK_SDK/runtime-pereliv"
sed -n '1,33p' src/runtime/runtime.c > "$BLIK_SDK/runtime-pereliv.LICENSE"
```

### Упаковка и проверка

Соберите библиотеку Rust и окно Qt в Ubuntu 22.04. Установите пакеты
разработки Fontconfig и FreeType. Экспортируйте `QT_INCLUDE_DIR` с абсолютным
путём к заголовкам Qt 6. Скрипт окна сам соберёт Rust-библиотеку, если
в `BLIK_RUST` не указан каталог с готовой `libpereliv_session.so`.

```bash
cd "$PERELIV"
export QT_LIB_DIR="$BLIK_QT/lib"
bash app/linux/build.sh
bash app/linux/appimage.sh
cd "${BLIK_OUT:-$PERELIV/.local/build/blik}"
sha256sum -c Pereliv-0.3.0-x86_64.AppImage.sha256
./Pereliv-0.3.0-x86_64.AppImage --appimage-extract
```

При нехватке места `--appimage-extract` сообщает об ошибке и возвращает
ненулевой код. Освободите место и повторите распаковку в пустую папку.
Запускайте `squashfs-root/AppRun` только после успешной распаковки.

Проверьте библиотеки и плагины в минимальной системе. В выводе не должно
быть `not found` или `undefined symbol`.

```bash
cd squashfs-root/usr
ldd -r bin/pereliv-blik
for module in lib/libQt6*.so.6 plugins/*/*.so; do
    LD_LIBRARY_PATH="$PWD/lib:$PWD/fonts-fallback" ldd -r "$module"
done
```

[Инструкции по сборке «Искры» 0.1.1](https://github.com/tomon-one/pereliv/blob/pr-%D0%98%D1%81%D0%BA%D1%80%D0%B0.0.1.1/docs/build.md).
