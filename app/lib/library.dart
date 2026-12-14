import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueNotifier;

import 'data.dart';
import 'engine.dart';
import 'journal.dart';
import 'memory.dart';

const audioExtensions = {'flac', 'mp3', 'm4a', 'm4b', 'mp4', 'ogg', 'oga', 'opus', 'wav', 'aif', 'aiff', 'aifc', 'caf'};

/// Музыка, которую движок не играет (APE, WavPack, WMA): не в библиотеке, но не молча — в «Не прочитались» с причиной.
const unsupportedExtensions = {'ape', 'wv', 'wma'};

bool isAudio(String path) => audioExtensions.contains(_ext(path));

bool isUnsupported(String path) => unsupportedExtensions.contains(_ext(path));

String _ext(String path) {
  final ext = splitName(fileName(path)).ext;
  return ext.isEmpty ? '' : ext.substring(1).toLowerCase();
}

String fileName(String path) => path.substring(path.lastIndexOf('/') + 1);

String folderOf(String path) => path.substring(0, path.lastIndexOf('/'));

/// Предел длины пути у Linux и Android (PATH_MAX без завершающего нуля + 1): путь не короче — система его не откроет.
const pathMost = 4096;

List<String> searchWords(String query) => [
  for (final w in _fold(query).split(RegExp(r'\s+')))
    if (w.isNotEmpty) w,
];

bool trackMatches(Track t, List<String> words) {
  // Строка — одна на трек: на 30 000 треков собирать её на каждую клавишу дорого
  final text = _searchText[t] ??= _fold('${t.title} ${t.info.artist ?? ''} ${t.info.album ?? ''}');
  return words.every(text.contains);
}

final _searchText = Expando<String>();

String _fold(String s) => foldText(s);

/// Для поиска и сортировки: строчные, «ё» как «е», без надстрочных знаков: «edith» находит «Édith»,
/// «Åsa» стоит у «a». Одна форма и для NFC, и для NFD (копии с macOS): знак отдельно (U+0301) просто снимается.
String foldText(String s) {
  final lower = s.toLowerCase();
  // Чаще всего менять нечего: кириллица без «ё» и латиница без знаков
  if (!lower.codeUnits.any((c) => (c >= 0xC0 && c < 0x180) || (c >= 0x300 && c <= 0x36f) || c == 0x451)) return lower;
  final out = <int>[];
  for (final r in lower.runes) {
    if (r >= 0x300 && r <= 0x36f) {
      // «й» в NFD — «и» и кратка: это своя буква, не знак
      if (r == 0x306 && out.isNotEmpty && out.last == 0x438) out.last = 0x439;
      continue;
    }
    if (r == 0x451) {
      out.add(0x435);
    } else if (_plainLatin[r] case final plain?) {
      out.addAll(plain.codeUnits);
    } else {
      out.add(r);
    }
  }
  return String.fromCharCodes(out);
}

final _plainLatin = {
  for (final (plain, marked) in [
    ('a', 'àáâãäåāăą'),
    ('c', 'çćĉċč'),
    ('d', 'ďđð'),
    ('e', 'èéêëēĕėęě'),
    ('g', 'ĝğġģ'),
    ('h', 'ĥħ'),
    ('i', 'ìíîïĩīĭįı'),
    ('j', 'ĵ'),
    ('k', 'ķ'),
    ('l', 'ĺļľŀł'),
    ('n', 'ñńņňŉ'),
    ('o', 'òóôõöøōŏő'),
    ('r', 'ŕŗř'),
    ('s', 'śŝşš'),
    ('t', 'ţťŧ'),
    ('u', 'ùúûüũūŭůűų'),
    ('w', 'ŵ'),
    ('y', 'ýÿŷ'),
    ('z', 'źżž'),
    ('ae', 'æ'),
    ('oe', 'œ'),
    ('ss', 'ß'),
    ('th', 'þ'),
  ])
    for (final r in marked.runes) r: plain,
};

/// Папки одного альбома: из них берётся обложка папки. Смешанная — нет: чужая картинка встала бы на чужие треки.
Set<String> albumFolders(Iterable<Track> tracks) {
  final albums = <String, Set<String?>>{};
  for (final t in tracks) {
    // NFC и NFD одного имени — один альбом
    final album = t.info.album == null ? null : foldText(t.info.album!.trim());
    albums.putIfAbsent(folderOf(t.path), () => {}).add(album == null || album.isEmpty ? null : album);
  }
  return {
    for (final MapEntry(key: dir, value: names) in albums.entries)
      if (names.nonNulls.length == 1 &&
          (!names.contains(null) || foldText(fileName(dir).trim()) == names.nonNulls.single))
        dir,
  };
}

/// Имя без расширения и расширение; точка в начале («.hidden») — не расширение.
({String stem, String ext}) splitName(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 ? (stem: name.substring(0, dot), ext: name.substring(dot)) : (stem: name, ext: '');
}

/// Занято ли [to] другим файлом. На телефоне регистр не различается («a.mp3» → «A.mp3» — тот же файл), на ПК — другой файл, его не затереть.
bool takenBy(String from, String to) =>
    FileSystemEntity.typeSync(to, followLinks: false) != FileSystemEntityType.notFound &&
    !FileSystemEntity.identicalSync(from, to);

