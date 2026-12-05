# FAAD2 2.11.4 — декодер AAC с HE-AAC (SBR, PS)

Откуда: https://github.com/knik0/faad2/archive/refs/tags/2.11.4.tar.gz
sha256 архива: ee479ccbae4a8387ab696e6f21a481bd83fe3881471cafa81b4ae59d7d3aed43
Взято 10 ноября 2026 (прежде 2.11.2, 14 октября): `libfaad/` (без `faad2.pc.in`), `include/neaacdec.h`, `COPYING`, `README` без правок.
Зачем обновили: в 2.11.3–2.11.4 исправления памяти в SBR, specrec, rvlc, huffman, PS.
Лицензия — GPL-2.0 или новее (сходится с GPL-3.0-or-later «Перелива»).

Зачем: symphonia не читает HE-AAC («aac too complex»); FAAD2 зовётся только
для AAC, от которого symphonia отказалась (`src/faad.rs`). Собирается
`build.rs` вместе с движком — одинаково на Linux и Android.
Обновлять: заменить папку свежим выпуском, сверить список определений в
`build.rs` с `CMakeLists.txt` выпуска.
