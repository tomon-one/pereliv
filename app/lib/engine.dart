import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'memory.dart';

/// Движок звука — библиотека на Rust (`../engine`, вызовы — `src/ffi.rs`).
class Engine {
  Engine._(this._lib);

  final DynamicLibrary _lib;

  static const fileName = 'libpereliv_engine.so';

  static Engine? open([String path = fileName]) {
    if (!Platform.isLinux && !Platform.isAndroid) {
      throw UnsupportedError('«Перелив» собирается только под Linux и Android');
    }
    // ПК: сперва рядом с плеером (lib/) — запускатель без GTK путей поиска не даёт.
    if (Platform.isLinux && path == fileName) {
      final beside = '${File(Platform.resolvedExecutable).parent.path}/lib/$fileName';
      if (File(beside).existsSync()) path = beside;
    }
    try {
      openError = null;
      return Engine._(DynamicLibrary.open(path));
    } on ArgumentError catch (e) {
      // Причина загрузчика (нет libasound.so.2, glibc старее) — человеку: без неё «Попробовать ещё раз» не поможет
      openError = '${e.message}';
      stderr.writeln('Перелив: движок звука не открылся: $openError');
      return null;
    }
  }

  /// Почему последний [open] не удался.
  static String? openError;

  late final _error = _lib.lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>('pereliv_error');
  late final _info = _lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>), Pointer<Utf8> Function(Pointer<Utf8>)>(
    'pereliv_info',
  );
  late final _freeString = _lib.lookupFunction<Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>(
    'pereliv_free_string',
  );
  late final _cover = _lib
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Utf8>, Pointer<Size>),
        Pointer<Uint8> Function(Pointer<Utf8>, Pointer<Size>)
      >('pereliv_cover');
  late final _freeBytes = _lib.lookupFunction<Void Function(Pointer<Uint8>, Size), void Function(Pointer<Uint8>, int)>(
    'pereliv_free_bytes',
  );
  late final _measure = _lib
      .lookupFunction<
        Bool Function(Pointer<Utf8>, Pointer<Double>, Pointer<Double>),
        bool Function(Pointer<Utf8>, Pointer<Double>, Pointer<Double>)
      >('pereliv_measure');
  late final _tagsAside = _lib.lookupFunction<Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>(
    'pereliv_tags_aside',
  );
  late final _writeGain = _lib
      .lookupFunction<Int32 Function(Pointer<Utf8>, Double), int Function(Pointer<Utf8>, double)>('pereliv_write_gain');
  late final _writeTags = _lib
      .lookupFunction<
        Int32 Function(
          Pointer<Utf8>,
          Pointer<Utf8>,
          Pointer<Utf8>,
          Pointer<Utf8>,
          Pointer<Utf8>,
          Int32,
          Pointer<Uint8>,
          Size,
        ),
        int Function(
          Pointer<Utf8>,
          Pointer<Utf8>,
          Pointer<Utf8>,
          Pointer<Utf8>,
          Pointer<Utf8>,
          int,
          Pointer<Uint8>,
          int,
        )
      >('pereliv_write_tags');
  late final _prepareCover = _lib
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Uint8>, Size, Uint32, Pointer<Size>),
        Pointer<Uint8> Function(Pointer<Uint8>, int, int, Pointer<Size>)
      >('pereliv_prepare_cover');
  late final _gainDb = _lib.lookupFunction<Double Function(Double, Double), double Function(double, double)>(
    'pereliv_gain_db',
  );

  String lastError() => _error().toDartString();

  TrackInfo? info(String path) {
    final text = _withPath(path, (p) {
      final json = _info(p);
      if (json == nullptr) return null;
      try {
        return json.toDartString();
      } finally {
        _freeString(json);
      }
    });
    if (text == null) return null;
    return TrackInfo.fromJson(jsonDecode(text) as Map<String, Object?>);
  }

  Uint8List? cover(String path) => _withPath(path, (p) {
    final len = calloc<Size>();
    try {
      final bytes = _cover(p, len);
      if (bytes == nullptr) return null;
      try {
        return Uint8List.fromList(bytes.asTypedList(len.value));
      } finally {
        _freeBytes(bytes, len.value);
      }
    } finally {
      calloc.free(len);
    }
  });

  /// Читает весь файл — не из потока окна.
  Measurement? measure(String path) => _withPath(path, (p) {
    final lufs = calloc<Double>();
    final peak = calloc<Double>();
    try {
      if (!_measure(p, lufs, peak)) return null;
      return Measurement(lufs: lufs.value, peakDb: peak.value);
    } finally {
      calloc.free(lufs);
      calloc.free(peak);
    }
  });

  /// Телефон: правка идёт копией в [dir] ([asidePath]); оригинал заменяет Android с согласия человека (phone.dart).
  void tagsAside(String? dir) => dir == null ? _tagsAside(nullptr) : _withPath(dir, _tagsAside);

  GainWrite writeGain(String path, double db) =>
      GainWrite.values[_withPath(path, (p) => _writeGain(p, db)).clamp(0, 4)];

  /// null — поле не трогать, '' — убрать; [removeCover] или [cover] (JPEG из [prepareCover]) — обложка.
  GainWrite writeTags(
    String path, {
    String? title,
    String? artist,
    String? album,
    String? year,
    Uint8List? cover,
    bool removeCover = false,
  }) {
    final texts = [
      for (final t in [path, title, artist, album, year]) t?.toNativeUtf8() ?? nullptr,
    ];
    final bytes = cover == null ? nullptr : malloc<Uint8>(cover.length);
    try {
      if (cover != null) bytes.asTypedList(cover.length).setAll(0, cover);
      final mode = cover != null ? 2 : (removeCover ? 1 : 0);
      final code = _writeTags(texts[0], texts[1], texts[2], texts[3], texts[4], mode, bytes, cover?.length ?? 0);
      return GainWrite.values[code.clamp(0, 4)];
    } finally {
      for (final t in texts) {
        if (t != nullptr) malloc.free(t);
      }
      if (bytes != nullptr) malloc.free(bytes);
    }
  }

  /// Картинка → JPEG до [side] точек без сведений о съёмке; null — не годится ([lastError]).
  Uint8List? prepareCover(Uint8List picture, {int side = _coverSide}) {
    final input = malloc<Uint8>(picture.length);
    final len = calloc<Size>();
    try {
      input.asTypedList(picture.length).setAll(0, picture);
      final out = _prepareCover(input, picture.length, side, len);
      if (out == nullptr) return null;
      try {
        return Uint8List.fromList(out.asTypedList(len.value));
      } finally {
        _freeBytes(out, len.value);
      }
    } finally {
      malloc.free(input);
      calloc.free(len);
    }
  }

  double gainDb(Measurement m) => _gainDb(m.lufs, m.peakDb);

  Player? player() {
    final Pointer<Void> handle;
    try {
      handle = _lib.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>('pereliv_player_new')();
    } on ArgumentError {
      // Чужая или старая библиотека — экран «Звук не запустился», а не обрыв
      return null;
    }
    if (handle == nullptr) return null;
    return Player._(this, handle);
  }

  T _withPath<T>(String path, T Function(Pointer<Utf8>) call) {
    final p = path.toNativeUtf8();
    try {
      return call(p);
    } finally {
      malloc.free(p);
    }
  }
}

