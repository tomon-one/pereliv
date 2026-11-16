import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import 'kit.dart' show say;
import 'library.dart';
import 'look.dart';
import 'playback.dart';
import 'seasons.dart';

/// Телефон: карточка и уведомление (audio_service), служба, кнопки гарнитуры, звонок, наушники.
class PhoneMedia extends BaseAudioHandler with SeekHandler {
  PhoneMedia(this.playback, this._art) {
    playback.addListener(_publish);
    _publish();
  }

  final Playback playback;

  final Future<String?> Function(Track) _art;
  String? _shownPath;

  @override
  Future<void> play() async {
    if (!playback.playing) playback.togglePause();
  }

  @override
  Future<void> pause() async {
    if (playback.playing) playback.togglePause();
  }

  @override
  Future<void> stop() => pause();

  @override
  Future<void> skipToNext() async => playback.next();

  @override
  Future<void> skipToPrevious() async => playback.previous();

  @override
  Future<void> seek(Duration position) async => playback.seek(position.inMilliseconds / 1000);

  /// «Закрыть плеер»: карточка и служба уходят совсем (обычный [stop] — пауза).
  Future<void> leave() => super.stop();

  @override
  Future<void> onNotificationDeleted() => stop();

  Future<void> _publish() async {
    final track = playback.current;
    // Нет трека — нечего ставить на паузу: карточка показывала яркую «паузу» вхолостую
    final playing = track != null && playback.playing;
    playbackState.add(
      PlaybackState(
        controls: [
          _previous,
          if (playing) _pause else _play,
          _next,
        ],
        systemActions: const {MediaAction.seek},
        androidCompactActionIndices: const [0, 1, 2],
        processingState: track == null ? AudioProcessingState.idle : AudioProcessingState.ready,
        // Звонок: карточка стоит, иначе экран блокировки уезжает вперёд
        playing: playing && !playback.held,
        updatePosition: Duration(milliseconds: (playback.position * 1000).round()),
      ),
    );
    // Не только путь: правка тегов или обложки играющего трека — новая карточка, а не старая до смены трека
    if (track == null || track.shownKey == _shownPath) return;
    _shownPath = track.shownKey;
    final item = MediaItem(
      id: track.path,
      title: track.title,
      artist: track.info.artist,
      album: track.info.album,
      duration: track.info.seconds == null ? null : Duration(milliseconds: (track.info.seconds! * 1000).round()),
    );
    // Название с обложкой — одним разом: «без обложки», посланное следом, порой приходило позже «с обложкой» и стирало её.
    final pending = _art(track).catchError((Object _) => null);
    String? art;
    try {
      art = await pending.timeout(artWait);
    } on TimeoutException {
      mediaItem.add(item);
      art = await pending;
    }
    // Пока обложка писалась, трек мог смениться
    if (playback.current?.shownKey != track.shownKey) return;
    mediaItem.add(art == null ? item : item.copyWith(artUri: Uri.file(art)));
  }

  static const artWait = Duration(milliseconds: 300);
}

Future<PhoneMedia?> startPhone(Playback playback, Future<String?> Function(Track) art) async {
  if (!Platform.isAndroid) return null;
  final media = await AudioService.init(
    builder: () => PhoneMedia(playback, art),
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'ru.pereliv.pereliv.playback',
      androidNotificationChannelName: 'Проигрывание',
      androidNotificationIcon: 'drawable/ic_stat_pereliv',
      androidNotificationOngoing: false,
      androidStopForegroundOnPause: true,
      // Обложку уменьшает и система карточки: на экране блокировки больше не нужно
      artDownscaleWidth: 600,
      artDownscaleHeight: 600,
    ),
  );

  final session = await AudioSession.instance;
  await session.configure(const AudioSessionConfiguration.music());
  var wasPlaying = false;
  // Перебой звука: музыка играла — снимем с паузы, когда он кончится.
  // `ours` — паузу поставили мы (не даём этому факту отменить возврат).
  var resume = false;
  var ours = false;
  playback.addListener(() {
    if (!playback.playing && !playback.held && !ours) resume = false;
    if (playback.playing && !wasPlaying) {
      playback.ducked = false;
      // Система не дала звук (идёт звонок): поверх разговора не играть
      unawaited(
        session.setActive(true).then((granted) {
          if (granted || !playback.playing) return;
          playback.togglePause();
          say('Звук занят другим приложением или звонком — музыка на паузе');
        }),
      );
    }
    wasPlaying = playback.playing;
  });
  session.interruptionEventStream.listen((event) {
    switch ((event.begin, event.type)) {
      case (true, AudioInterruptionType.duck):
        resume = playback.playing && !playback.held;
        playback.ducked = true;
      case (false, AudioInterruptionType.duck):
        playback.ducked = false;
      case (true, AudioInterruptionType.pause):
        // Звонок, будильник: на время. Конец приглушения после него может не прийти
        resume = playback.playing && !playback.held;
        playback.ducked = false;
        playback.held = true;
      case (false, AudioInterruptionType.pause):
        playback.held = false;
      case (true, AudioInterruptionType.unknown):
        // Чужой плеер, Тикток: фокус забрали молча — пауза наша, вернём её сами
        resume = playback.playing && !playback.held;
        playback.ducked = false;
        ours = true;
        if (playback.playing) playback.togglePause();
        ours = false;
      case (false, AudioInterruptionType.unknown):
        break;
    }
    if (event.begin) return;
    ours = false;
    if (!resume) return;
    resume = false;
    // Музыка не играет и не держится звонком — продолжаем с того же места
    if (!playback.playing && !playback.held) playback.togglePause();
  });
  session.becomingNoisyEventStream.listen((_) {
    if (playback.playing) playback.togglePause();
  });
  unawaited(startWidgets(playback, art));
  return media;
}

