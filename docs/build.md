# Сборка из исходников

Приложение состоит из двух компонентов: Flutter-приложение и аудиодвижок
на Rust. Flutter-приложение использует предварительно собранный
аудиодвижок, поэтому он собирается первым.

## Что нужно

- **Flutter 3.50.0** — клон в `~/SDK/flutter`; проверено на ревизии
  `ab2912035e` (движок `bf601093ad`). Скрипты берут Flutter оттуда и собирают
  собственный движок того же коммита.
- **Rust 1.100** (rustup).
- Для Android: `cargo-ndk 4.1.2`, Android SDK с платформой 37, NDK
  `28.2.13676358`, JDK 17 и цель `aarch64-linux-android`.
- Для Linux: python3, pkg-config, заголовки ALSA (`libasound2-dev`
  или `alsa-lib-devel`), cmake, ninja, make, компилятор C++, rsync и bubblewrap
  (`bwrap`).
- Для сборки на GTK (X11): заголовки GTK 3 — `libgtk-3-dev` (Debian, Ubuntu)
  или `gtk3-devel` (Fedora). Без GTK они не нужны.
- Место: однократная сборка Flutter Engine занимает десятки гигабайт. Папка
  задаётся через `PERELIV_ENGINE_ROOT`, по умолчанию `~/.cache/pereliv-engine`;
  её можно сделать ссылкой на другой диск.
- Flutter Embedder (Sony `flutter-embedded-linux`) скачается сам в
  `~/SDK/elinux/flutter-embedded-linux`, если его нет; путь можно задать
  через `ELINUX_EMBEDDER`.

## Клонирование

```bash
git clone https://github.com/tomon-one/pereliv.git
cd pereliv
```

`flutter pub get` скрипты не вызывают: его делает `flutter build` сам.

## Аудиодвижок

```bash
tool/build_engine.sh          # Linux и Android
tool/build_engine.sh linux    # только Linux
tool/build_engine.sh android  # только Android, arm64
```

Скрипт собирает `engine/` в release и кладёт `libpereliv_engine.so` в каталог,
используемый Flutter-приложением: `app/linux/engine/` для Linux и
`app/android/app/src/main/jniLibs/arm64-v8a/` для Android. `--remap-path-prefix`
убирает путь домашней папки из сборочных путей, но полной гарантии нет:
после сборки стоит проверить `strings libpereliv_engine.so | grep /home/`.
Для Android NDK ищется в `ANDROID_NDK_HOME` или в последней версии
`~/Android/Sdk/ndk`.

## Flutter-приложение

### Linux без GTK (Wayland)

```bash
tool/flutter-engine/build.sh   # однократная сборка Flutter Engine
tool/install_linux.sh          # собрать и установить в ~/.local/opt/pereliv
```

`tool/flutter-engine/build.sh` собирает движок Flutter с правкой сигнала кадра:
окно рисуется в такт монитору и не рисуется, когда скрыто. Результат — в
`$PERELIV_ENGINE_ROOT`. Пересобирать нужно при смене коммита Flutter и при
изменении собственного патча.

`tool/build_elinux.sh` собирает запускатель: Flutter Embedder Sony,
собственный клиент и патч Flutter Embedder из `tool/elinux`. Установка
копирует сборку в `~/.local/opt/pereliv`.

### Linux на GTK (X11)

```bash
tool/install_linux.sh --gtk
```

Тот же канал окна, другая рамка. Без GTK на X11 окно не открывается.

### Android

```bash
cd app && ../tool/neutral_path.sh flutter build apk --release \
  --target-platform android-arm64 \
  --split-debug-info=build/debug-symbols
```

Собирается только arm64: движок собран под эту архитектуру, лишние ABI
исключены в `app/android/app/build.gradle.kts`. `neutral_path.sh` собирает
в `bwrap`, где репозиторий виден как `/tmp/pereliv`: иначе путь домашней папки
попадает в `libapp.so`.

APK выпуска подписывается ключом из `~/.config/pereliv-sign/apk.properties`
(поля `storeFile`, `storePassword`, `keyAlias`, `keyPassword`). Без файла
выпускная сборка завершается ошибкой «Нет ключа подписи»; отладочная
(`flutter build apk --debug`) собирается без ключа.

### AppImage

Пока не собирается: распространяемая Linux-сборка — архив
`pereliv-linux-x86_64.tar.gz`. Кнопка обновления в настройках уже рассчитана
на AppImage, поэтому к выпуску 1.0 его нужно собрать; до тех пор Linux-версия
обновляется вручную — распаковкой архива.

## Где лежат готовые файлы

| что | где |
|---|---|
| APK | `app/build/app/outputs/flutter-apk/app-release.apk` |
| Linux без GTK | `app/build/elinux/bundle/` (внутри — `pereliv`) |
| Linux на GTK | `app/build/linux/x64/release/bundle/` |
| установленная копия | `~/.local/opt/pereliv`, команда `~/.local/bin/pereliv` |

## Проверки

```bash
(cd app && flutter test)     # около 330 проверок окна
(cd engine && cargo test)    # 93 проверки движка, нужен ffmpeg с libopus и libvorbis
```