/// Больше этого картинка для обложки не читается: ужимать гигантский файл — память на весь его размер.
const coverFileMost = 64 << 20;

/// Картинка для своей обложки с диска; слишком большая — [FileSystemException] с причиной по-русски.
Future<Uint8List> readCoverFile(String path) async {
  final file = File(path);
  if (await file.length() > coverFileMost) throw FileSystemException('файл больше ${coverFileMost >> 20} МБ', path);
  return file.readAsBytes();
}

const _coverSide = 1000;

Future<(Uint8List?, String?)> prepareCoverBytes(Uint8List picture, {int side = _coverSide, String enginePath = Engine.fileName}) =>
    Isolate.run(() {
      final engine = Engine.open(enginePath);
      if (engine == null) return (null, 'движок не найден');
      final jpeg = engine.prepareCover(picture, side: side);
      return (jpeg, jpeg == null ? engine.lastError() : null);
    });

Future<Uint8List?> shrinkCover(Uint8List picture, int side, [String enginePath = Engine.fileName]) async =>
    (await prepareCoverBytes(picture, side: side, enginePath: enginePath)).$1;

/// Обложки из файлов — в одном потоке, по очереди.
/// Миниатюры ([thumb]) лежат в [thumbs]: обложка бывает в 3000 точек, строке нужно 36 — ужимается один раз.
class CoverReader {
  CoverReader([String enginePath = Engine.fileName, this.thumbs]) {
    final port = RawReceivePort();
    void handle(Object? message) {
      switch (message) {
        case SendPort send:
          _ready.complete(send);
        case (int id, TransferableTypedData? data):
          _waiting.remove(id)?.complete(data?.materialize().asUint8List());
        default:
          // Поток обложек кончился (сбой): ждущим — «обложки нет», дальше тоже
          _dead = true;
          for (final c in _waiting.values) {
            c.complete(null);
          }
          _waiting.clear();
          port.close();
      }
    }

    port.handler = handle;
    unawaited(
      Isolate.spawn(
        _serve,
        (port.sendPort, enginePath, thumbs?.path),
        onExit: port.sendPort,
        onError: port.sendPort,
      ).catchError((Object _) {
        handle(null);
        return Isolate.current;
      }),
    );
  }

