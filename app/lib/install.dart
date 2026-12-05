import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'catalog.dart' show Net;
import 'memory.dart' show deleteQuietly, syncFile;
import 'update.dart';

/// Установка нового выпуска поверх себя (узнаёт о нём `update.dart`).
/// Linux — только из AppImage: прежняя отодвигается в `.старое`. Телефон сам себя не ставит (правила Google Play).

const oldMark = '.старое';

/// Пока качается — скрыто (с точки): недокачанное не запустят.
const updateDraftName = '.pereliv-обновление.AppImage';

String? get appImagePath => appImageOf(Platform.environment, Platform.resolvedExecutable);

/// APPIMAGE наследуется: плеер, запущенный из чужого AppImage, видел бы его своим и ставил себя поверх.
/// Свой — только когда сам плеер лежит внутри распакованного APPDIR.
String? appImageOf(Map<String, String> env, String executable) {
  final path = env['APPIMAGE'] ?? '';
  final dir = env['APPDIR'] ?? '';
  if (path.isEmpty || dir.isEmpty) return null;
  final inside = dir.endsWith('/') ? dir : '$dir/';
  return executable.startsWith(inside) ? path : null;
}

bool get canInstall => Platform.isLinux && appImagePath != null;

const fetchTimeout = Duration(minutes: 5);

enum Installed {
  ready,

  notFetched,

  /// На диске кончилось место — отдельно: «проверь связь» отправило бы чинить сеть.
  noRoom,

  readOnly,

  wrong,

  notSwapped,

  halfSwapped,
}

String? troubleOf(Installed how) => switch (how) {
  Installed.ready => null,
  Installed.notFetched => 'Обновление не скачалось — проверьте связь и попробуйте ещё раз.',
  Installed.noRoom => 'Обновление не скачалось: на диске не хватило места.',
  Installed.readOnly => 'В папку с плеером писать нельзя — скачайте выпуск с GitHub вручную.',
  Installed.wrong => 'Скачалось не то, что подписано. Обновление не установлено.',
  Installed.notSwapped => 'Обновление не встало на место; прежний плеер не тронут.',
  Installed.halfSwapped =>
    'Обновление не встало, а прежний плеер остался рядом под именем «…$oldMark». Верните ему прежнее имя.',
};

class Installing {
  const Installing(this.got, this.total);

  final int got;
  final int total;

  double get share => total <= 0 ? 0 : (got / total).clamp(0.0, 1.0);
}

/// Скачать в [into]/[named] сперва черновиком (оборванное не выглядит готовым); размер и отпечаток подписаны.
Future<File?> fetchBuild(
  News news,
  Directory into, {
  required String named,
  void Function(Installing)? onStep,
  void Function()? onNoRoom,
  void Function()? onWrong,
  bool Function(Uri) trusted = fromOurReleases,
}) async {
  final url = Uri.tryParse(news.url);
  if (!Net.on || url == null || !trusted(url)) return null;
  final draft = File('${into.path}/$named.part');
  final ready = File('${into.path}/$named');
  final client = HttpClient();
  try {
    into.createSync(recursive: true);
    final ask = await client.getUrl(url).timeout(fetchTimeout);
    final reply = await ask.close().timeout(fetchTimeout);
    if (reply.statusCode != HttpStatus.ok) return null;
    // Сервер называет другой размер — отдаёт не тот выпуск: не качать, и сказать «не то», а не «нет связи»
    if (reply.contentLength > 0 && reply.contentLength != news.size) {
      onWrong?.call();
      return null;
    }
    final sink = draft.openWrite();
    var got = 0;
    try {
      await for (final part in reply.timeout(fetchTimeout)) {
        sink.add(part);
        got += part.length;
        onStep?.call(Installing(got, news.size));
        // Больше подписанного — оборвать, а не качать гигабайты рядом с плеером
        if (got > news.size) break;
      }
    } finally {
      await sink.close();
    }
    if (got != news.size || await fingerprintOf(draft) != news.sha256) {
      onWrong?.call();
      draft.deleteSync();
      return null;
    }
    if (ready.existsSync()) ready.deleteSync();
    // Скачанное — на диске до того, как встанет на место плеера: после обрыва не будет образа в 0 байт
    syncFile(draft.path);
    return draft.renameSync(ready.path);
  } on Object catch (oops) {
    if (noRoomOnDisk(oops)) onNoRoom?.call();
    deleteQuietly(draft);
    return null;
  } finally {
    client.close(force: true);
  }
}