Часть проверок движка
(`app/test/engine_test.dart`) работает только с собранной
`libpereliv_engine.so` — без неё они пропускаются.

## Совместимость с дистрибутивами

Запуск и воспроизведение из выпускного архива проверены на Ubuntu 22.04.5
с glibc 2.35 и виртуальным Wayland. Запускатель и аудиодвижок требуют символы
GLIBC не выше 2.34, запускатель — GLIBCXX не выше 3.4.29. Собственный Flutter
Engine требует GLIBC 2.18. Совместимость с окружением зависит также от системных
библиотек и Wayland-композитора.

Dart-приложение и ресурсы берутся из обычной сборки для Wayland. В контейнере
Ubuntu 22.04 пересобираются звуковой движок и запускатель.

## Сборка выпускного комплекта в контейнере

Сначала соберите обычный комплект командой `tool/build_elinux.sh`, предварительно
собрав свой Flutter Engine. В `app/build/elinux/bundle/` должны быть запускатель,
`data/` и библиотеки. Нужен также уже подготовленный Sony Embedder, который
использовала эта сборка, и Wayland-протоколы с `staging/fractional-scale/fractional-scale-v1.xml`.

Создайте образ Ubuntu 22.04. Пример для ПК x86_64 с Podman

```bash
podman build -t pereliv-ubuntu2204 -f - <<'CONTAINERFILE'
FROM docker.io/library/ubuntu:22.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl build-essential clang cmake pkg-config \
    libasound2-dev libegl1-mesa-dev libgles2-mesa-dev libxkbcommon-dev \
    libwayland-dev wayland-protocols libsystemd-dev \
 && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain 1.100.0
ENV PATH="/root/.cargo/bin:${PATH}"
CONTAINERFILE
```

Команды ниже выполняются из корня репозитория в Bash. При использовании
отдельного хранилища Podman его глобальные аргументы указываются перед `run`.

```bash
set -euo pipefail
stage=$(mktemp -d)
protocols=${WAYLAND_PROTOCOLS_DIR:-/usr/share/wayland-protocols}
embedder=${ELINUX_EMBEDDER:-"$HOME/SDK/elinux/flutter-embedded-linux"}
test -f "$protocols/staging/fractional-scale/fractional-scale-v1.xml"
cp -a app/build/elinux/bundle "$stage/"
mkdir -p "$stage/embedder/build" "$stage/cargo"
rsync -a --exclude=.git --exclude=/build/ "$embedder/" "$stage/embedder/"
cp "$stage/bundle/lib/libflutter_engine.so" "$stage/embedder/build/"
CARGO_HOME="$stage/cargo" cargo fetch --locked --target x86_64-unknown-linux-gnu \
  --manifest-path engine/Cargo.toml

podman run -i --rm --network=none --security-opt label=disable \
  -v "$stage:/w" -v "$PWD/engine:/src/engine:ro" -v "$PWD/app/elinux:/src/elinux:ro" \
  -v "$protocols:/usr/share/wayland-protocols:ro" pereliv-ubuntu2204 bash -se <<'CONTAINER'
export CARGO_HOME=/w/cargo CARGO_TARGET_DIR=/w/target
export RUSTFLAGS="--remap-path-prefix=/root=~ --remap-path-prefix=/src=/tmp/pereliv"
export CFLAGS="-ffile-prefix-map=/src=/tmp/pereliv"
cargo build --locked --offline --release --lib --manifest-path /src/engine/Cargo.toml
cmake -S /w/embedder -B /w/runner -DUSER_PROJECT_PATH=/src/elinux \
  -DENABLE_VSYNC=ON -DUSE_DIRTY_REGION_MANAGEMENT=OFF -DCMAKE_BUILD_TYPE=Release \
  '-DCMAKE_EXE_LINKER_FLAGS=-Wl,-rpath,$ORIGIN/lib'
cmake --build /w/runner -j"$(nproc)"
install -m 755 /w/runner/pereliv /w/bundle/pereliv
install -m 755 /w/target/release/libpereliv_engine.so /w/bundle/lib/libpereliv_engine.so
CONTAINER

tar -czf pereliv-linux-x86_64.tar.gz -C "$stage" bundle
sha256sum pereliv-linux-x86_64.tar.gz
```

Перед выпуском проверьте `readelf --version-info` у запускателя и всех
библиотек в `bundle/lib/`. Запустите распакованный архив на целевой системе
и воспроизведите тестовый файл.

## Устранение неполадок

- **В APK нет значков и картинок.** Кэш сборки остался от другого пути:
  удалите `app/build/app` и `app/.dart_tool/flutter_build`, соберите заново.
  Признак — `Unable to load asset: assets/glyphs/play.svg` в логе телефона.
- **Gradle не видит `/tmp/pereliv`.** Демон, запущенный вручную, не знает
  про `bwrap`; `neutral_path.sh` поднимает одноразовый демон сам.
- **Окно не открывается на X11.** Нужна сборка с GTK (`--gtk`) и GTK 3.
- **Ошибка запуска приложения.** Запускайте из терминала: причина отказа
  движка печатается и попадает в журнал.
