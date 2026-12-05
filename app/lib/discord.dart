import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'catalog.dart';
import 'library.dart';
import 'playback.dart';
import 'upload.dart';
import 'memory.dart';
import 'journal.dart';

const discordAppId = '1538052666507264050';

/// Discord принимает пять обновлений за 20 с, лишние молча выбрасывает: держится последнее.
const minSendGap = Duration(seconds: 4);

const retryAfter = Duration(seconds: 6);

List<String> discordSockets(Map<String, String> env) {
  final base = env['XDG_RUNTIME_DIR'] ?? env['TMPDIR'] ?? env['TMP'] ?? env['TEMP'] ?? '/tmp';
  return [
    for (var n = 0; n < 10; n++) ...[
      '$base/discord-ipc-$n',
      '$base/app/com.discordapp.Discord/discord-ipc-$n',
      '$base/snap.discord/discord-ipc-$n',
    ],
  ];
}

Uint8List encodeFrame(int op, Object? body) {
  final payload = utf8.encode(jsonEncode(body));
  final head = ByteData(8)
    ..setUint32(0, op, Endian.little)
    ..setUint32(4, payload.length, Endian.little);
  return Uint8List.fromList([...head.buffer.asUint8List(), ...payload]);
}

/// Картинка сердечка в Discord (Rich Presence → Art Assets, имя `heart`).
const heartImage = 'heart';

Map<String, Object?>? activityOf(
  Playback playback, {
  String? icon,
  String? small,
  String? smallText,
  required int nowMs,
}) {
  final track = playback.current;
  if (track == null) return null;
  String clip(String s) => s.length <= 128 ? s : '${s.substring(0, 127)}…';
  final artist = clip(track.info.artist ?? '');
  final album = clip(track.info.album ?? '');
  final paused = !playback.playing;
  final activity = <String, Object?>{
    'type': 2,
    'details': clip(track.title).padRight(2), // Discord требует хотя бы два знака
    'state': paused ? clip(artist.isEmpty ? '⏸ На паузе' : '⏸ На паузе · $artist') : (artist.isEmpty ? '—' : artist),
  };
  if (icon != null) {
    activity['assets'] = {
      'large_image': icon,
      if (album.isNotEmpty) 'large_text': album,
      'small_image': ?small,
      if (small != null && smallText != null) 'small_text': smallText,
    };
  }
  // На паузе полосы нет — иначе она бы бежала
  final length = track.info.seconds;
  if (!paused && length != null && length > 0 && playback.position <= length) {
    final start = nowMs - (playback.position * 1000).round();
    activity['timestamps'] = {'start': start, 'end': start + (length * 1000).round()};
  }
  return activity;
}

/// Что уходит в Discord (`discord.json`, только владельцу файла: там ключ Imgur).
class DiscordSettings extends ChangeNotifier {
  DiscordSettings(this.memory);

  final File memory;

  bool show = true;

  /// Согласие: до ответа карточка не уходит; у кого память Discord уже есть — считается ответившим.
  bool asked = false;

  /// Свои обложки: копия уходит в открытое хранилище — только по согласию.
  bool covers = false;
  CoverHost host = CoverHost.litterbox;

  String imgurKey = '';

  String customImage = '';

  bool appIcon = true;

  bool heart = true;

  bool hideOnPause = false;

  void load() {
    try {
      final j = jsonDecode(memory.readAsStringSync()) as Map<String, Object?>;
      // Поле не того типа не сбрасывает остальные (ключ Imgur в их числе)
      T field<T>(String name, T fallback) => j[name] is T ? j[name] as T : fallback;
      show = field('show', show);
      asked = field('asked', j.containsKey('show'));
      covers = field('covers', covers);
      host = CoverHost.values.asNameMap()[j['host']] ?? host;
      imgurKey = field('imgurKey', imgurKey);
      customImage = field('customImage', customImage);
      appIcon = field('appIcon', appIcon);
      heart = field('heart', heart);
      hideOnPause = field('hideOnPause', hideOnPause);
    } on Object {
      // Нет памяти или испорчена — как по умолчанию
    }
  }

