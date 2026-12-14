import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/catalog.dart' show Net;
import 'package:pereliv/install.dart' show Installed;
import 'package:pereliv/update.dart';
import 'package:pereliv/updates.dart';
import 'package:pereliv/version.dart';

final _pair = ed.generateKey();
final _open = base64Encode(_pair.publicKey.bytes);

/// Подписанная тестовым ключом: память без подписи не принимается.
// Номера выпусков в проверках — далеко впереди любого настоящего: смена версии плеера тест не роняет
News _news({String version = 'r-Арфа.90.1.0', String level = 'обычное', int? release}) {
  final n = News(
    version: version,
    url: 'https://github.com/tomon-one/pereliv/releases/download/v/f.AppImage',
    size: 1,
    sha256: 'ab' * 32,
    level: level,
    release: release ?? appBuild + 1,
  );
  return News.fromJson(jsonEncode(n.toJson(sign: signNews(n, base64Encode(_pair.privateKey.bytes)))))!;
}

void main() {
  late Directory dir;
  late DateTime now;
  late Asked answer;
  late Updates updates;

  Updates make() =>
      Updates(File('${dir.path}/update.json'), random: Random(3), now: () => now, ask: () async => answer, key: _open)..load();

  setUp(() {
    dir = Directory.systemTemp.createTempSync('pereliv-updates-');
    now = DateTime(2026, 10, 18, 12);
    updates = make();
  });
  tearDown(() {
    updates.dispose();
    dir.deleteSync(recursive: true);
  });

  test('новый выпуск: точка, гаснет в настройках; срок — 12–23 ч; помнится между запусками', () async {
    answer = Fresh(_news());
    await updates.check();
    expect(updates.news?.version, 'r-Арфа.90.1.0');
    expect(updates.mark, Urgency.plain);
    expect(updates.strip, isFalse);
    final wait = updates.next!.difference(now);
    expect(wait >= checkFrom && wait <= checkTo, isTrue);
    updates.sawIt();
    expect(updates.mark, isNull);
    final again = make();
    expect(again.news?.version, 'r-Арфа.90.1.0');
    expect(again.mark, isNull);
    expect(again.next, updates.next);
    again.dispose();
  });

  test('сроки в памяти — мгновения с поясом: переезд в другой пояс их не сдвигает', () async {
    answer = Fresh(_news());
    await updates.check();
    final saved = jsonDecode(File('${dir.path}/update.json').readAsStringSync()) as Map;
    expect(saved['next'], endsWith('Z'));
    expect(saved['checked'], endsWith('Z'));
    // Прочитанное — местным временем, то же мгновение
    final again = make();
    expect(again.next, updates.next);
    expect(again.next!.isUtc, isFalse);
    again.dispose();
  });

  test('запись в памяти без подписи или с чужой — не принимается и не ставится', () async {
    final plain = News(
      version: '9.9.9',
      url: 'https://github.com/tomon-one/pereliv/releases/download/v/f.AppImage',
      size: 1,
      sha256: 'ab' * 32,
      level: 'срочное',
      release: appBuild + 1,
    );
    File('${dir.path}/update.json').writeAsStringSync(jsonEncode({'news': plain.toJson()}));
    final loaded = make();
    expect(loaded.news, isNull);
    loaded.news = plain;
    expect(await loaded.install(dir), Installed.wrong);
    loaded.dispose();
  });

  test('«Узнавать о новых сборках» выключено — сам не спрашивает, «Проверить» работает; помнится', () async {
    var asked = 0;
    final quiet = Updates(
      File('${dir.path}/update.json'),
      random: Random(3),
      now: () => now,
      ask: () async {
        asked++;
        return const NothingNew();
      },
    )..load();
    addTearDown(quiet.dispose);
    quiet.auto = false;
    quiet.start();
    await Future<void>.delayed(Duration.zero);
    expect(asked, 0);
    await quiet.check();
    expect(asked, 1);
    final again = make();
    expect(again.auto, isFalse);
    again.dispose();
  });

  test('нет связи — повтор через час, новость прежняя; новее нет — новости нет', () async {
    answer = const NothingNew();
    await updates.check();
    expect(updates.news, isNull);
    expect(updates.mark, isNull);
    answer = Fresh(_news());
    await updates.check();
    answer = const NotReached('нет сети');
    await updates.check();
    expect(updates.next, now.add(checkAgainOffline));
    expect(updates.news, isNotNull);
  });

  test('интернет выключен: проверка ждёт включения сети и сохраняет автопроверку', () async {
    final wasOnline = Net.on;
    addTearDown(() => Net.on = wasOnline);
    Net.on = false;
    answer = Fresh(_news());
    updates.start();
    await updates.check();
    expect(updates.checked, isNull);
    expect(updates.auto, isTrue);

    Net.on = true;
    updates.start();
    await Future<void>.delayed(Duration.zero);
    expect(updates.checked, now);
    expect(updates.news?.version, _news().version);
  });

  test('откат на площадке: подписанная старее пришедшей или 404 — пришедшая новость не стирается', () async {
    answer = Fresh(_news(version: 'r-Арфа.99.0.3', level: 'срочное'));
    await updates.check();
    answer = Fresh(_news(version: 'r-Арфа.99.0.2'));
    await updates.check();
    expect(updates.news!.version, 'r-Арфа.99.0.3');
    answer = const NothingNew();
    await updates.check();
    expect(updates.news!.version, 'r-Арфа.99.0.3');
    // Новее пришедшей — берётся
    answer = Fresh(_news(version: 'r-Арфа.99.0.4'));
    await updates.check();
    expect(updates.news!.version, 'r-Арфа.99.0.4');
  });

  test('обновились — помнившаяся новость о том, что уже стоит, уходит', () async {
    answer = Fresh(_news(version: appVersion));
    await updates.check();
    expect(make().news, isNull);
  });

  test('тихое: отстали на 5 выпусков и 14 дней — строка; срочное — окно один раз, строка до закрытия', () async {
    answer = Fresh(_news(release: appBuild + 5));
    await updates.check();
    expect(updates.strip, isFalse);
    now = now.add(const Duration(days: 14));
    expect(updates.how, Urgency.notable);
    expect(updates.strip, isTrue);

    answer = Fresh(_news(version: 'r-Арфа.90.1.1', level: 'срочное'));
    await updates.check();
    expect(updates.ring, isTrue);
    updates.rang();
    expect(updates.ring, isFalse);
    expect(updates.strip, isTrue);
    updates.closeStrip();
    expect(updates.strip, isFalse);
    expect(make().ring, isFalse);
  });
}
