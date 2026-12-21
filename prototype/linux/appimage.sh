#!/usr/bin/env bash
# Qt 6.4.2 из пакетов bookworm, type2-runtime и squashfs-tools в локальном SDK.
set -euo pipefail
cd "$(dirname "$0")/../.."
sdk=${BLIK_SDK:-"$PWD/.local/sdk/blik"}
if [[ ! -s "$sdk/runtime-pereliv" || ! -s "$sdk/runtime-pereliv.LICENSE" ]]; then
    echo "Подготовьте type2-runtime с проверкой записи по инструкции AppImage в docs/build.md" >&2
    exit 1
fi
qt="$sdk/usr/lib/x86_64-linux-gnu"
bin="${CARGO_TARGET_DIR:-"$PWD/.local/target/blik-linux"}/release"
out="$PWD/.local/build/blik"
mkdir -p "$out"
stage=$(mktemp -d "$out/image.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
root="$stage/AppDir"
mkdir -p "$root/usr/"{bin,lib,plugins,share}
install "$bin/pereliv-blik-portable" "$root/usr/bin/pereliv-blik"
install "${BLIK_RUST:-$bin}/libpereliv_prototype.so" "$root/usr/lib/"
strip --strip-unneeded "$root/usr/lib/libpereliv_prototype.so"
for name in Qt6{Core,Svg,Widgets,Gui,DBus,Network,XcbQpa,WaylandClient,WaylandEglClientHwIntegration,OpenGL}.so.6 \
    icu{uc,i18n,data}.so.72 b2.so.1 double-conversion.so.3 md4c.so.0 pcre2-16.so.0 \
    jpeg.so.62 png16.so.16 webp.so.7 webpdemux.so.2 webpmux.so.3 \
    xcb-{image,render-util}.so.0 xcb-icccm.so.4 xcb-util.so.1 xcb-keysyms.so.1 xcb-xkb.so.1 xcb-{shape,render}.so.0 \
    proxy.so.1 SM.so.6 ICE.so.6; do
    cp -L "$qt/lib$name" "$root/usr/lib"
done
# Использовать системную пару Fontconfig и FreeType, когда она есть.
mkdir "$root/usr/fonts-fallback"
cp -L "$qt"/lib{fontconfig.so.1,freetype.so.6,harfbuzz.so.0,graphite2.so.3} "$root/usr/fonts-fallback/"
cp -L "$sdk/lib/x86_64-linux-gnu/libdbus-1.so.3" "$root/usr/lib/"
for plugin in platforms/{qwayland-generic,qwayland-egl,qxcb,qoffscreen} tls/qopensslbackend imageformats/{qsvg,qgif,qjpeg,qwebp,qico} \
    wayland-shell-integration/xdg-shell wayland-decoration-client/bradient \
    wayland-graphics-integration-client/qt-plugin-wayland-egl platforminputcontexts/{compose,ibus}platforminputcontextplugin \
    xcbglintegrations/qxcb-{egl,glx}-integration; do
    path="${plugin%/*}/lib${plugin##*/}.so"
    install -D "$qt/qt6/plugins/$path" "$root/usr/plugins/$path"
done
printf '[Paths]\nPrefix=..\nPlugins=plugins\n' >"$root/usr/bin/qt.conf"
cp app/linux/icon/ru.pereliv.pereliv-256.png "$root/ru.pereliv.blik.png"
ln -s ru.pereliv.blik.png "$root/.DirIcon"
cat >"$root/ru.pereliv.blik.desktop" <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=Перелив · Блик
Categories=AudioVideo;Audio;Player;
Exec=pereliv-blik %F
Icon=ru.pereliv.blik
Terminal=false
MimeType=audio/flac;audio/mpeg;audio/ogg;audio/mp4;audio/x-wav;audio/x-aiff;audio/aiff;
DESKTOP
{
    cat "$sdk/runtime-pereliv.LICENSE"
    cat /usr/share/licenses/qt6-qtbase/LGPL-3.0-only.txt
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
        echo "Перелив распакован не полностью. Освободи место и распакуй образ заново в пустую папку." >&2
        exit 1
    fi
fi
unset QT_PLUGIN_PATH QT_QPA_PLATFORM_PLUGIN_PATH QT_QPA_PLATFORMTHEME QT_STYLE_OVERRIDE
if [ -z "$QT_QPA_PLATFORM" ] && [ -n "$WAYLAND_DISPLAY" ]; then export QT_QPA_PLATFORM='wayland;xcb'; fi
exec "$dir/usr/bin/pereliv-blik" "$@"
RUN
) >"$root/AppRun"
chmod +x "$root/AppRun"
image=Pereliv-0.2.0-x86_64.AppImage
"$sdk/usr/bin/mksquashfs" "$root" "$stage/fs" -noappend -all-root -no-xattrs -comp zstd -processors "${CARGO_BUILD_JOBS:-3}" -no-progress
cat "$sdk/runtime-pereliv" "$stage/fs" >"$stage/$image"
chmod +x "$stage/$image"
mv "$stage/$image" "$out/$image"
cd "$out"
sha256sum "$image" | tee "$image.sha256"