  void update(void Function(DiscordSettings s) change) {
    change(this);
    // Ключ Imgur — только владельцу
    final failed = saveJson(memory, private: true, {
      'show': show,
      'asked': asked,
      'covers': covers,
      'host': host.name,
      'imgurKey': imgurKey,
      'customImage': customImage,
      'appIcon': appIcon,
      'heart': heart,
      'hideOnPause': hideOnPause,
    });
    if (failed != null) trouble('Настройки Discord не запомнились: ${failed.message}');
    notifyListeners();
  }

  /// Сброс: как после установки (карточка снова спросит согласия), ключ Imgur тоже забыт.
  void reset() => update((s) {
    s.show = true;
    s.asked = false;
    s.covers = false;
    s.host = CoverHost.litterbox;
    s.imgurKey = '';
    s.customImage = '';
    s.appIcon = true;
    s.heart = true;
    s.hideOnPause = false;
  });

  String? get customImageUrl {
    final uri = Uri.tryParse(customImage.trim());
    return uri != null && uri.scheme == 'https' && uri.host.isNotEmpty ? customImage.trim() : null;
  }
}

/// Обложки для Discord и память ссылок (`discord-covers.json`): сперва из каталога (уходят только исполнитель и название), иначе уменьшенная копия своей в открытом хранилище.
/// Litterbox держит три дня — за пару часов до срока копия кладётся заново.
class CoverShare extends ChangeNotifier {
  CoverShare(this.memory, {required this.settings, required this.coverOf, this.upload = uploadCover, this.catalog});

  final File memory;
  final DiscordSettings settings;

  final Future<Uint8List?> Function(Track track) coverOf;
  final Future<String?> Function(Uint8List jpeg, CoverHost host, {String? imgurKey}) upload;

  final Future<String?> Function(Track track)? catalog;

  static const catalogRetry = Duration(days: 7);

  final _links = <String, ({String url, String host, DateTime at})>{};

  /// Что кладётся сейчас: второй просящий ждёт ту же отправку.
  final _busy = <String, Future<void>>{};

  static String _key(Track t) => '${t.path}|${t.modified}';

  static String _catalogKey(Track t) =>
      'catalog|${(t.info.artist ?? '').toLowerCase()}|${(t.info.album ?? t.title).toLowerCase()}';

  void load() {
    try {
      final j = jsonDecode(memory.readAsStringSync()) as Map<String, Object?>;
      final now = DateTime.now();
      // Чужая запись (поле «format», испорченная ссылка) — пропустить её одну, а не забыть все ссылки
      for (final MapEntry(:key, :value) in j.entries) {
        if (value case {'url': final String url, 'host': final String host, 'at': final String at}) {
          final when = DateTime.tryParse(at)?.toLocal();
          if (when == null) continue;
          // Метка из будущего (часы убегали) продлила бы жизнь ссылки
          _links[key] = (url: url, host: host, at: when.isAfter(now) ? now : when);
        }
      }
    } on Object {
      _links.clear();
    }
  }

  String? urlFor(Track track, {DateTime? now}) {
    final found = _links[_catalogKey(track)]?.url;
    if (found != null && found.isNotEmpty) return found;
    final link = _links[_key(track)];
    if (link == null || link.host != settings.host.name) return null;
    final life = settings.host.lifetime;
    if (life != null && (now ?? DateTime.now()).isAfter(link.at.add(life - const Duration(hours: 2)))) return null;
    return link.url;
  }

  Future<void> ensure(Track track) {
    final key = _key(track);
    // Сеть выключена — промах не запоминается: после включения каталог спросится
    if (!Net.on || !settings.covers || urlFor(track) != null) return Future.value();
    if (!track.info.hasCover && !_askCatalog(track)) return Future.value();
    return _busy[key] ??= _put(track).whenComplete(() {
      // Не «=> remove»: remove вернул бы это же ожидание, и оно ждало бы само себя
      _busy.remove(key);
    });
  }

