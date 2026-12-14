import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'catalog.dart';
import 'engine.dart';
import 'library.dart';
import 'listening_stats.dart';
import 'lists.dart' show Lists, OwnPlace;
import 'memory.dart';
import 'journal.dart';

/// То, чем играет [Playback]: проигрыватель движка или подделка в проверках.
abstract interface class Sound {
  int? play(String path, {double gainDb});
  int? setNext(String? path, {double gainDb});
  int? seek(String path, double seconds, {double gainDb});
  set blend(double seconds);
  set volume(double volume);
  set paused(bool paused);
  void setGain(int id, double gainDb);
  void stop();
  ({int id, double seconds})? now();
  List<PlayerEvent> poll();
}

enum Repeat { off, all, one }

/// Порядок библиотеки; «свой» — расставленный руками. Направление — [Playback.down].
enum LibraryOrder { title, artist, album, added, own }

enum Clock { left, passed, both }

enum LibraryView { grid, listening }

const blendSeconds = 8.0;

/// Насколько должно сдвинуться место, чтобы полоса перерисовалась, секунды.
const placeStep = 0.5;

/// «Назад» дальше этого от начала трека — к началу; 0 — никогда.
const backToStart = 3.0;

/// Ровный шаг в децибелах, как в старом плеере.
const sliderRangeDb = 40.0;

double perceivedVolume(double slider) {
  if (slider <= 0) return 0;
  return math.pow(10, (slider.clamp(0.0, 1.0) - 1) * sliderRangeDb / 20).toDouble();
}

class Playback extends ChangeNotifier {
  Playback({required this.sound, required this.memory, math.Random? random})
    : _random = random ?? math.Random(),
      _listening = ListeningStats(memory.parent) {
    sound.blend = blendSeconds;
  }

  final math.Random _random;

  final Sound sound;

  /// Открыть файл — ~10 мс в потоке окна; отложенный «следующий» не роняет кадр нажатия.
  Duration? prepareAfter;
  Timer? _preparing;

  /// На ПК можно писать прогресс в фоне. На телефоне процесс могут выгрузить.
  bool backgroundSaves = false;

  final File memory;
  final ListeningStats _listening;

  List<Track> _queue = const [];

  List<Track> _library = const [];

  /// null — библиотека как на экране; иначе имя списка.
  String? _source;
  String? _carried;
  int? _index;

  final Map<int, String> _ids = {};

  String? _nextPath;

  int? _nextId;

  int? _currentId;
  bool _playing = false;

  /// Отдельно: меняется 5 раз в секунду, перерисовывать должна только полоса.
  final place = ValueNotifier<double>(0);
  final _volume = ValueNotifier<double>(0.8);
  Repeat _repeat = Repeat.off;

  /// [_plain] — порядок на случай выключения «вперемешку».
  bool _shuffle = false;
  List<Track>? _plain;
  LibraryView _view = LibraryView.grid;
  LibraryOrder _order = LibraryOrder.artist;
  bool _down = false;

  LibraryOrder _listOrder = LibraryOrder.own;
  bool _listDown = false;

  /// Звук отняли (звонок): для системы играем, иначе служба уходит с переднего плана и не возвращается.
  bool _held = false;

  bool _ducked = false;
  double _listWidth = 380;
  Clock _clock = Clock.left;
  double _rowHeight = 56;
  int _columns = 0;
  bool _leveling = true;
  double _blend = blendSeconds;
  bool _moveDropped = false;
  bool _writeGain = true;
  double _backAfter = backToStart;
  int _seekStep = 5;
  bool _showFolder = true;
  bool _eraseNow = false;

  List<Track> get queue => _queue;
  List<Track> get library => _library;
  String? get source => _source;
  bool get finishingOutsideSource => _carried != null && current?.path == _carried;

  void renameSource(String from, String to) {
    if (_source != from || from == to) return;
    _source = to;
    notifyListeners();
  }
  int? get index => _index;
  Track? get current => _index == null ? null : _queue[_index!];
  bool get playing => _playing;

  Track? get upNext => switch (_following(_index)) {
    final i? => _queue[i],
    null => null,
  };
  double get position => place.value;
  ValueListenable<double> get volume => _volume;
  double get slider => _volume.value;
  Repeat get repeat => _repeat;
  bool get shuffle => _shuffle;

