#!/usr/bin/env bash
# Команда, для которой репозиторий лежит в /tmp/pereliv: путь сборщика (домашняя папка) не попадает
# в libapp.so — Dart вшивает file://-путь сгенерированного регистратора плагинов (R1).
#   tool/neutral_path.sh <команда…>   — из папки внутри репозитория; копий нет, root не нужен (bwrap)
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
here="$(pwd)"
[[ "$here" == "$root" || "$here" == "$root"/* ]] || here="$root"
# Кэш шагов Flutter помнит путь: собранный из домашней папки здесь пропускал распаковку заголовков GTK
config="$root/app/linux/flutter/ephemeral/generated_config.cmake"
if [[ -f "$config" ]] && ! grep -q '"PROJECT_DIR=/tmp/pereliv/app"' "$config"; then
  rm -rf "$root/app/.dart_tool/flutter_build" "$root/app/build/linux"
fi
# Демон Gradle, запущенный вне обёртки, /tmp/pereliv не видит — сборка APK со своим, одноразовым
export GRADLE_OPTS="${GRADLE_OPTS:-} -Dorg.gradle.daemon=false"
exec bwrap --dev-bind / / --bind "$root" /tmp/pereliv --chdir "/tmp/pereliv${here#"$root"}" -- "$@"