bool noRoomOnDisk(Object oops) => oops is FileSystemException && oops.osError?.errorCode == 28;

Future<String> fingerprintOf(File file) async => (await sha256.bind(file.openRead()).first).toString();


/// Поставлено этим запуском — ждёт перезапуска (второй раз не качать).
bool putHereThisRun = false;

/// Качается рядом с [image], не в `/tmp`: переименование — только в пределах диска.
Future<Installed> installAppImage(
  News news,
  File image, {
  void Function(Installing)? onStep,
  bool Function(Uri) trusted = fromOurReleases,
}) async {
  if (putHereThisRun && File('${image.path}$oldMark').existsSync()) return Installed.ready;
  final folder = image.parent;
  final refused = whyCannotWriteIn(folder);
  if (refused != null) return noRoomOnDisk(refused) ? Installed.noRoom : Installed.readOnly;
  var full = false;
  var wrong = false;
  final fresh = await fetchBuild(
    news,
    folder,
    named: updateDraftName,
    onStep: onStep,
    onNoRoom: () => full = true,
    onWrong: () => wrong = true,
    trusted: trusted,
  );
  if (fresh == null) return full ? Installed.noRoom : wrong ? Installed.wrong : Installed.notFetched;
  // Подпись сошлась бы и под выложенным по ошибке архивом
  if (!looksLikeAppImage(fresh)) {
    deleteQuietly(fresh);
    return Installed.wrong;
  }
  final mode = image.existsSync() ? image.statSync().mode & 0x1ff : 0x1ed;
  if (Process.runSync('chmod', [(mode | 0x40).toRadixString(8), fresh.path]).exitCode != 0) {
    deleteQuietly(fresh);
    return Installed.notSwapped;
  }
  return switch (swapAppImage(fresh, image)) {
    Swapped.done => Installed.ready,
    Swapped.back => Installed.notSwapped,
    Swapped.half => Installed.halfSwapped,
  };
}

enum Swapped { done, back, half }

/// Отодвинуть [image] в `.старое`, поставить [fresh]; сорвалось — вернуть прежнюю.
Swapped swapAppImage(File fresh, File image) {
  final old = File('${image.path}$oldMark');
  try {
    if (old.existsSync()) old.deleteSync();
    // Прежняя — второй ссылкой, новая встаёт поверх одним rename: плеер без образа не остаётся ни на миг.
    // Где ссылок нет (vfat) — как раньше, отодвинуть
    if (image.existsSync() && Process.runSync('ln', ['--', image.path, old.path]).exitCode != 0) {
      image.renameSync(old.path);
    }
  } on Object {
    deleteQuietly(fresh);
    return Swapped.back;
  }
  try {
    fresh.renameSync(image.path);
    syncFile(image.path);
    putHereThisRun = true;
    return Swapped.done;
  } on Object {
    try {
      if (old.existsSync()) old.renameSync(image.path);
      deleteQuietly(fresh);
      return Swapped.back;
    } on Object {
      return Swapped.half;
    }
  }
}

Object? whyCannotWriteIn(Directory folder) {
  final probe = File('${folder.path}/.pereliv-проба');
  try {
    probe.writeAsStringSync('.');
    probe.deleteSync();
    return null;
  } on Object catch (oops) {
    deleteQuietly(probe);
    return oops;
  }
}