  bool _askCatalog(Track track) {
    if (catalog == null) return false;
    final miss = _links[_catalogKey(track)];
    return miss == null || DateTime.now().isAfter(miss.at.add(catalogRetry));
  }

  Future<void> _put(Track track) async {
    if (_askCatalog(track)) {
      final url = await catalog!(track);
      // Промах тоже помнится: каталог не спрашивается на каждом треке заново
      _links[_catalogKey(track)] = (url: url ?? '', host: 'catalog', at: DateTime.now());
      _save();
      if (url != null) {
        notifyListeners();
        return;
      }
    }
    if (!track.info.hasCover) return;
    final jpeg = await coverOf(track);
    if (jpeg == null) return;
    final host = settings.host;
    final url = await upload(jpeg, host, imgurKey: settings.imgurKey);
    if (url == null) return;
    _links[_key(track)] = (url: url, host: host.name, at: DateTime.now());
    _save();
    notifyListeners();
  }

  void _save() {
    final failed = saveJson(memory, {
      for (final MapEntry(:key, :value) in _links.entries)
        key: {'url': value.url, 'host': value.host, 'at': value.at.toUtc().toIso8601String()},
    });
    if (failed != null) trouble('Ссылки обложек для Discord не запомнились: ${failed.message}');
  }
}

class Discord {
  Discord(
    this.playback, {
    Map<String, String>? environment,
    this.icon,
    this.settings,
    this.share,
    this.isFavorite,
    this.pauseHide = const Duration(seconds: 10),
    this.retry = retryAfter,
  }) : _sockets = discordSockets(environment ?? Platform.environment) {
    playback.addListener(_changed);
    settings?.addListener(_changed);
    share?.addListener(_changed);
    _connect();
  }

  final Playback playback;

  String? icon;

  final DiscordSettings? settings;
  final CoverShare? share;
  final bool Function(String path)? isFavorite;

  /// Короткая пауза не мигает: карточка убирается не сразу.
  final Duration pauseHide;

  /// Через сколько звонить снова, когда связи нет.
  final Duration retry;

  DateTime? _pausedAt;
  Timer? _hideLater;

  @visibleForTesting
  ({String? large, String? small, String? smallText}) imagesFor(Track track) {
    final s = settings;
    String? large = icon;
    if (s != null && s.covers) {
      unawaited(share?.ensure(track));
      large = share?.urlFor(track) ?? (track.info.hasCover ? null : s.customImageUrl) ?? icon;
    } else if (s != null && !track.info.hasCover && s.customImageUrl != null) {
      large = s.customImageUrl;
    }
    if ((s?.heart ?? true) && (isFavorite?.call(track.path) ?? false)) {
      return (large: large, small: heartImage, smallText: 'В избранном');
    }
    if ((s?.appIcon ?? true) && icon != null && large != icon) {
      return (large: large, small: icon, smallText: 'Перелив');
    }
    return (large: large, small: null, smallText: null);
  }

  final List<String> _sockets;
  Socket? _socket;
  bool _ready = false;
  bool _closed = false;
  final _incoming = BytesBuilder();
  Timer? _retry;
  Timer? _later;
  /// По ходу времени, а не по часам: часы назад растягивали паузу на свой шаг. null — ещё не слали.
  Duration? _lastSent;
  final _clock = Stopwatch()..start();
  int _nonce = 0;
  DateTime _pingsFrom = DateTime.fromMillisecondsSinceEpoch(0);
  int _pings = 0;

  bool get connected => _ready;

  /// Пора спросить согласие: Discord на связи, трек есть (окно — HomeScreen).
  final consent = ValueNotifier<bool>(false);

