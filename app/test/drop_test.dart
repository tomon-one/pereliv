import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/drop.dart';

/// Сколько добавлено и пропущено (перенесённое сверяется отдельно).
({int added, int skipped}) pick(DropResult r) => (added: r.added, skipped: r.skipped);

void main() {
  late Directory dir;
  late String music;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('pereliv-drop-');
    music = '${dir.path}/Музыка';
    Directory(music).createSync();
  });
  tearDown(() => dir.deleteSync(recursive: true));

  File file(String path, [String text = 'звук']) => File('${dir.path}/$path')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(text);

  test('копия: папки раскрываются, не-музыка и своё пропускаются, одноимённое не затирается', () {
    file('Музыка/песня.flac', 'старая');
    final loose = file('скачано/песня.flac', 'новая');
    file('скачано/альбом/диск 1/трек.mp3');
    file('скачано/альбом/обложка.jpg');
    final own = File('$music/песня.flac');
    final result = bringIn([loose.path, '${dir.path}/скачано/альбом', own.path, '${dir.path}/нет'], music, move: false);
    expect(pick(result), (added: 2, skipped: 3)); // обложка, своё, несуществующее
    expect(own.readAsStringSync(), 'старая');
    expect(File('$music/песня (2).flac').readAsStringSync(), 'новая');
    expect(File('$music/трек.mp3').existsSync(), isTrue);
    expect(loose.existsSync(), isTrue, reason: 'копия: исходник на месте');
  });

  test('перенос: исходник уходит', () {
    final loose = file('скачано/трек.m4a');
    expect(pick(bringIn([loose.path], music, move: true)), (added: 1, skipped: 0));
    expect(loose.existsSync(), isFalse);
    expect(File('$music/трек.m4a').readAsStringSync(), 'звук');
  });
}
