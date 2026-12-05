import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/look.dart';
import 'package:pereliv/seasons.dart';

Season _of(Palette p) => seasons.firstWhere((s) => s.palette == p);

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('pereliv-seasons-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('даты: границы, переход через Новый год, Пасха и Масленица по году, 256-й день', () {
    final h = _of(halloween);
    expect(h.yearAt(DateTime(2026, 10, 16)), isNull);
    expect(h.yearAt(DateTime(2026, 10, 17, 23, 59)), 2026);
    expect(h.yearAt(DateTime(2026, 11, 3)), 2026);
    expect(h.yearAt(DateTime(2026, 11, 4)), isNull);
    final ny = _of(newYear);
    expect(ny.yearAt(DateTime(2026, 12, 31)), 2026);
    expect(ny.yearAt(DateTime(2027, 1, 5)), 2026);
    expect(ny.yearAt(DateTime(2027, 2, 1)), isNull);
    // Православная Пасха: 2026 — 12 апреля, 2027 — 2 мая
    expect(orthodoxEaster(2026), DateTime(2026, 4, 12));
    expect(orthodoxEaster(2027), DateTime(2027, 5, 2));
    expect(_of(maslenitsa).range(2026), (DateTime(2026, 2, 16), DateTime(2026, 2, 22)));
    expect(_of(easter).yearAt(DateTime(2026, 4, 19)), 2026);
    // 256-й день: 13 сентября, в високосный — 12-го (вокруг — на день раньше)
    expect(_of(programmers).range(2026).$1, DateTime(2026, 9, 12));
    expect(_of(programmers).range(2028).$1, DateTime(2028, 9, 11));
    expect(_of(maslenitsa).noteAt(DateTime(2026, 1, 1)), '16–22 февраля');
  });

  test('тема сезона надевается сама раз за сезон, собирается и помнится; сезон прошёл — прежняя', () {
    final look = Look(File('${dir.path}/look.json'))..load();
    final own = readyPalettes[2];
    look.update((l) => l.palette = own);
    wearSeason(look, DateTime(2026, 10, 20));
    expect(look.palette, halloween);
    expect(look.collected, {'Хэллоуин'});
    // Сняли руками — в тот же сезон сама больше не надевается
    look.update((l) => l.palette = pereliv);
    wearSeason(look, DateTime(2026, 10, 25));
    expect(look.palette, pereliv);
    // Сезон прошёл: выбранное руками остаётся, коллекция — тоже
    wearSeason(look, DateTime(2026, 11, 10));
    expect(look.palette, pereliv);
    expect(look.beforeSeason, isNull);
    // Новый год пришёл и ушёл — вернулась своя
    wearSeason(look, DateTime(2026, 12, 25));
    expect(look.palette, newYear);
    wearSeason(look, DateTime(2027, 1, 20));
    expect(look.palette, pereliv);
    final again = Look(look.memory)..load();
    expect(again.collected, {'Хэллоуин', 'Новый год'});
  });

  test('сезоны внахлёст: выбранная рукой в первом не теряется после второго', () {
    final look = Look(File('${dir.path}/look.json'))..load();
    final own = readyPalettes[2];
    look.update((l) => l.palette = own);
    wearSeason(look, DateTime(2027, 3, 6));
    expect(look.palette, march8);
    // Посреди 8 Марта выбрали руками другую
    final chosen = readyPalettes[3];
    look.update((l) => l.palette = chosen);
    // Масленица 8–14 марта поверх, потом оба кончились — выбранная рукой, а не та, что до 8 Марта
    wearSeason(look, DateTime(2027, 3, 9));
    expect(look.palette, maslenitsa);
    wearSeason(look, DateTime(2027, 3, 20));
    expect(look.palette, chosen);
  });

  test('часы ушли назад за начало сезона или дата была ложной — настоящий сезон тему надевает', () {
    final look = Look(File('${dir.path}/look.json'))..load();
    final own = readyPalettes[2];
    look.update((l) => l.palette = own);
    // Ложная дата верного года: 25.12 при настоящем 06.11
    wearSeason(look, DateTime(2026, 12, 25));
    expect(look.palette, newYear);
    wearSeason(look, DateTime(2026, 11, 6));
    expect(look.palette, own);
    // Настоящий сезон пришёл — тема надета
    wearSeason(look, DateTime(2026, 12, 22));
    expect(look.palette, newYear);
    // Часы назад за начало сезона и вперёд снова — тема на месте
    wearSeason(look, DateTime(2026, 12, 1));
    expect(look.palette, own);
    wearSeason(look, DateTime(2026, 12, 23));
    expect(look.palette, newYear);
  });

  test('коллекция: открытым текстом её нет, правка файла руками — ничего не собрано', () {
    final look = Look(File('${dir.path}/look.json'))..load();
    wearSeason(look, DateTime(2026, 10, 20));
    final vault = File('${dir.path}/collection.dat');
    expect(File('${dir.path}/look.json').readAsStringSync(), isNot(contains('collected')));
    expect(vault.readAsStringSync(), isNot(contains('Хэллоуин')));
    expect(readCollection(vault), {'Хэллоуин'});
    // Тело подменили — подпись не сходится
    final [body, mark] = vault.readAsStringSync().split('.');
    vault.writeAsStringSync('${body}A.$mark');
    expect(readCollection(vault), isNull);
    // Только тело без подписи — тоже
    vault.writeAsStringSync(body);
    expect(readCollection(vault), isNull);
  });

  test('сбор — по времени из сети, а без сети — по часам устройства (его слово 19.10)', () async {
    final look = Look(File('${dir.path}/look.json'))..load();
    // Сеть есть — её дата важнее часов устройства
    startSeasons(look, clock: () async => DateTime(2026, 2, 14), local: () => DateTime(2026, 7, 1)).cancel();
    await Future<void>.delayed(Duration.zero);
    expect(look.palette, valentine);
    // Сети нет — часы устройства: праздник без интернета не пропадает
    startSeasons(look, clock: () async => null, local: () => DateTime(2026, 10, 31)).cancel();
    await Future<void>.delayed(Duration.zero);
    expect(look.collected, contains(halloween.name));
  });

  test('сети нет, часы сбиты на 1970 — сезонная тема не надевается и не собирается', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-clock-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final look = Look(File('${dir.path}/look.json'))..load();
    startSeasons(look, clock: () async => null, local: () => DateTime(1970, 1, 1)).cancel();
    await Future<void>.delayed(Duration.zero);
    expect(look.collected, isEmpty);
  });

  test('прежнее имя «закат» читается как «Cloudless»', () {
    expect(
      Palette.fromJson({
        'name': 'закат',
        'colors': [0xF58031],
      }),
      cloudless,
    );
  });

  test('напоминания: первый день в 12:00, собранные и идущий сезон — нет', () {
    // 19 октября: Хэллоуин идёт (17.10–3.11) — о нём нет, плеер открыт и соберёт сам
    final now = DateTime(2026, 10, 19, 15);
    final all = seasonReminders({}, now);
    // Ближайший — Мужской день, в сам день
    expect((all.first.at, all.first.title), (DateTime(2026, 11, 19, 12), '👔 С Мужским днём!'));
    final ny = all[1];
    expect(ny.at, DateTime(2026, 12, 20, 12));
    expect((ny.title, ny.text), ('🎅 Хо-хо-хо', 'Новый год на носу, не время ли получить подарки?'));
    expect(ny.end, DateTime(2027, 1, 10, 23, 59));
    expect(all.where((r) => r.title.contains('Кошелёк')).first.at, DateTime(2027, 10, 17, 12));
    // Новый год собран — о нём больше никогда
    final rest = seasonReminders({'Новый год', 'Мужской день'}, now);
    expect(rest.any((r) => r.title.contains('Хо-хо')), isFalse);
    expect(rest.first.title, '💌 Кому-то пришла открытка');
    // По времени
    expect([for (final r in all) r.at], [for (final r in all) r.at]..sort());
  });

  test('коллекция, подписанная на другой машине, читается', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-vault-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final vault = File('${dir.path}/collection.dat');
    writeCollection(vault, {'Хэллоуин'});
    final signed = vault.readAsStringSync();
    expect(signed, isNot(contains('machine')));
    expect(readCollection(vault), {'Хэллоуин'});
  });
}
