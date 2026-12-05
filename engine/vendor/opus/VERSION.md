# libopus 1.6.1 — декодер Opus

Откуда: https://downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz
sha256 архива: 6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1 (сверен с SHA256SUMS.txt на xiph.org)
Взято 20 октября 2026: `include/`, `celt/`, `silk/` (с `silk/float/`), `src/`, списки `*_sources.mk`, `COPYING`,
`README`, `AUTHORS` без правок. Убрано: код под процессор (arm, x86, mips), `silk/fixed`, `dnn/`, проверки и демо.
Лицензия — BSD-3-Clause (совместима с GPL-3.0-or-later «Перелива»).

Зачем: symphonia разбирает Ogg, но Opus не декодирует; libopus зовётся для дорожек Opus
(`src/opus.rs`). Собирается `build.rs` вместе с движком — одинаково на Linux и Android, только с плавающей точкой.
Обновлять: заменить папки свежим выпуском, сверить определения в `build.rs` с `CMakeLists.txt` выпуска.
