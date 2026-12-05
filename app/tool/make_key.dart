// Печать здесь и есть смысл файла.
// ignore_for_file: avoid_print

/// Заводит пару ключей для подписи выпусков — один раз на всю жизнь плеера
/// (как в Cloudless и byway). Запуск из `app/`: `dart run tool/make_key.dart`.
///
/// Закрытая половина — в `~/.config/pereliv-sign/release.key` (600), в проект
/// не попадает никогда. Потерять — больше не выпустить обновления (плеер
/// принимает только этот ключ); отдать — отдать право выпускать от своего
/// имени. Открытая — вписать в `lib/update.dart`, в `releaseKey`.
library;

import 'dart:convert';
import 'dart:io';

import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;

void main(List<String> args) {
  final home = Platform.environment['HOME'] ?? '';
  final room = Directory('$home/.config/pereliv-sign');
  final file = File('${room.path}/release.key');
  if (home.isEmpty) {
    print('Не выяснить домашнюю папку — некуда класть ключ.');
    exitCode = 1;
    return;
  }
  if (file.existsSync() && !args.contains('--заново')) {
    print('Ключ уже есть: ${file.path}');
    print('Второй незачем: плеер принимает подписи только одним. Всё же нужен —');
    print('--заново, но у всех, кто уже поставил плеер, обновления отвалятся.');
    exitCode = 1;
    return;
  }
  final pair = ed.generateKey();
  room.createSync(recursive: true);
  file.writeAsStringSync('');
  // Права не встали — ключ не писать: иначе он лежал бы открытым под «беречь»
  for (final (mode, path) in [('700', room.path), ('600', file.path)]) {
    final done = Process.runSync('chmod', [mode, path]);
    if (done.exitCode != 0) {
      file.deleteSync();
      print('Не вышло закрыть $path (chmod $mode): ${done.stderr}'.trim());
      exitCode = 1;
      return;
    }
  }
  file.writeAsStringSync(base64Encode(pair.privateKey.bytes));
  print('Закрытый ключ: ${file.path} — беречь, сделать копию, в проект не класть.');
  print('Открытый — вписать в lib/update.dart:');
  print("const releaseKey = '${base64Encode(pair.publicKey.bytes)}';");
}
