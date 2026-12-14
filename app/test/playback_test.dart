import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/catalog.dart' show Net;
import 'package:pereliv/engine.dart';
import 'package:pereliv/kit.dart' show Notes;
import 'package:pereliv/library.dart';
import 'package:pereliv/listening_stats.dart';
import 'package:pereliv/lists.dart';
import 'package:pereliv/playback.dart';

/// Движок понарошку: помнит команды, события выдаёт по просьбе проверки.
class FakeSound implements Sound {
  final log = <String>[];
  final events = <PlayerEvent>[];
  int _id = 0;
  ({int id, double seconds})? playing;
  double? lastVolume;
  int? lastNextId;
  bool lastPaused = false;

  int _next(String what) {
    log.add(what);
    return _id++;
  }

  @override
  int? play(String path, {double gainDb = 0}) {
    final id = _next('play $path $gainDb');
    playing = (id: id, seconds: 0);
    return id;
  }

  @override
  int? setNext(String? path, {double gainDb = 0}) {
    if (path == null) {
      log.add('next —');
      return null;
    }
    return lastNextId = _next('next $path');
  }

  @override
  int? seek(String path, double seconds, {double gainDb = 0}) {
    final id = _next('seek $path $seconds');
    playing = (id: id, seconds: seconds);
    return id;
  }

  @override
  set blend(double seconds) => log.add('blend $seconds');
  @override
  set volume(double volume) => lastVolume = volume;
  @override
  set paused(bool paused) => lastPaused = paused;
  @override
  void setGain(int id, double gainDb) => log.add('gain $id $gainDb');
  @override
  void stop() => log.add('stop');
  @override
  ({int id, double seconds})? now() => playing;
  @override
  List<PlayerEvent> poll() {
    final out = [...events];
    events.clear();
    return out;
  }
}

/// Движок, который не открывает файл [broken] (убран, нет прав).
class _Failing extends FakeSound {
  String? broken;

  @override
  int? play(String path, {double gainDb = 0}) => path == broken ? null : super.play(path, gainDb: gainDb);

  @override
  int? seek(String path, double seconds, {double gainDb = 0}) =>
      path == broken ? null : super.seek(path, seconds, gainDb: gainDb);
}

Track _track(String name, {double? gain, double? measured}) => Track(
  path: '/m/$name.flac',
  modified: 0,
  size: 0,
  info: TrackInfo(title: name, gainDb: gain),
  measuredDb: measured,
);