/// Хвост промежуточного имени при смене регистра.
const renameStep = '.~r';

/// Хвосты промежуточного имени, брошенного обрывом между двумя переименованиями (и прежний, длинный).
final _renameLeft = RegExp(r'(\.~r|\.pereliv-rename)\d*$');

/// Только регистр («Of» → «of») — через промежуточное имя: память телефона регистр не различает, прямое переименование молча пропускается (на TECNO `mv a A` оставляет имя).
void renameFile(String from, String to) {
  if (takenBy(from, to)) throw FileSystemException('такой файл уже есть', to);
  if (from != to && from.toLowerCase() == to.toLowerCase()) {
    // Где регистр различается (ext4), хватает прямого — без промежуточного имени, что могло не влезть в 255 байт
    File(from).renameSync(to);
    final name = fileName(to);
    if (Directory(folderOf(to)).listSync().any((e) => fileName(e.path) == name)) return;
    // Остаток прошлого обрыва не затирается: промежуточное имя — свободное и короткое; брошенное вернёт обход
    var step = '$from$renameStep';
    for (var n = 2; FileSystemEntity.typeSync(step, followLinks: false) != FileSystemEntityType.notFound; n++) {
      step = '$from$renameStep$n';
    }
    File(from).renameSync(step);
    try {
      File(step).renameSync(to);
    } on FileSystemException {
      // Не встало на новое имя — файл возвращается, а не остаётся под промежуточным
      File(step).renameSync(from);
      rethrow;
    }
  } else {
    File(from).renameSync(to);
  }
  // Система сказала «да», а имя прежнее — сказать об этом
  final names = [for (final f in File(to).parent.listSync()) fileName(f.path)];
  if (!names.contains(fileName(to))) throw FileSystemException('система не сменила имя', to);
}

String freeName(String dir, String name) {
  final (:stem, :ext) = splitName(name);
  var candidate = '$dir/$name';
  for (var n = 2; FileSystemEntity.typeSync(candidate, followLinks: false) != FileSystemEntityType.notFound; n++) {
    candidate = '$dir/$stem ($n)$ext';
  }
  return candidate;
}

/// Папка с музыкой по умолчанию: на Linux — из `user-dirs.dirs`, на телефоне — общая «Music».
String defaultMusicFolder({Map<String, String>? environment}) {
  final env = environment ?? Platform.environment;
  if (Platform.isAndroid) return '/storage/emulated/0/Music';
  final home = env['HOME'] ?? '';
  final xdg = env['XDG_CONFIG_HOME'] ?? '';
  final dirs = File('${xdg.isEmpty ? '$home/.config' : xdg}/user-dirs.dirs');
  try {
    for (final line in dirs.readAsLinesSync(encoding: const Utf8Codec(allowMalformed: true))) {
      final match = RegExp(r'^XDG_MUSIC_DIR="(.*)"$').firstMatch(line.trim());
      if (match == null) continue;
      final folder = match.group(1)!.replaceFirst(r'$HOME', home);
      // Папка музыки отключена — это весь дом, а не библиотека
      if (folder.replaceAll(RegExp(r'/+$'), '') != home.replaceAll(RegExp(r'/+$'), '')) return folder;
    }
  } on FileSystemException {
    // Файла нет или не читается — как у всех
  }
  return '$home/Music';
}

typedef _Scan = ({Map<String, (int, int)> found, List<String> unsupported, List<String> dirs});

/// Пик чужого тега не читается: до своего замера тег только убавляет, прибавка вслепую клиппует.
const tagGainCeilingDb = 0.0;

// Изолят записи получает ссылки на треки и теги без копирования всей библиотеки.
@pragma('vm:deeply-immutable')
final class Track {
  const Track({
    required this.path,
    required this.modified,
    required this.size,
    required this.info,
    this.measuredDb,
    this.added,
    this.gone,
  });

  final String path;

  final int modified;
  final int size;
  final TrackInfo info;

  /// Тегу без своего замера не верим: он чужой или от старого плеера (к −14).
  final double? measuredDb;

  /// Когда появился в библиотеке, мс; null — время файла.
  final int? added;

  int get addedAt => added ?? modified;

  /// Что видно в карточках рабочего стола и телефона: правка тегов или обложки того же файла меняет и его.
  String get shownKey => '$path\u0000$modified\u0000$size\u0000${info.title}\u0000${info.artist}\u0000${info.album}\u0000${info.seconds}';

  /// С какого времени файла нет при живой папке, мс; null — есть или папки нет целиком.
  final int? gone;

  Track goneSince(int? at) =>
      Track(path: path, modified: modified, size: size, info: info, measuredDb: measuredDb, added: added, gone: at);

  /// Чужому тегу — не громче потолка: бывает и +60 дБ.
  double? get gainDb {
    final tag = info.gainDb;
    return measuredDb ?? (tag == null ? null : math.min(tag, tagGainCeilingDb));
  }

  String get title => info.title ?? splitName(fileName(path)).stem;

  Map<String, Object?> toJson() {
    final row = <String, Object?>{};
    _fields((key, value) => row[key] = value);
    return row;
  }