  set shuffle(bool on) {
    if (_shuffle == on) return;
    _shuffle = on;
    if (on) {
      _plain = _source == null ? _library : _queue;
      // Отыгранное остаётся позади и не тасуется
      final now = current;
      bool behind(Track t) => _heard.contains(t.path) && t.path != now?.path;
      _setQueue([..._queue.where(behind), ..._mixed(_queue.where((t) => !behind(t)).toList(), now)]);
      if (_index != null) _prepareNext();
    } else {
      // Прежний порядок — из тех, что ещё в очереди; добавленные — в конце
      final base = _source == null ? _library : (_plain ?? _queue);
      final inQueue = {for (final t in _queue) t.path};
      final kept = [
        for (final t in base)
          if (inQueue.contains(t.path)) t,
      ];
      final seen = {for (final t in kept) t.path};
      _setQueue([
        ...kept,
        for (final t in _queue)
          if (!seen.contains(t.path)) t,
      ]);
      _plain = null;
    }
    save();
    notifyListeners();
  }

  List<Track> _mixed(List<Track> tracks, Track? first) {
    final rest = [
      for (final t in tracks)
        if (t.path != first?.path) t,
    ]..shuffle(_random);
    final keep = first != null && tracks.any((t) => t.path == first.path);
    return [if (keep) first, ...rest];
  }

  void _update(VoidCallback change) {
    change();
    save();
    notifyListeners();
  }

  LibraryView get view => _view;

  LibraryOrder get order => _order;

  set order(LibraryOrder value) {
    if (_order != value) _update(() => _order = value);
  }

  /// Обратное направление (у даты — старые первыми).
  bool get down => _down;

  set down(bool value) => _update(() => _down = value);

  LibraryOrder get listOrder => _listOrder;
  bool get listDown => _listDown;

  void setListOrder(LibraryOrder order, {bool? down}) => _update(() {
    _listOrder = order;
    _listDown = down ?? _listDown;
  });

  double get listWidth => _listWidth;

  Clock get clock => _clock;

  double get rowHeight => _rowHeight;

  set rowHeight(double value) => _update(() => _rowHeight = value.clamp(36.0, 60.0).roundToDouble());

  /// ReplayGain, −18.
  bool get leveling => _leveling;

  set leveling(bool on) {
    _leveling = on;
    if (current case final track? when _currentId != null) sound.setGain(_currentId!, _gain(track));
    final next = _nextPath == null ? null : _queue.where((t) => t.path == _nextPath).firstOrNull;
    if (next != null && _nextId != null) sound.setGain(_nextId!, _gain(next));
    save();
    notifyListeners();
  }

  /// 0 — сколько влезет по ширине.
  int get columns => _columns;

  set columns(int value) => _update(() => _columns = value == 0 ? 0 : value.clamp(2, 8));

  double? _beforeMute;

  void toggleMute() {
    if (slider > 0) {
      _beforeMute = slider;
      slider = 0;
    } else {
      slider = _beforeMute ?? 0.5;
    }
  }

  /// Только ПК.
  bool get writeGain => _writeGain;

  set writeGain(bool value) => _update(() => _writeGain = value);

  bool get moveDropped => _moveDropped;

  set moveDropped(bool value) => _update(() => _moveDropped = value);

  bool get netOn => Net.on;

  /// Негодное отвергает поле ([proxyTrouble]).
  String get proxy => Net.proxy;

  set proxy(String value) => _update(() => Net.proxy = value.trim());

  set netOn(bool value) => _update(() => Net.on = value);

  bool get askApple => Net.apple;

  set askApple(bool value) => _update(() => Net.apple = value);

  bool get showShops => Net.shops;

  set showShops(bool value) => _update(() => Net.shops = value);

  /// 0 — никогда.
  double get backAfter => _backAfter;

  set backAfter(double value) => _update(() => _backAfter = value.clamp(0.0, 10.0).roundToDouble());

  double get blend => _blend;

  set blend(double seconds) {
    final value = seconds.clamp(0.0, 12.0);
    if (_blend != value) _update(() => sound.blend = _blend = value);
  }

  int get seekStep => _seekStep;

  set seekStep(int value) => _update(() => _seekStep = value.clamp(1, 30));

  bool get showFolder => _showFolder;

  set showFolder(bool value) => _update(() => _showFolder = value);

  /// false — корзина системы, true — стереть сразу.
  bool get eraseNow => _eraseNow;

  set eraseNow(bool value) => _update(() => _eraseNow = value);

  bool get journalFull => Journal.full;
  bool get journalNames => Journal.names;

  set journalFull(bool value) => _update(() => Journal.full = value);

  set journalNames(bool value) => _update(() => Journal.names = value);

  void nudge({required bool forward}) {
    final length = current?.info.seconds;
    if (current == null || length == null) return;
    seek((position + (forward ? _seekStep : -_seekStep)).clamp(0.0, length));
  }

