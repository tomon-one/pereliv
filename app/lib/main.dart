import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show AppExitResponse, FramePhase;

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'autostart.dart' show refreshAutostart, setStartWithSystem;
import 'carry.dart';
import 'catalog.dart' show NetOverrides;
import 'data.dart';
import 'discord.dart';
import 'edit.dart';
import 'engine.dart';
import 'install.dart' show appImagePath, sweepAfterUpdate, updateWentBack;
import 'journal.dart';
import 'kit.dart' show Beat, Note, Notes, Tone, appNavigator, appRoutes, framesOn, onPhone, say;
import 'library.dart';
import 'lists.dart';
import 'look.dart';
import 'memory.dart' show holdDataLock;
import 'mpris.dart';
import 'phone.dart';
import 'portal.dart' show followColorScheme, systemDark;
import 'playback.dart';
import 'screen.dart';
import 'seasons.dart';
import 'shapes.dart';
import 'window.dart';
import 'updates.dart';
import 'welcome.dart';
import 'version.dart';

/// Окно на телефоне видно, когда MainActivity сообщит: первый кадр дорисован, заставка ушла.
final _shown = Completer<void>();

/// XDG-папка плеера — по имени приложения, не файла: без GTK path_provider отдавал `pereliv`, плеер открывался пустым.
Directory _xdg(String variable, String fallback) {
  final env = Platform.environment;
  final home = env['HOME'] ?? '';
  final base = env[variable]?.isNotEmpty == true ? env[variable] : (home.isEmpty ? null : '$home/$fallback');
  if (base != null) {
    try {
      return Directory('$base/ru.pereliv.pereliv')..createSync(recursive: true);
    } on FileSystemException catch (e) {
      stderr.writeln('Перелив: папка памяти недоступна (${e.osError?.message ?? e.message}), память — во временной');
    }
  } else {
    stderr.writeln('Перелив: ни $variable, ни HOME не заданы, память — во временной папке');
  }
  // Запуск важнее памяти: плеер играет, а настройки не доживут до перезагрузки
  return Directory.systemTemp.createTempSync('pereliv-');
}