/// Виджеты на рабочем столе: что играет и пять следующих (PlayerWidget.kt).
Future<void> startWidgets(Playback playback, Future<String?> Function(Track) art) async {
  const channel = MethodChannel('pereliv/widget');
  channel.setMethodCallHandler((call) async {
    final at = playback.index;
    if (call.method == 'playNext' && at != null) {
      final i = at + 1 + (call.arguments as int);
      if (i < playback.queue.length) playback.playAt(i);
    }
  });
  String? sent;
  Future<void> send() async {
    final track = playback.current;
    final at = playback.index ?? -1;
    final next = playback.queue.skip(at + 1).take(5).toList();
    final key = '${track?.path}|${track?.title}|${track?.info.artist}|${track?.modified}|${playback.playing}|'
        '${next.map((t) => t.path).join('|')}';
    if (key == sent) return;
    sent = key;
    final state = {
      'title': track?.title ?? '',
      'artist': track?.info.artist ?? '',
      'playing': playback.playing && track != null,
      'cover': track == null ? null : await art(track),
      'next': [
        for (final t in next) {'title': t.title, 'artist': t.info.artist ?? '', 'cover': await art(t)},
      ],
    };
    if (key != sent) return;
    try {
      await channel.invokeMethod('state', state);
    } on PlatformException {
      // Виджетов нет или окно ещё не связало канал — не беда
    } on MissingPluginException {
      // То же
    }
  }

  playback.addListener(() => unawaited(send()));
  await send();
}

/// Доступ к музыке и уведомлению. «Ко всем файлам» не просит (правила Google Play): чужой файл меняется с разрешения на каждую правку.
Future<bool> askPhoneAccess() async {
  if (!Platform.isAndroid) return true;
  // «Фото» — только обложки из папок альбомов (D33A-1); на старых Android это тот же доступ к памяти
  final results = await [
    Permission.audio,
    Permission.storage,
    Permission.photos,
    Permission.notification,
  ].request();
  return results[Permission.audio] == PermissionStatus.granted || results[Permission.storage] == PermissionStatus.granted;
}

Future<bool> hasMusicAccess() async => await Permission.audio.isGranted || await Permission.storage.isGranted;

const _files = MethodChannel('pereliv/files');

// Подписи кнопок карточки: Android 8–12 показывает и озвучивает их, у audio_service они английские
const _previous = MediaControl(androidIcon: 'drawable/audio_service_skip_previous', label: 'Предыдущий', action: MediaAction.skipToPrevious);
const _pause = MediaControl(androidIcon: 'drawable/audio_service_pause', label: 'Пауза', action: MediaAction.pause);
const _play = MediaControl(androidIcon: 'drawable/audio_service_play_arrow', label: 'Играть', action: MediaAction.play);
const _next = MediaControl(androidIcon: 'drawable/audio_service_skip_next', label: 'Следующий', action: MediaAction.skipToNext);

/// Версия Android (API); 0 — не узнали или не телефон.
Future<int> androidSdk() async {
  if (!Platform.isAndroid) return 0;
  try {
    return await _files.invokeMethod<int>('sdk') ?? 0;
  } on Object {
    return 0;
  }
}

