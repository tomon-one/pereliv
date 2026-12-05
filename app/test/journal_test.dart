import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/journal.dart';

void main() {
  test('журнал: кратко и подробно, названия файлов скрыты, не растёт больше ~2 МБ', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-journal-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/journal/journal.txt');
    Journal.start(file);
    addTearDown(() {
      Journal.full = false;
      Journal.names = false;
    });
    Journal.note('главное');
    Journal.note('подробность', detail: true);
    expect(file.readAsStringSync(), contains('главное'));
    expect(file.readAsStringSync(), isNot(contains('подробность')));
    Journal.full = true;
    Journal.note('подробность', detail: true);
    expect(file.readAsStringSync(), contains('подробность'));
    Journal.note('Не скачалось: /storage/emulated/0/Music/Кто-то - Песня.flac');
    expect(file.readAsStringSync(), contains('Не скачалось: [файл]'));
    Journal.names = true;
    Journal.note('Играет /home/t/Музыка/A - B.mp3');
    expect(file.readAsStringSync(), contains('/home/t/Музыка/A - B.mp3'));
    final line = 'x' * 1000;
    for (var i = 0; i < 2200; i++) {
      Journal.note('$i $line');
    }
    expect(file.lengthSync(), lessThanOrEqualTo(Journal.most));
    // Обрезано по строке: первая — целая запись
    expect(file.readAsLinesSync().first, matches(RegExp(r'^\d{4}-')));
  });

  test('без названий: голое имя, пути и запрос в адресе не попадают в журнал', () {
    Journal.names = false;
    expect(Journal.clean('Не открылся файл: Моя песня.aiff'), 'Не открылся файл: [файл]');
    expect(Journal.clean('Не прочитался файл: Моя песня.wma'), 'Не прочитался файл: [файл]');
    expect(Journal.clean('Не удалилось: песня.flac — gio: песня.flac: Permission denied'),
        'Не удалилось: [файл] — gio: [файл]: Permission denied');
    expect(Journal.clean('Картинка не годится для обложки: обложка альбома.jpg'), 'Картинка не годится для обложки: [файл]');
    expect(Journal.clean('нет /m/It\'s/a b.flac'), 'нет [файл]');
    expect(Journal.clean('https://x.org/s?q=Песня'), 'https://x.org');
    expect(Journal.clean('папка /home/h/Музыка/Альбом'), 'папка [файл]');
  });
  test('повтор отказа на нажатие виден, фоновый — раз в минуту', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-trouble-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/journal.txt');
    Journal.start(file);
    int count(String text) => file.readAsLinesSync().where((l) => l.contains(text)).length;
    trouble('фоновое');
    trouble('фоновое');
    expect(count('фоновое'), 1);
    trouble('нажатие', asked: true);
    trouble('нажатие', asked: true);
    expect(count('нажатие'), 2);
  });
}