  void _fields(void Function(String, Object?) put) {
    put('path', path);
    put('modified', modified);
    put('size', size);
    put('title', info.title);
    put('artist', info.artist);
    put('album', info.album);
    put('albumArtist', info.albumArtist);
    put('year', info.year);
    put('genre', info.genre);
    put('seconds', info.seconds);
    put('gainDb', info.gainDb);
    put('hasCover', info.hasCover);
    // Ключ сменился с переходом на −18: прежние замеры (к −14) не годятся
    put('ownGainDb', measuredDb);
    put('added', added);
    if (gone != null) put('gone', gone);
  }

  factory Track.fromJson(Map<String, Object?> json) => Track(
    path: json['path'] as String,
    modified: json['modified'] as int,
    size: json['size'] as int,
    info: TrackInfo.fromJson(json),
    measuredDb: switch (json['ownGainDb']) {
      final num db when db.isFinite => db.toDouble(),
      _ => null,
    },
    added: json['added'] as int?,
    gone: json['gone'] as int?,
  );
}

/// Пишет поля треков прямо в буфер UTF-8, без промежуточного Map на каждый трек.
class _TrackJson {
  _TrackJson(this.out);
  final RandomAccessFile out;
  final _bytes = Uint8List(64 * 1024);
  int _at = 0;
  late final _put = _field;
  bool _firstTrack = true;
  bool _firstField = true;

  void write(List<Track> active, List<Track> away, Set<String> later) {
    _ascii('[');
    for (final track in active) {
      _track(track, later.contains(track.path) ? 'writeLater' : null);
    }
    for (final track in away) {
      _track(track, 'away');
    }
    _ascii(']');
    _flush();
  }

  void _track(Track track, String? flag) {
    _ascii(_firstTrack ? '{' : ',{');
    _firstTrack = false;
    _firstField = true;
    track._fields(_put);
    if (flag != null) _field(flag, true);
    _ascii('}');
  }

  void _field(String key, Object? value) {
    // Имена заданы в Track._fields и состоят только из букв ASCII.
    if (_at + key.length + 4 > _bytes.length) _flush();
    if (!_firstField) _bytes[_at++] = 44;
    _firstField = false;
    _bytes[_at++] = 34;
    for (var i = 0; i < key.length; i++) {
      _bytes[_at++] = key.codeUnitAt(i);
    }
    _bytes[_at++] = 34;
    _bytes[_at++] = 58;
    if (value == null) return _ascii('null');
    if (value is bool) return _ascii(value ? 'true' : 'false');
    if (value is String) return _text(value);
    if (value is int && value >= 0) return _integer(value);
    if (value is num && value.isFinite) return _ascii(value.toString());
    throw JsonUnsupportedObjectError(value);
  }

  // Даты и размеры файлов встречаются в каждой записи. Пишем цифры без временной строки.
  void _integer(int value) {
    if (_at + 20 > _bytes.length) _flush();
    var left = _at;
    do {
      _bytes[_at++] = 48 + value % 10;
      value ~/= 10;
    } while (value != 0);
    for (var right = _at - 1; left < right; right--, left++) {
      final digit = _bytes[left];
      _bytes[left] = _bytes[right];
      _bytes[right] = digit;
    }
  }

  void _flush() {
    out.writeFromSync(_bytes, 0, _at);
    _at = 0;
  }

  // Только синтаксис, фиксированные имена полей и скалярные значения.
  void _ascii(String s) {
    if (_at + s.length > _bytes.length) _flush();
    for (var i = 0; i < s.length; i++) {
      _bytes[_at++] = s.codeUnitAt(i);
    }
  }

  void _text(String s) {
    // До трёх байтов на единицу UTF-16 и две кавычки. До конца строки _at не меняется:
    // при редком управляющем символе или одиночном суррогате кодируем строку заново.
    final size = 3 * s.length + 2;
    if (size > _bytes.length) return _escaped(s);
    if (_at + size > _bytes.length) _flush();
    var i = _at;
    _bytes[i++] = 34;
    for (var index = 0; index < s.length; index++) {
      final c = s.codeUnitAt(index);
      if (c == 34 || c == 92 || c == 10 || c == 13 || c == 9) {
        _bytes[i++] = 92;
        _bytes[i++] = switch (c) { 10 => 110, 13 => 114, 9 => 116, _ => c };
      } else if (c < 32) {
        return _escaped(s);
      } else if (c < 0x80) {
        _bytes[i++] = c;
      } else if (c < 0x800) {
        _bytes[i++] = 0xc0 | (c >> 6);
        _bytes[i++] = 0x80 | (c & 63);
      } else if (c >= 0xd800 && c <= 0xdfff) {
        if (c >= 0xdc00 || ++index == s.length) return _escaped(s);
        final low = s.codeUnitAt(index);
        if (low < 0xdc00 || low > 0xdfff) return _escaped(s);
        final rune = 0x10000 + ((c - 0xd800) << 10) + low - 0xdc00;
        _bytes[i++] = 0xf0 | (rune >> 18);
        _bytes[i++] = 0x80 | ((rune >> 12) & 63);
        _bytes[i++] = 0x80 | ((rune >> 6) & 63);
        _bytes[i++] = 0x80 | (rune & 63);
      } else {
        _bytes[i++] = 0xe0 | (c >> 12);
        _bytes[i++] = 0x80 | ((c >> 6) & 63);
        _bytes[i++] = 0x80 | (c & 63);
      }
    }
    _bytes[i++] = 34;
    _at = i;
  }