bool looksLikeAppImage(File file) {
  try {
    final raf = file.openSync();
    try {
      final head = raf.readSync(11);
      return head.length == 11 &&
          head[0] == 0x7f &&
          head[1] == 0x45 &&
          head[2] == 0x4c &&
          head[3] == 0x46 &&
          head[8] == 0x41 &&
          head[9] == 0x49 &&
          head[10] == 2;
    } finally {
      raf.closeSync();
    }
  } on Object {
    return false;
  }
}

/// При запуске: прежняя и огрызок скачивания (старше 10 мин — вдруг качает другая копия) — вон.
void sweepAfterUpdate(File image) {
  final beside = image.parent;
  // Готовый, но так и не подменённый тоже лишний
  for (final name in ['$updateDraftName.part', updateDraftName]) {
    final draft = File('${beside.path}/$name');
    // Файла нет — дата нулевая, и убирать нечего
    if (DateTime.now().difference(draft.statSync().modified) > const Duration(minutes: 10)) deleteQuietly(draft);
  }
  deleteQuietly(File('${image.path}$oldMark'));
}

/// Окружение для новой AppImage без следов этой: пути распаковки (`/tmp/.mount_…`) исчезнут, жетон активации — её.
/// Окружение для чужих программ (xdg-open, gio): из AppImage — без его библиотек и путей, иначе null — как есть.
Map<String, String>? get childEnvironment {
  final now = Platform.environment;
  return now.containsKey('APPIMAGE') ? restartEnvironment(now) : null;
}

Map<String, String> restartEnvironment(Map<String, String> now) {
  final mount = now['APPDIR'] ?? '';
  bool ours(String path) => path.startsWith('/tmp/.mount_') || (mount.isNotEmpty && path.startsWith(mount));
  final out = <String, String>{};
  for (final MapEntry(:key, :value) in now.entries) {
    switch (key) {
      case 'APPIMAGE' || 'APPDIR' || 'ARGV0' || 'OWD' || 'XDG_ACTIVATION_TOKEN' || 'DESKTOP_STARTUP_ID' || 'PERELIV_UPDATE_BACK':
        continue;
      case 'LD_LIBRARY_PATH':
        final kept = value.split(':').where((one) => one.isNotEmpty && !ours(one));
        if (kept.isNotEmpty) out[key] = kept.join(':');
      default:
        out[key] = value;
    }
  }
  return out;
}

/// Сколько новая ждёт закрытия этой: при живой новая отдала бы файлы ей и ушла (плеер в системе один).
const restartWait = Duration(seconds: 30);

/// Сколько ждать, что новая сборка поднялась, прежде чем вернуть прежнюю ([restartAppImage]).
const startWaitSeconds = 5;

/// Запуск прежней после неудачного обновления ([restartAppImage]).
bool get updateWentBack => Platform.environment['PERELIV_UPDATE_BACK'] == '1';

/// Ждёт выхода [\$1], запускает [\$2]; новая не поднялась за несколько секунд (не та машина, битая сборка) —
/// прежняя на место и запускается с пометкой: человек узнаёт, почему он снова на старой.
String restartScript(int ticks, {int wait = startWaitSeconds}) =>
    'i=0; while kill -0 "\$1" 2>/dev/null; do i=\$((i+1)); [ "\$i" -gt $ticks ] && exit 1; sleep 0.1; done; '
    '"\$2" & c=\$!; sleep $wait; '
    'if ! kill -0 \$c 2>/dev/null && ! wait \$c && [ -e "\$2$oldMark" ]; then '
    'mv -f -- "\$2$oldMark" "\$2" && PERELIV_UPDATE_BACK=1 exec "\$2"; fi; wait \$c';

Future<void> restartAppImage(String image, void Function() close) async {
  final ticks = restartWait.inMilliseconds ~/ 100;
  await Process.start(
    '/bin/sh',
    [
      '-c',
      restartScript(ticks),
      'pereliv-перезапуск',
      '$pid',
      image,
    ],
    mode: ProcessStartMode.detached,
    environment: restartEnvironment(Platform.environment),
    includeParentEnvironment: false,
  );
  close();
}
