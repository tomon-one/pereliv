import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/memory.dart';

void main() {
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