  /// Очередь, место, громкость, повтор, вид, порядок остаются.
  void resetSettings() {
    _rowHeight = 56;
    _columns = 0;
    leveling = true;
    sound.blend = _blend = blendSeconds;
    _moveDropped = false;
    _writeGain = true;
    _backAfter = backToStart;
    _seekStep = 5;
    _showFolder = true;
    _eraseNow = false;
    Journal.full = false;
    Journal.names = false;
    _clock = Clock.left;
    Net.on = true;
    Net.proxy = '';
    Net.apple = true;
    Net.shops = false;
    save();
    notifyListeners();
  }

  void nextClock() => _update(() => _clock = Clock.values[(_clock.index + 1) % Clock.values.length]);

  set view(LibraryView value) {
    if (_view == value) return;
    _view = value;
    if (Platform.isLinux) {
      unawaited(_saveState());
    } else {
      save();
    }
    notifyListeners();
  }

  set listWidth(double value) {
    _listWidth = value.clamp(260.0, 720.0);
    notifyListeners();
  }

  /// Очередь по библиотеке следует за ней; своя — без пропавших (играющий доигрывает).
  void setLibrary(List<Track> tracks) {
    _library = List.unmodifiable(tracks);
    if (_source == null && _shuffle && _queue.isNotEmpty) {
      // Не тасовать заново на каждый обход.
      final byPath = {for (final t in tracks) t.path: t};
      final kept = [for (final t in _queue) ?(byPath[t.path] ?? (_stays(t) ? t : null))];
      final seen = {for (final t in kept) t.path};
      _setQueue([
        ...kept,
        ...[
          for (final t in tracks)
            if (!seen.contains(t.path)) t,
        ]..shuffle(_random),
      ]);
    } else if (_source == null) {
      _setQueue(_shuffle ? _mixed(_library, current) : _keepPlaying(_library));
    } else {
      final byPath = {for (final t in tracks) t.path: t};
      // Вне библиотеки, но на месте — остаются.
      _setQueue([for (final t in _queue) ?(byPath[t.path] ?? (_stays(t) || File(t.path).existsSync() ? t : null))]);
    }
    final now = current;
    _leaving = now != null && !_library.any((t) => t.path == now.path) && !File(now.path).existsSync()
        ? now.path
        : null;
    if (now == null && _currentId != null) {
      sound.stop();
      _currentId = null;
      _playing = false;
    }
    notifyListeners();
  }

  /// Пропавший играющий доигрывает; на паузе уходит.
  bool _stays(Track t) => t.path == current?.path && (_playing || File(t.path).existsSync());

  String? _leaving;

  bool _dropLeaving() {
    final path = current?.path;
    final gone = _leaving == path ? null : _leaving;
    final carried = _carried == path ? null : _carried;
    if (gone == null && carried == null) return false;
    if (gone != null) _leaving = null;
    if (carried != null) {
      _carried = null;
      _plain = _plain?.where((t) => t.path != carried).toList();
      _heard.remove(carried);
    }
    _setQueue([
      for (final t in _queue)
        if (t.path != gone && t.path != carried) t,
    ], immediately: carried != null);
    return true;
  }

  /// Иначе очередь теряла играющий: «Ничего не играет» при звуке.
  List<Track> _keepPlaying(List<Track> tracks) {
    final playing = current;
    if (playing == null || tracks.any((t) => t.path == playing.path) || !_stays(playing)) return tracks;
    final left = {for (final t in tracks) t.path};
    final after = _queue.skip(_index! + 1).where((t) => left.contains(t.path)).firstOrNull;
    final at = after == null ? tracks.length : tracks.indexWhere((t) => t.path == after.path);
    return [...tracks]..insert(at, playing);
  }

  void _setQueue(List<Track> tracks, {bool immediately = false}) {
    final path = current?.path;
    _queue = identical(tracks, _library) ? _library : List.unmodifiable(tracks);
    final at = path == null ? -1 : _queue.indexWhere((t) => t.path == path);
    _index = at < 0 ? null : at;
    // При смене источника сразу заменить уже подготовленный переход.
    if (immediately) return _prepareNext();
    _nextPath = null;
    _nextId = null;
    if (_index != null) _prepareNextSoon();
  }

  /// Не библиотека: обход папок её не заменит.
  void _edited(List<Track> tracks) {
    _source = 'Очередь';
    _setQueue(tracks);
    notifyListeners();
  }

  /// [i] — позиция в видимом списке.
  void playShown(int i, {List<int>? only, String? source}) {
    if (only == null) return playLibrary(i);
    playList([for (final k in only) _library[k]], source ?? 'Поиск', i: i);
  }