  void _escaped(String s) {
    _flush();
    out.writeStringSync(jsonEncode(s));
  }
}

final unreadableFiles = ValueNotifier<List<String>>(const []);

/// Музыка папок и память о её тегах (`library.json`): файлы не читаются на каждом запуске.
class Library {
  Library({required this.memory, required this.enginePath});

  final File memory;

  final String enginePath;

  Map<String, Track> _tracks = {};

  /// Треки папок, которых сейчас нет (диск отключён): память о них ждёт папку, иначе каждый диск мерился бы заново и «добавлялся» сегодня.
  Map<String, Track> _away = {};

  final _writeLater = <String>{};

  /// Один файл — одним замером: запись тега идёт через временную копию.
  final _measuring = <String>{};

  final _unmeasurable = <String>{};

  void Function(Track track)? onMeasured;

  List<Track> get tracks => _tracks.values.toList();

  List<String> folders = const [];

  List<String> unreadable = const [];

  // Сразу заменяем карту полей на трек, чтобы не держать обе копии библиотеки.
  static Object? _readTrack(Object? key, Object? value) {
    if (key is! int || value is! Map<String, Object?>) return value;
    try {
      return (Track.fromJson(value), away: value['away'] == true, later: value['writeLater'] == true);
    } on Object {
      return null; // Испорченная запись не мешает загрузить остальные.
    }
  }

  void load() {
    final (json, kept) = readKept(memory, (j) => j is List, reviver: _readTrack);
    switch (kept) {
      case Kept.none:
        return;
      case Kept.lost:
        trouble('Память библиотеки испорчена, копии нет: даты добавления и замеры громкости начнутся заново');
        return;
      case Kept.restored:
        trouble('Память библиотеки была испорчена: взята копия с прошлого запуска, испорченная — library.json.broken');
      case Kept.read:
    }
    try {
      final list = json! as List<Object?>;
      _tracks = {};
      _away = {};
      var damaged = false;
      for (final item in list) {
        if (item case (Track track, away: bool away, later: bool later)) {
          (away ? _away : _tracks)[track.path] = track;
          if (later) _writeLater.add(track.path);
        } else {
          damaged = true;
        }
      }
      if (damaged) DataHome.setAside(memory);
    } on Object {
      _tracks = {};
      _away = {};
      DataHome.setAside(memory);
    }
  }

  /// В своём изоляте: на 30 000 файлов интерфейс не ждёт.
  static Future<_Scan> _scanIn(List<String> folders) => Isolate.run(() => _scan(folders));

  static _Scan _scan(List<String> folders) {
    final found = <String, (int, int)>{};
    final unsupported = <String>[];
    final dirs = <String>[];
    // Папки-ссылки тоже; пройденные помнятся по настоящему пути, чтобы ссылка на себя не зациклила.
    // Ссылки — после настоящих папок: путь трека не зависит от порядка в каталоге.
    final seen = <String>{};
    final links = <Directory>[];
    final roots = <String>{};
    void walk(Directory dir) {
      final String real;
      try {
        real = dir.resolveSymbolicLinksSync();
      } on FileSystemException {
        unsupported.add(dir.path);
        return;
      }
      // Ссылка на папку выше: за ней чужие файлы, а не библиотека
      if (roots.any((root) => root.startsWith('$real/'))) return;
      if (!seen.add(real)) return;
      dirs.add(dir.path);
      final List<FileSystemEntity> items;
      try {
        items = dir.listSync(followLinks: true);
      } on FileSystemException {
        unsupported.add(dir.path);
        return;
      }
      for (final entity in items) {
        // Имя не в UTF-8 (архив из CP1251): resolveSymbolicLinksSync роняет весь изолят мимо try, а открыть файл нечем — «Не прочитались».
        // Настоящий U+FFFD в имени (валидный UTF-8) — файл на месте по этому пути; от битых байтов — нет
        if (entity.path.contains('\uFFFD') &&
            FileSystemEntity.typeSync(entity.path, followLinks: false) == FileSystemEntityType.notFound) {
          unsupported.add(entity.path);
          continue;
        }
        if (entity is Directory) {
          // Скрытые — не музыка: там корзина (.Trash-1000) и настройки программ; у Windows — свои, без точки
          if (fileName(entity.path).startsWith('.') || _systemFolders.contains(fileName(entity.path))) continue;
          if (FileSystemEntity.isLinkSync(entity.path)) {
            links.add(entity);
          } else {
            walk(entity);
          }
        } else if (entity is File &&
            utf8.encode(entity.path).length >= pathMost - 1 &&
            entity.statSync().type == FileSystemEntityType.notFound) {
          // Путь на пределе системы: Dart отдаёт его обрезанным до 4095 байт («.wav» → «.wa»), открыть нечем —
          // назвать в «Не прочитались», а не пропустить молча
          unsupported.add(entity.path);
        } else if (entity is File && _renameLeft.hasMatch(entity.path)) {
          // Обрыв между двумя переименованиями: файлу — прежнее имя, иначе трек пропал бы из библиотеки
          // Живое переименование идёт миг: брошенное — то, что стоит дольше минуты (ctime меняет и rename)
          final back = entity.path.replaceFirst(_renameLeft, '');
          final stat = entity.statSync();
          if (isAudio(back) &&
              DateTime.now().difference(stat.changed) > const Duration(minutes: 1) &&
              FileSystemEntity.typeSync(back, followLinks: false) == FileSystemEntityType.notFound) {
            try {
              entity.renameSync(back);
              found[back] = (stat.modified.millisecondsSinceEpoch, stat.size);
            } on FileSystemException {
              unsupported.add(entity.path);
            }
          }
        } else if (entity is File && fileName(entity.path).startsWith('.pereliv-tmp-')) {
          // Копия правки тегов, брошенная падением; живая старше часа не бывает
          if (DateTime.now().difference(entity.statSync().modified).inHours >= 1) deleteQuietly(entity);
        } else if (entity is File && fileName(entity.path).startsWith('.')) {
          // Скрытые — не музыка: удалённое в корзину Android (.trashed-…), служебные ._ от macOS
          continue;
        } else if (entity is File && isAudio(entity.path)) {
          final stat = entity.statSync();
          // FIFO с именем трека: чтение его не вернётся никогда
          if (stat.type != FileSystemEntityType.file) continue;
          found[entity.path] = (stat.modified.millisecondsSinceEpoch, stat.size);
        } else if (entity is File && isUnsupported(entity.path)) {
          unsupported.add(entity.path);
        }
      }
    }

    for (final folder in folders) {
      final dir = Directory(folder);
      if (!dir.existsSync()) continue;
      try {
        roots.add(dir.resolveSymbolicLinksSync());
      } on FileSystemException {
        continue;
      }
    }
    for (final folder in folders) {
      final dir = Directory(folder);
      if (dir.existsSync()) walk(dir);
    }
    while (links.isNotEmpty) {
      walk(links.removeLast());
    }
    return (found: found, unsupported: unsupported, dirs: dirs);
  }

