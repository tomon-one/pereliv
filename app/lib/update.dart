import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;

import 'catalog.dart' show Net;
import 'version.dart';

/// Узнать о новом выпуске и насколько громко об этом сказать. Срок проверки — как у byway: раз в 12–23 ч, случайно, не повторяясь.

String get newsFile => Platform.isAndroid ? 'latest-android.json' : 'latest-linux.json';

/// Откуда спрашиваем: файлы последнего выпуска (GitHub отвечает переадресацией, `HttpClient` идёт сам). Константа, не настройка: правка памяти плеера не должна назначать, откуда взять код, который запустится.
const newsHome = 'https://github.com/tomon-one/pereliv/releases/latest/download';

/// Откуда разрешено брать сборку: выпуски того же репозитория.
const buildsHome = 'https://github.com/tomon-one/pereliv/releases/download/';

/// Открытый ключ выпусков (ed25519, base64), пара — у владельца (`tool/make_key.dart`). Пусто — обновления не ставятся вовсе.
const releaseKey = '3TGCdG7HzgJZmdrSsQROCTTOKcna3/Rdd16nzpwx90w=';

/// Сборка среди выпусков своего репозитория: [buildsHome], метка, имя — и ничего сверх. Сверяется разобранный адрес: `..` после верного начала увёл бы из выпусков.
bool fromOurReleases(Uri at) {
  final home = Uri.parse(buildsHome);
  if (at.scheme != home.scheme || at.host != home.host) return false;
  if (at.hasPort || at.userInfo.isNotEmpty || at.hasQuery || at.hasFragment) return false;
  final base = home.pathSegments.where((one) => one.isNotEmpty).toList();
  final path = at.pathSegments;
  if (path.length != base.length + 2) return false;
  for (var i = 0; i < base.length; i++) {
    if (path[i] != base[i]) return false;
  }
  for (final one in path.skip(base.length)) {
    if (one.isEmpty || one == '.' || one == '..' || one.contains('/')) return false;
  }
  return true;
}


/// Проверка — раз в 12–23 ч: в одно время суток запрос к GitHub выделялся бы.
const checkFrom = Duration(hours: 12);
const checkTo = Duration(hours: 23);

const checkApart = Duration(minutes: 30);

/// Связи не было — повтор через час, а не через полсуток (как у byway).
const checkAgainOffline = Duration(hours: 1);

Duration nextCheck(Random random, {Duration? last}) {
  final span = checkTo.inMinutes - checkFrom.inMinutes;
  while (true) {
    final next = Duration(minutes: checkFrom.inMinutes + random.nextInt(span + 1));
    if (last == null || (next - last).abs() >= checkApart) return next;
  }
}


/// Стадии по порядку (`docs/versions.md`): со сменой стадии числа идут заново.
const _stages = ['b', 'pr', 'r'];

({int stage, List<int> numbers})? partsOf(String version) {
  final dash = version.indexOf('-');
  if (dash <= 0) return null;
  final stage = _stages.indexOf(version.substring(0, dash));
  if (stage < 0) return null;
  final pieces = version.substring(dash + 1).split('.');
  if (pieces.length < 4) return null;
  final numbers = <int>[];
  for (final piece in pieces.skip(pieces.length - 3)) {
    final one = int.tryParse(piece);
    if (one == null) return null;
    numbers.add(one);
  }
  return (stage: stage, numbers: numbers);
}

bool isNewer(String offered, String have) {
  final next = partsOf(offered);
  final now = partsOf(have);
  if (next == null || now == null) return false;
  if (next.stage != now.stage) return next.stage > now.stage;
  for (var i = 0; i < 3; i++) {
    if (next.numbers[i] != now.numbers[i]) return next.numbers[i] > now.numbers[i];
  }
  return false;
}


/// Важность выпуска — по тому, что случилось, а не по числу исправлений. Срочное — узко и проверяемо (потеря данных, дыра, не играет), иначе окно всплывает через раз и его закрывают не читая.
enum Urgency {
  plain('обычное'),

  notable('важное'),

  urgent('срочное');

  const Urgency(this.word);

  final String word;

  /// Незнакомое слово — самый тихий уровень: окно по описке не всплывает.
  static Urgency of(String word) => values.firstWhere((one) => one.word == word.trim(), orElse: () => plain);
}

/// Сколько выпусков и времени надо отстать, чтобы точка выросла в строку: оба условия вместе (одно тыкало бы за опечатку или посреди работы).
const newsPileUp = 5;
const newsPileFor = Duration(days: 14);

/// Подрос ли уровень от накопления; выше важного не поднимается: окно — только за то, что случилось в выпуске.
Urgency grownUp(Urgency said, {required int behind, required Duration waited}) {
  if (said != Urgency.plain || behind < newsPileUp || waited < newsPileFor) return said;
  return Urgency.notable;
}

/// Обновлялись ли с тех пор, как впервые увидели непоставленный выпуск: тогда накопление — с нуля. [from] — выпуск по счёту тогда (ноль — не помним).
bool pileOutdated({required int from, required int now}) => from != 0 && now > from;

/// Метка на шестерёнке; гаснет, когда заглянули в настройки, а не крестиком — чтобы не смахивали не глядя.
Urgency? markFor(News? news, {required String seen, required Urgency how}) =>
    news == null || news.version == seen ? null : how;

/// Закрываемая строка — и для срочного: закрытое окно не значит «забыть навсегда».
bool showStrip(News? news, {required String closed, required Urgency how}) =>
    news != null && how != Urgency.plain && news.version != closed;

bool ringUrgent(News? news, {required String shown, required Urgency how}) =>
    news != null && how == Urgency.urgent && news.version != shown;