/// Замер кадров (`framesOn`): раз в 3 с в журнал Flutter, мс: сборка и отрисовка (медиана, 90-я доля, худший).
void _watchFrames() {
  if (!framesOn) return;
  final build = <double>[], raster = <double>[], step = <double>[];
  var last = 0;
  WidgetsBinding.instance.addTimingsCallback((timings) {
    for (final t in timings) {
      final b = t.buildDuration.inMicroseconds / 1000, r = t.rasterDuration.inMicroseconds / 1000;
      build.add(b);
      raster.add(r);
      final at = t.timestampInMicroseconds(FramePhase.vsyncStart);
      if (last > 0 && at - last < 100000) step.add((at - last) / 1000);
      last = at;
      // ignore: avoid_print
      if (b > 16 || r > 16) print('ДОЛГИЙ КАДР: сборка ${b.toStringAsFixed(1)}, отрисовка ${r.toStringAsFixed(1)} мс');
    }
  });
  String line(List<double> ms) {
    ms.sort();
    String at(double q) => ms[((ms.length - 1) * q).round()].toStringAsFixed(1);
    return '${at(0.5)}/${at(0.9)}/${ms.last.toStringAsFixed(1)}';
  }

  Timer.periodic(const Duration(seconds: 3), (_) {
    if (build.isEmpty) return;
    // ignore: avoid_print
    print(
      'КАДРЫ ${build.length}: сборка ${line(build)}, отрисовка ${line(raster)}, '
      'шаг ${step.isEmpty ? '-' : line(step)} мс',
    );
    build.clear();
    raster.clear();
    step.clear();
  });
}

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  // На ПК оставляем в кэше пять обложек 900×900 или около сотни плиток 200×200.
  if (Platform.isLinux) PaintingBinding.instance.imageCache.maximumSizeBytes = 16 << 20;
  _watchFrames();
  // Любое соединение идёт через «Прокси» из настроек, даже до их чтения (HttpClient смотрит при каждом запросе).
  HttpOverrides.global = NetOverrides();
  await Shapes.load();
  final window = AppWindow();
  const MethodChannel('pereliv/window').setMethodCallHandler((call) async {
    if (call.method == 'shown' && !_shown.isCompleted) _shown.complete();
    // Телефон: «Открыть с помощью»; на ПК обработчик заменяет AppWindow.start
    if (call.method == 'open') window.received(call.arguments);
  });
  var opened = Engine.open();
  var sound = opened?.player();
  var windowStarted = false;
  // Звука нет — сказать почему и дать попробовать ещё раз: движок мог открыться раньше, чем Android дал ему контекст.
  // Журнал заводится позже (нужна папка памяти) — сбои до него ждут здесь.
  final early = <String>[];
  while (opened == null || sound == null) {
    final reason = opened == null
        ? (Engine.openError == null ? 'Движок звука не найден' : 'Движок звука не открылся: ${Engine.openError}')
        // Причина системы сырая («ALSA function 'snd_pcm_open' failed…») — сперва человеческое, она в скобках
        : 'Нет звука: звуковой сервер не запущен или нет карты (${opened.lastError()})';
    early.add(reason);
    if (!windowStarted) {
      await window.start(Look());
      windowStarted = true;
    }
    final again = Completer<void>();
    runApp(
      _Plain(
        window: window,
        child: _Trouble(key: UniqueKey(), reason: reason, onRetry: again.complete),
      ),
    );
    await again.future;
    opened ??= Engine.open();
    sound = opened?.player();
  }
  final engine = opened;
  final player = sound;
  Beat.source = () => player.level;

  final beside = Platform.isLinux ? DataHome.besideApp() : null;
  final system = Platform.isLinux ? _xdg('XDG_DATA_HOME', '.local/share') : await getApplicationSupportDirectory();
  final data = beside == null ? system : DataHome.resolve(system, beside);
  // Второй плеер на той же памяти (шины нет — ограда запускателя не сработала) затирал бы изменения первого
  while (Platform.isLinux && !holdDataLock(data)) {
    if (!windowStarted) {
      await window.start(Look());
      windowStarted = true;
    }
    final again = Completer<void>();
    runApp(
      _Plain(
        window: window,
        child: _Trouble(
          key: UniqueKey(),
          title: 'Перелив уже открыт',
          reason: 'Он работает в другом окне. Второй на той же памяти затёр бы его избранное и настройки',
          onRetry: again.complete,
        ),
      ),
    );
    await again.future;
  }
  Journal.start(File('${data.path}/journal/journal.txt'));
  early.forEach(Journal.note);
  if (DataHome.problem case final why?) trouble(why);
  Journal.note('Запуск: Перелив $appVersion, сборка $appBuild, ${Platform.operatingSystem}');
  // Облик — до окна: размер и развёрнутость нужны до первого кадра
  final look = Look(File('${data.path}/look.json'))..load();
  if (!windowStarted) await window.start(look);
  final library = Library(memory: File('${data.path}/library.json'), enginePath: Engine.fileName)..load();
  final fresh = !File('${data.path}/lists.json').existsSync();
  final lists = Lists(File('${data.path}/lists.json'))..load();
  final keeper = Keeper(look: look, lists: lists, data: data, relink: () => lists.relink(library.tracks));
  final playback = Playback(sound: EngineSound(player), memory: File('${data.path}/state.json'))
    ..backgroundSaves = Platform.isLinux
    // Следующий трек — после кадра нажатия
    ..prepareAfter = const Duration(milliseconds: 150)
    // Для восстановления нужен путь. Сортируем один раз, когда известен выбранный порядок.
    ..setLibrary(library.tracks)
    // Продолжает с места закрытия, когда окно уже показано (_Plain.onShown)
    ..restore(play: false, outside: (path) => _outside(engine, path), lists: lists);
  // Сезонная тема: дата из сети, поэтому после чтения «Выходить в сеть» и прокси
  startSeasons(look);
  // Светлый или тёмный стол — из портала: без GTK Flutter его не знает
  unawaited(followColorScheme());
  void rearrange() => playback.setLibrary(arrange(library.tracks, playback.order, lists.own, down: playback.down));
  rearrange();
  final cache = Platform.isLinux ? _xdg('XDG_CACHE_HOME', '.cache') : await getApplicationCacheDirectory();
  // Телефон: правленые копии — в кэш плеера, оригинал заменяет Android с разрешения человека (phone.dart)
  if (Platform.isAndroid) {
    asideDir = cache.path;
    engine.tagsAside(cache.path);
  }
  final thumbs = Directory('${cache.path}/thumbs');
  final reader = CoverReader(Engine.fileName, thumbs);
  // Обложка из папки — только у папок одного альбома; после обхода — заново
  var albumDirs = albumFolders(library.tracks);
  bool fromFolder(String path) => albumDirs.contains(folderOf(path));
  final covers = Covers(
    (path) => reader.cover(path, folder: fromFolder(path)),
    thumb: (path) => reader.thumb(path, folder: fromFolder(path)),
    sized: (path, side) => reader.sized(path, side, folder: fromFolder(path)),
  );
  final ticker = Ticker(playback);
  /// Сколько первых обложек готовить на старте: экран сетки или списка с запасом
  const warmFirst = 100;
  final art = Directory('${cache.path}/covers');
  // Обложки для системы живут между запусками: пустой кэш — то окно, когда карточка
  // спросила обложку, а файла ещё не было. Имена с датой файла не путаются, старое уходит по возрасту.
  try {
    if (art.existsSync()) {
      final old = DateTime.now().subtract(const Duration(days: 7));
      for (final file in art.listSync()) {
        if (file is File && file.statSync().modified.isBefore(old)) file.deleteSync();
      }
    }
  } on FileSystemException {
    // Не убрались — не беда: уйдут в следующий раз
  }
  // Системе (карточка, MPRIS) хватает миниатюры: картинка легче, приходит быстрее
  Future<String?> artOf(Track t) => coverFile(art, t, covers.thumb);
  final mpris = await Mpris.start(playback, art: artOf);
  void open(List<String> paths) {
    final known = {for (final t in library.tracks) t.path: t};
    final tracks = <Track>[];
    final failed = <String>[];
    for (final path in paths.map((p) => File(p).absolute.path)) {
      final track = known[path] ?? _outside(engine, path);
      track == null ? failed.add(path) : tracks.add(track);
    }
    if (failed.isNotEmpty) {
      trouble(
        failed.length == 1 ? 'Не открылся файл: ${fileName(failed.single)}' : 'Не открылись файлы: ${failed.length}',
      );
    }
    playback.open(tracks);
  }

  mpris?.onOpen = open;
  window.onOpen = open;
  open(args);
  final discordSettings = DiscordSettings(File('${data.path}/discord.json'))..load();
  // Раз запустились из новой AppImage — прежняя не нужна; из Google Play обновляет Play
  final updates = await installedFromPlay() ? null : (Updates(File('${data.path}/update.json'))..load());
  if (appImagePath case final image?) sweepAfterUpdate(File(image));
  if (updateWentBack) trouble('Новая версия не запустилась на этой машине — возвращена прежняя');
  if (Platform.isLinux) refreshAutostart();
  final share = CoverShare(
    File('${data.path}/discord-covers.json'),
    settings: discordSettings,
    // В открытое хранилище — уменьшенная копия
    coverOf: (track) async {
      final bytes = await covers.of(track.path);
      return bytes == null ? null : shrinkCover(bytes, 512);
    },
    catalog: catalogCover,
  )..load();
  final discord = Platform.isLinux
      ? Discord(playback, settings: discordSettings, share: share, isFavorite: lists.isFavorite)
      : null;

  var asking = false;
  void askIcon() {
    if (discord == null || !playback.netOn || asking) return;
    if (discord.icon != null || !discordSettings.show || !discordSettings.asked) return;
    asking = true;
    unawaited(
      rememberedIcon(File('${data.path}/discord-icon.txt'), discordAppId).then((url) {
        asking = false;
        if (url == null) return;
        discord.icon = url;
        discord.refresh();
      }),
    );
  }

  if (discord != null) {
    lists.addListener(discord.refresh);
    askIcon();
    discordSettings.addListener(askIcon);
  }
  var online = playback.netOn;
  playback.addListener(() {
    if (online == playback.netOn) return;
    online = playback.netOn;
    updates?.start();
    askIcon();
  });

  AppLifecycleListener(
    onExitRequested: () async {
      playback.save();
      final (size, max) = await window.geometry();
      look.rememberWindow(size, max);
      ticker.dispose();
      await mpris?.close();
      await discord?.close();
      await library.pendingSave;
      return AppExitResponse.exit;
    },
    onPause: playback.save,
  );

  // Новое в папке — в очередь; играющий трек не прерывается
  final home = defaultMusicFolder();
  late final FolderWatch watch;
  // Не прочитавшиеся файлы — постоянным сообщением, пока не появятся новые
  var closed = <String>{};
  // Телефон без доступа к музыке: обходить нечего, ждать «Разрешить»
  var noAccess = false;
  void tellUnreadable() {
    if (noAccess) return;
    final paths = library.unreadable;
    unreadableFiles.value = paths;
    if (paths.isEmpty || closed.containsAll(paths)) {
      if (paths.isEmpty && Notes.instance.lasting != null) Notes.instance.lasting = null;
      return;
    }
    Notes.instance.lasting = Note(
      paths.length == 1
          ? '${FileSystemEntity.isDirectorySync(paths.single) ? 'Не прочиталась папка' : 'Не прочитался файл'}: ${fileName(paths.single)}'
          : 'Не прочитались: ${paths.length}',
      bad: true,
      action: 'Какие',
      onAction: () {
        final context = appNavigator.currentContext;
        if (context != null) unawaited(showUnreadable(context, paths));
      },
      onClose: () => closed = paths.toSet(),
    );
  }

  void afterScan() {
    tellUnreadable();
    albumDirs = albumFolders(library.tracks);
    lists.relink(library.tracks);
    rearrange();
  }

  Future<int> reread() async {
    final n = await library.refresh([home], all: true);
    afterScan();
    return n;
  }

  Future<void> rescan() async {
    await library.refresh([home]);
    afterScan();
    watch.follow(
      library.folders,
      missing: [
        if (!Directory(home).existsSync()) home,
        // Только то, чего нет сейчас: иначе поиск сработал бы сразу и обход шёл бы по кругу
        ...{
          for (final p in library.waiting.take(50)) ...[folderOf(p), p],
        }.where((p) => FileSystemEntity.typeSync(p) == FileSystemEntityType.notFound),
      ],
    );
    // Только первый экран: на 30 000 треков полный обход — 16 минут работы фона на старте,
    // остальные обложки готовятся по мере прокрутки и запоминаются
    unawaited(
      reader.warm(
        playback.queue.map((t) => t.path),
        albumDirs: albumDirs,
        gridSide: () => covers.gridSide,
        // У плейлиста своя очередь. Остальные треки библиотеки тоже остаются в кэше.
        waiting: playback.source == null
            ? library.waiting
            : playback.library.map((t) => t.path).followedBy(library.waiting),
        limit: warmFirst,
      ),
    );
    await library.measureMissing();
  }

  // Правка трека: имя файла — за ним списки и очередь; обложку и теги — заново
  Timer? rescanSoon;
  void edited(List<Saved> all) {
    for (final (:from, :to) in all) {
      final was =
          playback.queue.where((t) => t.path == from).firstOrNull ??
          library.tracks.where((t) => t.path == from).firstOrNull;
      if (to != null) library.moved(from, to);
      // Файла больше нет — и в списках его нет (теги правят, не убирая файл)
      if (to == null && !File(from).existsSync()) lists.forget(from);
      if (to != null && was != null) {
        lists.moved(from, to);
        playback.moved(
          from,
          Track(path: to, modified: was.modified, size: was.size, info: was.info, added: was.addedAt),
        );
      }
      covers.forget(from);
      if (to != null) covers.forget(to);
    }
    // «Назвать по тегам» сообщает о каждом файле сразу: обход — один, после последнего
    rescanSoon?.cancel();
    rescanSoon = Timer(const Duration(milliseconds: 300), () => unawaited(rescan()));
  }

  void forgetCovers() {
    covers.clear();
    try {
      if (art.existsSync()) art.deleteSync(recursive: true);
      if (thumbs.existsSync()) thumbs.deleteSync(recursive: true);
    } on FileSystemException {
      // Не убрались — имена с датой файла не путаются
    }
    playback.setLibrary(playback.library);
  }

  void forgetOwn() {
    lists.setOwn(const []);
    rearrange();
  }

  late final Future<PhoneMedia?> phone;
  Future<void> quit() async {
    // exit(0) мимо onExitRequested: размер окна запоминается здесь
    final (size, max) = await window.geometry();
    look.rememberWindow(size, max);
    await playback.fadeAway();
    await (await phone)?.leave();
    // Кнопки гарнитуры больше не поднимают закрытый плеер, до открытия окна
    if (Platform.isAndroid) {
      try {
        await const MethodChannel('pereliv/update').invokeMethod<void>('closed');
      } on PlatformException {
        // Закрыть всё равно: хуже плеер, который не закрывается
      }
    }
    // Виджет успевает получить «на паузе»
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await library.pendingSave;
    if (Platform.isAndroid) await SystemNavigator.pop();
    exit(0);
  }

  void resetAll() {
    playback.resetSettings();
    look.reset();
    discordSettings.reset();
    updates?.auto = true;
    if (Platform.isLinux) setStartWithSystem(false);
  }

  final shown = Completer<void>();
  runApp(
    _Plain(
      look: look,
      window: window,
      onShown: () {
        playback.resume();
        if (!shown.isCompleted) shown.complete();
      },
      child: HomeScreen(
        look: look,
        playback: playback,
        covers: covers,
        lists: lists,
        onReread: reread,
        onRescan: rescan,
        keeper: keeper,
        musicFolder: home,
        discord: discord == null ? null : discordSettings,
        discordConsent: discord?.consent,
        updates: updates,
        onEdited: edited,
        collected: [
          Collected('Кэш обложек', 'Обложки будут загружены заново', forgetCovers, on: true),
          Collected('Замеры громкости', 'Громкость треков будет измерена заново', () {
            library.forgetGains();
            unawaited(library.measureMissing());
          }),
          Collected('Свой порядок', 'Удалится порядок, заданный вручную', forgetOwn, lost: true),
          Collected('Избранное', 'Список избранного будет очищен', lists.clearFavorites, lost: true),
          Collected('Плейлисты', 'Удалятся только списки треков', lists.clearPlaylists, lost: true),
        ],
        data: DataPlace(folder: data, cache: cache, beside: beside),
        onResetAll: resetAll,
        onQuit: quit,
        warm: onPhone,
      ),
    ),
  );

  // Карточка и уведомление телефона — после первого кадра: служба поднимается 0,2–1,5 с, окно ждало бы её на чёрном
  phone = startPhone(playback, artOf);
  startReminders(look);
  updates?.start();
  watch = FolderWatch(rescan);
  // Вернулись в плеер — обойти папки (на телефоне музыку докидывают другие программы), не чаще раза в две минуты
  final scanned = Stopwatch()..start();
  var waitingForPhotos = false;
  AppLifecycleListener(
    onResume: () async {
      if (noAccess) return;
      // Доступ к обложкам могли выдать в настройках, пока плеер был свёрнут.
      if (waitingForPhotos && await hasPhotoAccess()) {
        waitingForPhotos = false;
        covers.clear();
        playback.setLibrary(playback.library);
      }
      if (scanned.elapsed < const Duration(minutes: 2)) return;
      scanned.reset();
      unawaited(rescan());
    },
  );
  library.onMeasured = playback.retune;
  library.writeGain = () => playback.writeGain;
  // Заигравший без замера мерить, только если на нём остановились: серия «следующий» плодила бы изолят на каждое нажатие
  String? asked;
  Timer? measure;
  playback.addListener(() {
    final track = playback.current;
    if (track == null || track.path == asked) return;
    asked = track.path;
    measure?.cancel();
    if (track.measuredDb != null) return;
    measure = Timer(const Duration(seconds: 2), () {
      unawaited(library.measureNow(track.path).then((fresh) => fresh ? library.save() : null));
    });
  });
  // Разбудила кнопка виджета — окна нет, а спросить без него нельзя.
  if (Platform.isAndroid || fresh || welcomeAlways) await shown.future;
  final sdk = await androidSdk();
  if (fresh || welcomeAlways) {
    final context = appNavigator.currentContext;
    if (context != null && context.mounted) await showWelcome(context, sdk: sdk);
    lists.keepEmpty();
  }
  // Телефон без доступа к музыке: постоянное сообщение с «Разрешить»; дали доступ и вернулись — уходит.
  final lackedPhotos = sdk >= 33 && !await hasPhotoAccess();
  if (!await askPhoneAccess()) {
    noAccess = true;
    final back = Completer<void>();
    Notes.instance.lasting = Note(
      'Нет доступа к музыке',
      bad: true,
      action: 'Разрешить',
      onAction: () => unawaited(openAccessSettings()),
    );
    AppLifecycleListener(
      onResume: () async {
        if (!back.isCompleted && await hasMusicAccess()) back.complete();
      },
    );
    await back.future;
    noAccess = false;
    Notes.instance.lasting = null;
  }
  if (lackedPhotos) {
    waitingForPhotos = !await hasPhotoAccess();
    if (!waitingForPhotos) covers.clear();
  }
  // Перенос: новая установка — из копии; до обхода папок, иначе он ждёт замера всей библиотеки (4,5 минуты без избранного)
  if (keeper.restoreIfFresh(fresh: fresh || lists.broken || look.collectionBroken) case final added?) {
    say('Коллекция вернулась из копии: $added');
  }
  // Копии не нашлось: молча пустые списки — хуже всего
  if (lists.broken) trouble('Избранное и плейлисты были испорчены, копии нет: что прочлось — на месте, прежний файл — lists.json.broken');
  if (look.collectionBroken) trouble('Коллекция тем была испорчена, копии нет: прежний файл — collection.dat.broken');
  await rescan();
  keeper
    ..start()
    ..keep();
  if (playback.current == null) {
    // Громкость и повтор, сменённые за обход, — в файл до повторного чтения, иначе они откатывались
    playback
      ..save()
      ..restore(play: true, lists: lists);
  }
}

