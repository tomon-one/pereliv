import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/trash.dart';

void main() {
  test('удалить насовсем — файла нет; в корзину несуществующий — явная причина, без падения', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-trash-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/a.flac')..writeAsStringSync('x');
    expect((await removeFile(file.path, erase: true)).$1, Removed.done);
    expect(file.existsSync(), isFalse);
    final (how, why) = await removeFile('${dir.path}/нет.flac', erase: false);
    expect(how, Removed.failed);
    expect(why, isNotEmpty);
    expect((await removeFile('${dir.path}/нет.flac', erase: true)).$1, Removed.failed);
  });

  test('«в корзину» на ПК — через gio trash, файл не стёрт; «насовсем» — стёрт, корзина не зовётся', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-trash2-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final log = File('${dir.path}/вызовы');
    final gio = File('${dir.path}/gio')..writeAsStringSync('#!/bin/sh\necho "\$@" >> "${log.path}"\nmv "\$2" "\$2.в-корзине"\n');
    Process.runSync('chmod', ['755', gio.path]);
    final a = File('${dir.path}/a.flac')..writeAsStringSync('звук');
    expect((await removeFile(a.path, erase: false, gio: gio.path)).$1, Removed.done);
    expect(File('${a.path}.в-корзине').existsSync(), isTrue);
    expect(log.readAsStringSync(), contains('trash ${a.path}'));
    final b = File('${dir.path}/b.flac')..writeAsStringSync('звук');
    expect((await removeFile(b.path, erase: true, gio: gio.path)).$1, Removed.done);
    expect(b.existsSync(), isFalse);
    expect(File('${b.path}.в-корзине').existsSync(), isFalse);
    expect(log.readAsStringSync().split('\n').where((l) => l.isNotEmpty), hasLength(1));
  });

  test('зависший том: корзина не ждёт вечно и не плодит gio', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-trash-hung-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final gio = File('${dir.path}/gio')..writeAsStringSync('#!/bin/sh\nexec sleep 30\n');
    Process.runSync('chmod', ['755', gio.path]);
    final a = File('${dir.path}/a.flac')..writeAsStringSync('x');
    final started = DateTime.now();
    final (how, why) = await removeFile(a.path, erase: false, gio: gio.path, wait: const Duration(seconds: 1));
    expect((how, why), (Removed.failed, 'том не отвечает'));
    expect(DateTime.now().difference(started), lessThan(const Duration(seconds: 5)));
    expect(a.existsSync(), isTrue);
  }, skip: !Platform.isLinux);
}