  final Directory? thumbs;

  static const thumbSide = 600;

  final _ready = Completer<SendPort>();
  final _waiting = <int, Completer<Uint8List?>>{};
  var _next = 0;
  var _dead = false;

  Future<Uint8List?> _ask(Object what, _CoverJob job) {
    if (_dead) return Future.value();
    final id = _next++;
    final done = _waiting[id] = Completer<Uint8List?>();
    unawaited(_ready.future.then((send) => send.send((id, what, job))));
    return done.future;
  }

  /// [folder] — папка трека: в файле обложки нет — берётся картинка папки.
  Future<Uint8List?> cover(String path, {bool folder = false}) => _ask((path, folder), _CoverJob.full);

  Future<Uint8List?> thumb(String path, {bool folder = false}) => _ask((path, folder), _CoverJob.thumb);

  /// Миниатюра ровно в [side] точек (Lanczos): показ рисует её один к одному, без ужатия Flutter.
  Future<Uint8List?> sized(String path, int side, {bool folder = false}) =>
      _ask((path, folder, side), _CoverJob.sized);

  /// Заготовить миниатюры по одной, чтобы показ не ждал; затем убрать миниатюры исчезнувших и сменившихся файлов.
  /// [waiting] — треки вне очереди, в том числе с отключённого диска: их миниатюры тоже остаются.
  /// [limit] — сколько первых: полный обход 30 000 треков — 16 минут работы на старте (35 мс на миниатюру).
  Future<void> warm(
    Iterable<String> paths, {
    Set<String> albumDirs = const {},
    int Function()? gridSide,
    Iterable<String> waiting = const [],
    int limit = 0,
  }) async {
    for (final path in limit > 0 ? paths.take(limit) : paths) {
      if (_dead) return;
      final fromFolder = albumDirs.contains(File(path).parent.path);
      await _ask((path, fromFolder, gridSide?.call() ?? thumbSide), _CoverJob.warm);
    }
    // Папки музыки нет (диск отключён) — миниатюры ждут её, а не стираются
    if (paths.isNotEmpty && thumbs != null) {
      await _ask((<String>[...paths, ...waiting], albumDirs), _CoverJob.prune);
    }
  }