Track? _outside(Engine engine, String path) {
  final stat = File(path).statSync();
  // FIFO: чтение встало бы в потоке окна
  if (stat.type != FileSystemEntityType.file) return null;
  final info = engine.info(path);
  if (info == null) return null;
  return Track(path: path, modified: stat.modified.millisecondsSinceEpoch, size: stat.size, info: info);
}

class _Plain extends StatelessWidget {
  _Plain({Look? look, required this.window, required this.child, this.onShown}) : look = look ?? Look();

  final Look look;
  final AppWindow window;
  final Widget child;

  final VoidCallback? onShown;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([look, systemDark]),
      builder: (context, _) => MaterialApp(
        title: appTitle,
        debugShowCheckedModeBanner: false,
        // Счётчик кадров поверх окна (сборка с замером): верхний график — отрисовка, нижний — сборка кадра
        showPerformanceOverlay: framesOn,
        navigatorKey: appNavigator,
        navigatorObservers: [appRoutes],
        // Android выгрузил плеер в фоне — открытое возвращается (home.dart, _open)
        restorationScopeId: 'pereliv',
        // Плеер только по-русски: и подписи Material (подложка окна, меню текста) — тоже
        locale: const Locale('ru'),
        supportedLocales: const [Locale('ru')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: themeFor(look, Brightness.light),
        darkTheme: themeFor(look, Brightness.dark),
        themeAnimationDuration: look.motion && MediaQuery.maybeDisableAnimationsOf(context) != true
            ? const Duration(milliseconds: 320)
            : Duration.zero,
        themeMode: switch ((look.shade, systemDark.value)) {
          (Shade.system, true) => ThemeMode.dark,
          (Shade.system, false) => ThemeMode.light,
          _ => look.shade.mode,
        },
        builder: (context, content) {
          final theme = Theme.of(context);
          final back = theme.extension<LookShade>()?.backdrop;
          final season = seasonOf(look.palette);
          return TooltipVisibility(
            visible: look.tips,
            child: Stack(
              children: [
                Positioned.fill(child: ColoredBox(color: theme.colorScheme.surface)),
                if (back != null) Positioned.fill(child: DecoratedBox(decoration: back)),
                // Украшения сезона — между заливкой и окном; окно с ключом, смена темы его не пересоздаёт.
                if (season != null)
                  Positioned.fill(
                    key: const ValueKey('сезон'),
                    child: SeasonDecor(season: season, motion: look.motion),
                  ),
                Positioned.fill(
                  key: const ValueKey('окно'),
                  child: WindowFrame(window: window, child: content!),
                ),
                if (onShown != null) const Positioned.fill(child: NoteHost()),
                if (onShown case final onShown?) Positioned.fill(child: _Intro(onDone: onShown)),
              ],
            ),
          );
        },
        home: child is HomeScreen ? child : Scaffold(body: child),
      ),
    );
  }
}

