import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'install.dart' show childEnvironment;

enum Removed { done, cancelled, failed }



/// Удалить файл музыки: в корзину системы (ПК `gio trash`, телефон — корзина Android, система переспросит и хранит 30 дней); [erase] — насовсем.
/// [gio] — для проверки: подставной, чтобы не трогать настоящую корзину.
/// Дольше [wait] не ждут: том завис.
Future<(Removed, String?)> removeFile(
  String path, {
  required bool erase,
  String gio = 'gio',
  Duration wait = const Duration(seconds: 30),
}) async {
  try {
    if (erase && !Platform.isAndroid) {
      // Не в потоке окна и со сроком: зависший том (FUSE, сеть) держал бы окно
      await File(path).delete().timeout(wait);
      return (Removed.done, null);
    }
    if (Platform.isAndroid) {
      // Чужой файл стирается только через окно системы, как и в корзину
      final yes = await const MethodChannel('pereliv/update').invokeMethod<bool>(erase ? 'erase' : 'trash', path);
      return (yes == true ? Removed.done : Removed.cancelled, null);
    }
    final env = childEnvironment;
    final run = await Process.start(gio, ['trash', path], environment: env, includeParentEnvironment: env == null);
    unawaited(run.stdout.drain<void>());
    final stderr = run.stderr.transform(const SystemEncoding().decoder).join();
    final int code;
    try {
      code = await run.exitCode.timeout(wait);
    } on TimeoutException {
      // Повтор плодил бы зависшие gio — этот убрать
      run.kill(ProcessSignal.sigkill);
      return (Removed.failed, 'том не отвечает');
    }
    if (code == 0) return (Removed.done, null);
    // «gio: file:///длинный/путь: причина» — тост обрезался до причины; путь человек и так видит
    final said = (await stderr).trim();
    return (Removed.failed, said.contains(': ') ? said.substring(said.lastIndexOf(': ') + 2) : said);
  } on TimeoutException {
    return (Removed.failed, 'том не отвечает');
  } on PlatformException catch (e) {
    return (Removed.failed, e.message);
  } on FileSystemException catch (e) {
    // e.message — английское «Cannot delete file»; причина — у системы
    return (Removed.failed, e.osError?.message ?? e.message);
  } on ProcessException catch (e) {
    // Нет gio: «No such file or directory» читалось как «файла нет», а файл на месте
    return (Removed.failed, e.errorCode == 2 ? 'нет программы gio, через неё идёт корзина' : e.message);
  }
}