  static void _serve((SendPort, String, String?) args) {
    final (reply, enginePath, thumbs) = args;
    final engine = Engine.open(enginePath);
    final inbox = RawReceivePort();
    inbox.handler = (Object? message) {
      final (id, what, job) = message as (int, Object, _CoverJob);
      Uint8List? bytes;
      if (engine != null) {
        switch (job) {
          case _CoverJob.full:
            final (path, folder) = what as (String, bool);
            bytes = engine.cover(path);
            if (bytes == null && folder) bytes = _read(_folderPicture(path));
            // Миниатюры нет при картинке — огромная или не читается ([_unshrunk]): крупно тоже не показывать
            if (bytes != null && _thumbOf(engine, path, folder, thumbs) == null) bytes = null;
          case _CoverJob.thumb:
            final (path, folder) = what as (String, bool);
            bytes = _thumbOf(engine, path, folder, thumbs);
          case _CoverJob.sized:
            final (path, folder, side) = what as (String, bool, int);
            bytes = _thumbOf(engine, path, folder, thumbs, side: Platform.isLinux ? side : thumbSide);
            if (!Platform.isLinux && bytes != null && side < thumbSide) {
              bytes = engine.prepareCover(bytes, side: side) ?? bytes;
            }
          case _CoverJob.warm:
            final (path, folder, side) = what as (String, bool, int);
            _thumbOf(engine, path, folder, thumbs, side: side);
          case _CoverJob.prune:
            final (paths, albums) = what as (List<String>, Set<String>);
            if (thumbs != null) _prune(Directory(thumbs), paths, albums);
        }
      }
      reply.send((id, bytes == null ? null : TransferableTypedData.fromList([bytes])));
    };
    reply.send(inbox.sendPort);
  }

  static final _pictureName = RegExp(r'^(cover|folder|front)\.(jpe?g|png|webp)$', caseSensitive: false);

  static File? _folderPicture(String path) {
    try {
      final found = {
        for (final f in File(path).parent.listSync().whereType<File>())
          if (_pictureName.firstMatch(f.uri.pathSegments.last) case final m?) m[1]!.toLowerCase(): f,
      };
      return found['cover'] ?? found['folder'] ?? found['front'];
    } on FileSystemException {
      return null;
    }
  }

  static Uint8List? _read(File? file) {
    try {
      // FIFO с именем картинки встал бы здесь навсегда, а за ним все обложки
      if (file == null || file.statSync().type != FileSystemEntityType.file) return null;
      return file.readAsBytesSync();
    } on FileSystemException {
      return null;
    }
  }

  static String _pathKey(String path) {
    var hash = 0xcbf29ce484222325;
    for (final unit in path.codeUnits) {
      hash = (hash ^ unit) * 0x100000001b3;
    }
    return hash.toUnsigned(64).toRadixString(16);
  }

  /// Имя миниатюры: от пути, даты и размера файла и картинки папки — смена обложки или cover.jpg сбрасывает старую.
  /// «.2» — прежние миниатюры могли хранить огромную картинку как есть: они не читаются и убираются.
  static String? _nameOf(String path, File? picture, {String? key}) {
    final stat = FileStat.statSync(path);
    if (stat.type == FileSystemEntityType.notFound) return null;
    final name = '${key ?? _pathKey(path)}-${stat.modified.millisecondsSinceEpoch}-${stat.size}';
    final pic = picture?.statSync();
    return pic == null || pic.type == FileSystemEntityType.notFound
        ? '$name.2.jpg'
        : '$name-${pic.modified.millisecondsSinceEpoch}-${pic.size}.2.jpg';
  }

  /// «Обложки нет» на диске: не пусто — пустым файл остаётся и после оборванной записи.
  static const _noCover = [0x6E, 0x6F, 0x6E, 0x65];

  static bool _isNoCover(List<int> bytes) =>
      bytes.length == _noCover.length && Iterable.generate(_noCover.length).every((i) => bytes[i] == _noCover[i]);

