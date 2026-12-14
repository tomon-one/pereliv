import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class Net {
  static bool on = true;

  static bool apple = true;

  static bool shops = false;

  /// Прокси «http://адрес:порт»; пусто — как в системе (http_proxy, https_proxy).
  static String proxy = '';
}

/// Сеть плеера (Dart) ходит только через HTTP-прокси: SOCKS и https:// — отказ.
String? proxyTrouble(String text, {bool field = true}) {
  final t = text.trim();
  if (t.isEmpty) return null;
  final uri = Uri.tryParse(t.contains('://') ? t : 'http://$t');
  if (uri == null || uri.host.isEmpty) return 'Не похоже на адрес: нужно «http://адрес:порт»';
  if (uri.scheme != 'http') return 'Прокси «${uri.scheme}» не поддерживается — только http://';
  if (field && uri.userInfo.isNotEmpty) return 'Прокси со входом не поддерживается — адрес без логина и пароля';
  if (!uri.hasPort) return 'Нужен порт: «http://${uri.host}:порт»';
  return null;
}

String proxyFor(Uri uri, {Map<String, String>? environment}) {
  final t = Net.proxy.trim();
  if (t.isEmpty || proxyTrouble(t) != null) {
    final env = environment ?? Platform.environment;
    // Из окружения — те же правила, что в поле: SOCKS не притворяется HTTP-прокси.
    // Смотрится то, что Dart и возьмёт для этого адреса; all_proxy Dart не читает —
    // он важен, только когда своего для схемы нет (иначе запрос ушёл бы мимо прокси)
    final own = uri.scheme == 'https' ? const ['https_proxy', 'HTTPS_PROXY'] : const ['http_proxy', 'HTTP_PROXY'];
    final name = own.firstWhere((n) => (env[n] ?? '').isNotEmpty,
        orElse: () => const ['all_proxy', 'ALL_PROXY'].firstWhere((n) => (env[n] ?? '').isNotEmpty, orElse: () => ''));
    if (name.isNotEmpty) {
      final value = env[name]!;
      final why = proxyTrouble(value, field: false);
      if (why != null) throw HttpException('$name: $why');
      if (name.startsWith(RegExp('all', caseSensitive: false))) {
        final p = Uri.parse(value.contains('://') ? value : 'http://$value');
        return HttpClient.findProxyFromEnvironment(uri, environment: {...env, 'http_proxy': '${p.host}:${p.port}', 'https_proxy': '${p.host}:${p.port}'});
      }
    }
    return HttpClient.findProxyFromEnvironment(uri, environment: env);
  }
  final p = Uri.parse(t.contains('://') ? t : 'http://$t');
  return 'PROXY ${p.host}:${p.port}';
}

class NetOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => super.createHttpClient(context)..findProxy = proxyFor;
}

class Found {
  const Found({
    required this.source,
    required this.title,
    required this.artist,
    this.album,
    this.year,
    this.cover,
    this.thumb,
    this.albumId,
    this.seconds,
    this.page,
  });

  final String source;
  final String title;
  final String artist;
  final String? album;
  final String? year;

  final String? cover;

  final String? thumb;

  /// Альбом Deezer: год у него — отдельным запросом.
  final int? albumId;

  final int? seconds;

  final String? page;

  bool get isRemix => remixWord.hasMatch(title);

  Found withYear(String? year) => Found(
    source: source,
    title: title,
    artist: artist,
    album: album,
    year: year,
    cover: cover,
    thumb: thumb,
    albumId: albumId,
    seconds: seconds,
    page: page,
  );
}

final remixWord = RegExp(r'\b(remix|mix|edit|rework|bootleg|live|cover|sped up|slowed)\b', caseSensitive: false);

/// Запись с этим названием и исполнителем; переделки не берутся.
Found? catalogMatch(String title, String artistText, List<Found> among) {
  for (final f in among) {
    if (f.isRemix) continue;
    if (_share(f.title, title) >= 0.7 && _share(f.artist, artistText) >= 0.5) return f;
  }
  return null;
}

Set<String> _words(String text) => {
  for (final w in text.toLowerCase().split(RegExp(r'[^\p{L}\p{N}]+', unicode: true)))
    if (w.length > 1 && !const {'feat', 'ft', 'the', 'official', 'video', 'audio', 'lyrics'}.contains(w)) w,
};

double _share(String want, String got) {
  final w = _words(want);
  if (w.isEmpty) return 0;
  final g = _words(got);
  return w.where(g.contains).length / w.length;
}

/// Поле нужного вида или null: одна чужая запись в ответе не должна обнулять весь список.
T? _as<T>(Object? v) => v is T ? v : null;

