import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/edit.dart' show TrackEditing;
import 'package:pereliv/engine.dart';
import 'package:pereliv/kit.dart';
import 'package:pereliv/library.dart';
import 'package:pereliv/lists.dart';
import 'package:pereliv/playback.dart';
import 'package:pereliv/screen.dart';
import 'package:pereliv/settings.dart' show showLicenses;
import 'package:pereliv/shapes.dart';
import 'package:pereliv/side.dart' show showTrackMenu;

import 'glyph_finder.dart';

import 'package:pereliv/welcome.dart';

import 'playback_test.dart' show FakeSound;

Track _track(String title, String artist, String album) => Track(
  path: '/m/$title.flac',
  modified: 0,
  size: 0,
  info: TrackInfo(title: title, artist: artist, album: album, seconds: 200),
);

/// Списки в памяти: файл во временной папке, которая не создаётся.
Lists _lists() => Lists(File('${Directory.systemTemp.path}/pereliv-нет/lists.json'));

void main() {
  test('число треков склоняется', () {
    expect([1, 2, 5, 11, 12, 14, 21, 22, 25, 111, 112, 152, 157].map(tracksLabel), [
      '1 трек',
      '2 трека',
      '5 треков',
      '11 треков',
      '12 треков',
      '14 треков',
      '21 трек',
      '22 трека',
      '25 треков',
      '111 треков',
      '112 треков',
      '152 трека',
      '157 треков',
    ]);
  });

  test('порядок: исполнитель, альбом, название', () {
    final order = libraryOrder([_track('Б', 'Zeta', 'X'), _track('А', 'alpha', 'Y'), _track('В', 'Alpha', 'X')]);
    expect(order.map((t) => t.title), ['В', 'А', 'Б']);
  });

  test('одна сортировка: название, исполнитель, альбом, дата добавления; направление; «Свой» — как есть', () {
    Track t(String title, String artist, String album, int added) => Track(
      path: '/m/$title.flac',
      modified: 0,
      size: 0,
      added: added,
      info: TrackInfo(title: title, artist: artist, album: album),
    );
    final all = [t('В', 'Б', 'Я', 2), t('А', 'В', 'Ю', 3), t('Б', 'А', 'Э', 1)];
    List<String> by(LibraryOrder o, {bool down = false}) => [for (final x in sortTracks(all, o, down: down)) x.title];
    expect(by(LibraryOrder.title), ['А', 'Б', 'В']);
    expect(by(LibraryOrder.title, down: true), ['В', 'Б', 'А']);
    expect(by(LibraryOrder.artist), ['Б', 'В', 'А']);
    expect(by(LibraryOrder.album), ['Б', 'А', 'В']);
    // Новые первыми, наоборот — старые
    expect(by(LibraryOrder.added), ['А', 'В', 'Б']);
    expect(by(LibraryOrder.added, down: true), ['Б', 'В', 'А']);
    expect(by(LibraryOrder.own), ['В', 'А', 'Б']);
  });

  testWidgets('панель: нажатие в скруглённом углу не проходит в библиотеку под ней', (tester) async {
    var under = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: () => under++),
            ),
            Center(
              child: SizedBox(
                width: 760,
                child: PlayerBar(
                  playback: Playback(sound: FakeSound(), memory: File('${Directory.systemTemp.path}/pereliv-нет/s.json')),
                  covers: Covers((_) async => null),
                  lists: _lists(),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    final bar = tester.getRect(find.byType(PlayerBar));
    for (final corner in [bar.bottomLeft + const Offset(2, -2), bar.bottomRight + const Offset(-2, -2)]) {
      await tester.tapAt(corner);
      await tester.pump(const Duration(milliseconds: 500));
    }
    expect(under, 0);
    await tester.tapAt(bar.topLeft - const Offset(4, 4));
    await tester.pump(const Duration(milliseconds: 500));
    expect(under, 1);
  });

  testWidgets('лицензии: текст GPL, адрес исходников и чужой код движка', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(onPressed: () => showLicenses(context), child: const Text('открыть')),
        ),
      ),
    );
    await tester.tap(find.text('открыть'));
    // Чтение NOTICES Flutter идёт настоящим временем
    for (var i = 0; i < 50 && find.textContaining('libopus').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
    }
    expect(find.textContaining('github.com/tomon-one/pereliv'), findsWidgets);
    expect(find.textContaining('Version 3, 29 June 2007'), findsOneWidget);
    expect(find.textContaining('symphonia'), findsWidgets);
    expect(find.textContaining('libopus'), findsOneWidget);
  });

  testWidgets('клавиши: пробел — пауза, стрелки — перемотка на шаг; в поле ввода клавиши — полю', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-keys-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final sound = FakeSound();
    final playback = Playback(sound: sound, memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Первая', 'Кто-то', 'А')])
      ..playAt(0)
      ..seekStep = 7;
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: _lists()),
      ),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(playback.playing, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    expect(playback.position, 7);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    expect(playback.position, 0);
    // Поле имени нового плейлиста в панели — пробел ему, плеер не трогается
    await tester.sendKeyEvent(LogicalKeyboardKey.keyQ);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Плейлисты'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Новый плейлист'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(playback.playing, isFalse);
  });

  testWidgets('пробел управляет воспроизведением после клика мимо поля поиска', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-space-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Первая', 'Кто-то', 'А')])
      ..playAt(0);
    await tester.pumpWidget(
      MaterialApp(home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: _lists())),
    );
    await tester.tap(find.byTooltip('Поиск по библиотеке (Ctrl+F)'));
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.focusNode!.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.space, character: ' ');
    expect(playback.playing, isTrue);
    final inBar = find.descendant(of: find.byType(PlayerBar), matching: find.text('Первая'));
    await tester.tap(inBar, kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(field.focusNode!.hasFocus, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(playback.playing, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(playback.playing, isTrue);
  });

  testWidgets('удаление играющего файла сразу включает следующий трек', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-delete-playing-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/playing.flac')..createSync();
    final track = Track(path: file.path, modified: 0, size: 0, info: const TrackInfo(title: 'Играющий'));
    final next = _track('Следующий', 'Кто-то', 'А');
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([track, next])
      ..eraseNow = true
      ..playAt(0);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: _lists(), onEdited: (_) {}),
      ),
    );
    final context = tester.element(find.byType(PlayerBar));
    late Future<void> removing;
    await tester.runAsync(() async {
      removing = TrackEditing.maybeOf(context)!.remove!(context, track);
    });
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('Удалить'));
      await removing.timeout(const Duration(seconds: 5));
    });
    await tester.pumpAndSettle();
    expect(file.existsSync(), isFalse);
    expect(playback.current, next);
    expect(playback.playing, isTrue);
    expect(playback.queue, [next]);
  });

  testWidgets('клавиши — по месту на клавиатуре: любая раскладка и Caps Lock', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-keys-layout-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Первая', 'Кто-то', 'А')])
      ..playAt(0);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: _lists()),
      ),
    );
    await tester.pump();
    Future<void> press(PhysicalKeyboardKey where, LogicalKeyboardKey what, String character) async {
      await tester.sendKeyDownEvent(what, physicalKey: where, character: character);
      await tester.sendKeyUpEvent(what, physicalKey: where);
    }

    // Раскладка, где на месте S другая буква (в тестах эмулятор знает только латиницу), и «S» с Caps Lock
    await press(PhysicalKeyboardKey.keyS, LogicalKeyboardKey.keyY, 'y');
    expect(playback.shuffle, isTrue);
    await press(PhysicalKeyboardKey.keyS, LogicalKeyboardKey.keyS, 'S');
    expect(playback.shuffle, isFalse);
    await press(PhysicalKeyboardKey.keyR, LogicalKeyboardKey.keyP, 'p');
    expect(playback.repeat, isNot(Repeat.off));
  });

  test('«ё» — рядом с «е», не после «я»', () {
    final order = libraryOrder([_track('Ёж', 'А', 'А'), _track('Яблоко', 'А', 'А'), _track('Ель', 'А', 'А')]);
    expect(order.map((t) => t.title), ['Ёж', 'Ель', 'Яблоко']);
  });

  test('свой порядок: как расставили; новое — в конце; переименованный — на своём месте', () {
    final a = _track('А', 'X', '1'), b = _track('Б', 'X', '1'), c = _track('В', 'X', '1');
    final own = [OwnPlace.of(c), OwnPlace.of(a), OwnPlace.of(b)];
    expect(arrange([a, b, c], LibraryOrder.own, own).map((t) => t.title), ['В', 'А', 'Б']);
    expect(arrange([a, b, c], LibraryOrder.artist, own).map((t) => t.title), ['А', 'Б', 'В']);
    // «А» переименовали: путь другой, теги те же; появился «Г»
    final renamed = Track(path: '/m/новое имя.flac', modified: 0, size: 0, info: a.info);
    final d = _track('Г', 'X', '1');
    expect(arrange([renamed, b, c, d], LibraryOrder.own, own).map((t) => t.path), [
      c.path,
      renamed.path,
      b.path,
      d.path,
    ]);
    // Ещё не расставляли — по исполнителю
    expect(arrange([c, a], LibraryOrder.own, const []).map((t) => t.title), ['А', 'В']);
  });

  test('часы', () {
    expect(clock(0), '0:00');
    expect(clock(187.9), '3:07');
    expect(clock(double.nan), '0:00');
    expect(clock(3599), '59:59');
    expect(clock(3600), '1:00:00');
    expect(clock(3725), '1:02:05');
  });

  testWidgets('сетка: нажал на обложку — играет, панель показывает трек', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-screen-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final sound = FakeSound();
    final playback = Playback(sound: sound, memory: File('${dir.path}/state.json'))
      ..setLibrary([_track('Первая', 'Кто-то', 'А'), _track('Вторая', 'Кто-то', 'А')]);
    final covers = Covers((_) async => null);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: covers, lists: _lists()),
      ),
    );
    expect(find.text('Ничего не играет'), findsOneWidget);

    await tester.tap(find.text('Вторая'));
    await tester.pump();
    expect(sound.log, contains('play /m/Вторая.flac 0.0'));
    // Название — и в сетке, и в панели
    expect(find.text('Вторая'), findsNWidgets(2));
    expect(find.byTooltip('Пауза'), findsOneWidget);

    await tester.tap(find.byTooltip('Пауза'));
    await tester.pump();
    expect(sound.lastPaused, isTrue);
    expect(find.byTooltip('Играть'), findsOneWidget);
  });

  testWidgets('пустая библиотека говорит об этом', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-empty-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'));
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: _lists()),
      ),
    );
    expect(find.text('Музыки пока нет'), findsOneWidget);

    // Папки музыки нет (диск не подключён) — так и сказано
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(
          playback: playback,
          covers: Covers((_) async => null),
          lists: _lists(),
          musicFolder: '${dir.path}/нет',
        ),
      ),
    );
    expect(find.text('Нет папки музыки: ${dir.path}/нет'), findsOneWidget);

    // Папка есть: сказано, какая; нет прав — «не читается», а не «музыки нет»
    final music = Directory('${dir.path}/музыка')..createSync();
    Widget at() => MaterialApp(
      home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: _lists(), musicFolder: music.path),
    );
    await tester.pumpWidget(at());
    expect(find.text('Музыки пока нет в ${music.path}'), findsOneWidget);
    Process.runSync('chmod', ['000', music.path]);
    addTearDown(() => Process.runSync('chmod', ['755', music.path]));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(at());
    expect(find.text('Папка музыки не читается: ${music.path}'), findsOneWidget);
  });

  testWidgets('поиск по библиотеке: лупа — свои треки; Ctrl+F и Esc', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-search-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final sound = FakeSound();
    final playback = Playback(sound: sound, memory: File('${dir.path}/s.json'))
      ..setLibrary([
        _track('Первая', 'Кто-то', 'А'),
        _track('Ёлка', 'Другой', 'Зима'),
        _track('Третья', 'Кто-то', 'Лето'),
      ]);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(
          playback: playback,
          covers: Covers((_) async => null),
          lists: _lists(),
        ),
      ),
    );
    await tester.pump();

    // Регистр и «ё» — без разницы; слова — в любом из полей
    await tester.tap(find.byTooltip('Поиск по библиотеке (Ctrl+F)'));
    await tester.pump();
    await tester.pump();
    // Поле в фокусе сразу — печатать можно, не нажимая на него (телефон: клавиатура)
    tester.testTextInput.enterText('ЕЛКА');
    await tester.pump();
    expect(find.text('Первая'), findsNothing);
    expect(find.text('Ёлка'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'кто лето');
    await tester.pump();
    expect(find.text('Третья'), findsOneWidget);
    expect(find.text('Первая'), findsNothing);
    // Нажатие — играет тот самый трек библиотеки
    await tester.tap(find.text('Третья'));
    await tester.pump();
    expect(sound.log, contains('play /m/Третья.flac 0.0'));
    await tester.enterText(find.byType(TextField), 'нет такого');
    await tester.pump();
    expect(find.text('Ничего не нашлось'), findsOneWidget);

    // Esc — поиск закрыт, снова все; Ctrl+F — открыт
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(find.text('Первая'), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(find.byType(TextField), findsOneWidget);
  });

  testWidgets('переход к играющему треку с пустым и заполненным поиском', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-show-playing-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([for (var i = 0; i < 48; i++) _track('Песня $i', i.isEven ? 'Первый' : 'Второй', 'А')])
      ..order = LibraryOrder.own
      ..view = LibraryView.listening
      ..playAt(24);
    await tester.pumpWidget(
      MaterialApp(home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: _lists())),
    );
    await tester.tap(find.byTooltip('Поиск по библиотеке (Ctrl+F)'));
    await tester.pumpAndSettle();
    tester.widget<ReorderableListView>(find.byType(ReorderableListView)).scrollController!.jumpTo(0);
    await tester.pumpAndSettle();

    final title = find.text('Песня 24');
    final inBar = find.descendant(of: find.byType(PlayerBar), matching: title);
    Future<void> showPlaying() async {
      expect(title.hitTestable(), findsOneWidget);
      await tester.tap(inBar);
      await tester.pumpAndSettle();
      expect(title.hitTestable(), findsNWidgets(2));
    }

    await showPlaying();
    expect(find.byType(TextField), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Первый');
    await tester.pumpAndSettle();
    await showPlaying();
    expect(find.widgetWithText(TextField, 'Первый'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Второй');
    await tester.pumpAndSettle();
    await showPlaying();
    expect(find.byType(TextField), findsNothing);
  });

  testWidgets('«Прослушивание»: широкое — обложка и список, узкое — только список', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-listen-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Первая', 'Кто-то', 'А'), _track('Вторая', 'Кто-то', 'А')])
      ..playAt(0);
    final covers = Covers((_) async => null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: covers, lists: _lists()),
      ),
    );

    // Нажатие по обложке в панели — «Прослушивание»
    await tester.tap(find.byTooltip('Обложка крупно').first); // и в панели, и в «Сейчас играет»
    // Смена вида — растворением: дождаться, пока прежний уйдёт
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(playback.view, LibraryView.listening);
    expect(find.text('3:20'), findsNWidgets(2)); // длина у двух строк
    expect(find.text('−3:20'), findsOneWidget); // часы в панели: осталось
    expect(find.byType(AspectRatio), findsWidgets);

    tester.view.physicalSize = const Size(800, 800);
    await tester.pump();
    expect(find.text('Вторая'), findsOneWidget);
    await tester.tap(find.text('Вторая'));
    await tester.pump();
    expect(playback.current!.title, 'Вторая');
  });

  testWidgets('часы: щелчок — осталось, прошло, прошло и всего; выбор помнится', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-clock-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final sound = FakeSound();
    final playback = Playback(sound: sound, memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Первая', 'Кто-то', 'А')])
      ..playAt(0);
    sound.playing = (id: sound.playing!.id, seconds: 65);
    playback.tick();
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: _lists()),
      ),
    );
    expect(find.text('−2:15'), findsOneWidget);
    await tester.tap(find.text('−2:15'));
    await tester.pump();
    expect(find.text('1:05'), findsOneWidget);
    await tester.tap(find.text('1:05'));
    await tester.pump();
    expect(find.text('1:05 / 3:20'), findsOneWidget);
    final again = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))..restore(play: false);
    expect(again.clock, Clock.both);
  });

  testWidgets('мини-вид: узкое или низкое окно — обложка, название, три кнопки, полоса', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-mini-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Первая', 'Кто-то', 'А'), _track('Вторая', 'Кто-то', 'А')])
      ..playAt(0);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(500, 300);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: _lists()),
      ),
    );
    expect(find.byTooltip('Сетка'), findsNothing);
    expect(find.text('Первая'), findsOneWidget);
    expect(find.byType(LineSlider), findsOneWidget);
    await tester.tap(find.byTooltip('Дальше'));
    await tester.pump();
    expect(playback.current!.title, 'Вторая');
    // Самое маленькое окно — без обложки, но всё помещается
    tester.view.physicalSize = const Size(240, 150);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byTooltip('Пауза'), findsOneWidget);
  });

  testWidgets('телефон в портрете: полная библиотека, шапка и панель в два ряда помещаются', (tester) async {
    onPhone = true;
    addTearDown(() => onPhone = false);
    final dir = Directory.systemTemp.createTempSync('pereliv-phone-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([
        _track('Очень длинное название трека, чтобы не влезло', 'Кто-то', 'Альбом'),
        _track('Вторая', 'Кто-то', 'А'),
      ])
      ..playAt(0);
    tester.view.devicePixelRatio = 1;
    // TECNO POVA 3: 1080×2460 при плотности 2,75
    tester.view.physicalSize = const Size(392, 894);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: _lists()),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(find.byTooltip('Сетка'), findsOneWidget);
    expect(find.byTooltip('Настройки'), findsOneWidget);
    expect(find.text('Вторая'), findsOneWidget);
    expect(find.text('Исполнитель'), findsOneWidget);
    // Поиск — поле на месте названия, тоже помещается; закрыт — как было
    await tester.tap(find.byTooltip('Поиск по библиотеке'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.byTooltip('Закрыть поиск'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Дальше'));
    await tester.pump();
    expect(playback.current!.title, 'Вторая');
    // Громкость — капсулой над значком: нажатие и тяга по всей высоте, значок — без звука и обратно
    await tester.tap(find.byTooltip('Громкость'));
    await tester.pumpAndSettle();
    final capsule = find.bySemanticsLabel('Громкость').last;
    final box = tester.getRect(capsule);
    await tester.tapAt(Offset(box.center.dx, box.top + 14 + (box.height - 28) * 0.25));
    await tester.pump();
    expect(playback.slider, closeTo(0.75, 0.02));
    await tester.dragFrom(Offset(box.center.dx, box.center.dy), Offset(0, box.height));
    await tester.pump();
    expect(playback.slider, 0);
    await tester.tapAt(Offset(box.center.dx, box.top + 14));
    await tester.pump();
    expect(playback.slider, closeTo(1, 0.02));
    await tester.tap(find.byTooltip('Без звука'));
    await tester.pump();
    expect(playback.slider, 0);
    await tester.tap(find.byTooltip('Вернуть звук'));
    await tester.pump();
    expect(playback.slider, closeTo(1, 0.02));
    await tester.tapAt(const Offset(20, 100));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Без звука'), findsNothing);
    // Низкое окно телефона (поворот) — всё равно не мини-вид
    tester.view.physicalSize = const Size(894, 392);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byTooltip('Сетка'), findsOneWidget);
  });

  testWidgets('меню трека, панель по Q: избранное, очередь, плейлист', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-side-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final sound = FakeSound();
    final playback = Playback(sound: sound, memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Первая', 'Кто-то', 'А'), _track('Вторая', 'Кто-то', 'А'), _track('Третья', 'Кто-то', 'А')]);
    final lists = Lists(File('${dir.path}/lists.json'));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(extensions: [Tone.dark.copyWith(motion: true)]),
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: lists),
      ),
    );

    // Правая кнопка по плитке — меню: «В избранное»
    await tester.tap(find.text('Вторая'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('В избранное'));
    await tester.pumpAndSettle();
    expect(lists.favorites, ['/m/Вторая.flac']);

    // На ПК — «Показать в папке» и очередь; выключили в настройках — пункта нет сразу
    await tester.tap(find.text('Вторая'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.text('Показать в папке'), findsOneWidget);
    final edit = find.text('Изменить трек…');
    final playlist = find.text('В плейлист…');
    expect(tester.getBottomLeft(edit).dy, lessThan(tester.getTopLeft(playlist).dy));
    expect(find.text('Играть следующим'), findsNothing);
    final queueMenu = find.text('Очередь');
    final queuePosition = tester.getCenter(queueMenu);
    final below = find.text('Показать в папке');
    final closedY = tester.getCenter(below).dy;
    await tester.tap(queueMenu);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 35));
    expect(tester.getCenter(queueMenu), queuePosition);
    expect(edit, findsOneWidget);
    expect(find.text('Играть следующим'), findsOneWidget);
    final openingY = tester.getCenter(below).dy;
    await tester.pumpAndSettle();
    final openY = tester.getCenter(below).dy;
    expect(openingY, inExclusiveRange(closedY, openY));
    await tester.tap(queueMenu);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 35));
    expect(tester.getCenter(below).dy, inExclusiveRange(closedY, openY));
    await tester.pumpAndSettle();
    expect(find.text('Играть следующим'), findsNothing);
    await tester.tap(queueMenu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('В конец очереди'));
    await tester.pumpAndSettle();
    expect(playback.queue.last.title, 'Вторая');
    final menu = showTrackMenu(
      tester.element(find.byType(PlayerBar)), const Offset(300, 790), playback.library[1], lists,
    );
    await tester.pumpAndSettle();
    final closedNearEdge = tester.getCenter(queueMenu).dy;
    await tester.tap(queueMenu);
    await tester.pumpAndSettle();
    expect(closedNearEdge - tester.getCenter(queueMenu).dy, closeTo(72, 0.1));
    expect(tester.getBottomLeft(below).dy, lessThan(800));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await menu;
    playback.showFolder = false;
    await tester.tap(find.text('Вторая'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.text('Показать в папке'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    // «В плейлист…» — новый плейлист с этим треком
    await tester.tap(find.text('Третья'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('В плейлист…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Новый плейлист'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Вечер');
    await tester.tap(find.byTooltip('Создать плейлист'));
    await tester.pumpAndSettle();
    expect(find.text('Вечер'), findsOneWidget);
    expect(byGlyph(Glyph.check), findsOneWidget);
    await tester.tap(find.text('Готово'));
    await tester.pumpAndSettle();
    expect(lists.playlists.single.paths, ['/m/Третья.flac']);

    // Q — панель; «Избранное» → «Включить»
    await tester.sendKeyEvent(LogicalKeyboardKey.keyQ);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Избранное').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Включить'));
    await tester.pumpAndSettle();
    expect(playback.source, 'Избранное');
    expect(playback.current!.title, 'Вторая');

    // Очередь: играет библиотека с первой — крестик убирает «Дальше»
    playback.playLibrary(0);
    await tester.tap(find.text('Очередь'));
    await tester.pumpAndSettle();
    expect(find.text('2 трека · 7 мин'), findsOneWidget);
    await tester.tap(find.byTooltip('Убрать из очереди').first);
    await tester.pumpAndSettle();
    expect(playback.queue.map((t) => t.title), ['Первая', 'Третья']);

    // «Плейлисты»: новый — полем на месте, имя — карандашом, «Удалить?» — листом внизу
    await tester.tap(find.text('Плейлисты'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Новый плейлист'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Ночь');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(lists.playlists.map((l) => l.name), ['Вечер', 'Ночь']);
    playback.playList([playback.library.first], 'Плейлист «Ночь»');
    await tester.tap(find.byTooltip('Переименовать'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Ночная поездка');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(lists.playlists.last.name, 'Ночная поездка');
    expect(playback.source, 'Плейлист «Ночная поездка»');
    expect(playback.playing, isTrue);
    await tester.tap(find.text('Удалить'));
    await tester.pumpAndSettle();
    expect(find.text('Удалить «Ночная поездка»?'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Удалить «Ночная поездка»?'), findsNothing);
    expect(lists.playlists, hasLength(2));
    await tester.tap(find.text('Удалить'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Удалить').last);
    await tester.pumpAndSettle();
    expect(lists.playlists.map((l) => l.name), ['Вечер']);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byTooltip('Управление плейлистами'), findsNothing);
    await tester.tap(find.byTooltip('Очередь, избранное и плейлисты (Q)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Плейлисты'));
    await tester.pumpAndSettle();
    expect(find.text('Новый плейлист').hitTestable(), findsOneWidget);
  });

  testWidgets('«Добавить треки»: галочка — сразу в плейлисте, снята — убран; поиск', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-add-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Первая', 'Кто-то', 'А'), _track('Вторая', 'Другой', 'Б'), _track('Третья', 'Кто-то', 'В')]);
    final lists = _lists();
    final mix = lists.create('Смесь');
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: lists),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.keyQ);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Плейлисты'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Смесь'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Добавить треки'));
    await tester.pumpAndSettle();
    final window = find.byType(Dialog);
    await tester.tap(find.descendant(of: window, matching: find.text('Третья')));
    await tester.tap(find.descendant(of: window, matching: find.text('Первая')));
    await tester.pump();
    expect(mix.paths, ['/m/Третья.flac', '/m/Первая.flac']);
    expect(find.text('В плейлисте: 2 трека'), findsOneWidget);
    await tester.enterText(find.descendant(of: window, matching: find.byType(TextField)), 'другой');
    await tester.pump();
    expect(find.descendant(of: window, matching: find.text('Первая')), findsNothing);
    await tester.tap(find.descendant(of: window, matching: find.text('Вторая')));
    await tester.enterText(find.descendant(of: window, matching: find.byType(TextField)), '');
    await tester.pump();
    await tester.tap(find.descendant(of: window, matching: find.text('Третья')));
    await tester.pump();
    expect(mix.paths, ['/m/Первая.flac', '/m/Вторая.flac']);
    await tester.tap(find.text('Готово'));
    await tester.pumpAndSettle();
    expect(window, findsNothing);

    lists.toggleIn(mix, '/m/Недоступен.flac');
    lists.move(mix, 2, 1);
    await tester.pumpAndSettle();
    final tracks = find.byType(ReorderableListView);
    final second = find.descendant(of: tracks, matching: find.text('Вторая'));
    final drag = await tester.startGesture(tester.getCenter(second));
    for (var i = 0; i < 6; i++) {
      await drag.moveBy(const Offset(0, -12));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await drag.up();
    await tester.pumpAndSettle();
    expect(mix.paths, ['/m/Вторая.flac', '/m/Первая.flac', '/m/Недоступен.flac']);
  });

  testWidgets('свой порядок: выбор в шапке помнится, строку тянут, нажатие играет', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-own-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final sound = FakeSound();
    final playback = Playback(sound: sound, memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Первая', 'Кто-то', 'А'), _track('Вторая', 'Кто-то', 'А'), _track('Третья', 'Кто-то', 'А')])
      ..view = LibraryView.listening;
    final lists = Lists(File('${dir.path}/lists.json'));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: lists),
      ),
    );

    await tester.tap(find.byTooltip('Порядок в списке'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Свой').last);
    await tester.pumpAndSettle();
    expect(playback.order, LibraryOrder.own);

    // По названию: Вторая, Первая, Третья. «Третью» — наверх
    expect(playback.library.map((t) => t.title), ['Вторая', 'Первая', 'Третья']);
    final gesture = await tester.startGesture(tester.getCenter(find.text('Третья')));
    for (var i = 0; i < 12; i++) {
      await gesture.moveBy(const Offset(0, -12));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await gesture.up();
    await tester.pumpAndSettle();
    expect(playback.library.map((t) => t.title), ['Третья', 'Вторая', 'Первая']);
    expect(lists.own.map((p) => p.path), ['/m/Третья.flac', '/m/Вторая.flac', '/m/Первая.flac']);

    await tester.tap(find.text('Вторая'));
    await tester.pump();
    expect(playback.current!.title, 'Вторая');
    final again = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))..restore(play: false);
    expect(again.order, LibraryOrder.own);
  });

  testWidgets('свой порядок в сетке: плитку подержать и потянуть на другое место', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-owngrid-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Вторая', 'Кто-то', 'А'), _track('Первая', 'Кто-то', 'А'), _track('Третья', 'Кто-то', 'А')])
      ..order = LibraryOrder.own;
    final lists = Lists(File('${dir.path}/lists.json'));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: lists),
      ),
    );
    final gesture = await tester.startGesture(tester.getCenter(find.text('Третья')));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await gesture.moveTo(tester.getCenter(find.text('Вторая')));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(playback.library.map((t) => t.title), ['Третья', 'Вторая', 'Первая']);
    expect(lists.own, hasLength(3));
  });

  testWidgets('свой порядок на телефоне: свайп листает, удержание переносит, подержал и отпустил — меню', (
    tester,
  ) async {
    onPhone = true;
    addTearDown(() => onPhone = false);
    final dir = Directory.systemTemp.createTempSync('pereliv-ownphone-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([for (var i = 0; i < 40; i++) _track('Трек $i', 'Кто-то', 'А')])
      ..order = LibraryOrder.own
      ..view = LibraryView.listening;
    final lists = Lists(File('${dir.path}/lists.json'));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(392, 894);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: lists),
      ),
    );
    List<String> titles() => playback.library.map((t) => t.title).toList();
    final before = titles();
    // Свайп — прокрутка, порядок цел
    await tester.drag(find.text('Трек 2'), const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(titles(), before);
    expect(find.text('Трек 0'), findsNothing);
    await tester.drag(find.byType(ReorderableListView), const Offset(0, 2000));
    await tester.pumpAndSettle();
    // Подержать 350 мс и потянуть — перенос
    final g = await tester.startGesture(tester.getCenter(find.text('Трек 0')));
    await tester.pump(const Duration(milliseconds: 400));
    await g.moveBy(const Offset(0, 20));
    await tester.pump();
    await g.moveTo(tester.getCenter(find.text('Трек 3')) + const Offset(0, 10));
    await tester.pump();
    await g.up();
    await tester.pumpAndSettle();
    expect(titles().indexOf('Трек 0'), greaterThan(0));
    // Перенос — не меню (на телефоне меню — шторка: «В плейлист…», сердце в шапке)
    expect(find.text('В плейлист…'), findsNothing);
    // Подержать и отпустить на месте — меню трека
    final h = await tester.startGesture(tester.getCenter(find.text('Трек 1')));
    await tester.pump(const Duration(milliseconds: 400));
    await h.up();
    await tester.pumpAndSettle();
    expect(find.text('В плейлист…'), findsOneWidget);
    expect(find.byTooltip('В избранное'), findsOneWidget);
    expect(find.text('Играть следующим'), findsNothing);
    await tester.tap(find.text('Очередь'));
    await tester.pumpAndSettle();
    expect(find.text('Играть следующим'), findsOneWidget);
    expect(find.text('В конец очереди'), findsOneWidget);
    expect(find.text('В плейлист…'), findsOneWidget);
    await tester.tap(find.text('Очередь'));
    await tester.pumpAndSettle();
    expect(find.text('Играть следующим'), findsNothing);
    // Шторку закрывает свайп вниз
    await tester.fling(find.text('В плейлист…'), const Offset(0, 400), 1500);
    await tester.pumpAndSettle();
    expect(find.text('В плейлист…'), findsNothing);
  });

  testWidgets('меню трека: удаление внизу, красным и с подтверждением на ПК и телефоне', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-remove-menu-');
    addTearDown(() => dir.deleteSync(recursive: true));
    addTearDown(() => onPhone = false);
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Первая', 'Кто-то', 'А')]);
    final lists = Lists(File('${dir.path}/lists.json'));
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final phone in [false, true]) {
      onPhone = phone;
      tester.view.physicalSize = phone ? const Size(392, 894) : const Size(1280, 800);
      await tester.pumpWidget(
        MaterialApp(
          key: ValueKey(phone),
          home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: lists, onEdited: (_) {}),
        ),
      );
      final track = find.text('Первая');
      if (phone) {
        await tester.longPress(track);
      } else {
        await tester.tap(track, buttons: kSecondaryButton);
      }
      await tester.pumpAndSettle();
      final remove = find.text('Удалить файл…');
      expect(tester.widget<Text>(remove).style?.color, Tone.of(tester.element(remove)).bad);
      expect(tester.getTopLeft(remove).dy, greaterThan(tester.getBottomLeft(find.text('Очередь')).dy));
      await tester.tap(remove);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(find.text('Удалить файл?'), findsOneWidget);
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('настройки: высота строки, перенос брошенного, перечитать теги', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-settings-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Первая', 'Кто-то', 'А')])
      ..view = LibraryView.listening;
    var reread = 0;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(
          playback: playback,
          covers: Covers((_) async => null),
          lists: _lists(),
          onReread: () async => ++reread * 3,
        ),
      ),
    );
    await tester.tap(find.byTooltip('Настройки'));
    await tester.pumpAndSettle();
    // Настройки — вкладками: открыть раздел
    await tester.tap(find.text('Библиотека').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Переносить файлы, брошенные в окно'));
    await tester.pump();
    expect(playback.moveDropped, isTrue);
    await tester.tap(find.text('Перечитать теги всех файлов'));
    await tester.pumpAndSettle();
    expect(find.text('Перечитано: 3 трека'), findsOneWidget);
    // Настройки — страница: назад стрелкой
    await tester.tap(find.byTooltip('Назад'));
    await tester.pumpAndSettle();

    // При 42 две строки ещё влезают — текст не сжимается (его п. р); ниже 40 — в одну
    playback.rowHeight = 42;
    await tester.pump();
    expect(find.text('Первая — Кто-то', findRichText: true), findsNothing);
    playback.rowHeight = 38;
    await tester.pump();
    expect(find.text('Первая — Кто-то', findRichText: true), findsOneWidget);
    final again = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))..restore(play: false);
    expect(again.rowHeight, 38);
    expect(again.moveDropped, isTrue);
  });

  testWidgets('плеер выгрузили с открытым окном — оно возвращается (с разделом), поиск — с текстом; закрытое — нет', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-restore-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Первая', 'Кто-то', 'Лето'), _track('Ёлка', 'Другой', 'Зима')]);
    await tester.pumpWidget(
      MaterialApp(
        restorationScopeId: 'app',
        home: HomeScreen(
          playback: playback,
          covers: Covers((_) async => null),
          lists: _lists(),
        ),
      ),
    );
    await tester.tap(find.byTooltip('Настройки'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Библиотека').hitTestable());
    await tester.pumpAndSettle();
    expect(find.text('Переносить файлы, брошенные в окно'), findsOneWidget);
    await tester.restartAndRestore();
    await tester.pumpAndSettle();
    expect(find.text('Переносить файлы, брошенные в окно'), findsOneWidget);

    // Закрыли — после выгрузки не открывается
    await tester.tap(find.byTooltip('Назад'));
    await tester.pumpAndSettle();
    await tester.restartAndRestore();
    await tester.pumpAndSettle();
    expect(find.text('Переносить файлы, брошенные в окно'), findsNothing);

    // Поиск по библиотеке — с тем же запросом и тем же отбором
    await tester.tap(find.byTooltip('Поиск по библиотеке (Ctrl+F)'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'ёлка');
    await tester.pumpAndSettle();
    await tester.restartAndRestore();
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'ёлка'), findsOneWidget);
    expect(find.text('Первая'), findsNothing);
  });

  testWidgets('не прочитавшиеся файлы — строка в настройках «Библиотека», пока они есть', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-unread-row-');
    addTearDown(() {
      unreadableFiles.value = const [];
      dir.deleteSync(recursive: true);
    });
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'));
    unreadableFiles.value = ['${dir.path}/битый.flac'];
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: _lists()),
      ),
    );
    await tester.tap(find.byTooltip('Настройки'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Библиотека').hitTestable());
    await tester.pumpAndSettle();
    expect(find.text('Не прочитались: 1'), findsOneWidget);
    unreadableFiles.value = const [];
    await tester.pumpAndSettle();
    expect(find.text('Не прочитались: 1'), findsNothing);
  });

  testWidgets('стрелки по плиткам библиотеки и строкам без отладочной метки, как в релизе', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('pereliv-keys2-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([for (var i = 1; i <= 12; i++) _track('Трек $i', 'Кто-то', 'Лето $i')]);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: _lists()),
      ),
    );
    await tester.pump();
    final libraryStop = find.byWidgetPredicate(
      (widget) => widget is Focus && widget.focusNode?.debugLabel == 'остановка библиотеки',
    );
    tester.widget<Focus>(libraryStop).focusNode!.debugLabel = null;
    String? focused() => FocusManager.instance.primaryFocus?.debugLabel;
    Future<void> focusFirstTrack() async {
      for (var steps = 0; focused() != 'Трек 1' && steps < 30; steps++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
      expect(focused(), 'Трек 1');
    }

    await focusFirstTrack();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(focused(), 'Трек 2');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(focused(), startsWith('Трек '));
    expect(focused(), isNot('Трек 2'));

    playback.view = LibraryView.listening;
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await focusFirstTrack();
    for (final (key, title) in [
      (LogicalKeyboardKey.arrowDown, 'Трек 2'),
      (LogicalKeyboardKey.arrowDown, 'Трек 3'),
      (LogicalKeyboardKey.arrowUp, 'Трек 2'),
    ]) {
      await tester.sendKeyEvent(key);
      await tester.pump();
      expect(focused(), title);
    }
  });

  testWidgets('клавиатура: Tab по областям, библиотека — одна остановка, стрелки по плиткам, Enter — играть, Esc', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-keys-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final sound = FakeSound();
    final playback = Playback(sound: sound, memory: File('${dir.path}/s.json'))
      ..setLibrary([
        _track('Первая', 'Кто-то', 'Лето'),
        _track('Вторая', 'Кто-то', 'Лето'),
        _track('Третья', 'Кто-то', 'Лето'),
      ]);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: _lists()),
      ),
    );
    await tester.pump();
    String? focused() => FocusManager.instance.primaryFocus?.debugLabel;

    // Tab — по кнопкам, пока не дойдёт до библиотеки: она одной остановкой,
    // фокус — на первой плитке
    var steps = 0;
    while (focused() != 'Первая' && steps++ < 30) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    expect(focused(), 'Первая');
    // Стрелки — по плиткам; Enter — играть ту, что в фокусе
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(focused(), 'Вторая');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(sound.log, contains('play /m/Вторая.flac 0.0'));
    // Пробел на плитке — тоже «играть», а не пауза
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(sound.log, contains('play /m/Первая.flac 0.0'));
    expect(playback.playing, isTrue);
    // Tab из библиотеки — дальше, к панели, а не к следующей плитке
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(focused(), isNot(anyOf('Вторая', 'Третья')));
    // Esc — фокус снят: пробел снова пауза, стрелка — перемотка
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(playback.playing, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(sound.log.last, startsWith('seek /m/Первая.flac 5'));
  });

  testWidgets('выбор плейлиста над треками открывает его порядок и очередь', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('pereliv-source-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final tracks = [
      _track('Первая', 'Кто-то', 'А'),
      _track('Вторая', 'Кто-то', 'А'),
      _track('Третья', 'Кто-то', 'А'),
      for (var i = 4; i <= 12; i++) _track('Трек $i', 'Кто-то', 'А'),
    ];
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))..setLibrary(tracks)..order = LibraryOrder.own;
    final lists = Lists(File('${dir.path}/lists.json'));
    final playlist = lists.create('Вечер');
    lists.toggleIn(playlist, tracks[2].path);
    lists.toggleIn(playlist, tracks[0].path);
    await tester.pumpWidget(
      MaterialApp(home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: lists)),
    );
    await tester.tap(find.text('Библиотека'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Вечер'));
    await tester.pumpAndSettle();
    expect(find.text('Вторая'), findsNothing);
    expect(playback.current, isNull);
    expect(playback.queue, [tracks[2], tracks[0]]);
    await tester.tap(find.text('Первая'));
    expect(playback.source, 'Плейлист «Вечер»');
    expect(playback.queue, [tracks[2], tracks[0]]);
    expect(playback.current, tracks[0]);
    playback.view = LibraryView.listening;
    await tester.pumpAndSettle();
    expect(find.text('Вторая'), findsNothing);
    final selector = tester.getCenter(find.text('Вечер'));
    expect(selector.dx, greaterThan(640));
    expect(selector.dy, lessThan(tester.getTopLeft(find.text('Третья')).dy));
    final order = find.text('Как в плейлисте');
    expect(order, findsOneWidget);
    expect(find.text('2 трека'), findsOneWidget);
    final orderPosition = tester.getTopLeft(order);
    final firstRow = find.descendant(of: find.byType(HoldMenu), matching: find.text('Первая'));
    final trackLeft = tester.getTopLeft(firstRow).dx;
    final drag = await tester.startGesture(tester.getCenter(firstRow));
    for (var i = 0; i < 6; i++) {
      await drag.moveBy(const Offset(0, -12));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await drag.up();
    await tester.pumpAndSettle();
    expect(playlist.paths, [tracks[0].path, tracks[2].path]);
    final savedLists = Lists(lists.memory)..load();
    expect(savedLists.selectedPlaylist?.name, 'Вечер');
    expect(savedLists.selectedPlaylist?.paths, playlist.paths);
    await tester.tap(find.text('Третья'));
    expect(playback.current, tracks[2]);
    await tester.tap(find.text('Вечер'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Вечер'), findsOneWidget);
    expect(find.text('Вторая'), findsNothing);
    await tester.tap(find.text('Вечер'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Библиотека'));
    await tester.pumpAndSettle();
    expect(tester.getCenter(find.text('Библиотека')).dy, selector.dy);
    expect(find.text('Вторая'), findsOneWidget);
    expect(tester.getTopLeft(firstRow).dx, trackLeft);
    expect(tester.getTopLeft(find.text('Свой')), orderPosition);
    expect(find.text('12 треков'), findsOneWidget);
    expect(playback.current, tracks[2]);
    expect(playback.source, isNull);
    expect(playback.queue, tracks);
    expect((Lists(lists.memory)..load()).selectedPlaylist, isNull);
  });

  testWidgets('источник без плейлистов и меню с длинным списком', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 620);
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('pereliv-many-sources-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Трек', 'Кто-то', 'А')])
      ..view = LibraryView.listening;
    final lists = Lists(File('${dir.path}/lists.json'));
    await tester.pumpWidget(
      MaterialApp(home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: lists)),
    );
    final source = find.text('Библиотека');
    await tester.tap(source);
    await tester.pumpAndSettle();
    expect(source, findsOneWidget);
    for (var i = 1; i <= 20; i++) {
      lists.create('Плейлист $i');
    }
    await tester.pumpAndSettle();
    await tester.tap(source);
    await tester.pumpAndSettle();
    final last = find.text('Плейлист 20');
    expect(last.hitTestable(), findsNothing);
    final menu = find.byType(SingleChildScrollView).hitTestable();
    expect(tester.getSize(menu).height, lessThanOrEqualTo(320));
    await tester.drag(menu, const Offset(0, -600));
    await tester.pumpAndSettle();
    await tester.tap(last.hitTestable());
    await tester.pumpAndSettle();
    expect(find.text('Плейлист пуст'), findsOneWidget);
    expect(find.text('0 треков'), findsOneWidget);
    await tester.tap(last);
    await tester.pumpAndSettle();
    expect(last.hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(last, findsOneWidget);
  });

  testWidgets('очередь открывается на играющем: отыгранное выше, до него листать вверх', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pereliv-queue-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))
      ..setLibrary([for (var i = 0; i < 200; i++) _track('Трек $i', 'Кто-то', 'А')])
      ..playLibrary(160);
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(playback: playback, covers: Covers((_) async => null), lists: _lists()),
      ),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyQ);
    await tester.pumpAndSettle();
    expect(find.textContaining('ИГРАЕТ ИЗ').hitTestable(), findsOneWidget);
    expect(find.text('ОТЫГРАНО').hitTestable(), findsNothing);
    final queue = find.byType(CustomScrollView).hitTestable();
    final scroll = tester.widget<CustomScrollView>(queue).controller!;
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    final point = tester.getCenter(queue);
    await mouse.addPointer(location: point);
    await tester.sendEventToBinding(PointerScrollEvent(position: point, scrollDelta: const Offset(0, 100)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    expect(scroll.offset, inExclusiveRange(0, 100));
    await tester.pumpAndSettle();
    expect(scroll.offset, 100);
    scroll.jumpTo(0);
    await mouse.removePointer();
    await tester.pump();
    // Вверх — недавно отыгранное, по порядку
    await tester.drag(find.textContaining('ИГРАЕТ ИЗ'), const Offset(0, 300));
    await tester.pumpAndSettle();
    final above = tester.getTopLeft(find.text('Трек 158').last).dy;
    expect(above, lessThan(tester.getTopLeft(find.text('Трек 159').last).dy));
  });

  testWidgets('приветствие первого запуска: о плеере, кнопка закрывает', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(onPressed: () => showWelcome(context), child: const Text('открыть')),
        ),
      ),
    );
    await tester.tap(find.text('открыть'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Плеер для музыки из своих файлов'), findsOneWidget);
    await tester.tap(find.text('Начать'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Плеер для музыки'), findsNothing);
  });
}
