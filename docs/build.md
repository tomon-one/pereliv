# Сборка из исходников

## «Блик» 0.2.0

Исходники обеих платформ находятся в `app/`. Для линковки общего движка
нужны Rust с Cargo и компилятор C.

### Linux на Qt

Установите заголовки Qt 6 для Core, Widgets, DBus и Network, компилятор C++17,
`pkg-config` и заголовки ALSA. Выполните из корня репозитория:

```bash
bash app/linux/build.sh
./.local/target/blik-linux/release/pereliv-blik
```

Для сборки под другую версию библиотек скрипт принимает `QT_INCLUDE_DIR`
и `QT_LIB_DIR`. Рецепт упаковки приведён в [разделе AppImage](#appimage).

### Android на Kotlin

Сборка проверена с JDK 25, Gradle 9.9.4, Android SDK 36 и NDK
28.2.13676358. Также нужны cargo-ndk и FFmpeg с `anullsrc`, `gradients`,
FLAC и MJPEG.
Укажите путь к NDK в `ANDROID_NDK_HOME` и добавьте Rust-цель
`aarch64-linux-android`. Из корня репозитория:

```bash
(cd app && cargo ndk --platform 26 -t arm64-v8a \
  -o ../.local/build/blik/jniLibs build --release --lib --locked)
gradle -p app/android -Pabi=arm64-v8a -Pupgrade=true assembleRelease
```

`-Pupgrade=true` выбирает пакет `ru.pereliv.pereliv`, сборку 6 и ключ
из `~/.config/pereliv-sign/apk.properties`. Для установки рядом с основной
версией опустите этот флаг. Готовый APK находится в
`.local/build/blik/android/outputs/apk/release/blik-release.apk`.

Общая библиотека проверяется командой `cargo test --manifest-path app/Cargo.toml --no-default-features --lib --locked`.

## AppImage

Сборку 0.2.0 упаковывает `app/linux/appimage.sh`. В образ входят Qt
и библиотека плеера. Готовый образ требует glibc 2.35 или новее. Для запуска на минимальной системе
с Wayland проверьте наличие `libOpenGL.so.0` и `libgssapi_krb5.so.2`
(`libopengl0` и `libgssapi-krb5-2` в Debian и Ubuntu). Для X11 нужны
системные `libxkbcommon` и `libxkbcommon-x11`.

Для обычного запуска нужен работающий FUSE и `fusermount` или `fusermount3`.
Если FUSE недоступен, запустите образ с распаковкой во временную папку
командой `./Pereliv-0.2.0-x86_64.AppImage --appimage-extract-and-run`.
Подробнее о запуске и распаковке см. [документацию AppImage](https://docs.appimage.org/user-guide/run-appimages.html).

AppImage использует динамические библиотеки Qt 6.4.2 из Debian 12. Уведомления
об их лицензиях входят в `usr/share/licenses.txt` внутри образа. Исходные
пакеты Debian включают патчи и сценарии сборки. [Qt Base 6.4.2+dfsg-10](https://packages.debian.org/source/bookworm/qt6-base),
[Qt SVG 6.4.2-2](https://packages.debian.org/source/bookworm/qt6-svg),
[Qt Wayland 6.4.2-1](https://packages.debian.org/source/bookworm/qt6-wayland),
[Qt Image Formats 6.4.2-1](https://packages.debian.org/source/bookworm/qt6-imageformats).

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

Соберите плеер с заголовками и библиотеками Qt из Debian 12. Укажите их в
`QT_INCLUDE_DIR` и `QT_LIB_DIR` для `app/linux/build.sh`, затем запустите
`bash app/linux/appimage.sh`. Упаковщик читает библиотеки и инструменты
из `BLIK_SDK`, выходной файл находится в `.local/build/blik/`.

При нехватке места `--appimage-extract` сообщает об ошибке и возвращает
ненулевой код. Освободите место и повторите распаковку в пустую папку.
Запускайте `squashfs-root/AppRun` только после успешной распаковки.

[Инструкции по сборке «Искры» 0.1.1](https://github.com/tomon-one/pereliv/blob/pr-%D0%98%D1%81%D0%BA%D1%80%D0%B0.0.1.1/docs/build.md).