  Future<void> _connect() async {
    if (_closed || _socket != null) return;
    for (final path in _sockets) {
      if (FileSystemEntity.typeSync(path) == FileSystemEntityType.notFound) continue;
      try {
        final socket = await Socket.connect(InternetAddress(path, type: InternetAddressType.unix), 0);
        _socket = socket;
        socket.listen(_read, onDone: () => _lost(socket), onError: (Object _) => _lost(socket), cancelOnError: true);
        socket.add(encodeFrame(0, {'v': 1, 'client_id': discordAppId}));
        return;
      } on SocketException {
        continue;
      }
    }
    _retry?.cancel();
    _retry = Timer(retry, _connect);
  }

  /// Больше кадра Discord не шлёт (карточка — сотни байт); длиннее — чужой или сломанный сокет.
  static const maxFrame = 64 * 1024;

  void _read(Uint8List data) {
    _incoming.add(data);
    var bytes = _incoming.toBytes();
    while (bytes.length >= 8) {
      final head = ByteData.sublistView(bytes, 0, 8);
      final op = head.getUint32(0, Endian.little);
      final len = head.getUint32(4, Endian.little);
      if (len > maxFrame) {
        _lost();
        return;
      }
      if (bytes.length < 8 + len) break;
      final body = utf8.decode(bytes.sublist(8, 8 + len), allowMalformed: true);
      bytes = bytes.sublist(8 + len);
      switch (op) {
        case 1 when !_ready:
          _ready = true;
          _send(now: true);
        case 2:
          _lost();
          return;
        case 3:
          // PING → PONG с тем же телом, иначе карточка пропадёт. Поток PING — не Discord: ответы копились бы в памяти
          final now = DateTime.now();
          if (now.difference(_pingsFrom) > const Duration(seconds: 1)) {
            _pingsFrom = now;
            _pings = 0;
          }
          if (++_pings > 10) {
            _lost();
            return;
          }
          final Object? ping;
          try {
            ping = jsonDecode(body);
          } on FormatException {
            _lost();
            return;
          }
          _socket?.add(encodeFrame(4, ping));
      }
    }
    _incoming.clear();
    _incoming.add(bytes);
  }

  /// [from] — сокет, чей onDone пришёл: после destroy() он приходит ещё раз, второй круг не заводится.
  void _lost([Socket? from]) {
    if (from != null && from != _socket) return;
    _socket?.destroy();
    _socket = null;
    _ready = false;
    _incoming.clear();
    _retry?.cancel();
    if (!_closed) _retry = Timer(retry, _connect);
  }

  void _changed() {
    final paused = playback.current != null && !playback.playing;
    if (!paused) {
      _pausedAt = null;
      _hideLater?.cancel();
      _hideLater = null;
    } else {
      _pausedAt ??= DateTime.now();
      if ((settings?.hideOnPause ?? false) && _hideLater == null) {
        _hideLater = Timer(pauseHide, () => _send(now: true));
      }
    }
    _send();
  }

  bool get _hidden {
    final at = _pausedAt;
    return (settings?.hideOnPause ?? false) && at != null && DateTime.now().difference(at) >= pauseHide;
  }

  void refresh() => _send();

  /// Отправить карточку сейчас или, если только что отправляли, — позже
  /// (последнюю).
  void _send({bool now = false}) {
    if (!_ready || _closed) return;
    final wait = _lastSent == null ? Duration.zero : minSendGap - (_clock.elapsed - _lastSent!);
    if (!now && wait > Duration.zero) {
      _later ??= Timer(wait, () {
        _later = null;
        _send(now: true);
      });
      return;
    }
    _later?.cancel();
    _later = null;
    _lastSent = _clock.elapsed;
    final track = playback.current;
    final s = settings;
    if (s != null && !s.asked && track != null) consent.value = true;
    // Карточки нет — и в каталог с хранилищем обложек ничего не уходит
    final showing = Net.on && (s?.show ?? true) && (s?.asked ?? true) && !_hidden;
    final images = track == null || !showing ? null : imagesFor(track);
    final activity = showing
        ? activityOf(
            playback,
            icon: images?.large,
            small: images?.small,
            smallText: images?.smallText,
            nowMs: DateTime.now().millisecondsSinceEpoch,
          )
        : null;
    _socket?.add(_activityFrame(activity, '${++_nonce}'));
  }

