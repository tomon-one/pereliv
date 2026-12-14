import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dbus/dbus.dart';

import 'library.dart';
import 'playback.dart';
import 'version.dart';
import 'memory.dart';

const busName = 'org.mpris.MediaPlayer2.pereliv';

const mimeTypes = [
  'audio/flac',
  'audio/x-flac',
  'audio/mpeg',
  'audio/mp4',
  'audio/x-m4a',
  'audio/aac',
  'audio/ogg',
  'audio/x-vorbis+ogg',
  'audio/wav',
  'audio/x-wav',
  'audio/opus',
  'audio/x-opus+ogg',
  'audio/aiff',
  'audio/x-aiff',
  'audio/x-caf',
];
const _path = '/org/mpris/MediaPlayer2';
const _root = 'org.mpris.MediaPlayer2';
const _player = 'org.mpris.MediaPlayer2.Player';

/// Номер трека на шине по пути: одинаков при каждом запуске, иначе клиенты путают песни. FNV-1a, 64 бита.
DBusObjectPath trackIdOf(String path) {
  // Целые Dart — 64 бита: умножение переполняется по модулю 2⁶⁴, как надо
  var hash = 0xcbf29ce484222325;
  for (final byte in utf8.encode(path)) {
    hash ^= byte;
    hash *= 0x100000001b3;
  }
  // Беззнаково, двумя половинами: в имени объекта шины минус недопустим
  String half(int v) => v.toRadixString(16).padLeft(8, '0');
  return DBusObjectPath('/ru/pereliv/track/${half(hash >>> 32)}${half(hash & 0xFFFFFFFF)}');
}

/// Путь из file-адреса OpenUri: хозяин пуст или localhost; «?» и «#» — часть имени
/// (запускатели шлют их неэкранированными); байты не в UTF-8 — null (такое имя Dart не откроет).
String? filePathOf(String uri) {
  final m = RegExp(r'^file://([^/]*)(/.*)$', caseSensitive: false).firstMatch(uri);
  if (m == null || (m[1]!.isNotEmpty && m[1]!.toLowerCase() != 'localhost')) return null;
  final raw = utf8.encode(m[2]!);
  final bytes = <int>[];
  for (var i = 0; i < raw.length; i++) {
    final pair = raw[i] == 0x25 && i + 2 < raw.length ? String.fromCharCodes(raw, i + 1, i + 3) : '';
    final hex = RegExp(r'^[0-9a-fA-F]{2}$').hasMatch(pair) ? int.parse(pair, radix: 16) : null;
    if (hex != null) {
      bytes.add(hex);
      i += 2;
    } else {
      bytes.add(raw[i]);
    }
  }
  try {
    return utf8.decode(bytes);
  } on FormatException {
    return null;
  }
}

const busWait = Duration(seconds: 2);
const artWait = Duration(seconds: 2);

class Mpris extends DBusObject {
  Mpris._(this.playback, this._bus, this._art) : super(DBusObjectPath(_path)) {
    playback.addListener(_changed);
    playback.volume.addListener(_changed);
  }

  final Playback playback;
  final DBusClient _bus;

  final Future<String?> Function(Track) _art;

  void Function(List<String> paths)? onOpen;

  String? _artUrl;
  String? _shownPath;
  bool _announced = false;
  bool? _shownPlaying;
  String? _shownRepeat;
  bool? _shownShuffle;
  double? _shownVolume;

  static Future<Mpris?> start(
    Playback playback, {
    required Future<String?> Function(Track) art,
    DBusClient? bus,
  }) async {
    if (!Platform.isLinux) return null;
    final client = bus ?? DBusClient.session();
    final mpris = Mpris._(playback, client, art);
    try {
      // Обложка — до имени на шине: карточка читает метаданные один раз, как только плеер виден,
      // а на паузе второго сигнала может и не быть
      await mpris._coverFirst();
      // Шина приняла соединение и молчит — плеер не ждёт её до первого кадра
      await client.registerObject(mpris).timeout(busWait);
      final reply = await client.requestName(busName, flags: {DBusRequestNameFlag.doNotQueue}).timeout(busWait);
      if (reply != DBusRequestNameReply.primaryOwner && reply != DBusRequestNameReply.alreadyOwner) {
        await mpris.close();
        return null;
      }
    } on Object {
      unawaited(mpris.close());
      return null;
    }
    mpris._changed();
    return mpris;
  }

  Future<void> close() async {
    playback.removeListener(_changed);
    playback.volume.removeListener(_changed);
    _arrivedTimer?.cancel();
    await _bus.close();
  }