class _Trouble extends StatefulWidget {
  const _Trouble({super.key, required this.reason, required this.onRetry, this.title = 'Звук не запустился'});

  final String title;
  final String reason;
  final VoidCallback onRetry;

  @override
  State<_Trouble> createState() => _TroubleState();
}

class _TroubleState extends State<_Trouble> with SingleTickerProviderStateMixin {
  late final _float = AnimationController(vsync: this, duration: const Duration(milliseconds: 3200))..repeat();
  bool _trying = false;

  @override
  void dispose() {
    _float.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedBuilder(
              animation: _float,
              builder: (context, _) {
                final t = _float.value;
                return Transform.translate(
                  offset: Offset(0, 6 * sin(t * 2 * pi)),
                  child: SizedBox.square(
                    dimension: 160,
                    child: CustomPaint(painter: _WavePainter(glint: (t * 1.4).clamp(0.0, 1.0))),
                  ),
                );
              },
            ),
            const SizedBox(height: 8),
            Text(
              widget.title,
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: tone.fg),
            ),
            const SizedBox(height: 8),
            Text(
              widget.reason,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, height: 19 / 13, color: tone.mute),
            ),
            const SizedBox(height: 24),
            FilledButton(
              onPressed: _trying
                  ? null
                  : () {
                      setState(() => _trying = true);
                      widget.onRetry();
                    },
              child: const Text('Попробовать ещё раз'),
            ),
          ],
        ),
      ),
    );
  }
}