  Uint8List _activityFrame(Map<String, Object?>? activity, String nonce) => encodeFrame(1, {
    'cmd': 'SET_ACTIVITY',
    'args': {'pid': pid, 'activity': activity},
    'nonce': nonce,
  });

  Future<void> close() async {
    _closed = true;
    playback.removeListener(_changed);
    settings?.removeListener(_changed);
    share?.removeListener(_changed);
    _retry?.cancel();
    _later?.cancel();
    _hideLater?.cancel();
    final socket = _socket;
    _socket = null;
    if (socket != null) {
      socket.add(_activityFrame(null, 'bye'));
      await socket.flush();
      socket.destroy();
    }
  }
}

/// Значок из памяти, иначе из сети один раз; в памяти — номер приложения: сменится — спросится заново.
Future<String?> rememberedIcon(
  File memory,
  String appId, {
  Future<String?> Function(String) fetch = discordIcon,
}) async {
  try {
    final saved = memory.readAsLinesSync();
    if (saved.length == 2 && saved[0] == appId && saved[1].isNotEmpty) return saved[1];
  } on FileSystemException {
    // Памяти ещё нет
  }
  final url = await fetch(appId);
  if (url != null) {
    try {
      writeAtomic(memory, utf8.encode('$appId\n$url'));
    } on FileSystemException {
      // Не запомнилось — в следующий раз спросится снова
    }
  }
  return url;
}

Future<String?> discordIcon(String appId, {Future<String?> Function(Uri) get = fetchText}) async {
  final body = await get(Uri.https('discord.com', '/api/v10/applications/$appId/rpc'));
  if (body == null) return null;
  try {
    final data = jsonDecode(body);
    final icon = data is Map ? data['icon'] : null;
    if (icon is! String || icon.isEmpty) return null;
    return 'https://cdn.discordapp.com/app-icons/$appId/$icon.png?size=512';
  } on Object {
    return null;
  }
}

/// Обложка альбома из каталогов (Apple, Deezer): ссылка на их картинку, своё никуда не уходит.
Future<String?> catalogCover(Track track, {Future<String?> Function(Uri) get = fetchText}) async {
  final artist = track.info.artist?.trim() ?? '';
  if (artist.isEmpty) return null;
  return pickCover(track, await searchCatalogs('${firstArtist(artist)} ${_bare(track.title)}', get: get));
}

/// Запись того же исполнителя с тем же альбомом, иначе с той же песней.
@visibleForTesting
String? pickCover(Track track, List<Found> found) {
  final artist = _plain(firstArtist(track.info.artist ?? ''));
  final album = _plain(_bare(track.info.album ?? ''));
  final title = _plain(_bare(track.title));
  bool near(String a, String b) => a.isNotEmpty && b.isNotEmpty && (a.contains(b) || b.contains(a));
  final fits = [
    for (final f in found)
      if (f.cover != null && near(_plain(f.artist), artist)) f,
  ];
  final pick =
      fits.where((f) => near(_plain(_bare(f.album ?? '')), album)).firstOrNull ??
      fits.where((f) => near(_plain(_bare(f.title)), title)).firstOrNull;
  // Apple отдаёт любой размер по адресу — для карточки хватит 512
  return pick?.cover?.replaceFirst('1000x1000bb', '512x512bb');
}

/// «дора;МЭЙБИ БЭЙБИ», «Alex C. feat. Yass» — первый исполнитель.
String firstArtist(String artist) =>
    artist.split(RegExp(r';|,|&| feat\.? | ft\.? ', caseSensitive: false)).first.trim();

String _bare(String s) => s.replaceAll(RegExp(r'\s*[(\[][^)\]]*[)\]]'), '').trim();

String _plain(String s) => s.toLowerCase().replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '');