  Map<String, DBusValue> get _metadata {
    final track = playback.current;
    if (track == null) return {'mpris:trackid': DBusObjectPath('/org/mpris/MediaPlayer2/TrackList/NoTrack')};
    final info = track.info;
    // NUL в теге dbus-daemon считает нарушением и рвёт соединение: MPRIS пропадал до перезапуска
    String clean(String text) => text.replaceAll('\u0000', '');
    return {
      'mpris:trackid': trackIdOf(track.path),
      if (info.seconds case final s? when s > 0) 'mpris:length': DBusInt64((s * 1e6).round()),
      'xesam:title': DBusString(clean(track.title)),
      if (info.artist case final a?) 'xesam:artist': DBusArray.string([clean(a)]),
      if (info.album case final a?) 'xesam:album': DBusString(clean(a)),
      if (info.albumArtist case final a?) 'xesam:albumArtist': DBusArray.string([clean(a)]),
      if (info.genre case final g?) 'xesam:genre': DBusArray.string([clean(g)]),
      'xesam:url': DBusString(Uri.file(track.path).toString()),
      if (_artUrl case final art?) 'mpris:artUrl': DBusString(art),
    };
  }

  // Выхода звука нет — не «играет»: рабочий стол показывает паузу, пока звук не вернётся
  bool get _sounding => playback.playing && !playback.outputLost;

  /// Обложка трека, с которого плеер продолжил: имя на шине ещё не занято, а карточка
  /// спросит метаданные сразу — без этой подготовки название уходило без обложки.
  Future<void> _coverFirst() async {
    final track = playback.current;
    if (track == null) return;
    _shownPath = track.shownKey;
    try {
      if (await _art(track).timeout(artWait) case final art?) _artUrl = Uri.file(art).toString();
    } on Object {
      // Обложки нет или она не поспела — Metadata уйдёт без неё, как и раньше
    }
  }

  String get _status => playback.current == null ? 'Stopped' : (_sounding ? 'Playing' : 'Paused');

  String get _loop => switch (playback.repeat) {
    Repeat.off => 'None',
    Repeat.all => 'Playlist',
    Repeat.one => 'Track',
  };

  Future<void> _changed() async {
    final track = playback.current;
    // Не только путь: правка тегов или обложки играющего трека шлёт новые Metadata
    final newTrack = track?.shownKey != _shownPath;
    // Трек, с которого продолжили, назван до запуска — первый сигнал всё равно несёт Metadata
    final meta = newTrack || !_announced;
    if (newTrack) {
      _shownPath = track?.shownKey;
      _artUrl = null;
      if (track != null) {
        final art = await _art(track);
        // Пока обложка писалась, трек мог смениться — тогда это уже не его
        if (playback.current?.shownKey != track.shownKey) return;
        if (art != null) _artUrl = Uri.file(art).toString();
      }
    }
    final playing = _sounding;
    final repeat = _loop;
    final shuffle = playback.shuffle;
    final volume = playback.slider;
    // GNOME и Plasma читают Can* один раз: без сигнала первый пустой запуск оставлял кнопки серыми навсегда
    final can = _can;
    final canChanged = can.entries.any((e) => _shownCan?[e.key] != e.value);
    if (!meta &&
        !canChanged &&
        playing == _shownPlaying &&
        repeat == _shownRepeat &&
        shuffle == _shownShuffle &&
        volume == _shownVolume) {
      return;
    }
    _announced = true;
    _shownPlaying = playing;
    _shownRepeat = repeat;
    _shownShuffle = shuffle;
    _shownVolume = volume;
    _shownCan = can;
    // Всё одним сигналом: порознь клиенты видели новое название со старой длиной
    await emitPropertiesChanged(
      _player,
      changedProperties: {
        if (meta) 'Metadata': DBusDict.stringVariant(_metadata),
        'PlaybackStatus': DBusString(_status),
        'LoopStatus': DBusString(repeat),
        'Shuffle': DBusBoolean(shuffle),
        'Volume': DBusDouble(volume),
        if (canChanged) for (final e in can.entries) e.key: DBusBoolean(e.value),
      },
    );
  }

  Map<String, bool>? _shownCan;