  static Map<String, Object?> _named(Map<String, Object?> json) {
    if (json['title'] != null || json['artist'] != null) return json;
    final stem = splitName(fileName(json['path'] as String)).stem;
    final at = stem.indexOf(' - ');
    if (at <= 0 || at + 3 >= stem.length) return json;
    return {...json, 'artist': stem.substring(0, at).trim(), 'title': stem.substring(at + 3).trim()};
  }

  /// Новое и изменённое читает, пропавшее забывает; [all] — перечитать теги всех (правили другой программой).
  Future<int> refresh(List<String> folders, {bool all = false}) {
    // По одному: старый обход, долго читавший теги, затёр бы итог нового
    final run = _refreshed.catchError((Object _) => 0).then((_) => _refresh(folders, all: all));
    _refreshed = run;
    return run;
  }

  Future<int> _refreshed = Future.value(0);

  Future<int> _refresh(List<String> folders, {required bool all}) async {
    final known = {..._away, ..._tracks};
    final (:found, :unsupported, :dirs) = await _scanIn(folders);
    // Переехавший файл (сменили папку музыки, перенесли другой программой) узнаётся по имени, размеру и дате:
    // дата добавления и замер остаются, теги не перечитываются. Двое одинаковых — не угадывать
    final moved = <String>{};
    final left = <(String, int, int), String?>{};
    for (final t in known.values) {
      if (found.containsKey(t.path)) continue;
      final key = (fileName(t.path), t.size, t.modified);
      left[key] = left.containsKey(key) ? null : t.path;
    }
    if (left.isNotEmpty) {
      final arrived = <(String, int, int), String?>{};
      found.forEach((path, stamp) {
        if (known.containsKey(path)) return;
        final key = (fileName(path), stamp.$2, stamp.$1);
        arrived[key] = arrived.containsKey(key) ? null : path;
      });
      arrived.forEach((key, path) {
        final from = left[key];
        if (path == null || from == null) return;
        final was = known[from]!;
        known[path] = Track(
          path: path,
          modified: was.modified,
          size: was.size,
          info: was.info,
          measuredDb: was.measuredDb,
          added: was.addedAt,
        );
        moved.add(from);
      });
    }
    final stale = <String>[];
    found.forEach((path, stamp) {
      final track = known[path];
      if (all || track == null || track.modified != stamp.$1 || track.size != stamp.$2) stale.add(path);
    });

    final enginePath = this.enginePath;
    final read = await Isolate.run(() {
      final engine = Engine.open(enginePath);
      if (engine == null) return <Map<String, Object?>>[];
      return [
        for (final path in stale)
          if (engine.info(path) case final info?)
            Track(path: path, modified: found[path]!.$1, size: found[path]!.$2, info: info).toJson(),
      ];
    });

    // Замеры, закончившиеся за время чтения, — не забыть
    known
      ..addAll(_away)
      ..addAll(_tracks);
    final fresh = {for (final json in read) json['path'] as String: Track.fromJson(_named(json))};
    // «Перечитать все» и файл не менялся, но сейчас не читается (занят, нет прав на миг): прежние данные
    // остаются — иначе он выпадал из библиотеки вместе с замером и датой добавления
    bool kept(String path) {
      final was = known[path];
      return all && was != null && was.modified == found[path]!.$1 && was.size == found[path]!.$2;
    }

    unreadable = [
      for (final path in stale)
        if (!fresh.containsKey(path) && !kept(path)) path,
      ...unsupported,
    ];
    final staleSet = {for (final path in stale) if (!kept(path)) path};
    final next = <String, Track>{};
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final path in found.keys) {
      // Не прочёлся — в библиотеку не попадает; изменённый меряется заново.
      final track = fresh[path] ?? (staleSet.contains(path) ? null : known[path]);
      if (track == null) continue;
      final was = known[path];
      // Не менялся — замер прежний, когда добавлен помнится; новый — сейчас.
      final same = was != null && was.modified == track.modified && was.size == track.size;
      next[path] = Track(
        path: path,
        modified: track.modified,
        size: track.size,
        info: track.info,
        measuredDb: track.measuredDb ?? (same ? was.measuredDb : null),
        // Дата из будущего — обход шёл при убежавших часах: иначе старые треки навсегда стояли бы выше новых
        added: switch (was?.addedAt) {
          final at? when at <= now => at,
          _ => now,
        },
      );
    }
    final before = (_tracks, _away);
    _tracks = next;
    // Папка целиком не дала ни файла (диск отключён, ссылка повисла, точка
    // монтирования пуста) — треки ждут её, с датами и замерами, сколько угодно.
    // Папка жива (или удалена внутри живой), а файла нет — тоже ждёт, но не дольше [keepGone]: в точке монтирования
    // без диска бывает свой файл, и тогда папка «жива», а диск отключён
    final alive = {for (final path in next.keys) folderOf(path)};
    // Папки самой нет, а ближайшая живая выше — внутри папки музыки и с треками: её удалили или
    // переименовали, а не отключили диск — ждёт не вечно. Пустая точка монтирования и пропавшая
    // папка музыки целиком — по-прежнему ждут сколько угодно
    final removed = <String, bool>{};
    bool removedHere(String folder) => removed[folder] ??= () {
      if (Directory(folder).existsSync()) return false;
      var up = folderOf(folder);
      while (up.isNotEmpty && !Directory(up).existsSync()) {
        up = folderOf(up);
      }
      if (!folders.any((root) => up == root || up.startsWith('$root/'))) return false;
      return next.keys.any((t) => t.startsWith('$up/'));
    }();
    _away = {
      for (final MapEntry(key: path, value: track) in known.entries)
        if (!next.containsKey(path) && !moved.contains(path))
          if (!alive.contains(folderOf(path)) && !removedHere(folderOf(path)))
            path: track.goneSince(null)
          else if (track.gone == null)
            path: track.goneSince(now)
          else if (now - track.gone! < keepGone.inMilliseconds)
            path: track,
    };
    this.folders = dirs;
    // Ничего не поменялось — 8 МБ на 30 000 треков не переписываются на каждое событие папки
    if (_dirty || stale.isNotEmpty || moved.isNotEmpty || !_same(before.$1, _tracks) || !_same(before.$2, _away)) {
      await save();
    }
    return stale.length;
  }

  static bool _same(Map<String, Track> a, Map<String, Track> b) {
    if (a.length != b.length) return false;
    for (final MapEntry(:key, :value) in b.entries) {
      final was = a[key];
      if (was == null ||
          was.modified != value.modified ||
          was.size != value.size ||
          was.measuredDb != value.measuredDb ||
          was.addedAt != value.addedAt ||
          was.gone != value.gone) {
        return false;
      }
    }
    return true;
  }

  /// Пропавшие треки — по ним плеер узнаёт, что вернулся извлечённый том ([FolderWatch.follow]).
  Iterable<String> get waiting => _away.keys;

  bool Function() writeGain = () => true;

  static const keepGone = Duration(days: 90);

  /// Как часто проход замера сохраняет память.
  static const saveEvery = Duration(minutes: 1);

  void moved(String from, String to) {
    for (final tracks in [_tracks, _away]) {
      final t = tracks.remove(from);
      if (t == null) continue;
      _dirty = true;
      tracks[to] = Track(
        path: to,
        modified: t.modified,
        size: t.size,
        info: t.info,
        measuredDb: t.measuredDb,
        added: t.added,
        gone: t.gone,
      );
    }
  }

  /// Забыть замеры: все треки замерятся заново, и не замерившиеся тоже попробуют.
  void forgetGains() {
    Map<String, Track> plain(Map<String, Track> tracks) => {
      for (final MapEntry(key: path, value: t) in tracks.entries)
        path: Track(path: path, modified: t.modified, size: t.size, info: t.info, added: t.added, gone: t.gone),
    };
    _tracks = plain(_tracks);
    _away = plain(_away);
    _unmeasurable.clear();
    unawaited(save());
  }

  Future<int>? _sweep;
  bool _sweepAgain = false;

  /// Меряет по одному треки без замера; пока идёт обход, второй не заводится — новые он подберёт сам.
  Future<int> measureMissing() {
    if (_sweep case final running?) {
      _sweepAgain = true;
      return running;
    }
    return _sweep = _measureAll().whenComplete(() => _sweep = null);
  }

  Future<int> _measureAll() async {
    var done = 0;
    // Память — не чаще раза в минуту: library.json на 30 000 треков — 12 МБ, писался целиком в потоке окна
    // каждые 25 замеров (около 7 с). Оборванный проход потеряет минуту замеров, а не их все
    final since = Stopwatch()..start();
    do {
      _sweepAgain = false;
      // Готовые замеры не требуют отдельного Future. Снимок нужен только для оставшейся работы.
      final pending = [
        for (final track in _tracks.values)
          if (track.measuredDb == null || _writeLater.contains(track.path)) track.path,
      ];
      for (final path in pending) {
        if (await measureNow(path)) {
          done++;
          if (since.elapsed >= saveEvery) {
            await save();
            since.reset();
          }
        }
      }
      if (!_sweepAgain && _dirty) await save();
    } while (_sweepAgain);
    return done;
  }

  /// Замерить трек, если не замерен (играющий — вне очереди), и записать поправку в тег, если она расходится больше чем на 0,5 дБ.
  /// CAF, только чтение, телефон — поправка в памяти плеера; файл только что менялся — запись при следующем обходе. `true` — поправка новая.
  Future<bool> measureNow(String path) async {
    final track = _tracks[path];
    if (track == null || _measuring.contains(path) || _unmeasurable.contains(path)) return false;
    if (track.measuredDb != null && !_writeLater.contains(path)) return false;
    _measuring.add(path);
    try {
      final enginePath = this.enginePath;
      final known = track.measuredDb;
      final tagged = track.info.gainDb;
      final write = writeGain();
      final (gain, wrote) = await Isolate.run(() {
        final engine = Engine.open(enginePath);
        if (engine == null) return (null, GainWrite.failed);
        double? gain = known;
        if (gain == null) {
          final m = engine.measure(path);
          gain = m == null ? null : engine.gainDb(m);
        }
        if (gain == null) return (gain, GainWrite.failed);
        if (tagged != null && (tagged - gain).abs() <= 0.5) return (gain, null);
        // Телефон: чужой файл меняется только с разрешения человека — замер
        // в фоне остаётся в памяти плеера (правила Google Play)
        if (Platform.isAndroid || !write) return (gain, null);
        // Подменили за время замера (mv, rsync): поправка не этого файла
        final stat = File(path).statSync();
        if (stat.modified.millisecondsSinceEpoch != track.modified || stat.size != track.size) {
          return (gain, GainWrite.busy);
        }
        return (gain, engine.writeGain(path, gain));
      });
      if (_writeLater.remove(path)) _dirty = true;
      if (gain == null) {
        _unmeasurable.add(path);
        return false;
      }
      final now = _tracks[path];
      if (now == null) return false;
      if (wrote != GainWrite.written && (now.modified != track.modified || now.size != track.size)) return false;
      if (wrote == GainWrite.busy) _writeLater.add(path);
      final stat = wrote == GainWrite.written ? File(path).statSync() : null;
      _dirty = true;
      _tracks[path] = Track(
        path: path,
        modified: stat?.modified.millisecondsSinceEpoch ?? now.modified,
        size: stat?.size ?? now.size,
        info: stat == null ? now.info : TrackInfo.fromJson({...now.toJson(), 'gainDb': gain}),
        measuredDb: gain,
        added: now.addedAt,
      );
      if (known == null) onMeasured?.call(_tracks[path]!);
      return known == null;
    } finally {
      _measuring.remove(path);
    }
  }

  bool _dirty = false;
  bool _saveAgain = false;
  Future<void>? _saving;
  Future<void>? get pendingSave => _saving;

  Future<void> save() {
    _saveAgain = true;
    return _saving ??= _writePending();
  }

  // Запросы за время записи объединяются. Сам по себе замер не запускает запись до saveEvery.
  Future<void> _writePending() async {
    try {
      while (_saveAgain) {
        _saveAgain = false;
        _dirty = false;
        final file = memory;
        final active = _tracks.values.toList(growable: false);
        final away = _away.values.toList(growable: false);
        final later = _writeLater;
        try {
          await Isolate.run(() {
            writeAtomicFrom(file, (out) => _TrackJson(out).write(active, away, later), private: false);
          });
        } on FileSystemException catch (failed) {
          _dirty = true;
          trouble('Библиотека не запомнилась: ${whyNot(failed)}');
        }
      }
    } finally {
      _saving = null;
    }
  }
}

