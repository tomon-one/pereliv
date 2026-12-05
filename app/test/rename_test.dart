import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/edit.dart';
import 'package:pereliv/engine.dart';
import 'package:pereliv/kit.dart';
import 'package:pereliv/library.dart';
import 'package:pereliv/rename.dart';
import 'package:pereliv/screen.dart';
import 'package:pereliv/welcome.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('pereliv-rename-'));
  tearDown(() => dir.deleteSync(recursive: true));

  Track track(String name, {String? title, String? artist}) {
    final file = File('${dir.path}/$name')..writeAsStringSync(name);
    return Track(
      path: file.path,
      modified: 0,
      size: 0,
      info: TrackInfo(title: title, artist: artist),
    );
  }

  test('план: занятое и повтор — нельзя; без названия и уже названное — не в плане', () {
    track('Cascada - Bad Boy.flac');
    final plan = renamePlan([
      track('01 bad boy.flac', title: 'Bad Boy', artist: 'Cascada'),
      track('a.mp3', title: 'Тон', artist: 'Кто-то'),
      track('b.mp3', title: 'Тон', artist: 'Кто-то'),
      track('Дора - Барбисайз.m4a', title: 'Барбисайз', artist: 'Дора'),
      track('без тегов.flac'),
    ]);
    expect(
      [for (final r in plan) (r.to.split('/').last, r.blocked)],
      [
        ('Cascada - Bad Boy.flac', 'такой файл уже есть'),
        ('Кто-то - Тон.mp3', null),
        ('Кто-то - Тон.mp3', 'то же имя у другого трека'),
      ],
    );
  });

  test('план: путь на пределе системы — нельзя, с причиной', () {
    // Файла нет на диске: план смотрит только на имена
    final deep = '/m/${'п' * 2030}';
    final plan = renamePlan([
      Track(path: '$deep/a.flac', modified: 0, size: 0, info: const TrackInfo(title: 'Длинное название трека', artist: 'Кто-то')),
    ]);
    expect(plan.single.blocked, 'путь длиннее 4095 байт');
  });

  test('только регистр: не «такой файл уже есть» (на телефоне это тот же файл), через промежуточное имя', () {
    final plan = renamePlan([track('Ace Of Base - The Sign.flac', title: 'The Sign', artist: 'Ace of Base')]);
    expect([for (final r in plan) (r.to.split('/').last, r.blocked)], [('Ace of Base - The Sign.flac', null)]);
    // Телефон прямое переименование только регистра пропускает
    final from = track('Ace Of Base - Happy Nation.flac');
    final to = '${dir.path}/Ace of Base - Happy Nation.flac';
    renameFile(from.path, to);
    expect([for (final f in dir.listSync()) f.path.split('/').last], contains('Ace of Base - Happy Nation.flac'));
    expect(File(to).readAsStringSync(), 'Ace Of Base - Happy Nation.flac');
    expect(dir.listSync().where((f) => f.path.contains('.pereliv-rename') || f.path.contains('.~r')), isEmpty);
    // Имя у предела 255 байт: промежуточное в него бы не влезло
    final long = File('${dir.path}/${'а' * 120}.flac')..writeAsStringSync('x');
    renameFile(long.path, '${dir.path}/${'А' * 120}.flac');
    expect(File('${dir.path}/${'А' * 120}.flac').readAsStringSync(), 'x');
  });

  test('регистр различается (ПК) и рядом другой файл с таким именем — не затереть', () {
    final other = track('Ace of Base - The Sign.flac');
    final plan = renamePlan([track('ace of base - the sign.flac', title: 'The Sign', artist: 'Ace of Base')]);
    expect([for (final r in plan) r.blocked], ['такой файл уже есть']);
    expect(
      () => renameFile('${dir.path}/ace of base - the sign.flac', other.path),
      throwsA(isA<FileSystemException>()),
    );
    expect(File(other.path).readAsStringSync(), 'Ace of Base - The Sign.flac');
    // Сам в себя — не занято
    renameFile(other.path, other.path);
  });

  test('разница имён: общее начало и конец, между — убранное и добавленное', () {
    final d = nameDiff('Ace Of Base - The Sign.flac', 'Ace of Base - The Sign.flac');
    expect((d.head, d.gone, d.added, d.tail), ('Ace ', 'Of', 'of', ' Base - The Sign.flac'));
    final e = nameDiff('pupsies - misery.flac', 'pupsies - Misery.flac');
    expect((e.gone, e.added), ('misery', 'Misery'));
    // Вставка остаётся вставкой
    final f = nameDiff('Ellie Goulding - Hate Me.flac', 'Ellie Goulding, Juice Wrld - Hate Me.flac');
    expect((f.gone, f.added), ('', ', Juice Wrld'));
  });

  test('теги в чужой кодировке — в «Нельзя», хорошее имя не меняется на кашу', () {
    expect(looksGarbled('Ïåñíÿ î ãëàâíîì'), isTrue);
    expect(looksGarbled('Ð\u0098Ð¼Ñ\u008f'), isTrue);
    expect(looksGarbled('Ко\uFFFDт'), isTrue);
    expect(looksGarbled('Café Müller'), isFalse);
    expect(looksGarbled('Ace Of Base - The Sign'), isFalse);
    expect(looksGarbled('Кино - Группа крови'), isFalse);
    final plan = renamePlan([track('1.flac', title: 'Ïåñíÿ', artist: 'Ãðóïïà')]);
    expect(plan.single.blocked, contains('кодировка'));
  });

  testWidgets('переименовать: пропуск нажатием, строки уходят, окно закрывается итогом внизу', (tester) async {
    final tracks = [track('1.flac', title: 'Первая', artist: 'А'), track('2.flac', title: 'Вторая', artist: 'А')];
    List<Saved>? done;
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => Stack(
          children: [
            child!,
            const Positioned.fill(child: NoteHost()),
          ],
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showRenameByTags(context, tracks: tracks, onDone: (r) => done = r),
              child: const Text('открыть'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('открыть'));
    await tester.pumpAndSettle();
    expect(find.text('Переименовать 2'), findsOneWidget);
    await tester.tap(find.textContaining('Вторая'));
    await tester.pump();
    await tester.tap(find.text('Переименовать 1'));
    await tester.pumpAndSettle();
    expect(find.byType(RenameByTags), findsNothing);
    expect(find.text('Переименовано: 1'), findsOneWidget);
    expect(done, [(from: '${dir.path}/1.flac', to: '${dir.path}/А - Первая.flac')]);
    expect(File('${dir.path}/А - Первая.flac').existsSync(), isTrue);
    expect(File('${dir.path}/2.flac').existsSync(), isTrue);
  });

  testWidgets('телефон лёжа: постоянная беда («Нет доступа») видна, обычное постоянное — прячется', (tester) async {
    tester.view.physicalSize = const Size(900, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final was = onPhone;
    onPhone = true;
    addTearDown(() => onPhone = was);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => Stack(children: [child!, const Positioned.fill(child: NoteHost())]),
        home: const Scaffold(),
      ),
    );
    // Сказанное прежними проверками — убрать: показывается первым
    Notes.instance
      ..dismiss()
      ..held = null
      ..lasting = const Note('Нет доступа к музыке', bad: true);
    await tester.pumpAndSettle();
    expect(find.text('Нет доступа к музыке'), findsOneWidget);
    Notes.instance.lasting = const Note('Что-то спокойное');
    await tester.pumpAndSettle();
    expect(find.text('Что-то спокойное'), findsNothing);
    Notes.instance.lasting = null;
    await tester.pumpAndSettle();
  });

  testWidgets('сообщения — пилюлей: сказанное уходит через 3 с, смахивается; долгое держится', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => Stack(
          children: [
            child!,
            const Positioned.fill(child: NoteHost()),
          ],
        ),
        home: const Scaffold(),
      ),
    );
    say('Добавлено: 3 трека');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Добавлено: 3 трека'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.text('Добавлено: 3 трека'), findsNothing);
    // Долгое — пока качается; сказанное поверх него, ушло — снова оно
    Notes.instance.held = const Note('Скачивается · Let Go', progress: 0.4);
    await tester.pumpAndSettle();
    expect(find.text('Скачивается · Let Go'), findsOneWidget);
    var played = false;
    say('Скачано: Let Go', action: 'Играть', onAction: () => played = true);
    await tester.pumpAndSettle();
    expect(find.text('Скачивается · Let Go'), findsNothing);
    await tester.tap(find.text('Играть'));
    await tester.pumpAndSettle();
    expect(played, isTrue);
    expect(find.text('Скачивается · Let Go'), findsOneWidget);
    // Смахнуть вниз
    say('Не скачалось: Let Go', bad: true);
    await tester.pumpAndSettle();
    await tester.fling(find.text('Не скачалось: Let Go'), const Offset(0, 120), 800);
    await tester.pumpAndSettle();
    expect(find.text('Не скачалось: Let Go'), findsNothing);
    Notes.instance.held = null;
    await tester.pumpAndSettle();
  });

  testWidgets('постоянное сообщение: само не уходит, уступает сказанному, «Какие» — окно, крестик закрывает', (
    tester,
  ) async {
    final file = File('${dir.path}/битый.flac')..writeAsBytesSync(const [1, 2, 3]);
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: key,
        builder: (context, child) => Stack(
          children: [
            child!,
            const Positioned.fill(child: NoteHost()),
          ],
        ),
        home: const Scaffold(),
      ),
    );
    var closed = false;
    Notes.instance.lasting = Note(
      'Не прочитался файл: битый.flac',
      bad: true,
      action: 'Какие',
      onAction: () => showUnreadable(key.currentContext!, [file.path]),
      onClose: () => closed = true,
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 10));
    expect(find.text('Не прочитался файл: битый.flac'), findsOneWidget);
    say('Добавлено: 1 трек');
    await tester.pumpAndSettle();
    expect(find.text('Не прочитался файл: битый.flac'), findsNothing);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.text('Не прочитался файл: битый.flac'), findsOneWidget);
    await tester.tap(find.text('Какие'));
    await tester.pumpAndSettle();
    expect(find.text('НЕ ПРОЧИТАЛИСЬ'), findsOneWidget);
    expect(find.textContaining('не читается'), findsOneWidget);
    await tester.tap(find.text('Готово'));
    await tester.pumpAndSettle();
    // После «Какие» не уходит: закрывается только крестиком
    expect(find.text('Не прочитался файл: битый.flac'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('закрыть сообщение')));
    await tester.pumpAndSettle();
    expect(find.text('Не прочитался файл: битый.flac'), findsNothing);
    expect(closed, isTrue);
    expect(Notes.instance.lasting, isNull);
  });

  testWidgets('постоянное — только на главном экране: под окном и открытой панелью не видно', (tester) async {
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: key,
        navigatorObservers: [appRoutes],
        builder: (context, child) => Stack(
          children: [
            child!,
            const Positioned.fill(child: NoteHost()),
          ],
        ),
        home: const Scaffold(),
      ),
    );
    Notes.instance.lasting = const Note('Не прочитались: 2', bad: true);
    await tester.pumpAndSettle();
    expect(find.text('Не прочитались: 2'), findsOneWidget);
    unawaited(key.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('окно')))));
    await tester.pumpAndSettle();
    expect(find.text('Не прочитались: 2'), findsNothing);
    key.currentState!.pop();
    await tester.pumpAndSettle();
    expect(find.text('Не прочитались: 2'), findsOneWidget);
    Notes.instance.drawerOpen = true;
    await tester.pumpAndSettle();
    expect(find.text('Не прочитались: 2'), findsNothing);
    Notes.instance.drawerOpen = false;
    Notes.instance.lasting = null;
    await tester.pumpAndSettle();
  });

  testWidgets('без обложки — квадрат с первой буквой, цвет от названия', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Row(
          children: [
            SizedBox.square(dimension: 100, child: NoCover(title: '«ёлка»', size: 100)),
            SizedBox.square(dimension: 100, child: NoCover(title: '...', size: 100)),
          ],
        ),
      ),
    );
    expect(find.text('Ё'), findsOneWidget);
    expect(find.text('♪'), findsOneWidget);
    expect(NoCover.colorOf('Тон', Brightness.dark), NoCover.colorOf('тон', Brightness.dark));
    expect(NoCover.colorOf('Тон', Brightness.dark), isNot(NoCover.colorOf('Тон 2', Brightness.dark)));
  });

  testWidgets('сообщение при открытом приветствии ждёт и показывается после него, длинное — в две строки', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => Stack(
          children: [
            child!,
            const Positioned.fill(child: NoteHost()),
          ],
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(onPressed: () => showWelcome(context), child: const Text('открыть')),
          ),
        ),
      ),
    );
    await tester.tap(find.text('открыть'));
    await tester.pumpAndSettle();
    const long = 'Коллекция вернулась из копии: тем: 2, плейлистов: 1, треков: 120';
    say(long);
    await tester.pump(const Duration(seconds: 4));
    expect(find.text(long), findsNothing, reason: 'поверх приветствия не показывается и не уходит по сроку');
    await tester.tap(find.text('Начать'));
    await tester.pumpAndSettle();
    expect(find.text(long), findsOneWidget);
    expect(tester.widget<Text>(find.text(long)).maxLines, 2);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text(long), findsNothing);
  });
}