void main() {
  late Directory dir;
  late FakeSound sound;
  late Playback playback;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('pereliv-playback-');
    sound = FakeSound();
    playback = Playback(sound: sound, memory: File('${dir.path}/state.json'))
      ..setLibrary([_track('a', gain: -3), _track('b'), _track('c')]);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('фоновая запись учитывает новые секунды и уступает сохранению при выходе', () async {
    final stats = ListeningStats(dir);
    final track = playback.library.first;
    void at(double seconds) => stats.tick((id: 1, seconds: seconds), track);
    int saved() {
      final file = Directory('${dir.path}/listening').listSync().whereType<File>().single;
      return (jsonDecode(file.readAsStringSync()) as Map).values.single['ms'] as int;
    }

    at(0);
    at(1);
    final first = stats.saveLater();
    at(2);
    await first;
    expect(saved(), 1000);
    await stats.saveLater();
    expect(saved(), 2000);
    at(3);
    final late = stats.saveLater();
    at(4);
    stats.save();
    await late;
    expect(saved(), 4000);
  });

  test('смена источника готовит перелив, сохраняя текущий трек и позицию', () {
    final [a, b, c] = playback.library;
    playback.playLibrary(0);
    playback.seek(23);
    final playing = sound.playing;
    playback.repeat = Repeat.all;
    sound.log.clear();
    playback.continueFrom([2, 1], 'Плейлист «Вечер»');
    expect(playback.current, a);
    expect(playback.position, 23);
    expect(playback.playing, isTrue);
    expect(playback.finishingOutsideSource, isTrue);
    expect(playback.upNext, c);
    expect(sound.playing, playing);
    expect(sound.log, ['next ${c.path}']);

    final next = sound.lastNextId!;
    sound.playing = (id: next, seconds: 1);
    sound.events.add(Started(next));
    playback.tick();
    expect(playback.finishingOutsideSource, isFalse);
    expect(playback.current, c);
    expect(playback.queue, [c, b]);
    expect(playback.upNext, b);

    playback.togglePause();
    playback.continueFrom(null, null);
    expect(playback.current, c);
    expect(playback.position, 1);
    expect(playback.playing, isFalse);
    expect(playback.queue, [a, b, c]);

    playback.continueFrom([], 'Плейлист «Пустой»');
    expect(playback.current, c);
    expect(playback.upNext, isNull);
    expect(sound.log.last, 'next —');
  });

  test('считает время и повтор без паузы и перемотки, сохраняет счётчики между запусками', () {
    Track track({String? year}) => Track(
      path: '/m/Песня.flac',
      modified: 0,
      size: 0,
      info: TrackInfo(title: 'Песня', artist: 'Музыкант', album: 'Альбом', year: year, seconds: 8),
    );
    const key = 'Песня\u0000Музыкант\u0000Альбом';
    const legacy = {'ms': 750, 'plays': 1};
    final day = DateTime.now().toIso8601String().substring(0, 10);
    final file = File('${dir.path}/listening/$day.json');
    file.parent.createSync();
    file.writeAsStringSync(jsonEncode({'Старый трек': legacy}));

    void at(double seconds, {int? id}) {
      sound.playing = (id: id ?? sound.playing!.id, seconds: seconds);
      playback.tick();
    }

    Map<String, Object?> stats() {
      playback.save();
      final rows = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
      expect(rows['Старый трек'], legacy);
      return rows[key] as Map<String, Object?>;
    }

    playback
      ..setLibrary([track(year: '1996')])
      ..repeat = Repeat.one
      ..playAt(0);
    at(0);
    at(2);
    playback.togglePause();
    at(3);
    playback
      ..togglePause()
      ..seek(5);
    at(5);
    at(6.5);
    expect(stats(), {'ms': 3500, 'plays': 0, 'year': 1996});
    at(7.5);
    expect(stats(), {'ms': 4500, 'plays': 1, 'year': 1996});

    final next = sound.lastNextId!;
    sound.events.add(Started(next));
    at(0, id: next);
    at(4);
    expect(stats(), {'ms': 8500, 'plays': 2, 'year': 1996});

    // Потерянный тег не стирает год, который сохранился в статистике.
    playback = Playback(sound: sound, memory: File('${dir.path}/state.json'))
      ..setLibrary([track()])
      ..restore(play: false)
      ..playAt(0);
    at(0);
    at(1);
    expect(stats(), {'ms': 9500, 'plays': 2, 'year': 1996});
  });

  test('выхода звука нет — помечено и сказано; вернулся — снято', () {
    playback.playAt(0);
    sound.events.add(const OutputLost());
    playback.tick();
    expect(playback.outputLost, isTrue);
    sound.events.add(const OutputBack());
    playback.tick();
    expect(playback.outputLost, isFalse);
  });

  test('повтор одного: «следующий» руками всё равно идёт дальше; «назад» на первом в начале — с начала его же', () {
    playback
      ..repeat = Repeat.one
      ..playAt(0)
      ..next();
    expect(playback.current!.title, 'b');
    playback
      ..repeat = Repeat.off
      ..playAt(0)
      ..previous();
    expect(playback.current!.title, 'a');
    expect(sound.log.last, contains('/m/a.flac'));
  });

  test('место пишется при нажатии трека; шаг перемотки — в пределах 1–30 с', () {
    playback.playAt(1);
    final saved = jsonDecode(File('${dir.path}/state.json').readAsStringSync()) as Map;
    expect(saved['path'], '/m/b.flac');
    playback.seekStep = 0;
    expect(playback.seekStep, 1);
    playback.seekStep = 99;
    expect(playback.seekStep, 30);
  });

  test('выбранный трек переименовали другой программой — находится по тегам, место в треке на месте', () {
    playback.playAt(1);
    playback.place.value = 42;
    playback.save();
    final renamed = Track(path: '/m/b (2).flac', modified: 0, size: 0, info: const TrackInfo(title: 'b'));
    final again = Playback(sound: FakeSound(), memory: File('${dir.path}/state.json'))
      ..setLibrary([_track('a'), renamed, _track('c')])
      ..restore(play: false);
    expect(again.current?.path, '/m/b (2).flac');
    expect(again.place.value, 42);
  });

  test('память без поля — умолчания: выравнивание громкости включено', () {
    File('${dir.path}/state.json').writeAsStringSync('{"slider": 0.5}');
    final again = Playback(sound: FakeSound(), memory: File('${dir.path}/state.json'))..restore(play: false);
    expect(again.leveling, isTrue);
    expect(again.seekStep, playback.seekStep);
  });

  test('вперемешку: номер за концом библиотеки — ничего, не падение', () {
    playback
      ..shuffle = true
      ..playLibrary(3);
    expect(playback.current, isNull);
    playback.playLibrary(2);
    expect(playback.current!.title, 'c');
  });

  test('после перезапуска: отыгранное не тасуется, звук возвращается к прежней громкости', () {
    final many = [for (var i = 0; i < 20; i++) _track('t$i')];
    playback = Playback(sound: sound, memory: File('${dir.path}/state.json'), random: math.Random(7))..setLibrary(many);
    playback
      ..slider = 0.72
      ..toggleMute()
      ..playLibrary(0)
      ..next()
      ..next()
      ..save();
    final again = Playback(sound: FakeSound(), memory: playback.memory, random: math.Random(1))
      ..setLibrary(many)
      ..restore(play: false);
    again.shuffle = true;
    final ahead = again.queue.skip(again.index! + 1).map((t) => t.title);
    expect(ahead, isNot(contains('t0')));
    expect(ahead, isNot(contains('t1')));
    again.toggleMute();
    expect(again.slider, 0.72);
  });

  test('поля будущей версии в state.json переживают запись', () {
    playback.memory.writeAsStringSync('{"format": 1, "slider": 0.3, "equalizer": {"bass": 2}}');
    Playback(sound: FakeSound(), memory: playback.memory)
      ..restore(play: false)
      ..save();
    final saved = jsonDecode(playback.memory.readAsStringSync()) as Map;
    expect(saved['equalizer'], {'bass': 2});
    expect(saved['slider'], 0.3);
    expect(saved['format'], Playback.stateFormat);
  });

  test('state.json испорчен без копии — выход в сеть выключен, с копией — прежний', () {
    Net.on = false;
    playback.save();
    Playback(sound: FakeSound(), memory: playback.memory).restore(play: false);
    playback.memory.writeAsStringSync('{"netOn": fal');
    Net.on = true;
    Playback(sound: FakeSound(), memory: playback.memory).restore(play: false);
    expect(Net.on, isFalse, reason: 'из копии');
    File('${playback.memory.path}.good').deleteSync();
    Net.on = true;
    Playback(sound: FakeSound(), memory: playback.memory).restore(play: false);
    expect(Net.on, isFalse, reason: 'копии нет — не включать самим');
    playback.memory.writeAsStringSync('{"netOn": "да"}');
    Net.on = true;
    Playback(sound: FakeSound(), memory: playback.memory).restore(play: false);
    expect(Net.on, isFalse, reason: 'не bool — не «включено»');
    Net.on = true;
  });

  test('вперемешку: играющий первым, выключили — прежний порядок, и после перезапуска', () {
    final many = [for (var i = 0; i < 20; i++) _track('t$i')];
    playback = Playback(sound: sound, memory: File('${dir.path}/state.json'), random: math.Random(7))..setLibrary(many);
    playback.playLibrary(5);
    playback.shuffle = true;
    // Играющий — первым, остальные все на месте, но в другом порядке
    expect(playback.index, 0);
    expect(playback.current!.title, 't5');
    expect(playback.queue.map((t) => t.path).toSet(), many.map((t) => t.path).toSet());
    expect(playback.queue.map((t) => t.title).toList(), isNot(many.map((t) => t.title).toList()));
    // Следующий в движке — следующий в перемешанной очереди
    expect(sound.log.last, 'next ${playback.queue[1].path}');
    // Нажатый в библиотеке — первым и вперемешку дальше
    playback.playLibrary(12);
    expect((playback.index, playback.current!.title), (0, 't12'));
    // Обход папок не тасует заново
    final before = playback.queue.map((t) => t.path).toList();
    playback.setLibrary(many);
    expect(playback.queue.map((t) => t.path).toList(), before);
    // Помнится
    playback.save();
    final again = Playback(sound: FakeSound(), memory: playback.memory, random: math.Random(1))
      ..setLibrary(many)
      ..restore(play: false);
    expect(again.shuffle, isTrue);
    expect(again.current!.title, 't12');
    expect(again.index, 0);
    // Выключили — порядок библиотеки, играющий на своём месте
    playback.shuffle = false;
    expect(playback.queue.map((t) => t.title).toList(), many.map((t) => t.title).toList());
    expect(playback.index, 12);
  });

  test('«Играть следующим» и «В конец очереди»: трек переезжает, играющий не прерывается', () {
    playback.playAt(0);
    playback.playNext(_track('c'));
    expect(playback.queue.map((t) => t.title).toList(), ['a', 'c', 'b']);
    expect(sound.log.last, 'next /m/c.flac');
    playback.addToEnd(_track('c'));
    expect(playback.queue.map((t) => t.title).toList(), ['a', 'b', 'c']);
    // Новый, не из очереди, — тоже; играющий — на месте
    playback.playNext(_track('d'));
    expect(playback.queue.map((t) => t.title).toList(), ['a', 'd', 'b', 'c']);
    expect((playback.index, playback.current!.title, playback.source), (0, 'a', 'Очередь'));
    // Сам играющий — не двигается
    playback.addToEnd(_track('a'));
    expect(playback.queue.first.title, 'a');
  });

  test('выравнивание громкости выключили — играющий сразу как записан; помнится', () {
    playback.playAt(0);
    final id = sound.playing!.id;
    playback.leveling = false;
    expect(sound.log, contains('gain $id 0.0'));
    playback.leveling = true;
    expect(sound.log, contains('gain $id -3.0'));
    playback.leveling = false;
    final again = Playback(sound: FakeSound(), memory: playback.memory)..restore(play: false);
    expect(again.leveling, isFalse);
  });

  test('«Перемешать» то, что дальше: играющий и отыгранные на местах, режим не включается', () {
    final many = [for (var i = 0; i < 12; i++) _track('t$i')];
    playback = Playback(sound: sound, memory: File('${dir.path}/state.json'), random: math.Random(5))..setLibrary(many);
    playback.playAt(3);
    playback.shuffleUpcoming();
    final titles = playback.queue.map((t) => t.title).toList();
    expect(titles.take(4), ['t0', 't1', 't2', 't3']);
    expect(titles.skip(4).toSet(), {for (var i = 4; i < 12; i++) 't$i'});
    expect(titles.skip(4), isNot([for (var i = 4; i < 12; i++) 't$i']));
    expect((playback.index, playback.shuffle), (3, false));
  });

  test('закрыли на паузе — после запуска на паузе; «играть» — с запомненного места', () {
    playback.playAt(1);
    sound.playing = (id: sound.playing!.id, seconds: 42);
    playback.tick();
    playback.togglePause();
    final quiet = FakeSound();
    final again = Playback(sound: quiet, memory: playback.memory)
      ..setLibrary([_track('a', gain: -3), _track('b'), _track('c')])
      ..restore(play: false);
    again.resume();
    again.restore(play: true);
    expect(again.playing, isFalse);
    expect(quiet.log.where((l) => l.startsWith('play') || l.startsWith('seek')), isEmpty);
    expect((again.current!.title, again.place.value), ('b', 42));
    again.togglePause();
    expect(again.playing, isTrue);
    expect(quiet.log, contains(startsWith('seek /m/b.flac 42')));
  });

  test('запуск: сортировка после восстановления сохраняет трек и позицию из несортированного кэша', () {
    playback.playAt(1);
    sound.playing = (id: sound.playing!.id, seconds: 42);
    playback.tick();
    playback.save();
    final again = Playback(sound: FakeSound(), memory: playback.memory)
      ..setLibrary([_track('b'), _track('c'), _track('a')])
      ..restore(play: false)
      ..setLibrary([_track('a'), _track('b'), _track('c')]);
    expect((again.current!.title, again.index, again.place.value), ('b', 1, 42));
    expect(again.upNext!.title, 'c');
    expect(again.queue, same(again.library));
    expect(() => again.queue.clear(), throwsUnsupportedError);
  });

  test('запуск: трек восстановлен без игры, заиграл — когда окно показано, с того же места', () {
    playback.playAt(1);
    sound.playing = (id: sound.playing!.id, seconds: 42);
    playback.tick();
    playback.save();
    final quiet = FakeSound();
    final again = Playback(sound: quiet, memory: playback.memory)
      ..setLibrary([_track('a', gain: -3), _track('b'), _track('c')])
      ..restore(play: false)
      // Свой порядок ставится после восстановления (main.dart)
      ..setLibrary([_track('a', gain: -3), _track('b'), _track('c')]);
    // «Следующий» движок без играющего запускает сразу — его тоже нельзя
    bool sounded() => quiet.log.any((l) => l.startsWith('play') || l.startsWith('seek') || l.startsWith('next'));
    expect(again.playing, isFalse);
    expect(sounded(), isFalse);
    expect(again.current!.title, 'b');
    again.resume();
    expect(again.playing, isTrue);
    expect(again.place.value, 42);
    expect(sounded(), isTrue);
    expect(quiet.log.last, 'next /m/c.flac');
    // Уже играет — второй раз не перезапускает
    final calls = quiet.log.length;
    again.resume();
    expect(quiet.log.length, calls);
  });

  test('вперемешку свой список: с выбранного, выключили — порядок списка', () {
    playback.shuffle = true;
    final list = [_track('x'), _track('y'), _track('z')];
    playback.playList(list, 'Избранное', i: 2);
    expect(playback.current!.title, 'z');
    expect(playback.index, 0);
    playback.shuffle = false;
    expect(playback.queue.map((t) => t.title).toList(), ['x', 'y', 'z']);
    expect(playback.index, 2);
  });

  test('сведение — 8 секунд; играет трек с его поправкой, следующий ставится сразу', () {
    expect(sound.log.first, 'blend 8.0');
    playback.playAt(0);
    expect(sound.log, containsAllInOrder(['play /m/a.flac -3.0', 'next /m/b.flac']));
    expect(playback.current!.title, 'a');
  });

  test('перелив в плейлисте: 0 и 12 секунд запоминаются, следующий трек подготовлен', () {
    playback.blend = 24;
    expect(playback.blend, 12);
    playback.playList([_track('x'), _track('y')], 'Плейлист «Вечер»');
    expect(sound.log, containsAllInOrder(['blend 12.0', 'play /m/x.flac 0.0', 'next /m/y.flac']));
    sound.events.add(Started(sound.lastNextId!));
    playback.tick();
    expect(playback.current?.title, 'y');
    for (final seconds in [12.0, 0.0]) {
      playback.blend = seconds;
      final restoredSound = FakeSound();
      final restored = Playback(sound: restoredSound, memory: playback.memory)..restore(play: false);
      expect(restored.blend, seconds);
      expect(restoredSound.log, contains('blend ${seconds.toStringAsFixed(1)}'));
    }
    playback.resetSettings();
    expect(playback.blend, 8);
    expect(sound.log.last, 'blend 8.0');
  });

  test('замер пришёл, когда трек уже играл, — поправка подстраивается на ходу', () {
    playback.playAt(1);
    final id = sound.playing!.id;
    final next = sound.lastNextId!;
    sound.log.clear();
    playback.retune(_track('b', measured: -4.5));
    playback.retune(_track('c', measured: 2));
    playback.retune(_track('a', measured: -1));
    // Играющий и ждущий — на ходу, без нового открытия; прочие — только в очереди
    expect(sound.log, ['gain $id -4.5', 'gain $next 2.0']);
    expect(playback.queue.first.gainDb, -1);
    expect(playback.current!.gainDb, -4.5);
  });

  test('выход открыт заново с другой частотой — играющий продолжается с места, пауза остаётся', () {
    playback.playAt(1);
    sound.playing = (id: sound.playing!.id, seconds: 42.5);
    playback.tick();
    sound.log.clear();
    sound.events.add(const OutputReset());
    playback.tick();
    expect(sound.log, containsAllInOrder(['seek /m/b.flac 42.5', 'next /m/c.flac']));
    expect(playback.playing, isTrue);

    playback.togglePause();
    sound.events.add(const OutputReset());
    playback.tick();
    expect(playback.playing, isFalse);
    expect(sound.lastPaused, isTrue);
  });

  test('открыть с помощью: свой трек — с его места, чужой — после играющего', () {
    playback.playAt(0);
    playback.open([_track('c')]);
    expect(playback.current!.title, 'c');
    expect(playback.queue.map((t) => t.title), ['a', 'b', 'c']);
    playback.open([_track('чужой'), _track('ещё')]);
    expect(playback.current!.title, 'чужой');
    expect(playback.queue.map((t) => t.title), ['a', 'b', 'c', 'чужой', 'ещё']);
    expect(sound.log.last, 'next /m/ещё.flac');
    playback.open(const []);
    expect(playback.current!.title, 'чужой');
  });

  test('свой список: играет он, обход папок его не заменяет, пропавшее уходит', () {
    playback.playList([_track('c'), _track('a')], 'Избранное');
    expect(playback.current!.title, 'c');
    expect(playback.source, 'Избранное');
    expect(playback.library.map((t) => t.title), ['a', 'b', 'c']);
    expect(sound.log.last, 'next /m/a.flac');
    // Обход: «a» пропал, появился «d» — список тот же, без «a»; играющий на месте
    playback.setLibrary([_track('b'), _track('c'), _track('d')]);
    expect(playback.queue.map((t) => t.title), ['c']);
    expect(playback.current!.title, 'c');
    // Нажали трек библиотеки — очередь снова библиотека
    playback.playLibrary(2);
    expect(playback.source, isNull);
    expect(playback.current!.title, 'd');
    expect(playback.queue.map((t) => t.title), ['b', 'c', 'd']);
  });

  test('движок не открыл файл — сказано, а не молча; играющий не сбит', () {
    final failing = _Failing();
    playback = Playback(sound: failing, memory: File('${dir.path}/state.json'))..setLibrary([_track('a'), _track('b')]);
    playback.playAt(0);
    failing.broken = '/m/b.flac';
    playback.playAt(1);
    expect(Notes.instance.shown?.text, 'Не открылся файл: b.flac');
    expect(playback.current!.title, 'a');
    failing.broken = '/m/a.flac';
    playback.seek(30);
    expect(Notes.instance.shown?.text, 'Не открылся файл: a.flac');
  });

  test('удаление последнего играющего трека останавливает звук и сбрасывает позицию', () {
    playback.playAt(2, from: 30);
    playback.fileDeleted('/m/c.flac');
    expect(sound.log.last, 'stop');
    expect(playback.current, isNull);
    expect(playback.playing, isFalse);
    expect(playback.position, 0);
    expect(playback.queue.map((track) => track.title), ['a', 'b']);
  });

  test('удаление текущего трека во время перебоя готовит следующий без звука', () {
    playback.playAt(0);
    playback.held = true;
    playback.fileDeleted('/m/a.flac');
    expect(playback.current?.title, 'b');
    expect(playback.held, isTrue);
    expect(sound.lastPaused, isTrue);
  });

  test('играющий файл убрали из папки — доигрывает на своём месте, дальше — что шло за ним', () {
    playback.playAt(1);
    playback.setLibrary([_track('a'), _track('c')]);
    expect(playback.current!.title, 'b');
    expect(playback.playing, isTrue);
    expect(playback.queue.map((t) => t.title), ['a', 'b', 'c']);
    expect(sound.log.last, 'next /m/c.flac');
    // Нажали трек библиотеки — номер по библиотеке, пропавший уходит
    playback.playLibrary(1);
    expect(playback.current!.title, 'c');
    expect(playback.queue.map((t) => t.title), ['a', 'c']);
  });

  test('играющий пропал вместе с соседями — встаёт перед первым уцелевшим из шедших за ним', () {
    playback.setLibrary([_track('a'), _track('b'), _track('c'), _track('d')]);
    playback.playAt(1);
    playback.setLibrary([_track('a'), _track('d')]);
    expect(playback.queue.map((t) => t.title), ['a', 'b', 'd']);
    // Доиграл: движок взял «d» — пропавший больше не держится
    sound.events.add(Started(sound.lastNextId!));
    playback.tick();
    expect(playback.current!.title, 'd');
    playback.setLibrary([_track('a'), _track('d')]);
    expect(playback.queue.map((t) => t.title), ['a', 'd']);
  });

  test('правка очереди: убрать, переставить; играющий не сбивается, «следующий» — новый', () {
    playback.playAt(0);
    playback.moveInQueue(2, 1);
    expect(playback.queue.map((t) => t.title), ['a', 'c', 'b']);
    expect(sound.log.last, 'next /m/c.flac');
    expect(playback.source, 'Очередь');
    playback.removeFromQueue(1);
    expect(playback.queue.map((t) => t.title), ['a', 'b']);
    expect(sound.log.last, 'next /m/b.flac');
    playback.removeFromQueue(0); // играющий не убирается
    expect(playback.current!.title, 'a');
    // Движок взял следующий — место в очереди найдено по пути
    sound.events.add(Started(sound.lastNextId!));
    playback.tick();
    expect(playback.current!.title, 'b');
    // Новый файл в папке в правленую очередь не попадает
    playback.setLibrary([_track('a'), _track('b'), _track('c'), _track('d')]);
    expect(playback.queue.map((t) => t.title), ['a', 'b']);
  });

  test('движок перешёл к следующему сам — очередь сдвигается, ставится третий; запоминается его начало', () {
    playback.playAt(0); // play — 0, next — 1
    sound.playing = (id: 0, seconds: 150);
    playback.tick();
    // Следующий зазвучал: движок уже на нём, полоса ещё на прежнем
    sound.playing = (id: 1, seconds: 0.2);
    sound.events.add(Started(1));
    playback.tick();
    expect(playback.current!.title, 'b');
    expect(sound.log.last, 'next /m/c.flac');
    final saved = jsonDecode(playback.memory.readAsStringSync()) as Map<String, Object?>;
    expect(saved['path'], '/m/b.flac');
    expect(saved['seconds'] as num, lessThan(1));
  });

  test('после последнего без повтора — ничего; с повтором — первый', () {
    playback.playAt(2);
    expect(sound.log.last, 'next —');
    playback.repeat = Repeat.all;
    expect(sound.log.last, 'next /m/a.flac');
  });

  test('повтор одного: после перехода тот же трек ставится снова', () {
    playback.repeat = Repeat.one;
    playback.playAt(1);
    expect(sound.log.last, 'next /m/b.flac');
    sound.events.add(Started(sound.lastNextId!));
    playback.tick();
    expect(sound.log.where((l) => l == 'next /m/b.flac'), hasLength(2));
  });

  test('«назад» дальше порога (3 с) — к началу трека, ближе — к прошлому; порог свой, ноль — никогда', () {
    playback.playAt(1);
    sound.playing = (id: sound.playing!.id, seconds: 10);
    playback.tick();
    playback.previous();
    expect(
      sound.log.last.startsWith('next') ? sound.log[sound.log.length - 2] : sound.log.last,
      startsWith('play /m/b.flac'),
    );
    playback.previous();
    expect(playback.current!.title, 'a');
    // Порог свой; ноль — к началу никогда; помнится и сбрасывается
    playback.backAfter = 0;
    playback.playAt(1);
    sound.playing = (id: sound.playing!.id, seconds: 10);
    playback.tick();
    playback.previous();
    expect(playback.current!.title, 'a');
    playback.backAfter = 12;
    expect(playback.backAfter, 10);
    final again = Playback(sound: FakeSound(), memory: playback.memory)..restore(play: false);
    expect(again.backAfter, 10);
    again.resetSettings();
    expect(again.backAfter, backToStart);
  });

  test('перемотка не трогает «следующий»', () {
    playback.playAt(0);
    final before = sound.log.length;
    playback.seek(42);
    expect(sound.log.sublist(before), ['seek /m/a.flac 42.0']);
    sound.events.add(Started(sound.playing!.id));
    playback.tick();
    expect(sound.log.sublist(before), ['seek /m/a.flac 42.0'], reason: 'следующий файл второй раз не открывается');
  });

  test('ход места в треке не будит весь экран — только полосу, и то от полсекунды', () {
    playback.playAt(0);
    var screen = 0, bar = 0;
    playback.addListener(() => screen++);
    playback.place.addListener(() => bar++);
    for (final t in [1.0, 1.2, 1.4, 1.6]) {
      sound.playing = (id: sound.playing!.id, seconds: t);
      playback.tick();
    }
    expect(bar, 2, reason: '1,0 и 1,6');
    expect(playback.position, 1.6);
    expect(screen, 0);
  });

  test('звонок: молчим, но для системы играем; после — дальше', () {
    playback.playAt(0);
    playback.held = true;
    expect(sound.lastPaused, isTrue);
    expect(playback.playing, isTrue, reason: 'служба остаётся на переднем плане');
    playback.held = false;
    expect(sound.lastPaused, isFalse);
    // Нажали паузу во время звонка — после звонка не заиграет
    playback.held = true;
    playback.togglePause();
    playback.held = false;
    expect(sound.lastPaused, isTrue);
  });

  test('навигатор приглушает до трети и возвращает', () {
    playback.slider = 1;
    playback.ducked = true;
    expect(sound.lastVolume, closeTo(0.3, 1e-9));
    playback.ducked = false;
    expect(sound.lastVolume, 1.0);
  });

  test('пауза и громкость по ползунку в децибелах', () {
    playback.playAt(0);
    playback.togglePause();
    expect(sound.lastPaused, isTrue);
    expect(playback.playing, isFalse);
    playback.slider = 1;
    expect(sound.lastVolume, 1.0);
    playback.slider = 0.5;
    expect(sound.lastVolume, closeTo(0.1, 1e-9)); // середина — −20 дБ
    playback.slider = 0;
    expect(sound.lastVolume, 0);
  });

  test('место запоминается и возвращается при запуске', () {
    playback.playAt(2);
    sound.playing = (id: sound.playing!.id, seconds: 61.5);
    playback.tick();
    playback.slider = 0.7;
    playback.save();

    final again = FakeSound();
    final restored = Playback(sound: again, memory: File('${dir.path}/state.json'))
      ..setLibrary([_track('a'), _track('b'), _track('c')])
      ..restore(play: true);
    expect(restored.current!.title, 'c');
    expect(again.log, contains('seek /m/c.flac 61.5'));
    expect(restored.slider, 0.7);
  });

  test('после перезапуска трек доигрывает перед очередью сохранённого источника', () {
    final [a, b, c] = playback.library;
    final lists = Lists(File('${dir.path}/lists.json'));
    final playlist = lists.create('Вечер');
    lists.toggleIn(playlist, c.path);
    lists.toggleIn(playlist, b.path);
    playback.playLibrary(0);
    playback.seek(23);
    playback.continueFrom([2, 1], 'Плейлист «Вечер»');
    Playback restart() => Playback(sound: FakeSound(), memory: playback.memory)
      ..setLibrary([a, b, c])
      ..restore(play: false, lists: lists);
    final restored = restart();
    expect(restored.current, a);
    expect(restored.position, 23);
    expect(restored.finishingOutsideSource, isTrue);
    expect(restored.queue, [a, c, b]);
    lists.delete(playlist);
    final fallback = restart();
    expect(fallback.current, a);
    expect(fallback.source, isNull);
    expect(fallback.queue, [a, b, c]);
  });

  test('без кэша библиотеки сохранённый трек остаётся в очереди после обхода вместе с остальными', () {
    final tracks = playback.library;
    playback.playLibrary(1);
    playback.seek(23);
    playback.save();

    final engine = FakeSound();
    final restored = Playback(sound: engine, memory: playback.memory)
      ..restore(play: false, outside: (path) => tracks[1])
      ..resume();
    expect(restored.current, tracks[1]);
    restored.setLibrary(tracks);
    expect(restored.queue, tracks);
    expect(restored.source, isNull);
    expect(restored.position, 23);
    expect(engine.log.where((s) => s.startsWith('seek ')), hasLength(1));
    restored.next();
    expect(restored.current, tracks[2]);
  });

  test('обход ещё идёт (трека нет): громкость и повтор сохраняются, место из памяти не стирается', () {
    playback.playAt(2);
    sound.playing = (id: sound.playing!.id, seconds: 61.5);
    playback.tick();
    playback.save();
    // Новый запуск: библиотека ещё пуста, человек крутит громкость и повтор
    final early = Playback(sound: FakeSound(), memory: File('${dir.path}/state.json'))..restore(play: false);
    expect(early.current, isNull);
    early
      ..slider = 0.4
      ..repeat = Repeat.one
      ..save();
    // После обхода — повторное чтение
    final again = FakeSound();
    final after = Playback(sound: again, memory: File('${dir.path}/state.json'))
      ..setLibrary([_track('a'), _track('b'), _track('c')])
      ..restore(play: true);
    expect(after.slider, 0.4);
    expect(after.repeat, Repeat.one);
    expect(after.current!.title, 'c');
    expect(again.log, contains('seek /m/c.flac 61.5'));
  });

  test('конец очереди: «играть» начинает последний трек заново', () {
    playback.playAt(2);
    sound.events.add(const Drained());
    sound.playing = null;
    playback.tick();
    expect(playback.playing, isFalse);
    playback.togglePause();
    expect(
      sound.log.last.startsWith('next') ? sound.log[sound.log.length - 2] : sound.log.last,
      startsWith('play /m/c.flac'),
    );
  });

  test('«следующий» после нажатия — через prepareAfter, новое нажатие переносит срок (п. аб)', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-later-');
    addTearDown(() => dir.deleteSync(recursive: true));
    // Поддельное время: на настоящих часах проверка падала, когда машина занята
    fakeAsync((time) {
      final sound = FakeSound();
      final playback = Playback(sound: sound, memory: File('${dir.path}/s.json'))
        ..prepareAfter = const Duration(milliseconds: 30)
        ..setLibrary([
          for (final n in ['a', 'b', 'c']) Track(path: '/m/$n.flac', modified: 0, size: 0, info: const TrackInfo()),
        ]);
      playback.playLibrary(0);
      expect(sound.log.last, 'play /m/a.flac 0.0');
      time.elapse(const Duration(milliseconds: 10));
      playback.playLibrary(1);
      time.elapse(const Duration(milliseconds: 20));
      expect(sound.log.where((l) => l.startsWith('next')), isEmpty);
      time.elapse(const Duration(milliseconds: 30));
      expect(sound.log.where((l) => l.startsWith('next')), ['next /m/c.flac']);
    });
  });

  test('«Закрыть плеер»: затихает до нуля, пауза, место запомнено', () async {
    playback.playAt(1);
    await playback.fadeAway();
    expect(sound.lastVolume, 0);
    expect((playback.playing, sound.lastPaused), (false, true));
    final again = Playback(sound: FakeSound(), memory: File('${dir.path}/state.json'))
      ..setLibrary([_track('a'), _track('b'), _track('c')])
      ..restore(play: true);
    expect((again.current?.title, again.playing), ('b', false));
  });

  test('включили вперемешку посреди очереди — отыгранное не возвращается в «Дальше»', () {
    final many = [for (var i = 0; i < 8; i++) _track('t$i')];
    playback = Playback(sound: sound, memory: File('${dir.path}/state.json'), random: math.Random(3))..setLibrary(many);
    playback.playLibrary(0);
    playback.next();
    playback.next();
    playback.shuffle = true;
    expect(playback.queue.take(3).map((t) => t.title), ['t0', 't1', 't2']);
    expect(playback.index, 2);
  });

  test('нажатый найденный — очередь из найденного, следующим не трек вне поиска', () {
    playback.playShown(1, only: [0, 2]);
    expect(playback.queue.map((t) => t.title), ['a', 'c']);
    expect(playback.current!.title, 'c');
  });

  test('«Далее» с учётом повтора — то же, что поставлено движку', () {
    playback.playLibrary(2);
    expect(playback.upNext, isNull);
    playback.repeat = Repeat.all;
    expect(playback.upNext?.title, 'a');
    playback.repeat = Repeat.one;
    expect(playback.upNext?.title, 'c');
  });

  test('«без звука» и обратно — прежняя громкость', () {
    playback.slider = 0.9;
    playback.toggleMute();
    expect(playback.slider, 0);
    playback.toggleMute();
    expect(playback.slider, 0.9);
  });

  test('память верного JSON неверного типа не роняет запуск', () {
    playback.memory.writeAsStringSync('{"slider":"x","path":5,"columns":${'9' * 400},"proxy":1,"seconds":"a"}');
    playback.restore(play: false);
    expect(playback.slider, 0.8);
  });

  test('пауза запоминает позицию движка между обновлениями полосы', () {
    playback.playAt(1);
    final id = sound.playing!.id;
    sound.playing = (id: id, seconds: 10);
    playback.tick();
    sound.playing = (id: id, seconds: 10.37);
    playback.togglePause();
    expect(playback.position, 10.37);
    expect(jsonDecode(playback.memory.readAsStringSync())['seconds'], 10.37);
    sound.playing = (id: id, seconds: 10.98);
    playback.tick();
    expect(jsonDecode(playback.memory.readAsStringSync())['seconds'], 10.98);
  });

  test('перемотка на паузе переживает остановку процесса до и после открытия трека', () {
    playback.playAt(1);
    playback.togglePause();
    final old = sound.playing;
    playback.seek(35);
    sound.playing = old;
    playback.tick();
    expect(playback.position, 35);
    Playback restore() => Playback(sound: FakeSound(), memory: playback.memory)
      ..setLibrary(playback.library)
      ..restore(play: false);
    final again = restore();
    expect((again.current!.title, again.playing, again.position), ('b', false, 35));
    again.seek(48);
    expect(restore().position, 48);
    again.seek(-1);
    expect(restore().position, 0);
  });

  test('перемотка, когда ничего не играет: только место', () {
    playback.restore(play: false);
    playback.playLibrary(0);
    playback.next();
    sound.events.add(Drained());
    playback.tick();
    sound.log.clear();
    playback.seek(5);
    expect(playback.position, 5);
    expect(sound.log.where((l) => l.startsWith('seek')), isEmpty);
  });

  test('позднее подтверждение старого трека не возвращает его после переключения', () {
    playback.playAt(0);
    final oldId = sound.playing!.id;
    playback.playAt(2);
    final latest = sound.playing!.id;
    sound.events.add(Started(oldId));
    playback.tick();
    expect(playback.current!.title, 'c');
    expect(playback.playing, isTrue);
    sound.events.add(Started(latest));
    playback.tick();
    expect(playback.current!.title, 'c');
    expect(playback.upNext, isNull);
  });

  test('конец очереди и нажатие одной пачкой: играет', () {
    playback.playLibrary(2);
    sound.events.add(Drained());
    playback.playAt(0);
    sound.events.add(Started(sound.playing!.id));
    playback.tick();
    expect(playback.playing, isTrue);
  });

  test('доигравший пропавший уходит из очереди', () {
    playback.playLibrary(1);
    playback.setLibrary([playback.library[0], playback.library[2]]);
    expect(playback.queue.map((t) => t.title), ['a', 'b', 'c']);
    playback.next();
    sound.events.add(Started(sound.playing!.id));
    playback.tick();
    expect(playback.queue.map((t) => t.title), ['a', 'c']);
  });

  test('на чём закрыли, если трек вне библиотеки', () {
    playback.playLibrary(0);
    playback.save();
    final saved = jsonDecode(playback.memory.readAsStringSync()) as Map<String, Object?>;
    playback.memory.writeAsStringSync(jsonEncode({...saved, 'path': '/вне/x.flac'}));
    final again = Playback(sound: FakeSound(), memory: playback.memory)..setLibrary(playback.library);
    again.restore(play: false, outside: (path) => _track('x'));
    expect(again.current?.title, 'x');
  });
}
