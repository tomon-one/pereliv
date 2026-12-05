import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/memory.dart';

void main() {
  test('подмена файла памяти сбрасывает и каталог; не каталог — тихо мимо', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-syncdir-');
    addTearDown(() => dir.deleteSync(recursive: true));
    writeAtomic(File('${dir.path}/a.json'), [1, 2, 3]);
    expect(File('${dir.path}/a.json').readAsBytesSync(), [1, 2, 3]);
    expect(syncFolder(dir.path), isTrue);
    expect(syncFolder('${dir.path}/a.json'), isFalse, reason: 'O_DIRECTORY: файл как каталог не открывается');
    expect(syncFolder('${dir.path}/нет такой'), isFalse);
  });
}