/// Следит за папками музыки, изменилось — через паузу зовёт [onChange]; за каждой отдельно: вложенные Dart на Linux не видит.
/// Слежка — в своём изоляте: имя не в UTF-8 убивает изолят Dart мимо onError (Dart_NewStringFromUTF8),
/// гибнет только он, а этот обходит папки заново и поднимает слежку снова.
class FolderWatch {
  FolderWatch(
    this.onChange, {
    this.settle = const Duration(seconds: 2),
    this.lookFor = const Duration(seconds: 5),
    this.pollEvery = const Duration(minutes: 1),
  });

  final void Function() onChange;

  /// Пауза после последнего изменения: файл успевает докопироваться.
  final Duration settle;

  final Duration lookFor;

  /// Слежка системы не заводится (исчерпан лимит inotify): обход раз в столько, а не каждые [settle] вечно.
  final Duration pollEvery;

  Timer? _polling;

  bool get polling => _polling != null;

  Set<String> _wanted = {};
  SendPort? _helper;
  ReceivePort? _events;
  ReceivePort? _exits;
  bool _spawning = false;
  bool _disposed = false;
  Timer? _timer;
  Timer? _looking;

  /// [missing] — папки и файлы, которых нет (диск отключён, том извлечён): вернувшийся том слежка не покажет —
  /// её подписки стоят на прежней папке под точкой монтирования; их ищут раз в [lookFor] и слежку заводят заново.
  void follow(Iterable<String> folders, {Iterable<String> missing = const []}) {
    _looking?.cancel();
    _looking = null;
    final absent = missing.toList();
    if (absent.isNotEmpty) {
      _looking = Timer.periodic(lookFor, (_) {
        if (!absent.any((f) => FileSystemEntity.typeSync(f) != FileSystemEntityType.notFound)) return;
        _looking?.cancel();
        _looking = null;
        _helper?.send(const <String>[]);
        _poke();
      });
    }
    _wanted = folders.toSet();
    final helper = _helper;
    if (helper != null) return helper.send(_wanted.toList());
    unawaited(_spawn());
  }