List<Found> parseApple(String body) {
  final results = _as<List>(_as<Map>(jsonDecode(body))?['results']) ?? const [];
  return [
    for (final r in results.whereType<Map>())
      if (_as<String>(r['trackName']) case final title?)
        if (_as<String>(r['artistName']) case final artist?)
          Found(
            source: 'Apple Music',
            title: title,
            artist: artist,
            album: _as<String>(r['collectionName']),
            year: switch (_as<String>(r['releaseDate'])) {
              final d? when RegExp(r'^\d{4}').hasMatch(d) => d.substring(0, 4),
              _ => null,
            },
            // Крупнее, чем в ответе: адрес картинки задаёт размер сам
            cover: _as<String>(r['artworkUrl100'])?.replaceFirst(RegExp(r'\d+x\d+bb'), '1000x1000bb'),
            thumb: _as<String>(r['artworkUrl100']),
            seconds: switch (_as<num>(r['trackTimeMillis'])) {
              final ms? when ms.isFinite => (ms / 1000).round(),
              _ => null,
            },
            page: _as<String>(r['trackViewUrl']),
          ),
  ];
}

List<Found> parseDeezer(String body) {
  final data = _as<List>(_as<Map>(jsonDecode(body))?['data']) ?? const [];
  return [
    for (final r in data.whereType<Map>())
      if (_as<String>(r['title']) case final title?)
        if (_as<String>(_as<Map>(r['artist'])?['name']) case final artist?)
          Found(
            source: 'Deezer',
            title: title,
            artist: artist,
            album: _as<String>(_as<Map>(r['album'])?['title']),
            cover: _as<String>(_as<Map>(r['album'])?['cover_xl']),
            thumb: _as<String>(_as<Map>(r['album'])?['cover_small']),
            albumId: _as<int>(_as<Map>(r['album'])?['id']),
            seconds: switch (_as<num>(r['duration'])) {
              final d? when d.isFinite => d.round(),
              _ => null,
            },
            page: _as<String>(r['link']),
          ),
  ];
}

class CatalogsSilent implements Exception {
  const CatalogsSilent();

  @override
  String toString() => Net.proxy.isEmpty
      ? 'Каталоги не отвечают: похоже, нет связи'
      : 'Каталоги не отвечают: нет связи или негоден прокси (настройки, «Сеть»)';
}

/// Поиск в обоих каталогах, до пяти записей. [strict]: не ответил ни один — [CatalogsSilent] (иначе «Ничего не нашлось» врало бы).
Future<List<Found>> searchCatalogs(
  String query, {
  Future<String?> Function(Uri) get = fetchText,
  bool strict = false,
}) async {
  final q = query.trim();
  if (q.isEmpty) return const [];
  final apple = Net.apple
      ? get(Uri.https('itunes.apple.com', '/search', {'term': q, 'entity': 'song', 'limit': '5'}))
      : Future<String?>.value();
  final deezer = get(Uri.https('api.deezer.com', '/search', {'q': q, 'limit': '5'}));
  List<Found> parse(String? body, List<Found> Function(String) parser) {
    if (body == null) return const [];
    try {
      return parser(body);
    } on Object {
      return const [];
    }
  }

  final appleBody = await apple;
  final deezerBody = await deezer;
  if (strict && deezerBody == null && (appleBody == null || !Net.apple)) throw const CatalogsSilent();
  final a = parse(appleBody, parseApple);
  final d = parse(deezerBody, parseDeezer);
  final out = <Found>[];
  for (var i = 0; out.length < 5 && (i < a.length || i < d.length); i++) {
    if (i < a.length) out.add(a[i]);
    if (out.length < 5 && i < d.length) out.add(d[i]);
  }
  return out;
}

Future<String?> deezerYear(int albumId, {Future<String?> Function(Uri) get = fetchText}) async {
  final body = await get(Uri.https('api.deezer.com', '/album/$albumId'));
  if (body == null) return null;
  try {
    final date = (jsonDecode(body) as Map)['release_date'] as String?;
    return date != null && date.length >= 4 ? date.substring(0, 4) : null;
  } on Object {
    return null;
  }
}

Future<String?> fetchText(Uri uri) async {
  final bytes = await fetchBytes(uri);
  return bytes == null ? null : utf8.decode(bytes, allowMalformed: true);
}

Future<Uint8List?> fetchBytes(Uri uri, {int maxBytes = 32 << 20, bool followRedirects = true}) async {
  if (!Net.on) return null;
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final ask = await client.getUrl(uri).timeout(const Duration(seconds: 15));
    ask.followRedirects = followRedirects;
    final response = await ask.close().timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) return null;
    final out = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 15))) {
      out.add(chunk);
      if (out.length > maxBytes) return null;
    }
    return out.takeBytes();
  } on Object {
    return null;
  } finally {
    client.close(force: true);
  }
}
