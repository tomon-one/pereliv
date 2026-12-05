import 'dart:io';

import 'library.dart';
import 'memory.dart';

typedef DropResult = ({int added, int skipped, List<(String, String)> moved});

/// Брошенное в окно — в папку музыки: не-музыка и уже лежащее пропускаются, одноимённое не затирается («имя (2).flac»).
/// Долго — не из потока окна.
DropResult bringIn(List<String> paths, String music, {required bool move}) {
  final home = Directory(music).absolute.path.replaceAll(RegExp(r'/+$'), '');
  var added = 0, skipped = 0;
  final moved = <(String, String)>[];
  final files = <File>[];
  for (final path in paths) {
    switch (FileSystemEntity.typeSync(path, followLinks: false)) {
      case FileSystemEntityType.directory:
        skipped += _walk(Directory(path), files);
      case FileSystemEntityType.file:
        files.add(File(path));
      default:
        skipped++;
    }
  }
  Directory(home).createSync(recursive: true);
  // Настоящий путь: папка музыки бывает подключена ссылкой
  final real = Directory(home).resolveSymbolicLinksSync();
  for (final file in files) {
    final source = file.absolute.path;
    if (!isAudio(source) || source.startsWith('$home/') || file.resolveSymbolicLinksSync().startsWith('$real/')) {
      skipped++;
      continue;
    }
    final target = freeName(home, fileName(source));
    try {
      if (move) {
        _move(file, target);
        moved.add((source, target));
      } else {
        _copy(file, target);
      }
      added++;
    } on FileSystemException {
      // Не вышло на полпути — недописанную копию убрать (исходник на месте)
      if (file.existsSync()) deleteQuietly(File(target));
      skipped++;
    }
  }
  return (added: added, skipped: skipped, moved: moved);
}

void _move(File file, String target) {
  try {
    file.renameSync(target);
  } on FileSystemException {
    _copy(file, target);
    file.deleteSync();
  }
}

/// Копия через скрытый черновик: оборванная не выглядит треком, черновик уберёт обход (`library.dart`).
void _copy(File file, String target) {
  final draft = '${File(target).parent.path}/.pereliv-tmp-$pid-${fileName(target).hashCode}';
  try {
    // До удаления исходника копия — на диске, иначе обрыв питания оставлял пустой файл и ни одного целого
    syncFile(file.copySync(draft).path);
    File(draft).renameSync(target);
    syncFile(target);
  } on FileSystemException {
    deleteQuietly(File(draft));
    rethrow;
  }
}

/// Файлы папки вглубь — в [into]; непрочитанные папки считаются.
int _walk(Directory dir, List<File> into) {
  var unread = 0;
  try {
    for (final entry in dir.listSync(followLinks: false)) {
      if (entry is Directory) {
        unread += _walk(entry, into);
      } else if (entry is File && entry.statSync().type == FileSystemEntityType.file) {
        // Проверка типа: FIFO — копия встала бы навсегда
        into.add(entry);
      }
    }
  } on FileSystemException {
    unread++;
  }
  return unread;
}