  static Uint8List? _thumbOf(Engine engine, String path, bool folder, String? dir, {int side = thumbSide}) {
    final picture = folder ? _folderPicture(path) : null;
    final name = _nameOf(path, picture);
    if (name == null) return null;
    final file = dir == null ? null : File('$dir/$name');
    // На ПК храним последний размер строки и плитки. При растягивании окна файлы заменяются.
    final resize = side > 0 && side < thumbSide;
    final exact = resize && file != null ? File('${file.path}.${side <= 96 ? 'row' : 'tile'}') : null;
    if (exact != null) {
      final saved = _read(exact);
      // Два байта размера и JPEG. Оборванную запись пересоздаём.
      if (saved != null &&
          saved.length > 4 &&
          ByteData.sublistView(saved).getUint16(0) == side &&
          saved[saved.length - 2] == 0xff &&
          saved.last == 0xd9) {
        return Uint8List.sublistView(saved, 2);
      }
    }
    Uint8List? full;
    if (file != null) {
      try {
        final bytes = file.readAsBytesSync();
        // Метка «обложки нет» — файл музыки второй раз не читается. Пустой файл — запись, оборванная
        // отключением питания (миниатюры без fsync): ужать заново, а не считать «нет» навсегда
        if (_isNoCover(bytes)) return null;
        if (bytes.isNotEmpty) {
          if (!resize) return bytes;
          full = bytes;
        }
      } on FileSystemException {
        // Ещё не ужата
      }
    }
    full ??= engine.cover(path);
    // Не прочёлся (занят, пропал) — не запоминать «обложки нет»
    if (full == null && engine.lastError().isNotEmpty) return null;
    if (full == null && picture != null) {
      full = _read(picture);
      if (full == null) return null;
    }
    // При первом показе сразу уменьшаем оригинал до нужного размера, без промежуточного JPEG.
    final jpeg = full == null ? null : engine.prepareCover(full, side: resize ? side : thumbSide);
    final small = full == null ? null : jpeg ?? _unshrunk(full);
    if (file != null) {
      try {
        if (exact != null && jpeg != null) {
          final saved = Uint8List(jpeg.length + 2)..setRange(2, jpeg.length + 2, jpeg);
          ByteData.sublistView(saved).setUint16(0, side);
          writeAtomic(exact, saved, durable: false);
        } else if (!resize || full == null) {
          writeAtomic(file, small ?? _noCover, durable: false);
        }
      } on FileSystemException {
        // Не записалась — в следующий раз ужмётся снова
      }
    }
    return small;
  }

  /// Не ужалась: GIF и BMP (движок их не ужимает) или картинка больше предела. Как есть показываются только
  /// GIF и BMP не больше [_rawSide] по заголовку; остальное — без обложки: огромная картинка при расшифровке —
  /// гигабайты (прогрессивный JPEG Flutter не уменьшает, на Android — и BitmapFactory), плеер снимает система.
  static Uint8List? _unshrunk(Uint8List full) {
    final head = ByteData.sublistView(full);
    final gif = full.length > 10 && full[0] == 0x47 && full[1] == 0x49 && full[2] == 0x46;
    final bmp = full.length > 26 && full[0] == 0x42 && full[1] == 0x4D;
    final (w, h) = gif
        ? (head.getUint16(6, Endian.little), head.getUint16(8, Endian.little))
        : bmp
        ? (head.getInt32(18, Endian.little).abs(), head.getInt32(22, Endian.little).abs())
        : (_rawSide + 1, 0);
    return w <= _rawSide && h <= _rawSide ? full : null;
  }

  static const _rawSide = 2048;