  /// Смена библиотеки или плейлиста: звук и позиция остаются, следующий — из нового источника.
  void continueFrom(List<int>? only, String? source) {
    final tracks = only == null ? _library : [for (final i in only) _library[i]];
    final now = current;
    final carry = now != null && !tracks.any((t) => t.path == now.path);
    final queue = carry ? [now, ...tracks] : tracks;
    _source = source;
    _carried = carry ? now.path : null;
    _heard.clear();
    _plain = _shuffle ? queue : null;
    _setQueue(_shuffle ? _mixed(queue, now) : queue, immediately: true);
    save();
    notifyListeners();
  }

  final Set<String> _heard = {};

  static const heardKept = 500;

  void playLibrary(int i) {
    _heard.clear();
    _carried = null;
    if (_shuffle) {
      if (i < 0 || i >= _library.length) return;
      _source = null;
      _plain = _library;
      _setQueue(_mixed(_library, _library[i]));
      playAt(0);
      return;
    }
    // Доигрывающий пропавший ([_keepPlaying]).
    if (_source != null || _queue.length != _library.length) {
      _source = null;
      _setQueue(_library);
    }
    playAt(i);
  }

  void playList(List<Track> tracks, String source, {int i = 0}) {
    _heard.clear();
    if (tracks.isEmpty) return;
    _carried = null;
    _source = source;
    if (_shuffle) {
      _plain = tracks;
      _setQueue(_mixed(tracks, tracks[i.clamp(0, tracks.length - 1)]));
      playAt(0);
      return;
    }
    _setQueue(tracks);
    playAt(i);
  }

  void removeFromQueue(int i) {
    if (i < 0 || i >= _queue.length || i == _index) return;
    _edited([..._queue]..removeAt(i));
  }

  /// Удаление через меню сразу убирает файл из очереди, даже если он ещё открыт движком.
  void fileDeleted(String path) {
    bool stays(Track track) => track.path != path;
    final at = current?.path == path ? _index : null;
    final nextAt = at == null ? null : _queue.take(at).where(stays).length;
    _library = List.unmodifiable(_library.where(stays));
    _plain = _plain?.where(stays).toList();
    _ids.removeWhere((_, value) => value == path);
    if (_leaving == path) _leaving = null;
    if (_carried == path) _carried = null;
    if (_saved['path'] == path) {
      _saved.remove('path');
      _saved.remove('tags');
      _saved.remove('seconds');
      _saved.remove('playing');
    }
    _setQueue(_queue.where(stays).toList());
    if (nextAt != null) {
      _preparing?.cancel();
      _ids.clear();
      _currentId = null;
      sound.stop();
      place.value = 0;
      if (_playing && _playFrom(_following(nextAt - 1, manual: true), keepHeld: _held)) return;
      _playing = false;
      _held = false;
    }
    save();
    notifyListeners();
  }

  void moveInQueue(int from, int to) {
    if (from < 0 || from >= _queue.length) return;
    final tracks = [..._queue];
    final track = tracks.removeAt(from);
    tracks.insert(to.clamp(0, tracks.length), track);
    _edited(tracks);
  }

  /// Играющий и отыгранные на местах.
  void shuffleUpcoming() {
    final at = _index ?? -1;
    if (_queue.length - at - 1 < 2) return;
    _edited([
      ..._queue.take(at + 1),
      ...[..._queue.skip(at + 1)]..shuffle(_random),
    ]);
  }

  void playNext(Track track) => _put(track, next: true);

  void addToEnd(Track track) => _put(track, next: false);

  void _put(Track track, {required bool next}) {
    final path = current?.path;
    if (track.path == path) return;
    final tracks = [
      for (final t in _queue)
        if (t.path != track.path) t,
    ];
    final at = path == null ? -1 : tracks.indexWhere((t) => t.path == path);
    tracks.insert(next ? at + 1 : tracks.length, track);
    _edited(tracks);
  }

  /// Играющий и ждущий подстраивают громкость на ходу, без переоткрытия.
  void retune(Track track) {
    final l = _library.indexWhere((t) => t.path == track.path);
    if (l >= 0) _library = List.unmodifiable([..._library]..[l] = track);
    final i = _queue.indexWhere((t) => t.path == track.path);
    if (i < 0) return;
    _queue = List.unmodifiable([..._queue]..[i] = track);
    if (i == _index && _currentId != null) sound.setGain(_currentId!, _gain(track));
    if (track.path == _nextPath && _nextId != null) sound.setGain(_nextId!, _gain(track));
  }