  Map<String, bool> get _can => {
    'CanGoNext': playback.queue.isNotEmpty,
    'CanGoPrevious': playback.current != null,
    'CanPlay': playback.queue.isNotEmpty,
    'CanPause': playback.current != null,
    'CanSeek': playback.current != null,
  };

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall methodCall) async {
    // Чужой тип аргумента или лишний символ в адресе — ответ ошибкой, а не молчание до таймаута клиента
    try {
      return _handle(methodCall);
    } on Object {
      return DBusMethodErrorResponse.invalidArgs();
    }
  }

  DBusMethodResponse _handle(DBusMethodCall methodCall) {
    final call = methodCall;
    if (call.interface == _root) {
      return DBusMethodSuccessResponse();
    }
    if (call.interface != _player) return DBusMethodErrorResponse.unknownInterface();
    switch (call.name) {
      case 'Next':
        playback.next();
      case 'Previous':
        playback.previous();
      case 'Pause' || 'Stop':
        if (playback.playing) playback.togglePause();
      case 'Play':
        if (!playback.playing) playback.togglePause();
      case 'PlayPause':
        playback.togglePause();
      case 'Seek':
        final offset = (call.values.first as DBusInt64).value / 1e6;
        _seekTo(playback.position + offset);
      case 'SetPosition':
        final track = playback.current;
        final id = call.values.first as DBusObjectPath;
        // Чужой трек — команда устарела; место меньше нуля или за концом — тоже (это не Seek)
        final at = (call.values[1] as DBusInt64).value / 1e6;
        final length = track?.info.seconds;
        if (track != null && id == trackIdOf(track.path) && at >= 0 && (length == null || at <= length)) {
          _seekTo(at);
        }
      case 'OpenUri':
        final path = filePathOf((call.values.first as DBusString).value);
        if (path == null) return DBusMethodErrorResponse.invalidArgs();
        // Несколько файлов запускатель присылает по одному, подряд: собрать и открыть разом, с первого
        _arrived.add(path);
        _arrivedTimer ??= Timer(const Duration(milliseconds: 250), () {
          final paths = [..._arrived];
          _arrived.clear();
          _arrivedTimer = null;
          onOpen?.call(paths);
        });
      default:
        return DBusMethodErrorResponse.unknownMethod();
    }
    return DBusMethodSuccessResponse();
  }

  final _arrived = <String>[];
  Timer? _arrivedTimer;

  void _seekTo(double seconds) {
    final length = playback.current?.info.seconds;
    if (seconds < 0) seconds = 0;
    // За концом — дальше, как просит спецификация
    if (length != null && seconds >= length) {
      playback.next();
      return;
    }
    playback.seek(seconds);
    emitSignal(_player, 'Seeked', [DBusInt64((seconds * 1e6).round())]);
  }

  Map<String, DBusValue> _properties(String interface) => switch (interface) {
    _root => {
      'CanQuit': const DBusBoolean(false),
      'CanRaise': const DBusBoolean(false),
      'HasTrackList': const DBusBoolean(false),
      'Identity': DBusString(appTitle),
      'DesktopEntry': const DBusString('ru.pereliv.pereliv'),
      'SupportedUriSchemes': DBusArray.string(['file']),
      'SupportedMimeTypes': DBusArray.string(mimeTypes),
    },
    _player => {
      'PlaybackStatus': DBusString(_status),
      'LoopStatus': DBusString(_loop),
      'Rate': const DBusDouble(1),
      'Shuffle': DBusBoolean(playback.shuffle),
      'Metadata': DBusDict.stringVariant(_metadata),
      'Volume': DBusDouble(playback.slider),
      'Position': DBusInt64((playback.position * 1e6).round()),
      'MinimumRate': const DBusDouble(1),
      'MaximumRate': const DBusDouble(1),
      for (final e in _can.entries) e.key: DBusBoolean(e.value),
      'CanControl': const DBusBoolean(true),
    },
    _ => {},
  };

  @override
  Future<DBusMethodResponse> getProperty(String interface, String name) async {
    final value = _properties(interface)[name];
    if (value == null) return DBusMethodErrorResponse.unknownProperty();
    return DBusGetPropertyResponse(value);
  }

  @override
  Future<DBusMethodResponse> getAllProperties(String interface) async =>
      DBusGetAllPropertiesResponse(_properties(interface));

  @override
  Future<DBusMethodResponse> setProperty(String interface, String name, DBusValue value) async {
    if (interface != _player) return DBusMethodErrorResponse.unknownProperty();
    switch (name) {
      case 'Volume':
        final volume = (value as DBusDouble).value;
        // NaN clamp пропускает как «больше верхней границы»: громкость стала бы полной
        if (volume.isNaN) return DBusMethodErrorResponse.invalidArgs();
        playback.slider = volume;
      case 'LoopStatus':
        playback.repeat = switch ((value as DBusString).value) {
          'Playlist' => Repeat.all,
          'Track' => Repeat.one,
          _ => Repeat.off,
        };
      case 'Shuffle':
        playback.shuffle = (value as DBusBoolean).value;
      case 'Rate':
        break;
      default:
        return DBusMethodErrorResponse.propertyReadOnly();
    }
    return DBusMethodSuccessResponse();
  }
}

Future<String?> coverFile(Directory dir, Track track, Future<Uint8List?> Function(String) cover) async {
  // Флажку «есть обложка» не верить: он бывает устаревшим, а «обложки нет» помнят миниатюры
  // С датой файла: сменили обложку — старая картинка не подставится
  final name = '${trackIdOf(track.path).value.split('/').last}-${track.modified}';
  final file = File('${dir.path}/$name.img');
  if (file.existsSync()) return file.path;
  final bytes = await cover(track.path);
  if (bytes == null) return null;
  writeAtomic(file, bytes, durable: false);
  return file.path;
}