  Future<void> _spawn() async {
    if (_spawning || _disposed || _wanted.isEmpty) return;
    _spawning = true;
    final events = _events = ReceivePort();
    final exits = _exits = ReceivePort();
    events.listen((message) {
      if (message is SendPort) {
        _helper = message..send(_wanted.toList());
      } else if (message is String) {
        _fail(message);
      } else {
        _poke();
      }
    });
    exits.listen((_) {
      events.close();
      exits.close();
      _helper = null;
      if (_disposed) return;
      Journal.note('Слежка за папками упала (имя файла не в UTF-8?), поднимается заново');
      // Что изменилось перед гибелью, не дошло — обойти заново; поднять после паузы, не в цикле
      _poke();
      Timer(settle, () => unawaited(_spawn()));
    });
    try {
      await Isolate.spawn(_watchFolders, events.sendPort, onExit: exits.sendPort, errorsAreFatal: true);
    } on Object catch (e) {
      events.close();
      exits.close();
      Journal.note('Слежка за папками не запустилась: $e');
    } finally {
      _spawning = false;
    }
  }

  void _poke() {
    _timer?.cancel();
    _timer = Timer(settle, onChange);
  }

  void _fail(String why) {
    if (_polling != null || _disposed) return;
    Journal.note('Слежка за папками не заводится: $why; обход раз в ${pollEvery.inSeconds} с');
    trouble('Новые файлы в папке музыки замечаются не сразу, а раз в минуту: система не даёт следить ($why)');
    _polling = Timer.periodic(pollEvery, (_) => _poke());
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _looking?.cancel();
    _polling?.cancel();
    _helper?.send(null);
    _helper = null;
    _events?.close();
    _exits?.close();
  }
}

