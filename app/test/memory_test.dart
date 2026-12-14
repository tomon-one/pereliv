import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/memory.dart';

void main() {
  test('запись порциями сохраняет формат JSON и не заменяет файл при ошибке кодирования', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-chunks-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/data.json');
    final rows = [
      for (var i = 0; i < 1200; i++) {'путь': '/музыка/$i 🎧', 'теги': 'а\u0000б\n"в"', 'номер': i},
    ];
    final expected = jsonEncode(rows);
    expect(saveJson(file, rows), isNull);
    expect(file.readAsStringSync(), expected);
    expect(() => saveJson(file, [...rows, double.nan]), throwsA(isA<JsonUnsupportedObjectError>()));
    expect(file.readAsStringSync(), expected);
    expect(dir.listSync(), hasLength(1));
    final background = File('${dir.path}/state.json');
    expect(await saveViewJson(background, rows, 1, () => true), isNull);
    expect(background.readAsStringSync(), expected);
  });

  test('чтение UTF-8 принимает метку BOM и восстанавливает копию при обрыве символа', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-read-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/data.json');
    const row = {'название': 'Лето 🌅'};
    file.writeAsBytesSync([0xef, 0xbb, 0xbf, ...utf8.encode(jsonEncode(row))]);
    final (first, original) = readKept(file, (j) => j is Map);
    expect(original, Kept.read);
    expect(first, row);
    file.writeAsBytesSync([0x22, 0xd0, 0x22]);
    final (second, fallback) = readKept(file, (j) => true);
    expect(fallback, Kept.restored);
    expect(second, row);
  });

  test('поздняя запись вида не затирает более новое состояние', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-view-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/state.json');
    var revision = 1;
    final first = saveViewJson(file, {'view': 'grid'}, 1, () => revision == 1);
    revision++;
    final second = saveViewJson(file, {'view': 'listening'}, 2, () => revision == 2);
    expect(await second, isNull);
    expect(await first, isNull);
    expect(file.readAsStringSync(), '{"view":"listening"}');
    final late = saveViewJson(file, {'view': 'grid'}, 2, () => revision == 2);
    revision++;
    expect(saveJson(file, {'seconds': 42}), isNull);
    expect(await late, isNull);
    expect(file.readAsStringSync(), '{"seconds":42}');
    expect(dir.listSync(), hasLength(1));
  });

  test('запись подменой: не встала на место — черновик не остаётся рядом', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-memory-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/x.json');
    writeAtomic(file, [1, 2]);
    expect(file.readAsBytesSync(), [1, 2]);
    // На месте файла — папка с содержимым: rename поверх невозможен
    file.deleteSync();
    Directory(file.path).createSync();
    File('${file.path}/внутри').createSync();
    expect(() => writeAtomic(file, [3]), throwsA(isA<FileSystemException>()));
    expect(File('${file.path}.tmp').existsSync(), isFalse);
  });

  test('память держит другой плеер — замок не берётся; отпустил — берётся', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-lock-');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/.pereliv.lock').createSync();
    final other = await Process.start('python3', [
      '-c',
      'import fcntl,sys,time; f=open(sys.argv[1],"a"); fcntl.lockf(f, fcntl.LOCK_EX); print("держу", flush=True); time.sleep(30)',
      '${dir.path}/.pereliv.lock',
    ]);
    await other.stdout.first;
    expect(holdDataLock(dir), isFalse);
    other.kill();
    await other.exitCode;
    expect(holdDataLock(dir), isTrue);
  });
}
