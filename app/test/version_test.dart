import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/version.dart';

void main() {
  test('версия: цифры и сборка совпадают с pubspec, имя — по правилам docs/versions.md', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    expect(RegExp(r'^version: (\S+)$', multiLine: true).firstMatch(pubspec)!.group(1), '$appNumber+$appBuild');
    expect(appStage, isIn(['b', 'pr', 'r']));
    const names = {
      'b': ['Капля', 'Роса', 'Родник', 'Ручей', 'Поток', 'Протока', 'Река', 'Устье', 'Море'],
      'pr': ['Искра', 'Блик', 'Луч', 'Отсвет', 'Сполох', 'Радуга', 'Заря', 'Зарево', 'Полдень'],
      'r': ['Арфа', 'Банджо', 'Виола', 'Гусли', 'Домра', 'Жалейка', 'Зурна', 'Калимба', 'Лютня'],
    };
    final [major, minor, _] = appNumber.split('.').map(int.parse).toList();
    // Имя — по второй цифре (у релиза — 1.0 Арфа, 1.1 Банджо…)
    expect(appRelease, names[appStage]![appStage == 'r' ? minor : minor - 1]);
    expect(major, appStage == 'r' ? greaterThanOrEqualTo(1) : 0);
    expect(appVersion, '$appStage-$appRelease.$appNumber');
  });

  test('название по языку системы: русский — «Перелив», иначе — «Pereliv»', () {
    expect(appTitleFor('ru_RU.UTF-8'), 'Перелив');
    expect(appTitleFor('ru'), 'Перелив');
    expect(appTitleFor('en_US.UTF-8'), 'Pereliv');
    expect(appTitleFor('de_DE'), 'Pereliv');
  });
}