Future<bool> installedFromPlay() async {
  if (!Platform.isAndroid) return false;
  try {
    return await _files.invokeMethod<String>('installer') == 'com.android.vending';
  } on PlatformException {
    return false;
  } on MissingPluginException {
    // Разбудила кнопка виджета: окна и канала ещё нет; без этого main падал до runApp и окно не загружалось.
    return false;
  }
}

/// Телефон: разрешить изменить файлы — одно окно системы на все. null — можно, иначе почему нельзя. ПК — всегда можно.
Future<String?> whyNoWrite(List<String> paths) async {
  if (!Platform.isAndroid || paths.isEmpty) return null;
  try {
    return await _files.invokeMethod<bool>('allowWrite', paths) == true ? null : 'без разрешения';
  } on PlatformException catch (e) {
    // Файл вне медиатеки (папка с .nomedia): окна не было, причина — не отказ человека
    return e.message ?? 'без разрешения';
  }
}

/// Телефон: куда движок кладёт правленые копии ([Engine.tagsAside]); null — ПК.
String? asideDir;

/// После записи тегов: на телефоне проверенная копия встаёт на место [path]. Ошибка — [FileSystemException], оригинал цел или дописан не до конца.
Future<void> finishWrite(String path) async {
  final dir = asideDir;
  if (dir == null) return;
  try {
    await _files.invokeMethod<void>('replace', [path, '$dir/${fileName(path)}.pereliv-tmp']);
  } on PlatformException catch (e) {
    if (e.code == 'replaceHalf') throw HalfWritten(e.message ?? 'не записалось', path);
    throw FileSystemException(e.message ?? 'не записалось', path);
  }
}

/// Замена оригинала оборвалась посреди: он может быть обрезан, целая копия у плеера вернётся при следующем запуске.
class HalfWritten extends FileSystemException {
  const HalfWritten(super.message, super.path);
}

/// Переименовать трек: ПК — [renameFile]; телефон — через медиатеку (Android не даёт прямо), регистр — через промежуточное имя.
Future<void> renameTrack(String from, String to) async {
  if (!Platform.isAndroid) return renameFile(from, to);
  if (takenBy(from, to)) throw FileSystemException('такой файл уже есть', to);
  final name = fileName(to);
  if (from != to && from.toLowerCase() == to.toLowerCase()) {
    final (:stem, :ext) = splitName(name);
    final step = '$stem.pereliv-rename$ext';
    await renameInMedia(from, step);
    try {
      await renameInMedia('${folderOf(from)}/$step', name);
    } on FileSystemException {
      // Как на ПК: не встало на новое имя — файл возвращается, а не остаётся под промежуточным
      // (с расширением звука он вошёл бы в библиотеку отдельным треком)
      await renameInMedia('${folderOf(from)}/$step', fileName(from));
      rethrow;
    }
  } else {
    await renameInMedia(from, name);
  }
  final names = [for (final f in File(to).parent.listSync()) fileName(f.path)];
  if (!names.contains(name)) throw FileSystemException('система не сменила имя', to);
}

Future<void> renameInMedia(String from, String name) async {
  try {
    await _files.invokeMethod<void>('rename', [from, name]);
  } on PlatformException catch (e) {
    throw FileSystemException(e.message ?? 'не переименовался', from);
  }
}

Future<void> openAccessSettings() => openAppSettings();

/// Проверочная сборка: первое напоминание через минуту (`--dart-define=PERELIV_REMIND_SOON=true`).
const _remindSoon = bool.fromEnvironment('PERELIV_REMIND_SOON');

/// Сезонные напоминания — системе (SeasonNote.kt, будильник Android: придут и при закрытом плеере); тему собрали или выключили — список заново.
void startReminders(Look look) {
  if (!Platform.isAndroid) return;
  String? sent;
  Future<void> send() async {
    final now = DateTime.now();
    final list = [
      if (_remindSoon)
        (
          at: now.add(const Duration(minutes: 1)),
          end: now.add(const Duration(hours: 1)),
          title: seasons.first.hint.$1,
          text: seasons.first.hint.$2,
        ),
      if (look.remindSeasons) ...seasonReminders(look.collected, now),
    ];
    final json = jsonEncode([
      for (final r in list)
        {'at': r.at.millisecondsSinceEpoch, 'end': r.end.millisecondsSinceEpoch, 'title': r.title, 'text': r.text},
    ]);
    if (json == sent) return;
    sent = json;
    try {
      await const MethodChannel('pereliv/update').invokeMethod('remind', json);
    } on PlatformException {
      sent = null;
    } on MissingPluginException {
      sent = null;
    }
  }

  look.addListener(() => unawaited(send()));
  unawaited(send());
}