class News {
  const News({
    required this.version,
    required this.url,
    required this.size,
    required this.sha256,
    this.notes = '',
    this.level = '',
    this.release = 0,
    this.sign = '',
  });

  final String version;

  final String url;

  final int size;
  final String sha256;

  final String notes;

  final String level;

  /// Какой это выпуск по счёту: по номерам не узнать, на сколько отстали.
  final int release;

  final String sign;

  Urgency get urgency => Urgency.of(level);

  static News? fromJson(String body) {
    try {
      final j = jsonDecode(body);
      if (j is! Map) return null;
      final version = '${j['version'] ?? ''}'.trim();
      final url = '${j['url'] ?? ''}'.trim();
      final at = Uri.tryParse(url);
      if (version.isEmpty || at == null || !fromOurReleases(at)) return null;
      return News(
        version: version,
        url: url,
        size: j['size'] is int ? j['size'] as int : 0,
        sha256: '${j['sha256'] ?? ''}'.trim().toLowerCase(),
        notes: '${j['notes'] ?? ''}'.trim(),
        level: '${j['level'] ?? ''}'.trim(),
        release: j['release'] is int ? j['release'] as int : 0,
        sign: '${j['sig'] ?? ''}'.trim(),
      );
    } on Object {
      return null;
    }
  }

  Map<String, Object> toJson({String? sign}) => {
    'version': version,
    'url': url,
    'size': size,
    'sha256': sha256,
    'notes': notes,
    'level': level,
    'release': release,
    'sig': sign ?? this.sign,
  };

  /// Что подписывается: своя строка, не JSON (у него нет единственного написания). Порядок полей — навсегда; примечания последними (в них бывают переводы строк).
  String get signedText =>
      'pereliv-release-1\n'
      'version=$version\n'
      'url=$url\n'
      'size=$size\n'
      'sha256=$sha256\n'
      'level=$level\n'
      'release=$release\n'
      'notes=$notes\n';
}

enum Signed { ours, missing, wrong, broken }

/// Порядок группы ed25519: L = 2^252 + 27742317777372353535851937790883648493.
final _groupOrder = (BigInt.one << 252) + BigInt.parse('27742317777372353535851937790883648493');

Signed checkSignature(News news, {String key = releaseKey}) {
  if (news.sign.isEmpty) return Signed.missing;
  try {
    final open = base64Decode(key.trim());
    final sign = base64Decode(news.sign);
    // Длины у ed25519 постоянные — чужой размер не разбирается вовсе
    if (open.length != 32 || sign.length != 64) return Signed.broken;
    // S < L (RFC 8032, 5.1.7): библиотека сравнивает части знаково и пропускает S ≥ L — вторую запись той же подписи
    var scalar = BigInt.zero;
    for (final byte in sign.sublist(32).reversed) {
      scalar = (scalar << 8) | BigInt.from(byte);
    }
    if (scalar >= _groupOrder) return Signed.wrong;
    final good = ed.verify(ed.PublicKey(open), Uint8List.fromList(utf8.encode(news.signedText)), sign);
    return good ? Signed.ours : Signed.wrong;
  } on Object {
    return Signed.broken;
  }
}

String signNews(News news, String secret) =>
    base64Encode(ed.sign(ed.PrivateKey(base64Decode(secret.trim())), Uint8List.fromList(utf8.encode(news.signedText))));

const newsTimeout = Duration(seconds: 15);

const newsMost = 1 << 20;

sealed class Asked {
  const Asked();
}

class Fresh extends Asked {
  const Fresh(this.news);
  final News news;
}

class NothingNew extends Asked {
  const NothingNew();
}

class NotReached extends Asked {
  const NotReached(this.why);
  final String why;
}

/// Спросить [host] о выпуске новее [have]. Подпись до всего: не сошлась — выпуска будто нет, чужое не качается.
/// Предел на весь ответ, а не на кусок: сервер по байту в несколько секунд держал проверку вечно.
const newsTotal = Duration(seconds: 30);

Future<Asked> askNews({String host = newsHome, String have = appVersion, String key = releaseKey, Duration total = newsTotal}) async {
  if (!Net.on) return const NotReached('сеть выключена');
  if (key.trim().isEmpty) return const NothingNew();
  final client = HttpClient()..connectionTimeout = newsTimeout;
  try {
    return await _askNews(client, host, have, key).timeout(total);
  } on Object catch (e) {
    return NotReached('$e');
  } finally {
    client.close(force: true);
  }
}

Future<Asked> _askNews(HttpClient client, String host, String have, String key) async {
  try {
    final ask = await client.getUrl(Uri.parse('$host/$newsFile')).timeout(newsTimeout);
    final reply = await ask.close().timeout(newsTimeout);
    // Выпусков ещё нет или файла под эту систему нет — нового нет
    if (reply.statusCode == HttpStatus.notFound) return const NothingNew();
    if (reply.statusCode != HttpStatus.ok) return NotReached('ответ ${reply.statusCode}');
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in reply.timeout(newsTimeout)) {
      bytes.add(chunk);
      if (bytes.length > newsMost) return const NotReached('ответ слишком велик');
    }
    final news = News.fromJson(utf8.decode(bytes.takeBytes(), allowMalformed: true));
    if (news == null) return const NotReached('ответ не понят');
    // Подмена или порча — не «новее нет»: человек видит, что проверка не удалась, пришедшая новость не стирается
    if (checkSignature(news, key: key) != Signed.ours) return const NotReached('подпись выпуска не сошлась');
    return isNewer(news.version, have) ? Fresh(news) : const NothingNew();
  } on Object catch (e) {
    return NotReached('$e');
  }
}