/// Вступление на телефоне: волна заставки на том же месте, по ней пробегает «перелив». Системная заставка показывает анимацию с опозданием и обрывает — потому движение здесь. На ПК сразу [onDone].
class _Intro extends StatefulWidget {
  const _Intro({required this.onDone});

  final VoidCallback onDone;

  @override
  State<_Intro> createState() => _IntroState();
}

class _IntroState extends State<_Intro> with SingleTickerProviderStateMixin {
  late final AnimationController _run = AnimationController(vsync: this, duration: const Duration(milliseconds: 750));
  bool _done = false;

  @override
  void initState() {
    super.initState();
    if (!onPhone) {
      _done = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => widget.onDone());
      return;
    }
    // Пока окно за заставкой — волна неподвижна; показали — «перелив». Ждёт и прогрева окон; сигнал не пришёл — через 3 с всё равно
    _shown.future.then((_) => windowsWarm.future).timeout(const Duration(seconds: 3), onTimeout: () {}).then((_) {
      if (mounted) _go();
    });
  }

  void _go() {
    _run.forward().whenComplete(() {
      if (!mounted) return;
      setState(() => _done = true);
      widget.onDone();
    });
  }

  @override
  void dispose() {
    _run.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_done) return const SizedBox.shrink();
    return AnimatedBuilder(
      animation: _run,
      builder: (context, _) {
        final t = _run.value;
        final fade = Curves.easeOut.transform(((t - 0.45) / 0.55).clamp(0.0, 1.0));
        return IgnorePointer(
          child: Opacity(
            opacity: 1 - fade,
            child: ColoredBox(
              color: const Color(0xFF15171B),
              child: Center(
                child: Transform.scale(
                  scale: 1 + 0.12 * fade,
                  child: SizedBox.square(
                    dimension: 240,
                    child: CustomPaint(
                      painter: _WavePainter(glint: Curves.easeInOut.transform((t / 0.6).clamp(0.0, 1.0))),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _WavePainter extends CustomPainter {
  _WavePainter({required this.glint});

  final double glint;

  static const _start = Offset(76, 292);
  static const _curves = <List<double>>[
    [86, 275.34, 96, 258.70, 106, 244],
    [116, 229.30, 126, 216.58, 136, 207.25],
    [146, 197.92, 156, 192, 166, 190],
    [176, 188, 186, 189.92, 196, 195.25],
    [206, 200.58, 216, 209.30, 226, 220],
    [236, 230.70, 246, 243.34, 256, 256],
    [266, 268.66, 276, 281.30, 286, 292],
    [296, 302.70, 306, 311.42, 316, 316.75],
    [326, 322.08, 336, 324, 346, 322],
    [356, 320, 366, 314.08, 376, 304.75],
    [386, 295.42, 396, 282.70, 406, 268],
    [416, 253.30, 426, 236.66, 436, 220],
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()..moveTo(_start.dx, _start.dy);
    for (final c in _curves) {
      path.cubicTo(c[0], c[1], c[2], c[3], c[4], c[5]);
    }
    canvas
      ..scale(size.width / 512)
      ..translate(256, 256)
      ..scale(0.62)
      ..translate(-256, -256);
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 56
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(
      path,
      line
        ..shader = const LinearGradient(colors: [Color(0xFF6FA8DC), Color(0xFF8B7CF6)])
            .createShader(const Rect.fromLTRB(76, 0, 436, 512)),
    );
    // Блик — отрезок в пятую часть волны, бежит слева направо
    final metric = path.computeMetrics().first;
    final head = glint * 1.22 * metric.length;
    final tail = head - 0.22 * metric.length;
    if (head > 0 && tail < metric.length) {
      canvas.drawPath(
        metric.extractPath(tail.clamp(0, metric.length), head.clamp(0, metric.length)),
        line
          ..shader = null
          ..color = const Color(0x8CFFFFFF),
      );
    }
  }

  @override
  bool shouldRepaint(_WavePainter old) => old.glint != glint;
}
