// Печать здесь и есть смысл файла.
// ignore_for_file: avoid_print

/// Ответ о выпуске для плеера: `latest-linux.json` к AppImage или
/// `latest-android.json` к APK, подписанный закрытым ключом
/// (`tool/make_key.dart`). Кладётся рядом со сборкой и уходит в файлы выпуска.
///
/// Из `app/`:
///   dart run tool/release_news.dart СБОРКА [--level важное] [--notes "что нового"]
///
/// Метка выпуска — номер плеера, по счёту — номер сборки (`lib/version.dart`). Уровень: обычное,
/// важное, срочное (срочное — только потеря данных, дыра, не играет).
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:pereliv/update.dart';
import 'package:pereliv/version.dart';

void main(List<String> args) {
  String? option(String name) {
    final i = args.indexOf(name);
    return i >= 0 && i + 1 < args.length ? args[i + 1] : null;
  }

  final build = args.isEmpty ? null : File(args.first);
  if (args.contains('--level') && option('--level') == null) {
    print('--level без значения');
    exitCode = 2;
    return;
  }
  final level = option('--level') ?? Urgency.plain.word;
  if (build == null || !build.existsSync()) {
    print('dart run tool/release_news.dart СБОРКА [--level обычное] [--notes "…"]');
    exitCode = 1;
    return;
  }
  if (Urgency.values.every((u) => u.word != level)) {
    print('Уровень — ${Urgency.values.map((u) => u.word).join(', ')}');
    exitCode = 1;
    return;
  }
  final name = build.uri.pathSegments.last;
  final android = name.endsWith('.apk');
  if (!android && !name.endsWith('.AppImage')) {
    print('Сборка — .AppImage или .apk');
    exitCode = 1;
    return;
  }
  // Подпись сошлась бы под любыми байтами: сперва убедиться, что это сборка и она этого номера
  if (whyNotOurBuild(build, android: android) case final why?) {
    print('Не подписано: $why');
    exitCode = 1;
    return;
  }
  final home = Platform.environment['HOME'] ?? '';
  final keyFile = File('$home/.config/pereliv-sign/release.key');
  if (!keyFile.existsSync()) {
    print('Нет закрытого ключа: dart run tool/make_key.dart');
    exitCode = 1;
    return;
  }
  final bytes = build.readAsBytesSync();
  final news = News(
    version: appVersion,
    url: '$buildsHome${Uri.encodeComponent(appVersion)}/${Uri.encodeComponent(name)}',
    size: bytes.length,
    sha256: sha256.convert(bytes).toString(),
    notes: (option('--notes') ?? '').trim(),
    level: level,
    release: appBuild,
  );
  final sign = signNews(news, keyFile.readAsStringSync());
  final out = File('${build.parent.path}/${android ? 'latest-android.json' : 'latest-linux.json'}');
  out.writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(news.toJson(sign: sign))}\n');
  // Сверка — как сверит плеер: разобрать записанное и проверить ключом из кода
  final back = News.fromJson(out.readAsStringSync());
  final how = back == null ? null : checkSignature(back);
  print('Записано: ${out.path}');
  print(switch (how) {
    Signed.ours => 'Подпись сходится с ключом плеера.',
    _ when releaseKey.isEmpty => 'В lib/update.dart нет releaseKey — плеер этот выпуск не примет.',
    _ => 'Подпись НЕ сходится с ключом плеера ($how) — не выкладывать.',
  });
  // Скрипт выпуска не идёт дальше с файлом, который плеер отвергнет
  if (how != Signed.ours) {
    out.deleteSync();
    exitCode = 1;
  }
}

/// Почему [build] — не сборка этого номера; null — годится. APK сверяется по versionName через aapt из Android SDK,
/// у AppImage номер изнутри не достать без распаковки — только заголовок.
String? whyNotOurBuild(File build, {required bool android}) {
  // Как looksLikeAppImage в lib/install.dart; оттуда не взять: install.dart тянет Flutter, а скрипт — чистый Dart
  final raf = build.openSync();
  final head = raf.readSync(11);
  raf.closeSync();
  bool at(int i, int byte) => head.length > i && head[i] == byte;
  if (!android) {
    final elf = at(0, 0x7f) && at(1, 0x45) && at(2, 0x4c) && at(3, 0x46) && at(8, 0x41) && at(9, 0x49) && at(10, 2);
    return elf ? null : 'не AppImage (заголовок не ELF с меткой AI)';
  }
  if (!at(0, 0x50) || !at(1, 0x4b)) return 'не APK (не zip)';
  final sdk = Platform.environment['ANDROID_HOME'] ?? '${Platform.environment['HOME']}/Android/Sdk';
  final tools = Directory('$sdk/build-tools');
  final aapt = tools.existsSync()
      ? (tools.listSync().map((d) => File('${d.path}/aapt')).where((f) => f.existsSync()).toList()
          ..sort((a, b) => a.path.compareTo(b.path)))
      : <File>[];
  if (aapt.isEmpty) {
    print('aapt не найден: номер внутри APK не сверен');
    return null;
  }
  final out = Process.runSync(aapt.last.path, ['dump', 'badging', build.path], stdoutEncoding: utf8);
  final name = RegExp(r"versionName='([^']*)'").firstMatch('${out.stdout}')?[1];
  if (name == null) return 'aapt не прочёл APK';
  if ('${out.stdout}'.contains('application-debuggable')) return 'отладочная сборка, не выпуск';
  return name == appVersion ? null : 'в APK номер $name, а в lib/version.dart — $appVersion';
}
