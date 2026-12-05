import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/catalog.dart';

const _apple = {
  'results': [
    {
      'trackName': 'Bad Boy (KYANU Remix)',
      'artistName': 'Cascada',
      'collectionName': 'Bad Boy (KYANU Remix) - Single',
      'releaseDate': '2022-05-27T12:00:00Z',
      'artworkUrl100': 'https://is1-ssl.mzstatic.com/image/thumb/a.jpg/100x100bb.jpg',
    },
    {'trackName': 'Без исполнителя'},
  ],
};

const _deezer = {
  'data': [
    {
      'title': 'Bad Boy',
      'artist': {'name': 'Cascada'},
      'album': {'id': 501107, 'title': 'Bad Boy', 'cover_xl': 'https://x/xl.jpg', 'cover_small': 'https://x/s.jpg'},
    },
  ],
};

void main() {
  test('прокси: только http с портом; соединения плеера идут через него, пусто — как в системе', () async {
    expect(proxyTrouble(''), isNull);
    expect(proxyTrouble('http://10.0.0.1:3128'), isNull);
    expect(proxyTrouble('10.0.0.1:3128'), isNull);
    expect(proxyTrouble('socks5://10.0.0.1:1080'), contains('только http'));
    expect(proxyTrouble('https://10.0.0.1:443'), contains('только http'));
    expect(proxyTrouble('http://10.0.0.1'), contains('порт'));
    expect(proxyTrouble('http://'), contains('адрес'));

    // Поддельный прокси на своей машине: к нему приходит запрос с полным адресом
    final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(proxy.close);
    final seen = <String>[];
    proxy.listen((r) {
      seen.add(r.uri.toString());
      r.response
        ..write('через прокси')
        ..close();
    });
    addTearDown(() => Net.proxy = '');
    Net.proxy = 'http://127.0.0.1:${proxy.port}';
    final answer = await HttpOverrides.runWithHttpOverrides(() async {
      final client = HttpClient();
      final response = await (await client.getUrl(Uri.parse('http://каталог.invalid/поиск'))).close();
      final text = await response.transform(utf8.decoder).join();
      client.close();
      return text;
    }, NetOverrides());
    expect(answer, 'через прокси');
    expect(seen.single, contains('invalid'));
    Net.proxy = '';
    expect(
      proxyFor(Uri.parse('http://x.invalid/')),
      HttpClient.findProxyFromEnvironment(Uri.parse('http://x.invalid/')),
    );
    // Рабочий http_proxy и SOCKS в all_proxy (так у многих): берётся http_proxy, отказа нет
    final env = {'http_proxy': 'http://10.0.0.1:3128', 'https_proxy': 'http://10.0.0.1:3128', 'all_proxy': 'socks5://10.0.0.1:1080'};
    expect(proxyFor(Uri.parse('https://x.invalid/'), environment: env), 'PROXY 10.0.0.1:3128');
    // Только SOCKS: Dart его не возьмёт и пошёл бы напрямую — отказ с причиной
    expect(() => proxyFor(Uri.parse('https://x.invalid/'), environment: {'all_proxy': 'socks5://10.0.0.1:1080'}),
        throwsA(isA<HttpException>()));
    expect(proxyFor(Uri.parse('https://x.invalid/'), environment: {'ALL_PROXY': 'http://10.0.0.2:8080'}), 'PROXY 10.0.0.2:8080');
    expect(() => proxyFor(Uri.parse('http://x.invalid/'), environment: {'http_proxy': 'socks5://h:1'}), throwsA(isA<HttpException>()));
  });

  test('Apple: поля, год из даты, обложка крупнее; неполное — мимо', () {
    final found = parseApple(jsonEncode(_apple));
    expect(found, hasLength(1));
    final f = found.single;
    expect(
      (f.title, f.artist, f.album, f.year, f.source),
      ('Bad Boy (KYANU Remix)', 'Cascada', 'Bad Boy (KYANU Remix) - Single', '2022', 'Apple Music'),
    );
    expect(f.cover, endsWith('/1000x1000bb.jpg'));
    expect(f.thumb, endsWith('/100x100bb.jpg'));
    expect(f.isRemix, isTrue);
  });

  test('Deezer: поля и номер альбома для года', () {
    final f = parseDeezer(jsonEncode(_deezer)).single;
    expect(
      (f.title, f.artist, f.album, f.year, f.albumId, f.cover),
      ('Bad Boy', 'Cascada', 'Bad Boy', null, 501107, 'https://x/xl.jpg'),
    );
    expect(f.isRemix, isFalse);
  });

  test('поиск: поровну из обоих, до пяти; сеть или мусор — просто меньше', () async {
    Future<String?> get(Uri uri) async => switch (uri.host) {
      'itunes.apple.com' => jsonEncode({'results': List.filled(4, (_apple['results']! as List).first)}),
      'api.deezer.com' => jsonEncode({'data': List.filled(4, (_deezer['data']! as List).first)}),
      _ => null,
    };
    final found = await searchCatalogs('Cascada Bad Boy', get: get);
    expect(found.map((f) => f.source), ['Apple Music', 'Deezer', 'Apple Music', 'Deezer', 'Apple Music']);
    expect(await searchCatalogs('  ', get: get), isEmpty);
    final half = await searchCatalogs(
      'x',
      get: (u) async => u.host == 'api.deezer.com' ? '{не json' : jsonEncode(_apple),
    );
    expect(half.map((f) => f.source), ['Apple Music']);
    expect(await deezerYear(1, get: (_) async => '{"release_date":"2006-02-03"}'), '2006');
    expect(await deezerYear(1, get: (_) async => null), isNull);
  });

  test('каталоги молчат: поиск человека — «нет связи», а не «ничего не нашлось»; фоновый — пусто', () async {
    expect(await searchCatalogs('ark', get: (_) async => null), isEmpty);
    await expectLater(searchCatalogs('ark', get: (_) async => null, strict: true), throwsA(isA<CatalogsSilent>()));
    // Ответил хоть один — не молчание, а пустой ответ
    expect(
      await searchCatalogs('ark', get: (u) async => u.host == 'api.deezer.com' ? '{"data":[]}' : null, strict: true),
      isEmpty,
    );
  });

  test('одна чужая запись в ответе каталога не обнуляет остальные', () {
    final apple = parseApple(jsonEncode({
      'results': [
        'не объект',
        {'trackName': 'Плохая', 'artistName': 'Кто', 'releaseDate': '20', 'trackTimeMillis': 'много'},
        {'trackName': 'Хорошая', 'artistName': 'Кто', 'releaseDate': '1999-01-01', 'trackTimeMillis': 200000},
      ],
    }));
    expect(apple.map((f) => (f.title, f.year, f.seconds)), [('Плохая', null, null), ('Хорошая', '1999', 200)]);
    final deezer = parseDeezer(jsonEncode({
      'data': [
        {'title': 'Плохая', 'artist': {'name': 'Кто'}, 'album': {'id': 'x'}, 'duration': 'долго'},
        {'title': 'Хорошая', 'artist': {'name': 'Кто'}, 'duration': 180},
      ],
    }));
    expect(deezer.map((f) => (f.title, f.albumId, f.seconds)), [('Плохая', null, null), ('Хорошая', null, 180)]);
  });
}
