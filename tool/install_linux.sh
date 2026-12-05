#!/usr/bin/env bash
# Ставит «Перелив» на эту машину: сборка, копия в ~/.local/opt/pereliv,
# команда pereliv в ~/.local/bin и ярлык в меню (с ним — «Открыть с помощью»).
#   tool/install_linux.sh            — собрать и поставить (без GTK, Wayland)
#   tool/install_linux.sh --gtk      — сборка с GTK: для X11, где запускателя без GTK нет
#   tool/install_linux.sh --no-build — поставить собранное (с --gtk — собранное с GTK)
# Без GTK по умолчанию: кадры в такт монитору, скрытое окно не рисует.
# Играет с копии на SSD: с HDD (app/build) плеер замирал, когда диск занят.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$HOME/SDK/flutter/bin:$PATH"
id="ru.pereliv.pereliv"

build=true
gtk=false
for arg in "$@"; do
  case "$arg" in
    --no-build) build=false ;;
    --gtk) gtk=true ;;
    *) echo "Не знаю: $arg" >&2; exit 1 ;;
  esac
done

# Без GTK окно открывается только на Wayland: на X11 ярлык из меню молча выходил
if ! $gtk && [[ "${XDG_SESSION_TYPE:-}" == x11 || ( -z "${WAYLAND_DISPLAY:-}" && -n "${DISPLAY:-}" ) ]]; then
  echo "Сеанс X11: без GTK плеер здесь не откроется — tool/install_linux.sh --gtk" >&2
  exit 1
fi

if $gtk; then
  if $build; then
    "$root/tool/build_engine.sh" linux
    # Урезанный шрифт значков сборка не обновляет — новые выходили чужими; ресурсы заново
    rm -rf "$root/app/build/flutter_assets"
    (cd "$root/app" && "$root/tool/neutral_path.sh" flutter build linux --release)
  fi
  bundle="$root/app/build/linux/x64/release/bundle"
else
  if $build; then "$root/tool/build_elinux.sh"; fi
  bundle="$root/app/build/elinux/bundle"
fi
[[ -x "$bundle/pereliv" && -f "$bundle/lib/libpereliv_engine.so" ]] || { echo "Сборки нет: $bundle" >&2; exit 1; }

opt="$HOME/.local/opt/pereliv"
mkdir -p "$opt" "$HOME/.local/bin" "$HOME/.local/share/applications"
# Только своя папка: сборка заменяется целиком, кроме памяти портативного режима (lib/data.dart)
rsync -a --delete --exclude='/данные*' --exclude='/портативный.txt' "$bundle/" "$opt/"
ln -sfn "$opt/pereliv" "$HOME/.local/bin/pereliv"
icons="$HOME/.local/share/icons/hicolor"
# CAF в shared-mime-info нет: без своего типа файловый менеджер не предложит плеер
mime="$HOME/.local/share/mime"
mkdir -p "$mime/packages"
cat > "$mime/packages/$id.xml" <<'MIME'
<?xml version="1.0" encoding="UTF-8"?>
<mime-info xmlns="http://www.freedesktop.org/standards/shared-mime-info">
  <mime-type type="audio/x-caf">
    <comment>Core Audio Format</comment>
    <glob pattern="*.caf"/>
  </mime-type>
</mime-info>
MIME
update-mime-database "$mime" >/dev/null 2>&1 || true
install -Dm644 "$root/app/linux/icon/$id.svg" "$icons/scalable/apps/$id.svg"
for n in 48 64 128 256 512; do
  install -Dm644 "$root/app/linux/icon/$id-$n.png" "$icons/${n}x$n/apps/$id.png"
done

cat > "$HOME/.local/share/applications/$id.desktop" <<DESKTOP
[Desktop Entry]
Type=Application
Name=Pereliv
Name[ru]=Перелив
Comment=Music player: crossfade and even loudness
Comment[ru]=Музыкальный плеер: сведение треков и одинаковая громкость
Exec=$opt/pereliv %F
MimeType=audio/flac;audio/x-flac;audio/mpeg;audio/mp4;audio/x-m4a;audio/aac;audio/ogg;audio/x-vorbis+ogg;audio/wav;audio/x-wav;audio/opus;audio/x-opus+ogg;audio/aiff;audio/x-aiff;audio/x-caf;
Icon=$id
Terminal=false
Categories=AudioVideo;Audio;Player;
StartupWMClass=$id
StartupNotify=true
DESKTOP
update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
echo "Поставлено: $opt, ярлык $id.desktop"
