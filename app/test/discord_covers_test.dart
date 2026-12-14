import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/catalog.dart';
import 'package:pereliv/discord.dart';
import 'package:pereliv/engine.dart';
import 'package:pereliv/kit.dart' show SettingRow;
import 'package:pereliv/library.dart';
import 'package:pereliv/playback.dart';
import 'package:pereliv/settings.dart';
import 'package:pereliv/upload.dart';

import 'playback_test.dart' show FakeSound;

Track _track(String name, {bool cover = true}) => Track(
  path: '/m/$name.flac',
  modified: 7,
  size: 1,
  info: TrackInfo(title: name, hasCover: cover),
);

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('pereliv-dcovers-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('настройки запоминаются, файл — только владельцу; своя картинка — только https', () {
    final file = File('${dir.path}/discord.json');
    final s = DiscordSettings(file)..load();
    expect((s.show, s.covers, s.host, s.appIcon, s.heart), (true, false, CoverHost.litterbox, true, true));
    s.update((s) {
      s.covers = true;
      s.host = CoverHost.imgur;
      s.imgurKey = 'abcd1234';
      s.customImage = 'http://x/y.png';
    });
    expect(s.customImageUrl, isNull);
    s.update((s) => s.customImage = 'https://x/y.png');
    expect(s.customImageUrl, 'https://x/y.png');
    final again = DiscordSettings(file)..load();
    expect((again.covers, again.host, again.imgurKey), (true, CoverHost.imgur, 'abcd1234'));
    expect(file.statSync().modeString(), 'rw-------');
  });

  test('обложка кладётся один раз; Litterbox — заново до срока; другое хранилище — заново', () async {
    final settings = DiscordSettings(File('${dir.path}/d.json'))..covers = true;
    var uploads = 0;
    final share = CoverShare(
      File('${dir.path}/c.json'),
      settings: settings,
      coverOf: (_) async => Uint8List.fromList([1, 2, 3]),
      upload: (jpeg, host, {imgurKey}) async => 'https://${host.name}/${++uploads}.jpg',
    );
    final t = _track('a');
    await share.ensure(t);
    await share.ensure(t);
    expect(uploads, 1);
    expect(share.urlFor(t), 'https://litterbox/1.jpg');
    // Через 71 час срок на исходе — ссылки нет, кладётся заново
    expect(share.urlFor(t, now: DateTime.now().add(const Duration(hours: 71))), isNull);
    settings.host = CoverHost.catbox;
    expect(share.urlFor(t), isNull);
    await share.ensure(t);
    expect(share.urlFor(t), 'https://catbox/2.jpg');
    expect(share.urlFor(t, now: DateTime.now().add(const Duration(days: 400))), 'https://catbox/2.jpg');
    // Память переживает перезапуск
    final again = CoverShare(File('${dir.path}/c.json'), settings: settings, coverOf: (_) async => null)..load();
    expect(again.urlFor(t), 'https://catbox/2.jpg');
    // Без согласия и без обложки — ничего не уходит
    settings.covers = false;
    await share.ensure(_track('b'));
    settings.covers = true;
    await share.ensure(_track('c', cover: false));
    expect(uploads, 2);
  });

  test('автовыбор пропускает Imgur без ключа и запоминает сервис с рабочей ссылкой', () async {
    final file = File('${dir.path}/discord.json');
    final settings = DiscordSettings(file)..update((s) {
      s.covers = true;
      s.autoHost = true;
      s.host = CoverHost.imgur;
    });
    final uploads = <CoverHost>[];
    final checked = <CoverHost>[];
    final jpeg = Uint8List.fromList([1, 2, 3]);
    final share = CoverShare(
      File('${dir.path}/covers.json'),
      settings: settings,
      coverOf: (_) async => jpeg,
      upload: (bytes, host, {imgurKey}) async {
        expect(bytes, jpeg);
        uploads.add(host);
        return 'https://${host.imageHost}/cover.jpg';
      },
      verify: (url, bytes, host) async {
        expect(url, 'https://${host.imageHost}/cover.jpg');
        expect(bytes, jpeg);
        checked.add(host);
        return host == CoverHost.litterbox;
      },
    );
    final track = _track('Песня');
    await share.ensure(track);
    expect(uploads, [CoverHost.catbox, CoverHost.litterbox]);
    expect(checked, uploads);
    expect(share.urlFor(track), 'https://litter.catbox.moe/cover.jpg');
    final loaded = DiscordSettings(file)..load();
    expect((loaded.autoHost, loaded.host), (true, CoverHost.litterbox));
    await share.ensure(_track('Следующая'));
    expect(uploads.last, CoverHost.litterbox);
    expect(uploads, hasLength(3));
  });

  test('все сервисы отказали: прежний остаётся и проверка ждёт десять смен трека', () async {
    final settings = DiscordSettings(File('${dir.path}/discord.json'))
      ..covers = true
      ..autoHost = true
      ..host = CoverHost.catbox
      ..imgurKey = 'id';
    final uploads = <CoverHost>[];
    final share = CoverShare(
      File('${dir.path}/covers.json'),
      settings: settings,
      coverOf: (_) async => Uint8List(1),
      catalog: (track) async => track.info.hasCover ? null : 'https://catalog.test/cover.jpg',
      upload: (_, host, {imgurKey}) async {
        if (host == CoverHost.imgur) expect(imgurKey, 'id');
        uploads.add(host);
        return null;
      },
    );
    final first = _track('Песня');
    await share.ensure(first);
    final round = [CoverHost.catbox, CoverHost.litterbox, CoverHost.imgur, CoverHost.zeroX0];
    expect(uploads, round);
    expect(settings.host, CoverHost.catbox);
    for (var i = 0; i < 12; i++) {
      await share.ensure(first);
    }
    for (var i = 0; i < 9; i++) {
      final track = _track('Трек $i', cover: false);
      await share.ensure(track);
      expect(share.urlFor(track), 'https://catalog.test/cover.jpg');
    }
    expect(uploads, round);
    final tenth = _track('Десятая');
    await share.ensure(tenth);
    expect(uploads, [...round, ...round]);
    expect(share.urlFor(tenth), isNull);
    expect(settings.host, CoverHost.catbox);
  });

  test('картинки карточки: обложка, своя картинка, сердечко, значок', () async {
    final settings = DiscordSettings(File('${dir.path}/d.json'));
    final share = CoverShare(
      File('${dir.path}/c.json'),
      settings: settings,
      coverOf: (_) async => Uint8List(1),
      upload: (jpeg, host, {imgurKey}) async => 'https://h/c.jpg',
    );
    final favorites = <String>{};
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'));
    final discord = Discord(
      playback,
      environment: {'XDG_RUNTIME_DIR': dir.path},
      icon: 'https://icon',
      settings: settings,
      share: share,
      isFavorite: favorites.contains,
    );
    addTearDown(discord.close);
    final a = _track('a');
    final bare = _track('b', cover: false);
    // Свои обложки выключены — значок
    expect(discord.imagesFor(a), (large: 'https://icon', small: null, smallText: null));
    // Включены: пока кладётся — значок, потом обложка и значок в углу
    settings.covers = true;
    expect(discord.imagesFor(a).large, 'https://icon');
    await share.ensure(a);
    expect(discord.imagesFor(a), (large: 'https://h/c.jpg', small: 'https://icon', smallText: 'Перелив'));
    // Любимый — сердечко в углу
    favorites.add(a.path);
    expect(discord.imagesFor(a).small, heartImage);
    // Без обложки — своя картинка
    settings.customImage = 'https://my/pic.png';
    expect(discord.imagesFor(bare).large, 'https://my/pic.png');
  });

  testWidgets('свои обложки включаются только после согласия', (tester) async {
    final settings = DiscordSettings(File('${dir.path}/d.json'));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 1600);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showSettings(context, playback, discord: settings),
            child: const Text('открыть'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('открыть'));
    await tester.pumpAndSettle();
    // Настройки — вкладками: открыть раздел
    await tester.tap(find.text('Discord').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Показывать обложки'));
    await tester.pumpAndSettle();
    expect(find.text('Показывать обложки?'), findsOneWidget);
    await tester.tap(find.text('Нет'));
    await tester.pumpAndSettle();
    expect(settings.covers, isFalse);
    await tester.tap(find.text('Показывать обложки'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Показывать'));
    await tester.pumpAndSettle();
    expect(settings.covers, isTrue);
    expect(find.text(CoverHost.litterbox.label), findsOneWidget);
    await tester.tap(find.text(CoverHost.litterbox.label));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Автоматически'));
    await tester.pumpAndSettle();
    expect(settings.autoHost, isTrue);
    expect(find.text('Текущий сервис — Litterbox'), findsOneWidget);
    expect(find.text('Без Client ID Imgur пропускается'), findsOneWidget);
    // Ссылка на свою картинку — полем прямо в строке, Enter — сохранить
    final imageRow = find.ancestor(
      of: find.text('Изображение для треков без обложки'),
      matching: find.byType(SettingRow),
    );
    await tester.tap(find.descendant(of: imageRow, matching: find.text('Задать')));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Адрес изображения (HTTPS)'), ' https://x.test/a.png ');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(settings.customImage, 'https://x.test/a.png');
    expect(find.text('Адрес изображения (HTTPS)'), findsNothing);
  });

  test('каталог: тот же исполнитель и альбом, иначе та же песня; чужое — нет', () {
    final t = Track(
      path: '/m/x.flac',
      modified: 1,
      size: 1,
      info: TrackInfo(title: 'Paralyzed', artist: 'The Cardigans', album: 'Gran Turismo (Remastered)', hasCover: true),
    );
    Found f(String artist, String title, String? album, String cover) =>
        Found(source: 'Apple Music', title: title, artist: artist, album: album, cover: cover);
    expect(
      pickCover(t, [
        f('Cardigans Tribute Band', 'Paralyzed', 'Gran Turismo', 'https://a/1000x1000bb.jpg'),
        f('The Cardigans', 'Paralyzed', 'Best Of', 'https://b/1000x1000bb.jpg'),
        f('The Cardigans', 'Paralyzed', 'The Gran Turismo Show', 'https://other/x.jpg'),
        f('The Cardigans', 'Erase/Rewind', 'Gran Turismo', 'https://c/1000x1000bb.jpg'),
      ]),
      'https://c/512x512bb.jpg',
    );
    // Альбома нет — та же песня с другого
    expect(pickCover(t, [f('The Cardigans', 'Paralyzed', 'Best Of', 'https://b/x.jpg')]), 'https://b/x.jpg');
    expect(pickCover(t, [f('Someone Else', 'Paralyzed', 'Gran Turismo', 'https://z/x.jpg')]), isNull);
    expect(pickCover(t, [f('The Cardigans Tribute', 'Paralyzed', 'Gran Turismo', 'https://z/x.jpg')]), isNull);
    expect(pickCover(t, [f('The Cardigans', 'Paralyzed Again', 'Gran Turismo II', 'https://z/x.jpg')]), isNull);
    expect(firstArtist('дора;МЭЙБИ БЭЙБИ'), 'дора');
    expect(firstArtist('Alex C. feat. Yass'), 'Alex C.');
  });

  test('запоздалый ответ каталога не подменяет обложку нового трека и не запускает загрузку', () async {
    final first = Completer<String?>();
    final share = CoverShare(
      File('${dir.path}/late.json'),
      settings: DiscordSettings(File('${dir.path}/d.json'))..covers = true,
      coverOf: (_) async => fail('Отправляется обложка прошлого трека'),
      catalog: (t) async => t.title == 'A' ? first.future : 'https://catalog/B.jpg',
    );
    Track t(String name) => Track(
      path: '/m/$name.flac', modified: 1, size: 1,
      info: TrackInfo(title: name, artist: 'C', album: 'Общий', hasCover: true),
    );
    final pending = share.ensure(t('A'));
    await share.ensure(t('B'));
    first.complete(null);
    await pending;
    expect(share.urlFor(t('B')), 'https://catalog/B.jpg');
  });

  test('обложка каталога переживает перезапуск, при промахе используется обложка из файла', () async {
    final settings = DiscordSettings(File('${dir.path}/d.json'))..covers = true;
    var uploads = 0;
    final asked = <String>[];
    final share = CoverShare(
      File('${dir.path}/c.json'),
      settings: settings,
      coverOf: (_) async => Uint8List.fromList([1]),
      upload: (jpeg, host, {imgurKey}) async {
        uploads++;
        return 'https://${host.name}/$uploads.jpg';
      },
      catalog: (t) async {
        asked.add(t.title);
        return t.info.album == 'есть' ? 'https://catalog/${t.info.album}.jpg' : null;
      },
    );
    Track t(String title, String album, {bool cover = true}) => Track(
      path: '/m/$title.flac',
      modified: 1,
      size: 1,
      info: TrackInfo(title: title, artist: 'A', album: album, hasCover: cover),
    );
    await share.ensure(t('из каталога', 'есть'));
    expect(share.urlFor(t('a', 'есть')), 'https://catalog/есть.jpg');
    final again = CoverShare(
      File('${dir.path}/c.json'),
      settings: settings,
      coverOf: share.coverOf,
      upload: share.upload,
      catalog: share.catalog,
    )..load();
    await again.ensure(t('a', 'есть'));
    expect(again.urlFor(t('a', 'есть')), 'https://catalog/есть.jpg');
    expect(uploads, 0);

    await again.ensure(t('b', 'пусто'));
    expect(again.urlFor(t('b', 'пусто')), 'https://litterbox/1.jpg');
    await again.ensure(t('e', 'пусто', cover: false));
    expect(again.urlFor(t('e', 'пусто', cover: false)), isNull);
    expect(asked, ['из каталога', 'b']);
    expect(uploads, 1);
  });
}
