import 'dart:io';
import 'dart:math' show max, min;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show timeDilation;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/library.dart';
import 'package:pereliv/engine.dart' show TrackInfo;
import 'package:pereliv/kit.dart' show Glass, Tone, glassAlpha, onPhone;
import 'package:pereliv/look.dart';
import 'package:pereliv/playback.dart';
import 'package:pereliv/settings.dart';
import 'package:pereliv/window.dart';
import 'package:pereliv/shapes.dart';

import 'glyph_finder.dart';

import 'playback_test.dart' show FakeSound;

double _contrast(Color a, Color b) {
  final la = a.computeLuminance(), lb = b.computeLuminance();
  return (la > lb ? la + 0.05 : lb + 0.05) / (la > lb ? lb + 0.05 : la + 0.05);
}

void main() {
  tearDown(() => timeDilation = 1);

  test('облик помнится: палитра, темы, окно; испорченное — по умолчанию', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-look-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/look.json');
    final look = Look(file)..load();
    expect(look.palette, pereliv);
    // На ПК размытие по умолчанию есть
    expect(look.blur, isTrue);
    look.update((l) {
      l.shade = Shade.light;
      l.tint = Tint.strong;
      l.slope = Slope.round;
      l.veil = 0.9;
      l.blur = false;
      l.opening = Opening.maximized;
      l.tips = false;
      l.wheel = false;
    });
    look.saveTheme('ночь', const [Color(0xFF112233), Color(0xFF445566)]);
    look.rememberWindow(const Size(900, 600), true);

    final again = Look(file)..load();
    expect(again.shade, Shade.light);
    expect(again.tint, Tint.strong);
    expect(again.slope, Slope.round);
    expect(again.veil, 0.9);
    expect(again.blur, isFalse);
    expect(again.opening, Opening.maximized);
    expect(again.tips, isFalse);
    expect(again.wheel, isFalse);
    expect(again.palette.name, 'ночь');
    expect(again.palette.colors, const [Color(0xFF112233), Color(0xFF445566)]);
    expect(again.themes, [again.palette]);
    expect(again.size, const Size(900, 600));
    expect(again.maximized, isTrue);

    file.writeAsStringSync('{"palette": 5, "veil": 0.1, "themes": [1, {"name": ""}], "width": 10, "height": 10}');
    final broken = Look(file)..load();
    expect(broken.palette, pereliv);
    expect(broken.veil, Look.minVeil);
    expect(broken.themes, isEmpty);
    expect(broken.size, isNull);
  });

  test('на телефоне размытие стекла по умолчанию выключено, и после сброса тоже', () {
    onPhone = true;
    addTearDown(() => onPhone = false);
    final look = Look();
    expect(look.blur, isFalse);
    look.update((l) => l.blur = true);
    look.reset();
    expect(look.blur, isFalse);
  });

  test('готовая палитра узнаётся по имени, цвета из файла ей не указ; больше пяти цветов не бывает', () {
    final ready = Palette.fromJson({
      'name': 'янтарный',
      'colors': [0xFF000000],
    });
    expect(ready, readyPalettes[1]);
    final many = Palette.fromJson({
      'name': 'своя',
      'colors': [1, 2, 3, 4, 5, 6, 7],
    })!;
    expect(many.colors.length, paletteMost);
  });

  test('своих тем не больше тринадцати; то же имя — замена', () {
    final look = Look();
    for (var i = 0; i < 15; i++) {
      look.saveTheme('тема $i', [Color(0xFF000000 + i)]);
    }
    expect(look.themes.length, themesMost);
    look.saveTheme('тема 0', const [Color(0xFFFF0000)]);
    expect(look.themes.length, themesMost);
    expect(look.themes.first.colors, const [Color(0xFFFF0000)]);
    look.forgetTheme(look.themes.first);
    expect(look.themes.length, themesMost - 1);
  });

  test('цвет записью', () {
    expect(colorFromHex('#4C9AFF'), const Color(0xFF4C9AFF));
    expect(colorFromHex('4c9aff'), const Color(0xFF4C9AFF));
    expect(colorFromHex('#4C9AF'), isNull);
    expect(colorFromHex('#80FFFFFF'), isNull);
    expect(hexOf(const Color(0xFF0A0B0C)), '#0A0B0C');
  });

  test('крашеный фон читается: любая готовая палитра, мера, сторона, тема', () {
    final palettes = [
      ...readyPalettes,
      // Крайние своих: чистые цвета, почти чёрный, почти белый
      const Palette('своя', [Color(0xFF00FF00), Color(0xFFFF0000), Color(0xFF0000FF)]),
      const Palette('своя', [Color(0xFF050505)]),
      const Palette('своя', [Color(0xFFFAFAFA), Color(0xFFFFFF00)]),
    ];
    for (final p in palettes) {
      for (final tint in Tint.values) {
        for (final brightness in Brightness.values) {
          final look = Look()
            ..palette = p
            ..tint = tint;
          final theme = themeFor(look, brightness);
          final scheme = theme.colorScheme;
          final back = theme.extension<LookShade>()!.backdrop;
          final grounds = [scheme.surface, scheme.surfaceContainer, if (back?.gradient case final g?) ...g.colors];
          for (final ground in grounds) {
            final where = '${p.name} ${tint.name} ${brightness.name} на $ground';
            expect(_contrast(scheme.onSurface, ground), greaterThanOrEqualTo(4.5), reason: 'текст: $where');
            expect(_contrast(scheme.primary, ground), greaterThanOrEqualTo(3), reason: 'кнопки: $where');
          }
          // Без краски — ровный фон, без перехода
          if (tint == Tint.none) expect(back, isNull);
        }
      }
    }
  });

  test('движение выключено — кадры доезжают сразу; включено — как было', () {
    final look = Look()..update((l) => l.motion = false);
    expect(timeDilation, lessThan(0.01));
    look.update((l) => l.motion = true);
    expect(timeDilation, 1);
  });

  testWidgets('зажатое колесо: метка, список едет вниз; щелчок останавливает', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: MiddleScroll(
          controller: controller,
          on: true,
          child: ListView.builder(
            controller: controller,
            itemCount: 500,
            itemExtent: 40,
            itemBuilder: (_, i) => Text('$i'),
          ),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
    await mouse.addPointer(location: const Offset(400, 300));
    await mouse.down(const Offset(400, 300));
    await mouse.up();
    await tester.pump();
    expect(byGlyph(Glyph.unfold), findsOneWidget);
    // Мышь ниже метки — едет вниз
    await mouse.moveTo(const Offset(400, 500));
    await tester.pump(const Duration(milliseconds: 200));
    expect(controller.offset, greaterThan(50));
    final at = controller.offset;
    // Любое нажатие — стоп
    await mouse.down(const Offset(400, 500));
    await mouse.up();
    await tester.pump();
    expect(byGlyph(Glyph.unfold), findsNothing);
    await tester.pump(const Duration(milliseconds: 100));
    expect(controller.offset, at);
  });

  testWidgets('зажатое колесо выключено — средняя кнопка ничего не делает', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: MiddleScroll(
          controller: controller,
          on: false,
          child: ListView.builder(
            controller: controller,
            itemCount: 50,
            itemExtent: 40,
            itemBuilder: (_, i) => Text('$i'),
          ),
        ),
      ),
    );
    await tester.tapAt(const Offset(400, 300), buttons: kMiddleMouseButton);
    await tester.pump();
    expect(byGlyph(Glyph.unfold), findsNothing);
  });

  testWidgets('своя полоса: три кнопки в углу поверх содержимого; рамка системы — одно содержимое', (tester) async {
    final window = AppWindow();
    var own = false;
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => WindowFrame(window: window, child: child!),
        home: Scaffold(
          body: Builder(
            builder: (context) {
              own = WindowChrome.of(context);
              return const Text('содержимое');
            },
          ),
        ),
      ),
    );
    expect(byGlyph(Glyph.close), findsNothing);
    expect(own, isFalse);
    window
      ..own = true
      ..notifyListeners();
    await tester.pump();
    expect(own, isTrue);
    // Отдельной полосы нет: содержимое — с самого верха окна
    expect(tester.getTopLeft(find.text('содержимое')).dy, 0);
    expect(find.text('содержимое'), findsOneWidget);
    expect(byGlyph(Glyph.close), findsOneWidget);
    expect(byGlyph(Glyph.minimize), findsOneWidget);
    expect(byGlyph(Glyph.maximize), findsOneWidget);
    window
      ..maximized = true
      ..notifyListeners();
    await tester.pump();
    expect(byGlyph(Glyph.restore), findsOneWidget);
  });

  testWidgets('настройки на широком окне: Tab проходит левый список целиком, не чередуя его со страницей', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('pereliv-look-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/state.json'));
    final look = Look(File('${dir.path}/look.json'));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showSettings(context, playback, look: look),
              child: const Text('открыть'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('открыть'));
    await tester.pumpAndSettle();
    bool inList() {
      var yes = false;
      FocusManager.instance.primaryFocus?.context?.visitAncestorElements((e) {
        if (e.widget.runtimeType.toString() == '_NavItem') yes = true;
        return !yes;
      });
      return yes;
    }

    // Список проходится целиком за один заход, а не чередуется со страницей по строке:
    // у всех заходов внутрь, кроме обрезанных краёв, одна и та же длина.
    final seen = <bool>[];
    for (var i = 0; i < 60; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      seen.add(inList());
    }
    final runs = <bool>[];
    final lengths = <int>[];
    for (final v in seen) {
      if (runs.isEmpty || runs.last != v) {
        runs.add(v);
        lengths.add(1);
      } else {
        lengths[lengths.length - 1]++;
      }
    }
    expect(seen, contains(true));
    final inside = [for (var i = 1; i < runs.length - 1; i++) if (runs[i]) lengths[i]];
    expect(inside, isNotEmpty, reason: '$seen');
    expect(inside.toSet(), hasLength(1), reason: 'заходы в список разной длины: $inside');
  });

  testWidgets('настройки: палитра, тема, мера краски, своя палитра под именем', (tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('pereliv-look-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/state.json'));
    final look = Look(File('${dir.path}/look.json'));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showSettings(context, playback, look: look),
              child: const Text('открыть'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('открыть'));
    await tester.pumpAndSettle();
    // Тема — значение справа, варианты — меню
    await tester.tap(find.text('Тёмная'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Светлая').last);
    await tester.pumpAndSettle();
    // Краска фона — списком
    await tester.tap(find.text('нет'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('заметно').last);
    await tester.pumpAndSettle();
    expect(look.shade, Shade.light);
    expect(look.tint, Tint.fair);
    await tester.tap(find.text('бирюзовый'));
    await tester.pump();
    expect(look.palette.name, 'бирюзовый');

    // Своя палитра — на месте и сразу на всём плеере; «Отменить» — прежняя
    await tester.tap(find.byTooltip('Своя палитра'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Цвет записью'), '#00FF00');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(look.palette.colors.first, const Color(0xFF00FF00));
    await tester.tap(find.text('Отменить'));
    await tester.pumpAndSettle();
    expect(look.palette.name, 'бирюзовый');
    expect(find.text('Цвет записью'), findsNothing);

    await tester.tap(find.byTooltip('Своя палитра'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Цвет записью'), '#FF0000');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.tap(find.byTooltip('Добавить цвет'));
    await tester.pump();
    // Имя готовой палитры занято
    await tester.enterText(find.widgetWithText(TextField, 'Имя темы'), 'Закат');
    await tester.pump();
    expect(find.text('Имя занято готовой палитрой'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'Имя темы'), 'огонь');
    await tester.pump();
    await tester.tap(find.text('Сохранить эту тему'));
    await tester.pumpAndSettle();
    expect(look.palette.name, 'огонь');
    expect(look.palette.colors.length, 2);
    expect(look.palette.colors.first, const Color(0xFFFF0000));
    expect(look.themes.map((t) => t.name), ['огонь']);
    // Правая кнопка по своей теме — забыть
    // Название темы — и в строке «Цвет», и под кружком: правая кнопка по кружку
    await tester.tap(find.text('огонь').last, buttons: kSecondaryButton);
    await tester.pump();
    expect(look.themes, isEmpty);
    expect(File('${dir.path}/look.json').existsSync(), isTrue);
  });

  testWidgets('настройки: поиск оставляет подходящие строки; образец — с играющим треком', (tester) async {
    tester.view.physicalSize = const Size(1200, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('pereliv-look-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/state.json'))
      ..setLibrary([
        const Track(
          path: '/m/a.flac',
          modified: 0,
          size: 0,
          info: TrackInfo(title: 'Iron Man', artist: 'The Cardigans'),
        ),
      ])
      ..playAt(0);
    final look = Look(File('${dir.path}/look.json'));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showSettings(context, playback, look: look),
              child: const Text('открыть'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('открыть'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    // Образец справа — играющий трек
    expect(find.text('ОБРАЗЕЦ'), findsOneWidget);
    expect(find.text('Iron Man'), findsOneWidget);
    // Вкладки: виден только выбранный раздел
    expect(find.text('Тема'), findsOneWidget);
    expect(find.text('Кнопка «Назад»'), findsNothing);
    await tester.enterText(find.widgetWithText(TextField, 'Поиск'), 'анимац');
    // Смена вкладки на поиск — растворением: дождаться
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Анимации'), findsOneWidget);
    expect(find.text('Тема'), findsNothing);
    await tester.enterText(find.widgetWithText(TextField, 'Поиск'), 'ъъъ');
    await tester.pump();
    expect(find.text('Ничего не нашлось'), findsOneWidget);
  });

  testWidgets('текст на стекле читаем на любом фоне под ним: светлая и тёмная, самое прозрачное стекло', (tester) async {
    double contrast(Color a, Color b) {
      final (x, y) = (a.computeLuminance(), b.computeLuminance());
      return (max(x, y) + 0.05) / (min(x, y) + 0.05);
    }

    for (final base in [Tone.light, Tone.dark]) {
      final tone = base.copyWith(blur: true, veil: Look.minVeil);
      late Tone inside;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(extensions: [tone]),
          home: Glass(
            child: Builder(
              builder: (context) {
                inside = Tone.of(context);
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      // Смена темы у MaterialApp плавная
      await tester.pumpAndSettle();
      for (final under in [const Color(0xFF000000), const Color(0xFFFFFFFF)]) {
        final back = Color.alphaBlend(tone.raise.withValues(alpha: glassAlpha * tone.veil), under);
        expect(contrast(inside.mute, back), greaterThanOrEqualTo(4.5));
        expect(contrast(inside.fg, back), greaterThanOrEqualTo(4.5));
      }
    }
  });
}
