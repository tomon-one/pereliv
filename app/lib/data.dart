import 'dart:io';

import 'package:flutter/foundation.dart' show VoidCallback;

import 'install.dart' show appImagePath;
import 'memory.dart' show writeAtomic;

/// Память плеера: системная папка или «данные» рядом с плеером (портативный режим, пока лежит [markerName]).
/// Переезд — при запуске, до чтения памяти: работающий плеер пишет в прежнюю папку.
class DataHome {
  DataHome._();

  static const markerName = 'портативный.txt';
  static const folderName = 'данные';

  static const _ownName = '.pereliv-portable';

  static const _backName = '.pereliv-back';

  static const _markerText =
      'Пока этот файл лежит здесь, «Перелив» хранит настройки, плейлисты и\n'
      'память в папке «данные» рядом — плеер можно унести целиком.\n'
      'Удалить файл — память вернётся в системную папку при следующем запуске.\n';

  static Directory besideApp() => File(appImagePath ?? Platform.resolvedExecutable).parent;

  /// Копия испорченной памяти рядом с ней: следующая запись её не сотрёт.
  static void setAside(File memory) {
    try {
      if (memory.existsSync()) memory.copySync('${memory.path}.broken');
    } on FileSystemException {
      // Не вышло — память от этого не хуже
    }
  }

  static bool isPortable(Directory beside) => File('${beside.path}/$markerName').existsSync();

  /// Вступает со следующего запуска.
  static String? setPortable(Directory beside, bool on) {
    final marker = File('${beside.path}/$markerName');
    try {
      if (on) {
        marker.writeAsStringSync(_markerText);
      } else if (marker.existsSync()) {
        marker.deleteSync();
      }
      return null;
    } on FileSystemException catch (e) {
      return 'Рядом с плеером писать нельзя: ${e.osError?.message ?? e.message}';
    }
  }

  /// Почему память не там, где просили; null — там.
  static String? problem;

  static Directory resolve(Directory system, Directory beside) {
    final portable = Directory('${beside.path}/$folderName');
    try {
      if (isPortable(beside)) {
        // Папка с тем же именем, но не от плеера: своей её не считать, иначе при выключении она зальёт системную
        if (portable.existsSync() && !_ours(portable)) {
          problem =
              'Рядом с плеером уже есть папка «$folderName», не от Перелива: память осталась в системной папке. '
              'Чтобы хранить рядом, переименуйте ту папку';
          return system;
        }
        // Через черновик: сорвавшаяся копия не выдаст себя за готовую папку
        if (!portable.existsSync()) {
          final part = Directory('${portable.path}.part');
          if (part.existsSync()) part.deleteSync(recursive: true);
          _copyFiles(system, part);
          part.renameSync(portable.path);
        }
        File('${portable.path}/$_ownName').writeAsStringSync('');
        // Метка прошлого возврата, брошенная обрывом: иначе следующий возврат не скопирует память этого сеанса
        final back = File('${system.path}/$_backName');
        if (back.existsSync()) back.deleteSync();
        return portable;
      }
      if (_ours(portable)) {
        // Выключили: память — обратно; папку не стирать, а отложить
        // Вернулось, но папку не убрать: второй раз новую память старой не залить
        final back = File('${system.path}/$_backName');
        if (!back.existsSync()) {
          _copyFiles(portable, system);
          back.writeAsStringSync('');
        }
        var aside = Directory('${beside.path}/$folderName — вернулись в систему');
        for (var i = 2; aside.existsSync(); i++) {
          aside = Directory('${beside.path}/$folderName — вернулись в систему $i');
        }
        portable.renameSync(aside.path);
        back.deleteSync();
      }
    } on FileSystemException catch (e) {
      // Не переехало — системная папка, как была: память в ней цела. Но сказать: человек просил другое
      problem = isPortable(beside)
          ? 'Память не встала рядом с плеером (${e.osError?.message ?? e.message}): осталась в системной папке'
          : 'Память не вернулась из папки рядом с плеером (${e.osError?.message ?? e.message})';
    }
    return system;
  }

  /// Своя: с меткой, или папка 0.1.x — метки тогда не было, а память плеера в ней есть (state.json и library.json).
  static bool _ours(Directory dir) =>
      File('${dir.path}/$_ownName').existsSync() ||
      (File('${dir.path}/state.json').existsSync() && File('${dir.path}/library.json').existsSync());

  static void _copyFiles(Directory from, Directory to) {
    to.createSync(recursive: true);
    if (!from.existsSync()) return;
    for (final f in from.listSync(recursive: true).whereType<File>()) {
      if (f.path.endsWith('.tmp') || f.path.endsWith('/$_ownName')) continue;
      final copy = File('${to.path}${f.path.substring(from.path.length)}');
      copy.parent.createSync(recursive: true);
      // С записью на диск: папка следом уезжает в сторону, а копия после обрыва питания осталась бы пустой
      writeAtomic(copy, f.readAsBytesSync());
    }
  }

  static int sizeOf(List<Directory> dirs) {
    var n = 0;
    for (final d in dirs) {
      try {
        if (!d.existsSync()) continue;
        for (final f in d.listSync(recursive: true).whereType<File>()) {
          n += f.lengthSync();
        }
      } on FileSystemException {
        // Убрали, пока считали, или папка не читается: сколько успели
      }
    }
    return n;
  }
}

class DataPlace {
  const DataPlace({required this.folder, this.cache, this.beside});

  final Directory folder;

  final Directory? cache;

  final Directory? beside;
}

String bytesLabel(int n) {
  if (n < 1024) return '$n Б';
  if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(0)} КБ';
  if (n < 1024 * 1024 * 1024) return '${(n / 1024 / 1024).toStringAsFixed(1).replaceAll('.', ',')} МБ';
  return '${(n / 1024 / 1024 / 1024).toStringAsFixed(1).replaceAll('.', ',')} ГБ';
}

/// Сбрасываемое накопленное: [on] — отмечено сразу; [lost] — не вернуть, перед сбросом переспросить.
class Collected {
  const Collected(this.name, this.note, this.forget, {this.on = false, this.lost = false});

  final String name;
  final String note;
  final VoidCallback forget;
  final bool on;
  final bool lost;
}
