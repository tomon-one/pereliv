import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/data.dart';
import 'package:pereliv/playback.dart';
import 'package:pereliv/settings.dart';

import 'playback_test.dart' show FakeSound;

void main() {
  late Directory root, system, beside;
  setUp(() {
    root = Directory.systemTemp.createTempSync('pereliv-data-');
    system = Directory('${root.path}/система')..createSync();
    beside = Directory('${root.path}/плеер')..createSync();
    File('${system.path}/lists.json').writeAsStringSync('плейлисты');
    File('${system.path}/state.json.tmp').writeAsStringSync('недописанное');
  });
  tearDown(() {
    // Папку могли закрыть от записи — открыть, чтобы убрать
    Process.runSync('chmod', ['-R', 'u+w', root.path]);
    root.deleteSync(recursive: true);
  });

  test('том рядом с плеером только для чтения — память в системной, и это сказано', () {
    DataHome.setPortable(beside, true);
    DataHome.problem = null;
    Process.runSync('chmod', ['555', beside.path]);
    expect(DataHome.resolve(system, beside).path, system.path);
    expect(DataHome.problem, contains('не встала рядом с плеером'));
    DataHome.problem = null;
  });

  test('рядом чужая папка «данные» — память остаётся в системной, чужое не трогается', () {
    File('${beside.path}/данные/lists.json')
      ..parent.createSync()
      ..writeAsStringSync('чужое');
    DataHome.setPortable(beside, true);
    expect(DataHome.resolve(system, beside).path, system.path);
    expect(DataHome.problem, contains('не от Перелива'));
    DataHome.setPortable(beside, false);
    DataHome.problem = null;
    expect(DataHome.resolve(system, beside).path, system.path);
    expect(File('${system.path}/lists.json').readAsStringSync(), 'плейлисты');
    expect(File('${beside.path}/данные/lists.json').readAsStringSync(), 'чужое');
  });

  test('портативная папка 0.1.x (метки ещё не было), режим выключен — память возвращается в систему', () {
    final old = Directory('${beside.path}/данные')..createSync();
    File('${old.path}/state.json').writeAsStringSync('место 0.1.x');
    File('${old.path}/library.json').writeAsStringSync('[]');
    File('${old.path}/lists.json').writeAsStringSync('плейлисты 0.1.x');
    expect(DataHome.resolve(system, beside).path, system.path);
    expect(File('${system.path}/lists.json').readAsStringSync(), 'плейлисты 0.1.x');
    expect(old.existsSync(), isFalse);
  });

  test('без метки — системная папка, ничего не переезжает', () {
    expect(DataHome.resolve(system, beside).path, system.path);
    expect(Directory('${beside.path}/данные').existsSync(), isFalse);
  });

  test('метка — память переезжает рядом с плеером один раз; убрали — возвращается, папка откладывается', () {
    File('${system.path}/playlist-covers/1.jpg')
      ..parent.createSync()
      ..writeAsStringSync('обложка');
    expect(DataHome.setPortable(beside, true), isNull);
    expect(File('${beside.path}/портативный.txt').readAsStringSync(), contains('данные'));
    final portable = DataHome.resolve(system, beside);
    expect(portable.path, '${beside.path}/данные');
    expect(File('${portable.path}/lists.json').readAsStringSync(), 'плейлисты');
    expect(File('${portable.path}/state.json.tmp').existsSync(), isFalse);
    // Вложенные папки — тоже (свои обложки плейлистов)
    expect(File('${portable.path}/playlist-covers/1.jpg').readAsStringSync(), 'обложка');
    // Второй запуск не переписывает сделанное в портативной папке
    File('${portable.path}/lists.json').writeAsStringSync('новые плейлисты');
    DataHome.resolve(system, beside);
    expect(File('${portable.path}/lists.json').readAsStringSync(), 'новые плейлисты');

    expect(DataHome.setPortable(beside, false), isNull);
    expect(DataHome.resolve(system, beside).path, system.path);
    expect(File('${system.path}/lists.json').readAsStringSync(), 'новые плейлисты');
    expect(portable.existsSync(), isFalse);
    expect(File('${beside.path}/данные — вернулись в систему/lists.json').existsSync(), isTrue);
    // Ещё раз туда и обратно — отложенная не затирается
    DataHome.setPortable(beside, true);
    DataHome.resolve(system, beside);
    DataHome.setPortable(beside, false);
    DataHome.resolve(system, beside);
    expect(Directory('${beside.path}/данные — вернулись в систему 2').existsSync(), isTrue);
  });

  test('метка возврата, брошенная обрывом, не съедает память следующего сеанса', () {
    DataHome.setPortable(beside, true);
    final portable = DataHome.resolve(system, beside);
    // Обрыв после переезда папки в сторону, до удаления метки
    File('${system.path}/.pereliv-back').writeAsStringSync('');
    DataHome.setPortable(beside, false);
    DataHome.resolve(system, beside);
    File('${system.path}/.pereliv-back').writeAsStringSync('');
    DataHome.setPortable(beside, true);
    DataHome.resolve(system, beside);
    File('${portable.path}/lists.json').writeAsStringSync('плейлисты сеанса');
    DataHome.setPortable(beside, false);
    expect(DataHome.resolve(system, beside).path, system.path);
    expect(File('${system.path}/lists.json').readAsStringSync(), 'плейлисты сеанса');
  });

  test('рядом с плеером писать нельзя — причина, а не падение', () {
    Process.runSync('chmod', ['555', beside.path]);
    expect(DataHome.setPortable(beside, true), startsWith('Рядом с плеером писать нельзя'));
    expect(DataHome.isPortable(beside), isFalse);
  });

  test('сколько занято', () {
    expect(
      DataHome.sizeOf([system, Directory('${root.path}/нет')]),
      'плейлисты'.length * 2 + 'недописанное'.length * 2,
    );
    expect(bytesLabel(512), '512 Б');
    expect(bytesLabel(2048), '2 КБ');
    expect(bytesLabel(1572864), '1,5 МБ');
  });

  testWidgets('настройки: сбросить накопленное галочками, все настройки — с переспросом', (tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final playback = Playback(sound: FakeSound(), memory: File('${root.path}/state.json'));
    final done = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showSettings(
                context,
                playback,
                data: DataPlace(folder: system, beside: beside),
                quit: () async {},
                collected: [
                  Collected('Обложки', 'заново', () => done.add('обложки'), on: true),
                  Collected('Избранное', 'не вернуть', () => done.add('избранное'), lost: true),
                ],
                resetAll: () => done.add('всё'),
              ),
              child: const Text('открыть'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('открыть'));
    await tester.pumpAndSettle();
    expect(find.text('Закрыть плеер'), findsOneWidget);
    expect(find.text('Лицензии и исходники'), findsNothing);
    // Настройки — вкладками: открыть раздел
    await tester.tap(find.text('Данные плеера').first);
    await tester.pumpAndSettle();
    expect(find.textContaining(system.path), findsOneWidget);
    expect(find.text('Собрано задолго до рассвета'), findsOneWidget);
    expect(find.text('Лицензии и исходники'), findsOneWidget);
    expect(find.text('Закрыть плеер'), findsOneWidget);

    await tester.tap(find.text('Сбросить накопленное…'));
    await tester.pumpAndSettle();
    // По умолчанию — только обложки: невозвратное не отмечено
    await tester.tap(find.text('Сбросить'));
    await tester.pumpAndSettle();
    expect(done, ['обложки']);
    done.clear();
    // Невозвратное — переспрос с перечислением; «Отмена» — ничего не ушло
    await tester.tap(find.text('Сбросить накопленное…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Избранное'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Сбросить'));
    await tester.pumpAndSettle();
    expect(find.text('Уйдёт: избранное. Это не вернуть.'), findsOneWidget);
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(done, isEmpty);
    await tester.tap(find.text('Сбросить накопленное…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Избранное'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Сбросить'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Сбросить'));
    await tester.pumpAndSettle();
    expect(done, ['обложки', 'избранное']);
    done
      ..clear()
      ..add('обложки');

    await tester.tap(find.text('Сбросить все настройки…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(done, ['обложки']);
    await tester.tap(find.text('Сбросить все настройки…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Сбросить'));
    await tester.pumpAndSettle();
    expect(done, ['обложки', 'всё']);

    await tester.tap(find.text('Хранить всё рядом с плеером'));
    await tester.pumpAndSettle();
    expect(DataHome.isPortable(beside), isTrue);
    expect(find.text('Переезд — при следующем запуске'), findsOneWidget);
  });

  test('чужая папка «данные» без метки плеера не трогает память', () {
    final foreign = Directory('${beside.path}/данные')..createSync();
    File('${foreign.path}/lists.json').writeAsStringSync('чужое');
    expect(DataHome.resolve(system, beside).path, system.path);
    expect(File('${system.path}/lists.json').readAsStringSync(), 'плейлисты');
    expect(foreign.existsSync(), isTrue);
  });

  test('сорвавшаяся копия в портативный режим не считается готовой', () {
    DataHome.setPortable(beside, true);
    final bad = File('${system.path}/закрыт.json')..writeAsStringSync('x');
    Process.runSync('chmod', ['000', bad.path]);
    expect(DataHome.resolve(system, beside).path, system.path);
    expect(Directory('${beside.path}/данные').existsSync(), isFalse);
  });
}