  static void _prune(Directory dir, List<String> paths, Set<String> albums) {
    if (!dir.existsSync()) return;
    final files = dir.listSync();
    if (files.isEmpty) return;
    String fileName(File file) => file.path.substring(file.path.lastIndexOf('/') + 1);
    // Если миниатюр мало, проверяем только их треки. При полном кэше экономим память на индексе.
    final keys = files.length < paths.length ? <String>{} : null;
    if (keys != null) {
      for (final file in files.whereType<File>()) {
        final name = fileName(file);
        final end = name.indexOf('-', 1); // Первый минус может быть знаком хеша.
        if (end > 0) keys.add(name.substring(0, end));
      }
    }
    final pictures = <String, File?>{};
    final keep = <String>{};
    for (final path in paths) {
      if (keys != null && keys.isEmpty) break;
      final key = _pathKey(path);
      if (keys != null && !keys.remove(key)) continue;
      final folder = File(path).parent.path;
      final picture = albums.contains(folder) ? pictures.putIfAbsent(folder, () => _folderPicture(path)) : null;
      final name = _nameOf(path, picture, key: key);
      if (name != null) keep.add(name);
    }
    for (final file in files.whereType<File>()) {
      final name = fileName(file);
      final base = name.endsWith('.row') || name.endsWith('.tile') ? name.substring(0, name.lastIndexOf('.')) : name;
      if (!keep.contains(base)) deleteQuietly(file);
    }
  }
}

enum _CoverJob { full, thumb, sized, warm, prune }

enum GainWrite {
  written,

  /// Формат не пишется (ogg, wav): поправка остаётся в памяти плеера.
  unsupported,
  readOnly,

  /// Файл только что менялся (возможно, его копируют) — попробовать позже.
  busy,

  failed,
}

@pragma('vm:deeply-immutable')
final class TrackInfo {
  const TrackInfo({
    this.title,
    this.artist,
    this.album,
    this.albumArtist,
    this.year,
    this.genre,
    this.seconds,
    this.gainDb,
    this.hasCover = false,
  });

  factory TrackInfo.fromJson(Map<String, Object?> json) => TrackInfo(
    title: json['title'] as String?,
    artist: json['artist'] as String?,
    album: json['album'] as String?,
    albumArtist: json['albumArtist'] as String?,
    year: json['year'] as String?,
    genre: json['genre'] as String?,
    seconds: (json['seconds'] as num?)?.toDouble(),
    gainDb: (json['gainDb'] as num?)?.toDouble(),
    hasCover: json['hasCover'] == true,
  );

  final String? title;
  final String? artist;
  final String? album;
  final String? albumArtist;
  final String? year;
  final String? genre;

  final double? seconds;

  final double? gainDb;
  final bool hasCover;
}

class Measurement {
  const Measurement({required this.lufs, required this.peakDb});

  final double lufs;

  final double peakDb;
}

sealed class PlayerEvent {
  const PlayerEvent();
}

class Started extends PlayerEvent {
  const Started(this.id);
  final int id;
}

class Ended extends PlayerEvent {
  const Ended(this.id);
  final int id;
}

class Drained extends PlayerEvent {
  const Drained();
}

/// Выход звука открыт заново с другой частотой: треки сброшены, играющий начать снова с того же места.
class OutputReset extends PlayerEvent {
  const OutputReset();
}

/// Выхода звука нет (звуковой сервер ушёл, карта пропала): «играет» в пустоту, место стоит.
class OutputLost extends PlayerEvent {
  const OutputLost();
}

class OutputBack extends PlayerEvent {
  const OutputBack();
}

final class _Event extends Struct {
  @Uint32()
  external int kind;

  @Uint64()
  external int id;
}

class Player {
  Player._(this._engine, this._handle);

  final Engine _engine;
  Pointer<Void> _handle;

  DynamicLibrary get _lib => _engine._lib;

