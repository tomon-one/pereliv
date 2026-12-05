import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;
import 'package:ed25519_edwards/src/edwards25519.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/catalog.dart' show Net;
import 'package:pereliv/update.dart';

const _url = 'https://github.com/tomon-one/pereliv/releases/download/b-Капля.0.1.2/Pereliv.AppImage';

News _news({String version = 'b-Капля.0.1.2', String notes = 'Починено', String level = 'обычное'}) =>
    News(version: version, url: _url, size: 1000, sha256: 'ab' * 32, notes: notes, level: level, release: 4);

void main() {
  final pair = ed.generateKey();
  final open = base64Encode(pair.publicKey.bytes);
  final secret = base64Encode(pair.privateKey.bytes);
  News signed(News n) => News.fromJson(jsonEncode(n.toJson(sign: signNews(n, secret))))!;

  test('сборка — только из своих выпусков', () {
    expect(fromOurReleases(Uri.parse(_url)), isTrue);
    // Так пишет tool/release_news.dart: метка кириллицей — закодированной
    expect(fromOurReleases(Uri.parse('$buildsHome${Uri.encodeComponent('b-Капля.0.1.2')}/Pereliv.AppImage')), isTrue);
    for (final bad in [
      'http://github.com/tomon-one/pereliv/releases/download/v/f',
      'https://github.com/tomon-one/other/releases/download/v/f',
      'https://github.com/tomon-one/pereliv/releases/download/v/../../x/f',
      'https://github.com/tomon-one/pereliv/releases/download/v/f?x=1',
      'https://evil.com/tomon-one/pereliv/releases/download/v/f',
      'https://github.com/tomon-one/pereliv/releases/download/f',
      'https://github.com/tomon-one/pereliv/releases/download/v/f/лишнее',
    ]) {
      expect(fromOurReleases(Uri.parse(bad)), isFalse, reason: bad);
    }
  });

  test('номер: стадия первой (числа со сменой стадии идут заново), потом числа', () {
    expect(isNewer('b-Капля.0.1.2', 'b-Капля.0.1.1'), isTrue);
    expect(isNewer('b-Роса.0.2.0', 'b-Капля.0.1.9'), isTrue);
    expect(isNewer('pr-Искра.0.1.0', 'b-Море.0.9.4'), isTrue);
    expect(isNewer('b-Капля.0.1.1', 'b-Капля.0.1.1'), isFalse);
    expect(isNewer('b-Капля.0.1.0', 'b-Капля.0.1.1'), isFalse);
    // Тестовый выпуск 0.0.0 обновляется до настоящего
    expect(isNewer('b-Капля.0.1.1', 'b-Проба.0.0.0'), isTrue);
    expect(isNewer('мусор', 'b-Капля.0.1.1'), isFalse);
    expect(isNewer('x-Капля.9.9.9', 'b-Капля.0.1.1'), isFalse);
  });

  test('срок проверки: 12–23 ч, новый не ближе получаса к прошлому', () {
    final random = Random(1);
    Duration? last;
    for (var i = 0; i < 500; i++) {
      final next = nextCheck(random, last: last);
      expect(next >= checkFrom && next <= checkTo, isTrue);
      if (last != null) expect((next - last).abs() >= checkApart, isTrue);
      last = next;
    }
  });

  test('громкость: накопление поднимает тихое до строки, окно — только за срочное', () {
    expect(grownUp(Urgency.plain, behind: 5, waited: const Duration(days: 14)), Urgency.notable);
    expect(grownUp(Urgency.plain, behind: 4, waited: const Duration(days: 30)), Urgency.plain);
    expect(grownUp(Urgency.plain, behind: 9, waited: const Duration(days: 13)), Urgency.plain);
    expect(grownUp(Urgency.urgent, behind: 0, waited: Duration.zero), Urgency.urgent);
    expect(pileOutdated(from: 3, now: 4), isTrue);
    expect(pileOutdated(from: 0, now: 4), isFalse);
    expect(Urgency.of('срочное'), Urgency.urgent);
    expect(Urgency.of('срочнОе!'), Urgency.plain);
    final n = _news();
    expect(markFor(n, seen: '', how: Urgency.plain), Urgency.plain);
    expect(markFor(n, seen: n.version, how: Urgency.plain), isNull);
    expect(showStrip(n, closed: '', how: Urgency.plain), isFalse);
    expect(showStrip(n, closed: '', how: Urgency.urgent), isTrue);
    expect(showStrip(n, closed: n.version, how: Urgency.notable), isFalse);
    expect(ringUrgent(n, shown: '', how: Urgency.urgent), isTrue);
    expect(ringUrgent(n, shown: n.version, how: Urgency.urgent), isFalse);
  });

  test('подпись: своя сходится, любое поле подменено — нет; без подписи и кривая — отказ', () {
    final good = signed(_news());
    expect(checkSignature(good, key: open), Signed.ours);
    for (final changed in [_news(notes: 'Другое'), _news(level: 'срочное'), _news(version: 'b-Капля.0.1.3')]) {
      final forged = News.fromJson(jsonEncode(changed.toJson(sign: good.sign)))!;
      expect(checkSignature(forged, key: open), Signed.wrong);
    }
    expect(checkSignature(_news(), key: open), Signed.missing);
    expect(checkSignature(News.fromJson(jsonEncode(_news().toJson(sign: 'xx')))!, key: open), Signed.broken);
    final other = base64Encode(ed.generateKey().publicKey.bytes);
    expect(checkSignature(good, key: other), Signed.wrong);
  });

  test('подпись с S ≥ L не принимается: библиотека сравнивала части знаково (пример аудита)', () {
    // Ключ — единица группы: подпись (S·B, S) сходится с любым текстом; S = 2^191 + L библиотека пропускала
    List<int> le(BigInt v) => [for (var i = 0; i < 32; i++) ((v >> (8 * i)) & BigInt.from(255)).toInt()];
    final s = BigInt.one << 191;
    final r = ExtendedGroupElement();
    GeScalarMultBase(r, Uint8List.fromList(le(s)));
    final point = Uint8List(32);
    r.ToBytes(point);
    final order = (BigInt.one << 252) + BigInt.parse('27742317777372353535851937790883648493');
    final key = base64Encode(le(BigInt.one));
    News withS(BigInt v) => News.fromJson(jsonEncode(_news().toJson(sign: base64Encode([...point, ...le(v)]))))!;
    expect(checkSignature(withS(s), key: key), Signed.ours);
    expect(checkSignature(withS(s + order), key: key), Signed.wrong);
  });

  test('ответ: свежий, не новее, нет файла, сбой, чужая подпись, сеть выключена', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var reply = (200, '');
    server.listen((r) {
      r.response.statusCode = reply.$1;
      r.response.write(reply.$2);
      r.response.close();
    });
    final host = 'http://127.0.0.1:${server.port}';
    Future<Asked> ask() => askNews(host: host, have: 'b-Капля.0.1.1', key: open);

    reply = (200, jsonEncode(signed(_news()).toJson()));
    expect(((await ask()) as Fresh).news.version, 'b-Капля.0.1.2');
    reply = (200, jsonEncode(signed(_news(version: 'b-Капля.0.1.1')).toJson()));
    expect(await ask(), isA<NothingNew>());
    reply = (404, '');
    expect(await ask(), isA<NothingNew>());
    reply = (500, '');
    expect(await ask(), isA<NotReached>());
    reply = (200, 'не json');
    expect(await ask(), isA<NotReached>());
    final forged = _news(level: 'срочное').toJson(sign: signed(_news()).sign);
    reply = (200, jsonEncode(forged));
    // Подмена видна: не «новее нет», а проверка не удалась
    expect(await ask(), isA<NotReached>());
    Net.on = false;
    expect(await ask(), isA<NotReached>());
    Net.on = true;
    // Ключ не заведён — не спрашиваем вовсе
    expect(await askNews(host: host, have: 'b-Капля.0.1.1', key: ''), isA<NothingNew>());
    await server.close(force: true);
  });

  test('сервер шлёт по байту — проверка кончается по общему пределу, а не висит', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((socket) async {
      socket.write('HTTP/1.1 200 OK\r\nContent-Length: 100000\r\n\r\n');
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        try {
          socket.write('x');
        } on Object {
          return;
        }
      }
    });
    final watch = Stopwatch()..start();
    final asked = await askNews(host: 'http://127.0.0.1:${server.port}', key: 'a' * 44, total: const Duration(seconds: 2));
    expect(asked, isA<NotReached>());
    expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
  });

  test('ответ больше предела — отказ, а не гигабайты в памяти', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      for (var i = 0; i < 3; i++) {
        r.response.add(List.filled(newsMost ~/ 2, 0x20));
      }
      await r.response.close();
    });
    final asked = await askNews(host: 'http://127.0.0.1:${server.port}', key: 'a' * 44);
    expect(asked, isA<NotReached>());
    expect((asked as NotReached).why, contains('велик'));
  });
}
