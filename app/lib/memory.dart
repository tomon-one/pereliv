import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'journal.dart';

/// Память плеера на диске — запись одна на всех: списки, библиотека, место,
/// облик, Discord, обложки.

/// Закрытый файл не закрылся — сказано в журнале: раз за запуск, не на каждую запись.
bool _openSaid = false;

/// Записать файл целиком подменой: рядом пишется `.tmp` и переименовывается
/// поверх — оборванная запись (выключили, кончилось место) не портит прежний
/// файл. Данные доходят до диска до подмены: обрыв питания не оставит пустой файл.
/// [durable] выключено — для того, что пересоздаётся (миниатюры): диск не изнашивается.
/// [private] — только владельцу (в файле ключ). Не вышло — [FileSystemException].
void writeAtomic(File file, List<int> bytes, {bool private = false, bool durable = true}) {
  file.parent.createSync(recursive: true);
  final temp = File('${file.path}.tmp')..createSync();
  if (private && Platform.isLinux) {
    final done = Process.runSync('chmod', ['600', temp.path]);
    // vfat и exfat права не хранят: chmod отказывает или молчит, файл с ключом читают все на машине
    if ((done.exitCode != 0 || temp.statSync().mode & 0x3f != 0) && !_openSaid) {
      _openSaid = true;
      Journal.note('${file.uri.pathSegments.last}: том не хранит права, ключ в файле виден всем пользователям машины');
    }
  }
  final out = temp.openSync(mode: FileMode.write);
  try {
    out.writeFromSync(bytes);
    if (durable) out.flushSync();
  } finally {
    out.closeSync();
  }
  try {
    temp.renameSync(file.path);
  } on FileSystemException {
    // Не встал на место — черновик не копится рядом при каждой записи
    deleteQuietly(temp);
    rethrow;
  }
  if (durable) {
    syncFile(file.path);
    // Подмена — запись в каталоге: без его сброса обрыв питания возвращал прежнюю версию файла (C21-11)
    syncFolder(file.parent.path);
  }
}

typedef _OpenC = Int32 Function(Pointer<Utf8>, Int32);
typedef _Open = int Function(Pointer<Utf8>, int);
typedef _FdC = Int32 Function(Int32);
typedef _Fd = int Function(int);

/// open, fsync, close из libc: папку Dart открыть не даёт.
final (_Open, _Fd, _Fd)? _libc = () {
  if (!Platform.isLinux && !Platform.isAndroid) return null;
  try {
    final c = DynamicLibrary.process();
    return (
      c.lookupFunction<_OpenC, _Open>('open'),
      c.lookupFunction<_FdC, _Fd>('fsync'),
      c.lookupFunction<_FdC, _Fd>('close'),
    );
  } on Object {
    return null;
  }
}();

/// Сбросить на диск сам каталог (имена в нём). Не вышло — не беда, как и в [syncFile]; `true` — сброшен.
bool syncFolder(String path) {
  final libc = _libc;
  if (libc == null) return false;
  final (open, fsync, close) = libc;
  final name = path.toNativeUtf8();
  try {
    // O_RDONLY | O_DIRECTORY | O_CLOEXEC (Linux: x86_64 и arm одинаково у O_RDONLY и O_CLOEXEC; O_DIRECTORY разный)
    final fd = open(name, _directory | 0x80000);
    if (fd < 0) return false;
    final done = fsync(fd) == 0;
    close(fd);
    return done;
  } finally {
    malloc.free(name);
  }
}

/// O_DIRECTORY: 0x10000 на x86, 0x4000 на arm и arm64.
final _directory =
    Abi.current() == Abi.linuxX64 ||
        Abi.current() == Abi.androidX64 ||
        Abi.current() == Abi.linuxIA32 ||
        Abi.current() == Abi.androidIA32
    ? 0x10000
    : 0x4000;

/// Сбросить на диск файл по новому имени: vfat пишет каталог отложенно, флешка, вынутая после подмены,
/// теряла обе версии. Не вышло — не беда: данные уже на диске, подмена сделана.
void syncFile(String path) {
  try {
    final raf = File(path).openSync(mode: FileMode.append);
    try {
      raf.flushSync();
    } finally {
      raf.closeSync();
    }
  } on FileSystemException {
    // Только для чтения или уже убран — подмена всё равно сделана
  }
}

/// Убрать лишний файл; нет его или не убрался — не беда.
void deleteQuietly(File file) {
  try {
    file.deleteSync();
  } on FileSystemException {
    // Лишний файл ничему не мешает
  }
}

/// [json] в файл подменой ([writeAtomic]); не вышло — почему, вышло — null.
FileSystemException? saveJson(File file, Object? json, {bool private = false}) {
  try {
    writeAtomic(file, utf8.encode(jsonEncode(json)), private: private);
    return null;
  } on FileSystemException catch (e) {
    return e;
  }
}

/// Почему не записалось — для человека: у ОС причина («No space left on device»), а [FileSystemException.message] —
/// только «flush failed» или «Cannot rename file».
String whyNot(FileSystemException e) => e.osError?.message ?? e.message;

/// Как прочиталась память, которой жаль лишиться ([readKept]).
enum Kept { none, read, restored, lost }

/// JSON из [file], подходящий под [fits]. Прочитался — копия `.good` на случай порчи (раз за чтение);
/// испорчен (порча диска, чужая рука) — откладывается в `.broken`, берётся `.good`, если есть.
/// Файла нет — [Kept.none]: человек его убрал, копия не возвращается.
(Object?, Kept) readKept(File file, bool Function(Object?) fits) {
  if (!file.existsSync()) return (null, Kept.none);
  final good = File('${file.path}.good');
  try {
    final json = jsonDecode(file.readAsStringSync());
    if (!fits(json)) throw const FormatException('не тот вид');
    try {
      file.copySync(good.path);
    } on FileSystemException {
      // Без копии прочитанное не хуже; хуже будет только следующая порча
    }
    return (json, Kept.read);
  } on Object {
    try {
      file.copySync('${file.path}.broken');
    } on FileSystemException {
      // Испорченное не отложилось — читается копия всё равно
    }
    try {
      final json = jsonDecode(good.readAsStringSync());
      if (fits(json)) return (json, Kept.restored);
    } on Object {
      // Копии нет или испорчена и она
    }
    return (null, Kept.lost);
  }
}

/// Замок на память плеера — на всё время работы; отпускает система с выходом процесса.
RandomAccessFile? dataLock;

/// Ложь — память держит другой работающий плеер (fcntl, между процессами).
bool holdDataLock(Directory data) {
  try {
    data.createSync(recursive: true);
    final file = File('${data.path}/.pereliv.lock').openSync(mode: FileMode.append);
    try {
      file.lockSync(FileLock.exclusive);
    } on FileSystemException {
      file.closeSync();
      return false;
    }
    dataLock = file;
    return true;
  } on FileSystemException {
    // Папка только для чтения — замка нет, но и затирать нечего
    return true;
  }
}