  void moved(String from, Track to) {
    Track swap(Track t) => t.path == from ? to : t;
    _queue = List.unmodifiable(_queue.map(swap));
    _library = List.unmodifiable(_library.map(swap));
    _plain = _plain?.map(swap).toList();
    _ids.updateAll((_, path) => path == from ? to.path : path);
    if (_nextPath == from) _nextPath = to.path;
    if (_carried == from) _carried = to.path;
    notifyListeners();
  }

  /// Чужие файлы встают после играющего.
  void open(List<Track> tracks) {
    if (tracks.isEmpty) return;
    final known = {for (final t in _queue) t.path};
    final outside = [
      for (final t in tracks)
        if (!known.contains(t.path)) t,
    ];
    if (outside.isNotEmpty) {
      final at = _index == null ? 0 : _index! + 1;
      final path = current?.path;
      _queue = List.unmodifiable([..._queue]..insertAll(at, outside));
      _index = path == null ? null : _queue.indexWhere((t) => t.path == path);
      _nextPath = null;
      _nextId = null;
      // Не библиотека: обход папок её не заменит.
      _source = 'Очередь';
    }
    playAt(_queue.indexWhere((t) => t.path == tracks.first.path));
  }

  /// [reopen] — новый выход: пауза и отнятый звук остаются.
  bool playAt(int i, {double from = 0, bool reopen = false}) {
    if (i < 0 || i >= _queue.length) return false;
    final track = _queue[i];
    final id = from > 0
        ? sound.seek(track.path, from, gainDb: _gain(track))
        : sound.play(track.path, gainDb: _gain(track));
    if (id == null) {
      _notOpened(track);
      return false;
    }
    Journal.note('Играет: ${track.path} (место ${from.toStringAsFixed(1)} с)', detail: true);
    // Предыдущая команда могла ещё не подтвердиться. Её Started уже не должен менять трек.
    _ids.remove(_currentId);
    _ids[id] = track.path;
    _currentId = id;
    if (current case final t?) _heard.add(t.path);
    _index = i;
    place.value = from;
    if (!reopen) {
      _listening.begin();
      _playing = true;
      _held = false;
    }
    sound.paused = !_playing || _held;
    _prepareNextSoon();
    _saveProgress();
    notifyListeners();
    return true;
  }

  void togglePause() {
    if (_index == null) {
      if (_queue.isNotEmpty) playAt(0);
      return;
    }
    if (!_playing && sound.now() == null) {
      // Восстановленный — с запомненного места; дошли до конца — заново.
      playAt(_index!, from: _currentId == null ? place.value : 0);
      return;
    }
    _playing = !_playing;
    _held = false;
    sound.paused = !_playing;
    if (!_playing) {
      // Полоса обновляется с шагом в полсекунды, для паузы нужна точная позиция.
      final now = sound.now();
      if (now != null && now.id == _currentId) place.value = now.seconds;
      save();
    }
    notifyListeners();
  }

  void next() => _playFrom(_following(_index, manual: true));

  bool _playFrom(int? i, {bool keepHeld = false}) {
    // Не открылся — следующий: иначе дальше битого не пройти.
    for (var tried = 0; i != null && tried < _queue.length; tried++) {
      if (playAt(i, reopen: keepHeld)) {
        if (keepHeld) _listening.begin();
        return true;
      }
      i = _following(i, manual: true);
    }
    return false;
  }

  void previous() {
    final i = _index;
    if (i == null) return;
    if ((_backAfter > 0 && place.value > _backAfter) || i == 0) {
      playAt(i, from: 0);
    } else {
      playAt(i - 1);
    }
  }

  void seek(double seconds) {
    final track = current;
    if (track == null || !seconds.isFinite) return;
    final target = math.max(0.0, seconds);
    if (_currentId != null) {
      final id = sound.seek(track.path, target, gainDb: _gain(track));
      if (id == null) return _notOpened(track);
      _ids.remove(_currentId);
      _ids[id] = track.path;
      _currentId = id;
    }
    place.value = target;
    // На паузе нет периодической записи. Android может остановить плеер без вызова выхода.
    if (!_playing) _saveProgress();
    notifyListeners();
  }

  /// Сказать, а не молчать.
  void _notOpened(Track track) => trouble('Не открылся файл: ${fileName(track.path)}');

  set slider(double value) {
    _volume.value = value.clamp(0.0, 1.0);
    _applyVolume();
  }

  bool get held => _held;

  set held(bool value) {
    _held = value && _playing;
    sound.paused = _held || !_playing;
    notifyListeners();
  }

