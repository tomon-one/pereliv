import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/catalog.dart';
import 'package:pereliv/edit.dart';
import 'package:pereliv/engine.dart';
import 'package:pereliv/kit.dart' show Notes, Tone;
import 'package:pereliv/library.dart';
import 'package:pereliv/lists.dart';
import 'package:pereliv/playback.dart';
import 'package:pereliv/screen.dart';
import 'package:pereliv/shapes.dart' show Glyph, GlyphIcon;

import 'playback_test.dart' show FakeSound;

const _built = 'linux/engine/${Engine.fileName}';

void main() {
  test('имя по тегам: «Исполнитель - Название», без «/» и точки в начале', () {
    expect(nameByTags('Cascada', 'Bad Boy'), 'Cascada - Bad Boy');
    expect(nameByTags(null, 'Тон'), 'Тон');
    expect(nameByTags('AC/DC', '.hidden'), 'AC-DC - .hidden');
    expect(nameByTags('Кто\u001b[31m', 'Две\nстроки\r'), 'Кто [31m - Две строки');
    expect(nameByTags('', '..x'), 'x');
    // Годно и на телефоне: без «:» и прочего запретного, без точек в конце
    expect(nameByTags('The Cardigans', '03.45: No Sleep'), 'The Cardigans - 03.45 - No Sleep');
    expect(nameByTags('pupsies', 'Misery.'), 'pupsies - Misery');
    expect(nameByTags('A', 'Why? "Me" <a|b> *x*'), "A - Why 'Me' -a-b- x");
  });

  test('переименовали файл: списки и очередь — за ним, играющий остаётся', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-moved-');
    addTearDown(() => dir.deleteSync(recursive: true));
    Track t(String p) => Track(
      path: p,
      modified: 0,
      size: 0,
      info: const TrackInfo(title: 'x'),
    );
    final lists = Lists(File('${dir.path}/l.json'));
    lists.toggleFavorite('/m/a.flac');
    lists.toggleIn(lists.create('П'), '/m/a.flac');
    lists.setOwn([t('/m/b.flac'), t('/m/a.flac')]);
    lists.moved('/m/a.flac', '/m/new.flac');
    expect(lists.favorites, ['/m/new.flac']);
    expect(lists.playlists.single.paths, ['/m/new.flac']);
    expect(lists.own.map((p) => p.path), ['/m/b.flac', '/m/new.flac']);

    final sound = FakeSound();
    final playback = Playback(sound: sound, memory: File('${dir.path}/s.json'))
      ..setLibrary([t('/m/a.flac'), t('/m/b.flac')])
      ..playAt(0);
    playback.moved('/m/a.flac', t('/m/new.flac'));
    expect(playback.current!.path, '/m/new.flac');
    playback.setLibrary([t('/m/new.flac'), t('/m/b.flac')]);
    expect(playback.current!.path, '/m/new.flac', reason: 'обход нашёл новый путь — играющий на месте');
  });

  testWidgets('«Изменить трек…»: название и имя файла на настоящем FLAC', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-edit-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final flac = '${dir.path}/тон.flac';
    final made = await tester.runAsync(
      () => Process.run('ffmpeg', [
        '-v',
        'error',
        '-y',
        '-f',
        'lavfi',
        '-i',
        'sine=duration=1',
        '-metadata',
        'title=Тон',
        flac,
      ]),
    );
    final engine = Engine.open(_built);
    if (made!.exitCode != 0 || engine == null) {
      markTestSkipped('нет ffmpeg или движка');
      return;
    }
    final track = Track(path: flac, modified: 0, size: 0, info: engine.info(flac)!);
    Saved? saved;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EditTrack(
            track: track,
            covers: Covers((_) async => null),
            enginePath: _built,
            onSaved: (s) => saved = s,
          ),
        ),
      ),
    );
    await tester.enterText(find.widgetWithText(TextField, 'Год'), '99');
    await tester.tap(find.text('Сохранить'));
    await tester.pump();
    expect(find.text('Год — четыре цифры'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, 'Год'), '');
    await tester.enterText(find.widgetWithText(TextField, 'Название'), 'Новое');
    await tester.enterText(find.widgetWithText(TextField, 'Исполнитель'), 'Кто-то');
    // Имя файла — на вкладке «Файл»
    await tester.tap(find.text('Файл'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('По тегам'));
    await tester.tap(find.text('Сохранить'));
    // Запись идёт в фоновом потоке — дождаться по-настоящему
    for (var i = 0; i < 100 && saved == null; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    final to = '${dir.path}/Кто-то - Новое.flac';
    expect(saved, (from: flac, to: to));
    expect(File(flac).existsSync(), isFalse);
    final info = engine.info(to)!;
    expect((info.title, info.artist), ('Новое', 'Кто-то'));
  });

  testWidgets('каталоги: индикатор поиска, применение тегов, ремиксы и источник', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-catalog-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final lists = Lists(File('${dir.path}/l.json'));
    const track = Track(
      path: '/m/bad boy.flac',
      modified: 0,
      size: 0,
      info: TrackInfo(title: 'Bad Boy', artist: 'Cascada'),
    );
    var found = const [
      Found(source: 'Apple Music', title: 'Bad Boy (KYANU Remix)', artist: 'Cascada', album: 'Single', year: '2022'),
      Found(source: 'Deezer', title: 'Bad Boy', artist: 'Cascada', album: 'Everytime We Touch', albumId: 7),
    ];
    var offline = false;
    final firstSearch = Completer<void>();
    lists.setOrigin(track.path, 'Deezer', at: DateTime(2026, 10, 1));
    // Окно высокое: пункты должны поместиться
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 1600);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(extensions: [Tone.light.copyWith(motion: true)]),
        home: Scaffold(
          body: EditTrack(
            track: track,
            covers: Covers((_) async => null),
            onSaved: (_) {},
            lists: lists,
            search: (_) async {
              await firstSearch.future;
              if (offline) throw const CatalogsSilent();
              return found;
            },
            yearOf: (_) async => '2006',
          ),
        ),
      ),
    );
    expect(find.text('Теги из Deezer, 1 октября 2026'), findsOneWidget);
    await tester.tap(find.text('Найти оригинал в каталогах'));
    await tester.pump();
    expect(find.text('Идёт поиск…'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    final scanning = find.byWidgetPredicate(
      (w) => w is Transform && w.child is GlyphIcon && (w.child as GlyphIcon).glyph == Glyph.globeSearch,
    );
    final before = tester.widget<Transform>(scanning).transform.getTranslation();
    await tester.pump(const Duration(milliseconds: 220));
    expect(tester.widget<Transform>(scanning).transform.getTranslation(), isNot(before));
    firstSearch.complete();
    await tester.pumpAndSettle();
    expect(scanning, findsNothing);
    expect(find.text('В каталогах только ремиксы и переделки'), findsNothing);
    await tester.tap(find.text('Bad Boy — Cascada'));
    await tester.pumpAndSettle();
    // Год Deezer — отдельным запросом; альбом и год — варианты у полей
    expect(find.text('Deezer: Everytime We Touch'), findsOneWidget);
    expect(find.text('Deezer: 2006'), findsOneWidget);
    expect(find.text('Применить теги: альбом, год'), findsOneWidget);
    await tester.tap(find.text('взять').first);
    await tester.pump();
    expect(find.widgetWithText(TextField, 'Everytime We Touch'), findsOneWidget);

    // Одни ремиксы — так и сказано
    found = const [Found(source: 'Apple Music', title: 'Bad Boy (Remix)', artist: 'Cascada')];
    await tester.tap(find.text('Найти оригинал в каталогах'));
    await tester.pumpAndSettle();
    expect(find.text('В каталогах только ремиксы и переделки'), findsOneWidget);

    offline = true;
    await tester.tap(find.text('Найти оригинал в каталогах'));
    await tester.pumpAndSettle();
    expect(Notes.instance.shown?.text, contains('нет связи'));
    expect(find.textContaining('не нашлось'), findsNothing);
    expect(find.text('В каталогах только ремиксы и переделки'), findsNothing);
    Notes.instance.dismiss();
  });

  testWidgets('на ширине телефона помещаются теги с обложкой и вкладка «Файл»', (tester) async {
    tester.view.physicalSize = const Size(393, 852);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const track = Track(
      path: '/нет/The Cardigans - Iron Man.flac',
      modified: 0,
      size: 0,
      info: TrackInfo(title: 'Iron Man'),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) =>
                  EditTrack(track: track, covers: Covers((_) async => null), enginePath: _built, onSaved: (_) {}),
            ),
            child: const Text('открыть'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('открыть'));
    await tester.pumpAndSettle();
    for (final label in ['Название', 'Исполнитель', 'Альбом']) {
      expect(tester.getSize(find.widgetWithText(TextField, label)).width, greaterThan(280), reason: label);
    }
    expect(tester.getSize(find.widgetWithText(TextField, 'Год')).width, greaterThanOrEqualTo(120));
    await tester.tap(find.text('Файл'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.widgetWithText(TextField, 'Имя файла')).width, greaterThan(280));
    await tester.tap(find.text('Теги'));
    await tester.pumpAndSettle();
    expect(find.text('Выбрать обложку…'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Выбрать обложку…')).dy,
      lessThan(tester.getTopLeft(find.widgetWithText(TextField, 'Название')).dy),
    );
    expect(tester.takeException(), isNull);
  });
}