  late final _play = _lib
      .lookupFunction<
        Int64 Function(Pointer<Void>, Pointer<Utf8>, Double),
        int Function(Pointer<Void>, Pointer<Utf8>, double)
      >('pereliv_play');
  late final _setNext = _lib
      .lookupFunction<
        Int64 Function(Pointer<Void>, Pointer<Utf8>, Double),
        int Function(Pointer<Void>, Pointer<Utf8>, double)
      >('pereliv_set_next');
  late final _seek = _lib
      .lookupFunction<
        Int64 Function(Pointer<Void>, Pointer<Utf8>, Double, Double),
        int Function(Pointer<Void>, Pointer<Utf8>, double, double)
      >('pereliv_seek');
  late final _setBlend = _lib
      .lookupFunction<Void Function(Pointer<Void>, Double), void Function(Pointer<Void>, double)>('pereliv_set_blend');
  late final _setVolume = _lib
      .lookupFunction<Void Function(Pointer<Void>, Float), void Function(Pointer<Void>, double)>('pereliv_set_volume');
  late final _setPaused = _lib.lookupFunction<Void Function(Pointer<Void>, Bool), void Function(Pointer<Void>, bool)>(
    'pereliv_set_paused',
  );
  late final _setGain = _lib
      .lookupFunction<Void Function(Pointer<Void>, Uint64, Double), void Function(Pointer<Void>, int, double)>(
        'pereliv_set_gain',
      );
  late final _stop = _lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('pereliv_stop');
  late final _now = _lib
      .lookupFunction<
        Bool Function(Pointer<Void>, Pointer<Uint64>, Pointer<Double>),
        bool Function(Pointer<Void>, Pointer<Uint64>, Pointer<Double>)
      >('pereliv_now');
  late final _level = _lib.lookupFunction<Float Function(Pointer<Void>), double Function(Pointer<Void>)>(
    'pereliv_level',
  );
  late final _poll = _lib
      .lookupFunction<
        Size Function(Pointer<Void>, Pointer<_Event>, Size),
        int Function(Pointer<Void>, Pointer<_Event>, int)
      >('pereliv_poll');
  late final _free = _lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
    'pereliv_player_free',
  );

  int? play(String path, {double gainDb = 0}) => _id(_engine._withPath(path, (p) => _play(_handle, p, gainDb)));

  int? setNext(String? path, {double gainDb = 0}) {
    if (path == null) {
      _setNext(_handle, nullptr, 0);
      return null;
    }
    return _id(_engine._withPath(path, (p) => _setNext(_handle, p, gainDb)));
  }

  int? seek(String path, double seconds, {double gainDb = 0}) =>
      _id(_engine._withPath(path, (p) => _seek(_handle, p, gainDb, seconds)));

  set blend(double seconds) => _setBlend(_handle, seconds);

  set volume(double volume) => _setVolume(_handle, volume);

  set paused(bool paused) => _setPaused(_handle, paused);

  /// Новая поправка трека [id]: звучащий подстраивается плавно, ждущий — сразу.
  void setGain(int id, double gainDb) => _setGain(_handle, id, gainDb);

  void stop() => _stop(_handle);

  ({int id, double seconds})? now() {
    final id = calloc<Uint64>();
    final seconds = calloc<Double>();
    try {
      if (!_now(_handle, id, seconds)) return null;
      return (id: id.value, seconds: seconds.value);
    } finally {
      calloc.free(id);
      calloc.free(seconds);
    }
  }

  /// Пик басов с прошлого вызова (для волны); пауза и тишина — 0.
  double get level => _handle == nullptr ? 0 : _level(_handle);

  List<PlayerEvent> poll() {
    const capacity = 32;
    final buffer = calloc<_Event>(capacity);
    try {
      final events = <PlayerEvent>[];
      while (true) {
        final n = _poll(_handle, buffer, capacity);
        for (var i = 0; i < n; i++) {
          final e = buffer[i];
          events.add(switch (e.kind) {
            1 => Started(e.id),
            2 => Ended(e.id),
            4 => const OutputReset(),
            5 => const OutputLost(),
            6 => const OutputBack(),
            _ => const Drained(),
          });
        }
        if (n < capacity) return events;
      }
    } finally {
      calloc.free(buffer);
    }
  }

  void dispose() {
    if (_handle == nullptr) return;
    _free(_handle);
    _handle = nullptr;
  }

  int? _id(int raw) => raw >= 0 ? raw : null;
}
