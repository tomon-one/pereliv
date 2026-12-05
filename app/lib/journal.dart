import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'kit.dart' show say;
import 'memory.dart' show writeAtomic;
import 'portal.dart' show openOutside;

/// Журнал: один файл рядом с данными, последние ~2 МБ; кратко и подробно.
/// Названия файлов и запросы — только если разрешено ([names]): журнал отправляют.
abstract final class Journal {
  static File? file;

  static bool full = false;

  static bool names = false;

  static const most = 2 * 1024 * 1024;

  static void start(File file) {
    Journal.file = file;
    try {
      file.parent.createSync(recursive: true);
    } on FileSystemException {
      // Папка не создалась — запись скажет сама
    }
    final print = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      print(message, wrapWidth: wrapWidth);
      if (message != null) note(message);
    };
    final onError = FlutterError.onError;
    FlutterError.onError = (details) {
      note('Сбой: ${details.exceptionAsString()}\n${details.stack ?? ''}');
      onError?.call(details);
    };
    PlatformDispatcher.instance.onError = (error, stack) {
      note('Сбой: $error\n$stack');
      return false;
    };
  }

  static void note(String text, {bool detail = false}) {
    final file = Journal.file;
    if (file == null || (detail && !full)) return;
    try {
      file.writeAsStringSync('${DateTime.now().toIso8601String()} ${clean(text)}\n', mode: FileMode.append);
      if (file.lengthSync() > most) _trim(file);
    } on FileSystemException {
      // Журнал не пишется — плеер работает и без него
    }
  }

  @visibleForTesting
  static String clean(String text) => names
      ? text
      : text
            // Адрес — только сервер: в запросе бывает название
            .replaceAllMapped(RegExp(r'(https?://[^/\s?"]+)[^\s"]*'), (m) => m[1]!)
            .replaceAll(RegExp(r'''(?<![:/\w])(?:/[^/\n"]+){2,}'''), '[файл]')
            // Голое имя после двоеточия: «Не открылся файл: песня.flac»; до ближайшего «: » — причина после имени остаётся
            .replaceAll(RegExp(': (?:(?!: )[^\\n])*?\\.(?:$_audio)\\b', caseSensitive: false), ': [файл]');

  // Не только звук плеера: в обходе и правке встречаются и чужие форматы, обложки, листы и тексты
  static const _audio =
      'flac|mp3|m4a|m4b|mp4|ogg|oga|opus|wav|aif|aiff|aifc|aac|webm|caf|wv|ape|wma|mka|mpc|dsf|dff|tta|'
      'jpg|jpeg|png|webp|gif|bmp|txt|cue|log|m3u|m3u8|lrc|nfo|pdf';

  static void _trim(File file) {
    final bytes = file.readAsBytesSync();
    var from = bytes.length - most ~/ 2;
    while (from < bytes.length && bytes[from] != 0x0A) {
      from++;
    }
    // Подменой, а не поверх: убитый между усечением и записью процесс оставлял пустой журнал
    writeAtomic(file, bytes.sublist((from + 1).clamp(0, bytes.length)), durable: false);
  }
}

/// Одно и то же — не чаще раза в минуту (место запоминается каждые 10 с).
/// Минута — по ходу времени, не по часам: часы назад глушили ошибку до тех пор, пока не догонят.
/// [asked] — ответ на нажатие: повтор виден всегда, иначе второе нажатие молчит и не понять, дошло ли.
void trouble(String text, {bool asked = false}) {
  final at = _troubleClock.elapsed;
  if (!asked && text == _lastTrouble && at - _lastAt < const Duration(minutes: 1)) return;
  _lastTrouble = text;
  _lastAt = at;
  Journal.note('Не вышло: $text');
  say(text, bad: true);
}

final _troubleClock = Stopwatch()..start();
String _lastTrouble = '';
Duration _lastAt = const Duration(days: -1);

Future<void> shareJournal(File file) async {
  try {
    if (Platform.isAndroid) {
      await const MethodChannel('pereliv/update').invokeMethod<void>('share', file.path);
    } else if (!await openOutside(Uri.file(file.path))) {
      trouble('Журнал не открылся: ${file.path}');
    }
  } on PlatformException catch (e) {
    trouble('Журналом не поделиться: ${e.message}');
  }
}
