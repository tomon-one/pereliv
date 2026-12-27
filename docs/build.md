# Сборка из исходников

## «Блик» 0.2.1

Исходники обеих платформ находятся в `app/`. Для линковки общего движка
нужны Rust с Cargo и компилятор C. В CI используется Rust 1.101.0.

### Linux на Qt

Установите заголовки Qt 6 для Core, Widgets, DBus и Network, Clang с поддержкой C++17,
`pkg-config` и заголовки ALSA. Выполните из корня репозитория:

```bash
CXX=clang++ bash app/linux/build.sh
./.local/target/blik-linux/release/pereliv-blik
```

Для сборки под другую версию библиотек скрипт принимает `QT_INCLUDE_DIR`
и `QT_LIB_DIR`. Рецепт упаковки приведён в [разделе AppImage](#appimage).

### Встроенные форматы в текущих исходниках

Для движка после сборки 8 нужны также C++17, GNU Make, tar с xz и gzip,
sha256sum и стандартные утилиты сборки Linux. На Android используются компиляторы NDK.
Архивы исходников [FFmpeg 8.1.4](https://ffmpeg.org/releases/ffmpeg-8.1.4.tar.xz)
и [TagLib 2.3.2](https://taglib.org/releases/taglib-2.3.2.tar.gz) лежат в `engine/vendor/`.
Сборка проверяет SHA-256 и распаковывает их в каталог Cargo. Из FFmpeg используются
только демультиплексоры APE и ASF и декодеры APE и WMA. Сеть и внешние протоколы
отключены. Из TagLib собирается код записи APEv2 и ASF с необходимыми зависимостями.
Для работы плеера устанавливать FFmpeg и TagLib отдельно не требуется.

Декодер и код работы с тегами [WavPack 5.9.0](https://github.com/dbry/WavPack/releases/tag/5.9.0)
собираются в движке из `engine/vendor/wavpack` на Linux и Android. Системная
libwavpack не требуется. Взяты файлы из `wavpack-5.9.0.tar.xz` с SHA-256
`b5291bc4e6d69ebbd3da3800c5bf4a70f19bb92679b23e09b3b612c1e648d1ff`.
[Условия распространения](../engine/vendor/wavpack/licenses/WavPack-BSD.txt)
включаются в AppImage и APK.

Для проверки гибридного WavPack нужны CLI `wavpack` и два синтетических файла
по 88 200 стереокадров. Из корня репозитория в Bash можно выполнить

```bash
export PERELIV_WV_TEST="$(mktemp -d)"
for bits in 16 24; do
    base="$PERELIV_WV_TEST/ramp$bits"
    ffmpeg -v error -f lavfi -i anoisesrc=r=44100:d=2:seed=42 -ac 2 -c:a "pcm_s${bits}le" "$base.wav"
    wavpack -b3 -c "$base.wav" -o "$base.wv"
done
cargo test --manifest-path engine/Cargo.toml --locked --lib hybrid_wavpack -- --ignored
```

Тест сверяет исходные отсчёты с декодированием пары до и после записи тегов,
проверяет перемотку и неизменность файла коррекции.

### Сборка с ZVELL

Декодер ZVELL 0.1.0-beta.1 (ZVLG v6) входит в обычные сборки Linux и Android
из этих исходников. Используется [копия декодера](../engine/vendor/zvell/README.md)
с лицензией Apache License 2.0.

Для разработки декодера `ZVELL_SOURCE_DIR` принимает абсолютный путь к другому
подготовленному каталогу с `codec.c` и `zvell.h` с совместимым API, потоком ZVLG v6 и блоком 3968 кадров.

Подробнее о воспроизведении и тегах см. в [списке форматов](formats.md#поддерживаемые-аудиоформаты).

### Android на Kotlin

Сборка проверена с JDK 25, Gradle 9.9.4, Android SDK 37 и NDK
28.2.13676358. Также нужны cargo-ndk и FFmpeg с `anullsrc`, `gradients`,
FLAC и MJPEG.
Укажите путь к NDK в `ANDROID_NDK_HOME` и добавьте Rust-цель
`aarch64-linux-android`. Из корня репозитория:

```bash
(cd app && cargo ndk --platform 26 -t arm64-v8a \
  -o ../.local/build/blik/jniLibs build --release --lib --locked)
gradle -p app/android -Pabi=arm64-v8a -Pupgrade=true assembleRelease
```

`-Pupgrade=true` выбирает пакет `ru.pereliv.pereliv`, сборку 8 и ключ
из `~/.config/pereliv-sign/apk.properties`. Для установки рядом с основной
версией опустите этот флаг. Готовый APK находится в
`.local/build/blik/android/outputs/apk/release/blik-release.apk`.

Общая библиотека проверяется командой `cargo test --manifest-path app/Cargo.toml --no-default-features --lib --locked`.

## AppImage

Сборку 0.2.1 упаковывает `app/linux/appimage.sh`. В образ входят Qt 6.12.1
и библиотека плеера. Для Linux x86_64 нужна glibc 2.35 или новее.
В минимальной системе Debian или Ubuntu установите `libgl1`,
`libglib2.0-0`, `libgssapi-krb5-2` и `libasound2`. В новых выпусках
пакеты GLib и ALSA называются `libglib2.0-0t64` и `libasound2t64`.
Для Wayland нужны системные EGL и Wayland, для X11 — XCB, `libxkbcommon0` и
`libxkbcommon-x11-0`. Fontconfig и FreeType плеер берёт из системы,
а при их отсутствии использует копии из образа.

Для обычного запуска нужен работающий FUSE и `fusermount` или `fusermount3`.
Если FUSE недоступен, запустите образ с распаковкой во временную папку
командой `./Pereliv-0.2.1-x86_64.AppImage --appimage-extract-and-run`.
Подробнее о запуске и распаковке см. [документацию AppImage](https://docs.appimage.org/user-guide/run-appimages.html).

Нативные библиотеки и плагины Qt берутся из
[PySide6 Essentials 6.12.1](https://pypi.org/project/PySide6-Essentials/6.12.1/)
для `manylinux_2_34_x86_64`. Распакуйте `PySide6/Qt/lib/` и
`PySide6/Qt/plugins/` из wheel в отдельный каталог SDK и укажите его в
`BLIK_QT`. Интерпретатор Python и Python-модули в образ не входят.
SHA-256 проверенного wheel:
`a00502f8690532b30eb5a40fc2b9268cb43448c668030812f29b542c09f5cec2`.

Положите в каталог `BLIK_QT` файл `THIRD-PARTY.txt` с указанием источника
бинарников, текстами LGPL/GPL и уведомлениями из исходников
[Qt 6.12.1](https://download.qt.io/official_releases/qt/6.12/6.12.1/submodules/)
(qtbase, qtsvg, qtwayland, qtimageformats) и
[ICU 73.2](https://github.com/unicode-org/icu/tree/release-73-2).
Упаковщик объединяет этот файл с уведомлениями вспомогательных пакетов Debian 12
в `usr/share/licenses.txt` внутри образа.

Для упаковки нужна сборка [type2-runtime](https://github.com/AppImage/type2-runtime/tree/fedfad51acc2860b2916a1eef32ba4a500ff31ef)
с [проверкой записи](../app/linux/type2-write.patch). В чистой копии исходников
этой ревизии выполните команды ниже. Укажите в `PERELIV` абсолютный путь к плееру.
Скрипт проекта AppImage использует Docker и Alpine 3.21.

```bash
sdk=${BLIK_SDK:-"$PERELIV/.local/sdk/blik"}
git apply "$PERELIV/app/linux/type2-write.patch"
echo fedfad51-pereliv-write-check > src/runtime/version
ARCH=x86_64 bash scripts/docker/build-with-docker.sh
install -m 755 runtime-x86_64 "$sdk/runtime-pereliv"
sed -n '1,33p' src/runtime/runtime.c > "$sdk/runtime-pereliv.LICENSE"
```

Соберите Rust-библиотеку в окружении Ubuntu 22.04. Для сборки окна укажите
путь к совместимым заголовкам Qt в `QT_INCLUDE_DIR`, библиотеки Qt 6.12.1
в `QT_LIB_DIR` и каталог готовой Rust-библиотеки в `BLIK_RUST`. Затем
запустите `bash app/linux/build.sh` и `bash app/linux/appimage.sh` с тем же
`BLIK_RUST`. Упаковщик читает вспомогательные библиотеки Debian 12 и
инструменты из `BLIK_SDK`. Готовый образ находится в `.local/build/blik/`.

При нехватке места `--appimage-extract` сообщает об ошибке и возвращает
ненулевой код. Освободите место и повторите распаковку в пустую папку.
Запускайте `squashfs-root/AppRun` только после успешной распаковки.

[Инструкции по сборке «Искры» 0.1.1](https://github.com/tomon-one/pereliv/blob/pr-%D0%98%D1%81%D0%BA%D1%80%D0%B0.0.1.1/docs/build.md).
