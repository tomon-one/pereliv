import 'dart:convert';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/engine.dart';
import 'package:pereliv/library.dart';
import 'package:pereliv/mpris.dart';
import 'package:pereliv/playback.dart';

import 'playback_test.dart' show FakeSound;

Track _track(String title) => Track(
  path: '/m/$title.flac',
  modified: 0,
  size: 0,
  info: TrackInfo(title: title, artist: 'Кто-то', seconds: 200, hasCover: true),
);

void main() {
  late Process daemon;
  late DBusAddress address;
  late Directory dir;
  late Playback playback;
  late FakeSound sound;
  late Mpris mpris;
  late DBusClient desktop;
  late DBusRemoteObject card;

  setUp(() async {
    // Своя шина: на шину владельца проверки не выходят
    daemon = await Process.start('dbus-daemon', ['--session', '--nofork', '--print-address']);
    final line = await daemon.stdout.transform(utf8.decoder).transform(const LineSplitter()).first;
    address = DBusAddress(line.trim());
    dir = Directory.systemTemp.createTempSync('pereliv-mpris-');
    sound = FakeSound();
    playback = Playback(sound: sound, memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Первая'), _track('Вторая')]);
    mpris = (await Mpris.start(playback, art: (_) async => '/tmp/обложка.img', bus: DBusClient(address)))!;
    desktop = DBusClient(address);
    card = DBusRemoteObject(desktop, name: busName, path: DBusObjectPath('/org/mpris/MediaPlayer2'));
  });

  tearDown(() async {
    await desktop.close();
    await mpris.close();
    daemon.kill();
    dir.deleteSync(recursive: true);
  });

  const player = 'org.mpris.MediaPlayer2.Player';

  test('номер трека одинаков для одного пути и разный для разных', () {
    expect(trackIdOf('/m/a.flac'), trackIdOf('/m/a.flac'));
    expect(trackIdOf('/m/a.flac'), isNot(trackIdOf('/m/b.flac')));
    expect(trackIdOf('/музыка/трек.flac').value, matches(RegExp(r'^/ru/pereliv/track/[0-9a-f]+$')));
  });

  test('рабочий стол видит трек, обложку и состояние', () async {
    playback.playAt(1);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final status = await card.getProperty(player, 'PlaybackStatus');
    expect((status as DBusString).value, 'Playing');
    final meta = (await card.getProperty(player, 'Metadata') as DBusDict).mapStringVariant();
    expect((meta['xesam:title'] as DBusString).value, 'Вторая');
    expect((meta['mpris:length'] as DBusInt64).value, 200000000);
    expect((meta['xesam:url'] as DBusString).value, 'file:///m/%D0%92%D1%82%D0%BE%D1%80%D0%B0%D1%8F.flac');
    expect((meta['mpris:artUrl'] as DBusString).value, startsWith('file:///tmp/'));
  });

  test('NUL в теге — вычищается, шина не рвётся', () async {
    playback.setLibrary([_track('Пер\u0000вая')]);
    playback.playAt(0);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final meta = (await card.getProperty(player, 'Metadata') as DBusDict).mapStringVariant();
    expect((meta['xesam:title'] as DBusString).value, 'Первая');
    expect((await card.getProperty(player, 'PlaybackStatus') as DBusString).value, 'Playing');
  });

  test('смена трека — одним сигналом, со всем сразу', () async {
    final signals = <DBusPropertiesChangedSignal>[];
    final sub = DBusRemoteObject(desktop, name: busName, path: DBusObjectPath('/org/mpris/MediaPlayer2'))
        .propertiesChanged
        .listen(signals.add);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    playback.playAt(0);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await sub.cancel();
    final withMeta = signals.where((s) => s.changedProperties.containsKey('Metadata')).toList();
    expect(withMeta, hasLength(1));
    expect(withMeta.single.changedProperties.keys, containsAll(['Metadata', 'PlaybackStatus']));
    // Пауза и «назад» стали доступны — рабочий стол узнаёт об этом сигналом, а не только при первом чтении
    expect(withMeta.single.changedProperties['CanPause'], const DBusBoolean(true));
    expect(withMeta.single.changedProperties['CanSeek'], const DBusBoolean(true));
  });

  test('правка тегов играющего трека — новые Metadata сигналом, путь тот же', () async {
    playback.playAt(0);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final signals = <DBusPropertiesChangedSignal>[];
    final sub = DBusRemoteObject(desktop, name: busName, path: DBusObjectPath('/org/mpris/MediaPlayer2'))
        .propertiesChanged
        .listen(signals.add);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    playback.moved(
      '/m/Первая.flac',
      Track(path: '/m/Первая.flac', modified: 5, size: 0, info: const TrackInfo(title: 'Новое имя', artist: 'Кто-то', seconds: 200)),
    );
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await sub.cancel();
    final meta = signals.where((s) => s.changedProperties.containsKey('Metadata')).toList();
    expect(meta, hasLength(1));
    expect('${meta.single.changedProperties['Metadata']}', contains('Новое имя'));
  });

  test('адрес OpenUri: localhost, «?» и «#» в имени; чужой хозяин и не UTF-8 — ошибка', () {
    expect(filePathOf('file://localhost/m/a.flac'), '/m/a.flac');
    expect(filePathOf('file:///m/что?.flac'), '/m/что?.flac');
    expect(filePathOf('file:///m/%231 a#b.flac'), '/m/#1 a#b.flac');
    expect(filePathOf('file://other/m/a.flac'), isNull);
    expect(filePathOf('file:///m/%C7%E2%E5%E7%E4%E0.mp3'), isNull);
    expect(filePathOf('https://example.org/a.mp3'), isNull);
  });

  test('чужие типы аргументов — ответ ошибкой, а не молчание', () async {
    for (final (name, args) in [
      ('OpenUri', [const DBusInt32(1)]),
      ('Seek', [const DBusString('x')]),
      ('SetPosition', [const DBusString('x')]),
      ('OpenUri', [const DBusString('file:///m/%FF.mp3')]),
    ]) {
      await expectLater(
        card.callMethod(player, name, args).timeout(const Duration(seconds: 2)),
        throwsA(isA<DBusMethodResponseException>()),
        reason: name,
      );
    }
  });

  test('медиаклавиши: пауза, дальше, назад, перемотка', () async {
    playback.playAt(0);
    await card.callMethod(player, 'PlayPause', [], replySignature: DBusSignature(''));
    expect(playback.playing, isFalse);
    await card.callMethod(player, 'Play', [], replySignature: DBusSignature(''));
    expect(playback.playing, isTrue);
    await card.callMethod(player, 'Next', [], replySignature: DBusSignature(''));
    expect(playback.current!.title, 'Вторая');
    await card.callMethod(player, 'SetPosition', [trackIdOf('/m/Вторая.flac'), const DBusInt64(30000000)],
        replySignature: DBusSignature(''));
    expect(sound.log.last, 'seek /m/Вторая.flac 30.0');
    // Устаревшая команда для другого трека не исполняется
    await card.callMethod(player, 'SetPosition', [trackIdOf('/m/Первая.flac'), const DBusInt64(5000000)],
        replySignature: DBusSignature(''));
    expect(sound.log.last, 'seek /m/Вторая.flac 30.0');
    // Место за концом трека или меньше нуля — по спецификации не исполняется
    // (обход ПК 19.10: уходило на следующий трек)
    for (final at in [500000000, -1000000]) {
      await card.callMethod(player, 'SetPosition', [trackIdOf('/m/Вторая.flac'), DBusInt64(at)],
          replySignature: DBusSignature(''));
      expect(playback.current!.title, 'Вторая');
      expect(sound.log.last, 'seek /m/Вторая.flac 30.0');
    }
  });

  test('громкость и повтор — с рабочего стола', () async {
    await card.setProperty(player, 'Volume', const DBusDouble(0.5));
    expect(playback.slider, 0.5);
    // NaN — отказ, а не полная громкость
    await expectLater(card.setProperty(player, 'Volume', const DBusDouble(double.nan)),
        throwsA(isA<DBusMethodResponseException>()));
    expect(playback.slider, 0.5);
    await card.setProperty(player, 'LoopStatus', const DBusString('Track'));
    expect(playback.repeat, Repeat.one);
  });

  test('смена громкости объявляется сигналом', () async {
    final signals = <DBusPropertiesChangedSignal>[];
    final sub = DBusRemoteObject(desktop, name: busName, path: DBusObjectPath('/org/mpris/MediaPlayer2'))
        .propertiesChanged
        .listen(signals.add);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    playback.slider = 0.25;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await sub.cancel();
    expect(signals.map((s) => s.changedProperties['Volume']), contains(const DBusDouble(0.25)));
  });

  test('открыть файл (второй запуск с файлом) — путь приходит плееру', () async {
    final opened = <List<String>>[];
    mpris.onOpen = opened.add;
    await card.callMethod(player, 'OpenUri', [const DBusString('file:///%D0%BC/%D1%82%D1%80%D0%B5%D0%BA%201.flac')]);
    await card.callMethod(player, 'OpenUri', [const DBusString('file:///%D0%BC/b.flac')]);
    // Подряд пришедшие собираются: играет первый, остальные за ним
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(opened, [
      ['/м/трек 1.flac', '/м/b.flac'],
    ]);
    await expectLater(card.callMethod(player, 'OpenUri', [const DBusString('https://example.org/a.mp3')]),
        throwsA(isA<DBusMethodResponseException>()));
    final types = await card.getProperty('org.mpris.MediaPlayer2', 'SupportedMimeTypes');
    expect((types as DBusArray).children, contains(const DBusString('audio/flac')));
  });

  test('трек на паузе с прошлого запуска — обложка уже в первом ответе шины', () async {
    // Запуск системы: трек взяли из памяти на паузу, карточка спрашивает метаданные сразу
    playback.playAt(0);
    playback.togglePause();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await mpris.close();
    mpris = (await Mpris.start(
      playback,
      // Обложка читается не мгновенно: без подготовки название уходило раньше неё
      art: (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        return '/tmp/обложка.img';
      },
      bus: DBusClient(address),
    ))!;
    final meta = (await card.getProperty(player, 'Metadata') as DBusDict).mapStringVariant();
    expect((meta['mpris:artUrl'] as DBusString).value, startsWith('file:///tmp/'));
  });

  test('второй плеер на ту же шину имя не забирает', () async {
    final second = await Mpris.start(playback, art: (_) async => null, bus: DBusClient(address));
    expect(second, isNull);
  });
}
