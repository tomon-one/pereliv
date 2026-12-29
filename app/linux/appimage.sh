#!/usr/bin/env bash
# Qt 6.12.1 с исправлениями, вспомогательные библиотеки Debian и type2-runtime.
set -euo pipefail
cd "$(dirname "$0")/../.."
sdk=${BLIK_SDK:-"$PWD/.local/sdk/blik"}
if [[ ! -s "$sdk/runtime-pereliv" || ! -s "$sdk/runtime-pereliv.LICENSE" ]]; then
    echo "Подготовьте type2-runtime с проверкой записи по инструкции AppImage в docs/build.md" >&2
    exit 1
fi
qt=${BLIK_QT:-"$sdk/qt-6.12.1"}
deps="$sdk/usr/lib/x86_64-linux-gnu"
if [[ ! -s "$qt/lib/libQt6Core.so.6" || ! -s "$qt/THIRD-PARTY.txt" ]]; then
    echo "Подготовьте Qt 6.12.1 по инструкции AppImage в docs/build.md" >&2
    exit 1
fi
bin="${CARGO_TARGET_DIR:-"$PWD/.local/target/blik-linux"}/release"
out="${BLIK_OUT:-$PWD/.local/build/blik}"
mkdir -p "$out"
stage=$(mktemp -d "$out/image.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
root="$stage/AppDir"
mkdir -p "$root/usr/"{bin,lib,plugins,share}
install "$bin/pereliv-blik-portable" "$root/usr/bin/pereliv-blik"
install "${BLIK_RUST:-$bin}/libpereliv_session.so" "$root/usr/lib/"
strip --strip-unneeded "$root/usr/lib/libpereliv_session.so"
for name in Qt6{Core,Svg,Widgets,Gui,DBus,Network,XcbQpa,WaylandClient,OpenGL}.so.6 \
    icu{uc,i18n,data}.so.73; do
    cp -L "$qt/lib/lib$name" "$root/usr/lib/"
done
for name in xcb-{cursor,image,render-util}.so.0 xcb-icccm.so.4 xcb-util.so.1 \
    xcb-keysyms.so.1 xcb-xkb.so.1 xcb-{shape,render}.so.0; do
    cp -L "$deps/lib$name" "$root/usr/lib/"
done
# Использовать системную пару Fontconfig и FreeType, когда она есть.
mkdir "$root/usr/fonts-fallback"
cp -L "$deps"/lib{fontconfig.so.1,freetype.so.6,png16.so.16} "$root/usr/fonts-fallback/"
cp -L "$sdk/lib/x86_64-linux-gnu/libbz2.so.1.0" "$root/usr/fonts-fallback/"
cp -L "$sdk/lib/x86_64-linux-gnu/libdbus-1.so.3" "$root/usr/lib/"
# Не возвращать в образ прежние библиотеки из кэша SDK.
(
    cd "$root/usr"
    sha256sum --check --quiet - <<'SUMS'
e261093c3097526075dd61ec381024d9093f8d7c2fd18dc04191b6a6ac741b53  lib/libdbus-1.so.3
8a6b5ae14e223d7c01bf09988ea9631c38fd5c898df6d330c343654b76414897  fonts-fallback/libpng16.so.16
ed0d261ba36446b43a101662c177805035537404b6925fd097e7724c36da362a  fonts-fallback/libfreetype.so.6
e4f501c8bd22390e42422691093d8af4e744a3e854809b809948055e8b08bda5  fonts-fallback/libbz2.so.1.0
SUMS
    # Не упаковывать неизменённые библиотеки wheel 6.12.1 поверх исправленных.
    while read -r old file; do
        if [[ $(sha256sum "lib/$file") == "$old "* ]]; then
            echo "Обновите $file по инструкции AppImage в docs/build.md" >&2
            exit 1
        fi
    done <<'WHEEL'
8ce3427af0d2bf566bb422ce80a12014137d12ed452fe2dd9ed481ee46181168 libicuuc.so.73
9e9451a49d3b41f23025c4bcdbe111846fed33ad51a9f41a5d145afd372191cb libQt6Gui.so.6
fb0df8691ba381c46ede98d0721d1a7b63716e11194f48dd6aac46e0abe9b739 libQt6Network.so.6
WHEEL
)
for plugin in platforms/{qwayland,qxcb,qoffscreen} tls/qopensslbackend imageformats/{qsvg,qgif,qjpeg,qwebp,qico} \
    wayland-shell-integration/xdg-shell wayland-decoration-client/bradient \
    wayland-graphics-integration-client/qt-plugin-wayland-egl platforminputcontexts/{compose,ibus}platforminputcontextplugin \
    xcbglintegrations/qxcb-{egl,glx}-integration; do
    path="${plugin%/*}/lib${plugin##*/}.so"
    install -D "$qt/plugins/$path" "$root/usr/plugins/$path"
done
printf '[Paths]\nPrefix=..\nPlugins=plugins\n' >"$root/usr/bin/qt.conf"
cp app/linux/icon/ru.pereliv.pereliv-256.png "$root/ru.pereliv.blik.png"
ln -s ru.pereliv.blik.png "$root/.DirIcon"
install -Dm644 app/linux/ru.pereliv.zvell.xml "$root/usr/share/mime/packages/ru.pereliv.zvell.xml"
cat >"$root/ru.pereliv.blik.desktop" <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=Pereliv · Luch
Name[ru]=Перелив · Луч
Categories=AudioVideo;Audio;Player;
Exec=pereliv-blik %F
Icon=ru.pereliv.blik
Terminal=false
MimeType=audio/flac;audio/mpeg;audio/aac;audio/x-aac;audio/x-wavpack;audio/x-ape;audio/ape;audio/x-ms-wma;audio/ogg;audio/mp4;audio/x-wav;audio/x-aiff;audio/aiff;audio/zvell;audio/x-zvell;
DESKTOP
{
    cat "$sdk/runtime-pereliv.LICENSE"
    cat "$qt/THIRD-PARTY.txt"
    printf '\n\nZVELL\n'
    cat engine/vendor/zvell/licenses/ZVELL-Apache-2.0.txt
    printf '\n\nWavPack\n'
    cat engine/vendor/wavpack/licenses/WavPack-BSD.txt
    printf '\n\nFFmpeg, TagLib, utfcpp\n'
    cat engine/vendor/ffmpeg/licenses/*.txt engine/vendor/taglib/licenses/*.txt
    sha256sum "$sdk"/usr/share/doc/*/copyright | awk '!seen[$1]++ {print $2}' | while read -r file; do
        printf '\n\n%s\n' "$(basename "$(dirname "$file")")"
        cat "$file"
    done
} >"$root/usr/share/licenses.txt"
# После неудачной ручной распаковки пользователь может запустить оставшийся AppRun.
# Проверяем длины до загрузки Qt. В смонтированном образе проверка не нужна.
(
    cd "$root"
    export LC_ALL=C
    files=(usr/bin/* usr/lib/* usr/plugins/*/* usr/fonts-fallback/* usr/share/licenses.txt)
    sizes=$(stat -c %s -- "${files[@]}")
    cat <<'RUN'
#!/bin/sh
dir=$(dirname "$0")
if [ -z "$APPIMAGE" ] || [ -n "$APPIMAGE_EXTRACT_AND_RUN" ]; then
    actual=$(CDPATH=; export LC_ALL=C; cd "$dir" && stat -c %s -- usr/bin/* usr/lib/* usr/plugins/*/* usr/fonts-fallback/* usr/share/licenses.txt) || exit 1
RUN
    printf "    if [ \"\$actual\" != '%s' ]; then\n" "$sizes"
    cat <<'RUN'
        case "${LC_ALL:-${LC_MESSAGES:-$LANG}}" in
            ru*) echo "Перелив распакован не полностью. Освободи место и распакуй образ заново в пустую папку." >&2 ;;
            *) echo "Pereliv was not fully extracted. Free up some space and extract the AppImage into an empty folder." >&2 ;;
        esac
        exit 1
    fi
fi
unset QT_PLUGIN_PATH QT_QPA_PLATFORM_PLUGIN_PATH QT_QPA_PLATFORMTHEME QT_STYLE_OVERRIDE
if [ -z "$QT_QPA_PLATFORM" ] && [ -n "$WAYLAND_DISPLAY" ]; then export QT_QPA_PLATFORM='wayland;xcb'; fi
exec "$dir/usr/bin/pereliv-blik" "$@"
RUN
) >"$root/AppRun"
chmod +x "$root/AppRun"
image=Pereliv-0.3.0-x86_64.AppImage
"$sdk/usr/bin/mksquashfs" "$root" "$stage/fs" -noappend -all-root -no-xattrs -comp zstd -processors "${CARGO_BUILD_JOBS:-3}" -no-progress
cat "$sdk/runtime-pereliv" "$stage/fs" >"$stage/$image"
chmod +x "$stage/$image"
mv "$stage/$image" "$out/$image"
cd "$out"
sha256sum "$image" | tee "$image.sha256"
