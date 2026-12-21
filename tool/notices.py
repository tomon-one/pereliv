#!/usr/bin/env python3
"""Чужой код в сборке, которого нет в NOTICES Flutter: крейты движка, libopus, faad2, встраиватель, AndroidX.

Пишет app/assets/notices.txt; плеер показывает его на странице «Лицензии» (settings.dart).
Запуск после смены зависимостей движка: python3 tool/notices.py
"""
import json
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
BLIK = '--blik' in sys.argv
OUT = ROOT / ('prototype/notices.txt' if BLIK else 'app/assets/notices.txt')
TARGETS = ['x86_64-unknown-linux-gnu', 'aarch64-linux-android', 'armv7-linux-androideabi']
MIT = """MIT License

Copyright (c) {who}

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
documentation files (the "Software"), to deal in the Software without restriction, including without limitation the
rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit
persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the
Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE."""
NAMES = ('LICENSE', 'LICENCE', 'COPYING', 'NOTICE', 'COPYRIGHT')


def crates():
    """Крейты, что попадают в библиотеку движка: обычные зависимости под каждую цель, без dev и build."""
    found = {}
    for target in TARGETS:
        meta = json.loads(subprocess.run(
            ['cargo', 'metadata', '--format-version', '1', '--filter-platform', target,
             *(['--no-default-features', '--locked'] if BLIK else [])],
            cwd=ROOT / ('prototype' if BLIK else 'engine'), check=True, capture_output=True, text=True).stdout)
        packages = {p['id']: p for p in meta['packages']}
        nodes = {n['id']: n for n in meta['resolve']['nodes']}
        root = meta['resolve']['root']
        seen, todo = set(), [root]
        while todo:
            at = todo.pop()
            if at in seen:
                continue
            seen.add(at)
            for dep in nodes[at]['deps']:
                if any(k['kind'] is None for k in dep['dep_kinds']):
                    todo.append(dep['pkg'])
        for at in seen - {root}:
            p = packages[at]
            if p['source'] is not None or p['name'] == 'symphonia-codec-vorbis':
                found[(p['name'], p['version'])] = p
    return [found[k] for k in sorted(found)]


def texts(folder):
    """Тексты лицензий из папки, одинаковые — один раз."""
    out = []
    for f in sorted(pathlib.Path(folder).iterdir()):
        if f.is_file() and f.name.upper().startswith(NAMES):
            body = f.read_text(errors='replace').strip()
            if body not in out:
                out.append(body)
    return out


def main():
    parts = []
    shared = {}
    for p in crates():
        head = f"{p['name']} {p['version']} — {p.get('license') or 'лицензия не указана'}"
        source = p.get('repository') or f"https://crates.io/crates/{p['name']}/{p['version']}"
        if p['source'] is None:
            source += ' · правки в engine/vendor/symphonia-codec-vorbis в исходниках плеера'
        bodies = texts(pathlib.Path(p['manifest_path']).parent)
        refs = []
        for body in bodies:
            refs.append(shared.setdefault(body, f'текст {len(shared) + 1}'))
        if not bodies:
            # Файла в архиве нет: MIT — с авторами из Cargo.toml, Apache — общий текст ниже
            license = p.get('license') or ''
            if 'MIT' in license:
                who = ', '.join(p.get('authors') or [f"авторы {p['name']}"])
                refs.append(shared.setdefault(MIT.format(who=who), f'текст {len(shared) + 1}'))
            if 'Apache-2.0' in license:
                refs.append(next((r for b, r in shared.items() if b.startswith('Apache License')), 'Apache-2.0'))
        parts.append(f"{head}\nИсходники: {source}\nТекст: {', '.join(refs)}")

    def vendored(name, folder, source):
        for body in texts(ROOT / folder):
            parts.append(f'{name}\nИсходники: {source}\n\n{body}')

    vendored('libopus (engine/vendor/opus)', 'engine/vendor/opus', 'https://opus-codec.org')
    # Шапки FAAD2 требуют эту строку дословно в программе
    vendored('FAAD2 (engine/vendor/faad2)\nCode from FAAD2 is copyright (c) Nero AG, www.nero.com', 'engine/vendor/faad2',
             'https://github.com/knik0/faad2')
    parts.append(
        'Встраиватель Flutter для Linux (Sony flutter-embedded-linux, с правкой) — BSD-3-Clause\n'
        'Исходники: https://github.com/sony/flutter-embedded-linux, правка — tool/elinux в исходниках плеера')
    parts.append(
        'Android: AndroidX, Kotlin stdlib, kotlinx-coroutines, Material Components — Apache License 2.0\n'
        'Исходники: https://android.googlesource.com/platform/frameworks/support, https://github.com/JetBrains/kotlin, '
        'https://github.com/Kotlin/kotlinx.coroutines\nТекст: Apache License 2.0 ниже')
    # MPL §3.2: где исходники — и у пакета Dart, текст которого приносит NOTICES Flutter
    parts.append('dbus (пакет Dart) — MPL-2.0\nИсходники: https://github.com/canonical/dbus.dart')
    parts.append('Стандартная библиотека Rust — MIT или Apache-2.0\nИсходники: https://github.com/rust-lang/rust')
    # Лицензия IJG (условие 2) требует эту фразу дословно в документации программы; libjpeg-turbo — внутри движка Flutter
    parts.append('libjpeg-turbo (в движке Flutter) — IJG, BSD-3-Clause, zlib\n'
                 'This software is based in part on the work of the Independent JPEG Group.')
    if BLIK:
        parts = [s for s in parts if not s.startswith(('Встраиватель Flutter', 'Android:', 'dbus (пакет Dart)', 'libjpeg-turbo (в движке Flutter)'))]
        parts.append('Android: Kotlin stdlib — Apache License 2.0\nИсходники: https://github.com/JetBrains/kotlin')
    # Сам плеер — первым: GPL требует отдавать её текст вместе с программой (§4)
    parts.insert(0, 'Перелив — GNU General Public License 3.0 или новее; без каких-либо гарантий\n'
                    'Исходники: https://github.com/tomon-one/pereliv\n\n' + (ROOT / 'LICENSE').read_text().strip())
    full = '\n\n' + '=' * 60 + '\n\n'
    tail = [f'--- {ref} ---\n\n{body}' for body, ref in shared.items()]
    OUT.write_text(full.join(parts + tail) + '\n')
    print(f'{OUT.relative_to(ROOT)}: крейтов {len(crates())}, текстов {len(shared)}', file=sys.stderr)


if __name__ == '__main__':
    main()