/// Изолят слежки: получает список папок (null — конец), о любом изменении шлёт true.
void _watchFolders(SendPort out) {
  final watching = <String, StreamSubscription<FileSystemEvent>>{};
  final orders = ReceivePort();
  out.send(orders.sendPort);
  orders.listen((message) {
    if (message == null) {
      for (final sub in watching.values) {
        sub.cancel();
      }
      orders.close();
      return;
    }
    final wanted = (message as List).cast<String>().toSet();
    for (final gone in watching.keys.where((f) => !wanted.contains(f)).toList()) {
      watching.remove(gone)?.cancel();
    }
    for (final folder in wanted.where((f) => !watching.containsKey(f))) {
      // Ошибка слежения (папку удалили) — не беда: следующий обход разберётся
      void lost() {
        watching.remove(folder)?.cancel();
        out.send(true);
      }

      // Исчерпан лимит (ENOSPC на подписку): не «изменилось», иначе обход и новая попытка шли бы каждые 2 с вечно
      void failed(Object e) {
        watching.remove(folder)?.cancel();
        out.send(e is FileSystemException ? (e.osError?.message ?? e.message) : '$e');
      }

      try {
        watching[folder] = Directory(folder).watch().listen(
          (event) {
            // Папку удалили: подписка мертва, даже если такую создадут заново
            if (event is FileSystemDeleteEvent && event.path == folder) return lost();
            // Своя копия правки тега (создание, запись, переезд на место): замер пишет её каждую секунду,
            // и пауза до обхода сбрасывалась без конца — правки человека в папке не замечались весь проход
            if (fileName(event.path).startsWith('.pereliv-tmp-')) return;
            out.send(true);
          },
          onError: failed,
          onDone: lost,
        );
      } on FileSystemException catch (e) {
        // Папки нет — следующий обход разберётся; лимит — отдельно
        if (e.osError?.errorCode == 24 || e.osError?.errorCode == 28) failed(e);
        continue;
      } on Object catch (e) {
        // OSError мимо FileSystemException (EMFILE) ронял изолят по кругу
        failed(e);
      }
    }
  });
}

/// Служебные папки Windows на флешке и диске: корзина и метки тома, а не музыка.
const _systemFolders = {r'$RECYCLE.BIN', 'RECYCLER', 'System Volume Information', 'FOUND.000'};