  set ducked(bool value) {
    _ducked = value;
    _applyVolume();
  }

  void _applyVolume() => sound.volume = perceivedVolume(slider) * (_ducked ? 0.3 : 1);

  /// Затихает за 0,6 с, место запоминается.
  Future<void> fadeAway() async {
    if (_playing) {
      final from = perceivedVolume(slider) * (_ducked ? 0.3 : 1);
      for (var k = 1; k <= 12; k++) {
        sound.volume = from * (1 - k / 12);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      _playing = false;
      sound.paused = true;
      notifyListeners();
    }
    save();
  }

  set repeat(Repeat value) {
    _repeat = value;
    _prepareNext();
    notifyListeners();
  }

  void tick() {
    var changed = false;
    final events = sound.poll();
    for (final event in events) {
      switch (event) {
        case Started(:final id):
          final path = _ids.remove(id);
          if (path == null) break;
          final i = _queue.indexWhere((t) => t.path == path);
          if (i < 0) break;
          _currentId = id;
          final wasNext = id == _nextId;
          if (wasNext) {
            _nextId = null;
            _nextPath = null;
          }
          if (i != _index || wasNext) {
            _listening.begin();
            if (current case final t?) _heard.add(t.path);
            _index = i;
            // Место нового трека: иначе перезапуск начнёт с середины.
            final at = sound.now();
            place.value = at != null && at.id == id ? at.seconds : 0;
            _dropLeaving();
            _prepareNext();
            _saveProgress();
            changed = true;
          } else if (_dropLeaving()) {
            changed = true;
          }
        case Ended():
          break;
        case Drained():
          if (events.any((e) => e is Started && e.id == _currentId)) break;
          _playing = false;
          _currentId = null;
          // «Играть» — сначала.
          place.value = 0;
          changed = true;
        case OutputLost():
          outputLost = true;
          trouble('Звук не выводится: выхода нет (звуковой сервер или карта). Плеер ждёт его и продолжит сам');
          changed = true;
        case OutputBack():
          outputLost = false;
          Journal.note('Выход звука вернулся');
          changed = true;
        case OutputReset():
          final i = _index;
          if (i == null) break;
          _ids.clear();
          _nextId = null;
          _nextPath = null;
          playAt(i, from: place.value, reopen: true);
          changed = true;
      }
    }
    // От полсекунды: на ширине окна пиксель.
    final now = sound.now();
    _listening.tick(_playing && !_held && !outputLost && now?.id == _currentId ? now : null, current);
    if (now != null && now.id == _currentId && (now.seconds - place.value).abs() >= placeStep) {
      place.value = now.seconds;
      if (!_playing) _saveProgress();
    }
    if (changed) notifyListeners();
  }

  int? _following(int? i, {bool manual = false}) {
    if (i == null || _queue.isEmpty) return null;
    if (_repeat == Repeat.one && !manual) return i;
    if (i + 1 < _queue.length) return i + 1;
    if (_repeat == Repeat.off || (_queue.length == 1 && finishingOutsideSource)) return null;
    return 0;
  }

  /// Новое нажатие переносит срок.
  void _prepareNextSoon() {
    _preparing?.cancel();
    final after = prepareAfter;
    if (after == null) return _prepareNext();
    _preparing = Timer(after, _prepareNext);
  }

  void _prepareNext() {
    _preparing?.cancel();
    // Без играющего движок запустил бы «следующий» сразу.
    if (_currentId == null) return;
    var i = _following(_index);
    final path = i == null ? null : _queue[i].path;
    if (_nextId != null && path == _nextPath) return;
    if (_nextId != null) _ids.remove(_nextId);
    _nextPath = path;
    _nextId = null;
    if (i == null) {
      sound.setNext(null);
      return;
    }
    // Очередь не встаёт на битом файле.
    for (var tried = 0; i != null && tried < _queue.length; tried++) {
      final track = _queue[i];
      final id = sound.setNext(track.path, gainDb: _gain(track));
      if (id != null) {
        _ids[id] = track.path;
        _nextId = id;
        _nextPath = track.path;
        return;
      }
      _notOpened(track);
      i = _following(i);
    }
  }

  double _gain(Track track) => _leveling ? track.gainDb ?? 0 : 0;

  /// Номер вида state.json: новее этого — от будущей версии плеера.
  static const stateFormat = 1;

  /// Прочитанное целиком: поля будущей версии, которых эта не знает, переписываются как были.
  Map<String, Object?> _saved = const {};

  // Поздняя запись не должна затереть новую позицию, паузу или следующий выбор.
  int _revision = 0;

  void _saveProgress() {
    if (!backgroundSaves) return save();
    unawaited(_saveState());
    unawaited(_listening.saveLater());
  }

  Future<void> _saveState() async {
    final revision = ++_revision;
    final failed = await saveViewJson(memory, _state(), revision, () => revision == _revision);
    if (failed != null && revision == _revision) trouble('Состояние плеера не сохранилось: ${whyNot(failed)}');
  }

  void save() {
    _revision++;
    _listening.save();
    final failed = saveJson(memory, _state());
    if (failed != null) trouble('Место в треке не запомнилось: ${whyNot(failed)}');
  }

  Map<String, Object?> _state() => {
      ..._saved,
      'format': stateFormat,
      // Трека ещё нет (идёт обход): место из памяти не стирается — его возьмёт restore после обхода
      // Теги — чтобы найти трек, переименованный другой программой, как находят избранное ([Lists.relink])
      if (current case final t?) ...{'path': t.path, 'tags': ?(t.info.title == null ? null : OwnPlace.tagsOf(t)), 'seconds': place.value, 'playing': _playing, 'source': _source},
      'slider': slider,
      'beforeMute': _beforeMute,
      // Последние отыгранные: «Вперемешку» после перезапуска их не тасует; предел — запись раз в 10 с не растёт
      'heard': _heard.skip(math.max(0, _heard.length - heardKept)).toList(),
      'repeat': _repeat.name,
      'shuffle': _shuffle,
      'view': _view.name,
      'order': _order.name,
      'down': _down,
      'listOrder': _listOrder.name,
      'listDown': _listDown,
      'listWidth': _listWidth,
      'clock': _clock.name,
      'rowHeight': _rowHeight,
      'columns': _columns,
      'leveling': _leveling,
      'blend': _blend,
      'moveDropped': _moveDropped,
      'writeGain': _writeGain,
      'backAfter': _backAfter,
      'seekStep': _seekStep,
      'showFolder': _showFolder,
      'eraseNow': _eraseNow,
      'journalFull': Journal.full,
      'journalNames': Journal.names,
      'netOn': Net.on,
      'proxy': Net.proxy,
      'askApple': Net.apple,
      'showShops': Net.shops,
    };

  /// Выхода звука нет ([OutputLost]): окно и MPRIS не говорят «играет», пока он не вернётся.
  bool outputLost = false;

  bool _wasPlaying = true;

  void resume() {
    final at = _index;
    if (at == null || _playing || !_wasPlaying) return;
    playAt(at, from: place.value);
  }

  /// [outside] — путь вне библиотеки.
  void restore({required bool play, Track? Function(String path)? outside, Lists? lists}) {
    final (json, kept) = readKept(memory, (j) => j is Map<String, Object?>);
    switch (kept) {
      case Kept.none:
        _applyVolume();
        return;
      case Kept.lost:
        // Сеть мог выключить человек: без памяти — не включать самим
        Net.on = false;
        Net.apple = false;
        _applyVolume();
        trouble('Память плеера испорчена, копии нет: настройки по умолчанию, выход в сеть выключен');
        return;
      case Kept.restored:
        trouble('Память плеера была испорчена: взята копия с прошлого запуска, испорченная — state.json.broken');
      case Kept.read:
    }
    final saved = _saved = json! as Map<String, Object?>;
    if (saved['format'] case final int format when format > stateFormat) {
      trouble('Память от более новой версии плеера: незнакомое сохраняется, часть настроек — по умолчанию');
    }
    // Неверный тип — поле по умолчанию.
    num? number(String key) => switch (saved[key]) {
      final num n when n.isFinite => n,
      _ => null,
    };
    String? text(String key) => switch (saved[key]) {
      final String s => s,
      _ => null,
    };
    slider = number('slider')?.toDouble() ?? slider;
    _beforeMute = number('beforeMute')?.toDouble();
    _heard
      ..clear()
      ..addAll([for (final p in saved['heard'] as List? ?? const []) ?p as String?]);
    _repeat = Repeat.values.asNameMap()[saved['repeat']] ?? Repeat.off;
    _view = LibraryView.values.asNameMap()[saved['view']] ?? LibraryView.grid;
    _order = LibraryOrder.values.asNameMap()[saved['order']] ?? LibraryOrder.artist;
    _down = saved['down'] == true;
    _listOrder = LibraryOrder.values.asNameMap()[saved['listOrder']] ?? LibraryOrder.own;
    _listDown = saved['listDown'] == true;
    _listWidth = (number('listWidth')?.toDouble() ?? _listWidth).clamp(260.0, 720.0);
    _clock = Clock.values.asNameMap()[saved['clock']] ?? Clock.left;
    _rowHeight = (number('rowHeight')?.toDouble() ?? _rowHeight).clamp(36.0, 60.0);
    final columns = number('columns')?.toInt() ?? 0;
    _columns = columns == 0 ? 0 : columns.clamp(2, 8);
    _leveling = saved['leveling'] != false;
    sound.blend = _blend = (number('blend')?.toDouble() ?? blendSeconds).clamp(0.0, 12.0);
    _moveDropped = saved['moveDropped'] == true;
    _writeGain = saved['writeGain'] != false;
    _backAfter = (number('backAfter')?.toDouble() ?? backToStart).clamp(0.0, 10.0);
    _seekStep = (number('seekStep')?.toInt() ?? 5).clamp(1, 30);
    _showFolder = saved['showFolder'] != false;
    _eraseNow = saved['eraseNow'] == true;
    Journal.full = saved['journalFull'] == true;
    Journal.names = saved['journalNames'] == true;
    // Не bool — не «включено»: сеть включает только человек; нет поля — память старше настройки
    Net.on = saved['netOn'] is bool ? saved['netOn']! as bool : !saved.containsKey('netOn');
    Net.proxy = text('proxy') ?? '';
    Net.apple = saved['askApple'] is bool ? saved['askApple']! as bool : !saved.containsKey('askApple');
    Net.shops = saved['showShops'] == true;
    _wasPlaying = saved['playing'] != false;
    final path = text('path');
    final source = text('source');
    final playlist = lists?.playlists.where((p) => 'Плейлист «${p.name}»' == source).firstOrNull;
    if (playlist != null && path != null) {
      final byPath = {for (final track in _library) track.path: track};
      final visible = [for (final member in playlist.paths) ?byPath[member]];
      if (byPath[path] case final current?) {
        _source = source;
        final carry = !playlist.paths.contains(path);
        _carried = carry ? path : null;
        _queue = List.unmodifiable([if (carry) current, ...visible]);
      }
    }
    var at = path == null ? -1 : _queue.indexWhere((t) => t.path == path);
    if (at < 0 && path != null) {
      if (outside?.call(path) case final track?) {
        _queue = List.unmodifiable([..._queue, track]);
        // Без кэша трек из библиотеки открывается до обхода. Очередь пополнит setLibrary.
        if (source != null || _library.isNotEmpty) _source = 'Очередь';
        at = _queue.length - 1;
      }
    }
    // Файла на месте нет — единственный трек с теми же тегами; двое таких — не угадывать
    final tags = text('tags');
    if (at < 0 && tags != null) {
      final same = [for (final (i, t) in _queue.indexed) if (t.info.title != null && OwnPlace.tagsOf(t) == tags) i];
      if (same case [final one]) at = one;
    }
    if (saved['shuffle'] == true) {
      _shuffle = true;
      _plain = _source == null ? _library : _queue;
      _setQueue(_mixed(_queue, at < 0 ? null : _queue[at]));
      if (at >= 0) at = 0;
    }
    if (at < 0) return;
    final seconds = number('seconds')?.toDouble() ?? 0;
    if (play && _wasPlaying) {
      playAt(at, from: seconds);
    } else {
      _index = at;
      place.value = seconds;
      notifyListeners();
    }
  }
}

class EngineSound implements Sound {
  EngineSound(this.player);

  final Player player;

  @override
  int? play(String path, {double gainDb = 0}) => player.play(path, gainDb: gainDb);
  @override
  int? setNext(String? path, {double gainDb = 0}) => player.setNext(path, gainDb: gainDb);
  @override
  int? seek(String path, double seconds, {double gainDb = 0}) => player.seek(path, seconds, gainDb: gainDb);
  @override
  set blend(double seconds) => player.blend = seconds;
  @override
  set volume(double volume) => player.volume = volume;
  @override
  set paused(bool paused) => player.paused = paused;
  @override
  void setGain(int id, double gainDb) => player.setGain(id, gainDb);
  @override
  void stop() => player.stop();
  @override
  ({int id, double seconds})? now() => player.now();
  @override
  List<PlayerEvent> poll() => player.poll();
}

class Ticker {
  Ticker(this.playback) {
    _timer = Timer.periodic(const Duration(milliseconds: 200), (_) {
      playback.tick();
      if (++_ticks % 50 == 0 && playback.playing) playback._saveProgress();
    });
  }

  final Playback playback;
  late final Timer _timer;
  int _ticks = 0;

  void dispose() => _timer.cancel();
}
