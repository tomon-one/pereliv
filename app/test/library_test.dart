import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/engine.dart';
import 'package:pereliv/library.dart';

const _built = 'linux/engine/${Engine.fileName}';

/// Тишина в WAV длиной [seconds] при 8000 Гц.
void _wav(String path, double seconds, {double level = 0}) {
  final frames = (8000 * seconds).round();
  final head = ByteData(44);
  void tag(int at, String s) {
    for (var i = 0; i < 4; i++) {
      head.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  head.setUint32(4, 36 + frames * 4, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  head.setUint32(16, 16, Endian.little);
  head.setUint16(20, 1, Endian.little);
  head.setUint16(22, 2, Endian.little);
  head.setUint32(24, 8000, Endian.little);
  head.setUint32(28, 8000 * 4, Endian.little);
  head.setUint16(32, 4, Endian.little);
  head.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  head.setUint32(40, frames * 4, Endian.little);
  File(path)
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync([...head.buffer.asUint8List(), ..._pcm(frames, level)]);
}

/// 16-битный звук: синус 1 кГц с амплитудой [level] в обоих каналах.
Uint8List _pcm(int frames, double level) {
  final data = ByteData(frames * 4);
  for (var i = 0; i < frames; i++) {
    final v = (level * 32767 * math.sin(2 * math.pi * 1000 * i / 8000)).round();
    data.setInt16(i * 4, v, Endian.little);
    data.setInt16(i * 4 + 2, v, Endian.little);
  }
  return data.buffer.asUint8List();
}

void main() {
  test('папки одного альбома: один альбом или папка его имени; смешанная — нет', () {
    Track t(String path, String? album) => Track(
      path: path,
      modified: 0,
      size: 0,
      info: TrackInfo(title: 'т', album: album),
    );
    expect(
      albumFolders([
        t('/m/Один/1.flac', 'Один'),
        t('/m/Один/2.flac', ' один '),
        t('/m/Смесь/1.flac', 'А'),
        t('/m/Смесь/2.flac', 'Б'),
        // Без альбома у части — только если папка названа альбомом
        t('/m/Sign/1.flac', 'The Sign'),
        t('/m/Sign/2.flac', null),
        t('/m/The Sign/1.flac', 'The Sign'),
        t('/m/The Sign/2.flac', null),
        t('/m/Пусто/1.flac', null),
      ]),
      {'/m/Один', '/m/The Sign'},
    );
  });

  test('музыка узнаётся по расширению', () {
    expect(isAudio('/a/b.FLAC'), isTrue);
    expect(isAudio('/a/b.m4a'), isTrue);
    expect(isAudio('/a/b.lrc'), isFalse);
    expect(isAudio('/a/без точки'), isFalse);
  });

  test('папка музыки — из user-dirs.dirs', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-dirs-');
    File('${dir.path}/user-dirs.dirs').writeAsStringSync('# x\nXDG_MUSIC_DIR="\$HOME/Музыка"\n');
    expect(defaultMusicFolder(environment: {'HOME': '/home/u', 'XDG_CONFIG_HOME': dir.path}), '/home/u/Музыка');
    expect(defaultMusicFolder(environment: {'HOME': '/home/u', 'XDG_CONFIG_HOME': '/нет'}), '/home/u/Music');
    dir.deleteSync(recursive: true);
  });

  final skip = File(_built).existsSync() ? false : 'движок не собран: tool/build_engine.sh linux';

  test('новое читается, неизменное — из памяти, пропавшее забывается', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-library-');
    final music = '${dir.path}/music';
    _wav('$music/a.wav', 1);
    _wav('$music/альбом/b.wav', 2);
    File('$music/текст.lrc').writeAsStringSync('[00:01]строка');
    final memory = File('${dir.path}/data/library.json');

    final library = Library(memory: memory, enginePath: _built);
    expect(await library.refresh([music]), 2);
    expect(library.tracks.map((t) => t.title).toSet(), {'a', 'b'});
    expect(library.tracks.firstWhere((t) => t.title == 'b').info.seconds, closeTo(2, 1e-6));

    // Новый запуск: память прочитана, файлы те же — ничего не перечитывается
    final again = Library(memory: memory, enginePath: _built)..load();
    expect(again.tracks, hasLength(2));
    expect(await again.refresh([music]), 0);

    // Один файл заменили, другой удалили
    _wav('$music/a.wav', 3);
    File('$music/альбом/b.wav').deleteSync();
    expect(await again.refresh([music]), 1);
    expect(again.tracks.single.info.seconds, closeTo(3, 1e-6));
    dir.deleteSync(recursive: true);
  }, skip: skip);

  test('сменили папку музыки — тот же файл узнаётся: дата и замер прежние, в пропавших не висит; без перемен не пишется', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-moved-');
    addTearDown(() => dir.deleteSync(recursive: true));
    _wav('${dir.path}/old/a.wav', 1);
    final memory = File('${dir.path}/data/library.json');
    final library = Library(memory: memory, enginePath: _built);
    await library.refresh(['${dir.path}/old']);
    await library.measureMissing();
    final was = library.tracks.single;
    // Без перемен — память не переписывается
    memory.deleteSync();
    expect(await library.refresh(['${dir.path}/old']), 0);
    expect(memory.existsSync(), isFalse);

    Directory('${dir.path}/new').createSync();
    final moved = File('${dir.path}/old/a.wav').renameSync('${dir.path}/new/a.wav');
    expect(await library.refresh(['${dir.path}/new']), 0, reason: 'тот же файл — теги не перечитываются');
    final now = library.tracks.single;
    expect(now.path, moved.path);
    expect(now.added, was.added);
    expect(now.measuredDb, was.measuredDb);
    final saved = jsonDecode(memory.readAsStringSync()) as List;
    expect(saved.where((j) => (j as Map)['away'] == true), isEmpty);
  }, skip: skip);

  test('папки по ссылке — тоже, ссылка по кругу — без зацикливания; добавленное помнит время', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-links-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final music = '${dir.path}/music';
    _wav('$music/a.wav', 1);
    _wav('${dir.path}/elsewhere/b.wav', 1);
    Link('$music/подключено').createSync('${dir.path}/elsewhere');
    // Ссылка на саму папку музыки — круг
    Link('$music/круг').createSync(music);
    final library = Library(memory: File('${dir.path}/data/library.json'), enginePath: _built);
    expect(await library.refresh([music]), 2);
    expect(library.tracks.map((t) => t.title).toSet(), {'a', 'b'});
    final added = library.tracks.first.added;
    expect(added, isNotNull);
    await library.refresh([music], all: true);
    expect(library.tracks.first.added, added);
  }, skip: skip);

  test('папка музыки пропала (диск отключён) — треков нет, но замер и дата добавления дождались её', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-away-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final music = '${dir.path}/music';
    final other = '${dir.path}/other';
    _wav('$music/a.wav', 1);
    _wav('$other/b.wav', 1);
    final memory = File('${dir.path}/data/library.json');
    final library = Library(memory: memory, enginePath: _built);
    await library.refresh([music, other]);
    await library.measureMissing();
    final was = library.tracks.firstWhere((t) => t.title == 'a');
    expect(was.measuredDb, isNotNull);

    Directory(music).renameSync('${dir.path}/off');
    await library.refresh([music, other]);
    expect(library.tracks.map((t) => t.title), ['b']);

    // Перезапуск, пока папки нет, — память о ней не теряется
    final again = Library(memory: memory, enginePath: _built)..load();
    expect(again.tracks.map((t) => t.title), ['b']);
    await again.refresh([music, other]);

    Directory('${dir.path}/off').renameSync(music);
    expect(await again.refresh([music, other]), 0, reason: 'файлы те же — не перечитываются');
    final back = again.tracks.firstWhere((t) => t.title == 'a');
    expect(back.measuredDb, was.measuredDb);
    expect(back.added, was.added);
  }, skip: skip);

  test('папку внутри музыки удалили или переименовали — её треки ждут срок, а не вечно; пустая точка монтирования — вечно', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-removed-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final music = '${dir.path}/music';
    _wav('$music/Альбом/a.wav', 1);
    _wav('$music/Другой/b.wav', 1);
    _wav('$music/Диск/c.wav', 1);
    final memory = File('${dir.path}/data/library.json');
    final library = Library(memory: memory, enginePath: _built);
    await library.refresh([music]);
    Directory('$music/Альбом').deleteSync(recursive: true);
    // Диск отключён: точка монтирования осталась пустой
    File('$music/Диск/c.wav').deleteSync();
    await library.refresh([music]);
    final away = {
      for (final j in jsonDecode(memory.readAsStringSync()) as List)
        if ((j as Map)['away'] == true) j['path']: j['gone'],
    };
    expect(away.keys.toSet(), {'$music/Альбом/a.wav', '$music/Диск/c.wav'});
    expect(away['$music/Альбом/a.wav'], isNotNull, reason: 'удалённая папка — срок пошёл');
    expect(away['$music/Диск/c.wav'], isNull, reason: 'пустая папка на месте — ждёт без срока');
  }, skip: skip);

  test('путь на пределе системы (4096 байт) — не пропадает молча, а назван', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-long-');
    addTearDown(() => Process.runSync('rm', ['-rf', dir.path]));
    final music = '${dir.path}/music';
    _wav('$music/a.wav', 1);
    // Глубже 4095 байт абсолютным путём не создать — шагами через cd
    final step = 'п' * 100; // 200 байт
    var depth = '';
    while (utf8.encode('$music/$depth$step/').length < 4096 - 40) {
      depth += '$step/';
    }
    final left = 4096 - utf8.encode('$music/$depth').length - '.wav'.length;
    final name = '${'x' * left}.wav';
    final made = Process.runSync('sh', ['-c', 'cd "\$1" && for d in \$(echo "\$2" | tr / " "); do mkdir "\$d" && cd "\$d"; done && : > "\$3"', 'sh', music, depth, name]);
    expect(made.exitCode, 0, reason: '${made.stderr}');
    final library = Library(memory: File('${dir.path}/data/library.json'), enginePath: _built);
    await library.refresh([music]);
    expect(library.tracks.map((t) => t.title), ['a']);
    // Путь приходит обрезанным до 4095 байт — назван той папкой, где лежит
    expect(library.unreadable.single, startsWith('$music/$depth'));
  }, skip: skip);

  test('слежка не считает свою копию правки тега изменением папки', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-own-');
    addTearDown(() => dir.deleteSync(recursive: true));
    var changes = 0;
    final watch = FolderWatch(() => changes++, settle: const Duration(milliseconds: 50))..follow([dir.path]);
    addTearDown(watch.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // Как запись поправки: копия рядом, запись, переезд копии на место трека
    File('${dir.path}/a.flac').writeAsStringSync('a');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    changes = 0;
    final temp = File('${dir.path}/.pereliv-tmp-1-0')..writeAsStringSync('b');
    temp.renameSync('${dir.path}/.pereliv-tmp-1-1');
    File('${dir.path}/.pereliv-tmp-1-1').deleteSync();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(changes, 0);
    File('${dir.path}/b.flac').writeAsStringSync('b');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(changes, 1);
  });

  test('пропавшая папка музыки вернулась — слежка замечает', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-back-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final music = '${dir.path}/music';
    var changes = 0;
    final watch = FolderWatch(
      () => changes++,
      settle: const Duration(milliseconds: 50),
      lookFor: const Duration(milliseconds: 50),
    )..follow(const [], missing: [music]);
    addTearDown(watch.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(changes, 0);
    Directory(music).createSync();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(changes, 1);
  });

  test('битый, пустой и неподдерживаемый (APE) файлы — не в библиотеке, но названы', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-unread-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final music = '${dir.path}/music';
    _wav('$music/a.wav', 1);
    File('$music/битый.flac').writeAsBytesSync(List.generate(4096, (i) => i * 7 % 256));
    File('$music/пустой.mp3').writeAsBytesSync(const []);
    File('$music/альбом.ape').writeAsBytesSync(const [1, 2, 3]);
    File('$music/обложка.jpg').writeAsBytesSync(const [1, 2, 3]);
    final library = Library(memory: File('${dir.path}/l.json'), enginePath: _built);
    await library.refresh([music]);
    expect(library.tracks.map((t) => t.title), ['a']);
    expect(library.unreadable.toSet(), {'$music/битый.flac', '$music/пустой.mp3', '$music/альбом.ape'});
    // Испорченный убрали — больше не назван
    File('$music/битый.flac').deleteSync();
    File('$music/пустой.mp3').deleteSync();
    File('$music/альбом.ape').deleteSync();
    await library.refresh([music]);
    expect(library.unreadable, isEmpty);
  }, skip: skip);

  test('папка опустела (точка монтирования без диска) — треки ждут, с датой и замером', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-empty-');
    final music = '${dir.path}/music';
    _wav('$music/альбом/a.wav', 1);
    final memory = File('${dir.path}/data/library.json');
    final library = Library(memory: memory, enginePath: _built);
    await library.refresh([music]);
    final added = library.tracks.single.added;

    final mount = File('$music/альбом/a.wav').readAsBytesSync();
    File('$music/альбом/a.wav').deleteSync();
    await library.refresh([music]);
    expect(library.tracks, isEmpty);

    File('$music/альбом/a.wav').writeAsBytesSync(mount);
    await library.refresh([music]);
    expect(library.tracks.single.added, added);
    dir.deleteSync(recursive: true);
  }, skip: skip);

  test('плоская папка, диск отключён, в точке монтирования свой файл — треки диска ждут', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-flat-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final music = '${dir.path}/music';
    _wav('$music/a1.wav', 1);
    _wav('$music/a2.wav', 1);
    final library = Library(memory: File('${dir.path}/l.json'), enginePath: _built);
    await library.refresh([music]);
    final added = library.tracks.first.added;
    final disk = {for (final n in ['a1', 'a2']) n: File('$music/$n.wav').readAsBytesSync()};
    for (final n in disk.keys) {
      File('$music/$n.wav').deleteSync();
    }
    _wav('$music/свой.wav', 1);
    await library.refresh([music]);
    expect(library.tracks.map((t) => t.title), ['свой']);

    disk.forEach((n, bytes) => File('$music/$n.wav').writeAsBytesSync(bytes));
    await library.refresh([music]);
    final back = {for (final t in library.tracks) t.title: t};
    expect(back['a1']!.added, added);
    expect(back['a2']!.added, added);
  }, skip: skip);

  test('библиотека совпадает с обычным JSON на границах буфера и Unicode', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-json-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final memory = File('${dir.path}/library.json');
    final titles = [
      '',
      'Музыка 🎧 "Live"\n\\\t\r',
      String.fromCharCodes(List.generate(32, (i) => i)),
      '\u007f\u0080\u07ff\u0800\ud7ff\ue000\uffff\u{10000}\u{10ffff}',
      'до\ud800после\udfff',
      for (final n in [21844, 21845, 65537]) '雨' * n,
    ];
    final random = math.Random(14);
    final rows = [
      for (var i = 0; i < 1200; i++)
        {
          ...Track(
            path: '/музыка/$i.flac',
            modified: i == 0 ? 0x7fffffffffffffff : 1700000000000 + i,
            size: i,
            info: TrackInfo(
              title: i < titles.length ? titles[i] : titles[1],
              artist: String.fromCharCodes(List.generate(24, (_) => random.nextInt(0x110000))),
              seconds: 123.45,
              hasCover: i.isOdd,
            ),
            measuredDb: -0.75,
            added: -i,
            gone: i > 1190 ? i : null,
          ).toJson(),
          if (i == 42) 'writeLater': true,
          if (i > 1190) 'away': true,
        },
    ];
    final expected = jsonEncode(rows);
    memory.writeAsStringSync(expected);
    final library = Library(memory: memory, enginePath: _built)..load();
    await library.save();
    expect(memory.readAsStringSync(), expected);
    expect(library.tracks, hasLength(1191));
    expect(library.waiting, hasLength(9));
  });

  test('испорченная запись стоит только её, файл отложен', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-bad-one-');
    final memory = File('${dir.path}/library.json');
    final good = Track(path: '/m/a.wav', modified: 1, size: 2, info: const TrackInfo(seconds: 1));
    memory.writeAsStringSync(jsonEncode([good.toJson(), 7]));
    final library = Library(memory: memory, enginePath: _built)..load();
    expect(library.tracks.map((t) => t.path), ['/m/a.wav']);
    expect(File('${memory.path}.broken').existsSync(), isTrue);
    dir.deleteSync(recursive: true);
  });

  test('library.json испорчен целиком — берётся копия с прошлого чтения', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-kept-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final memory = File('${dir.path}/library.json');
    final good = Track(path: '/m/a.wav', modified: 1, size: 2, info: const TrackInfo(seconds: 1));
    memory.writeAsStringSync(jsonEncode([good.toJson()]));
    Library(memory: memory, enginePath: _built).load();
    // Обрезан посреди записи
    memory.writeAsStringSync(memory.readAsStringSync().substring(0, 10));
    final library = Library(memory: memory, enginePath: _built)..load();
    expect(library.tracks.map((t) => t.path), ['/m/a.wav']);
    expect(File('${memory.path}.broken').readAsStringSync().length, 10);
  });

  test('испорченная память — просто пустая библиотека', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-bad-');
    final memory = File('${dir.path}/library.json')..writeAsStringSync('{не json');
    final library = Library(memory: memory, enginePath: _built)..load();
    expect(library.tracks, isEmpty);
    dir.deleteSync(recursive: true);
  });

  test('новый файл во вложенной папке замечается сам', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-watch-');
    Directory('${dir.path}/альбом').createSync();
    var changes = 0;
    final watch = FolderWatch(() => changes++, settle: const Duration(milliseconds: 100))
      ..follow([dir.path, '${dir.path}/альбом']);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    // Копирование кусками — одно изменение после паузы, а не по каждому куску
    for (var i = 0; i < 3; i++) {
      File('${dir.path}/альбом/новый.flac').writeAsStringSync('$i', mode: FileMode.append);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(changes, 1);
    watch.dispose();
    dir.deleteSync(recursive: true);
  });

  test('имя не в UTF-8 в папке — слежка падает и поднимается, плеер жив', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-utf8-');
    addTearDown(() => dir.deleteSync(recursive: true));
    var changes = 0;
    final watch = FolderWatch(() => changes++, settle: const Duration(milliseconds: 100))..follow([dir.path]);
    addTearDown(watch.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    // Имя байтами: 0xFF в UTF-8 не бывает, Dart такого имени не напишет
    final bad = Process.runSync('sh', ['-c', 'touch "\$1/bad\$(printf "\\377").flac"', 'sh', dir.path]);
    expect(bad.exitCode, 0);
    await Future<void>.delayed(const Duration(milliseconds: 800));
    final after = changes;
    expect(after, greaterThan(0));
    // Слежка поднялась заново и видит новое
    File('${dir.path}/новый.flac').writeAsStringSync('1');
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(changes, greaterThan(after));
  });

  test('извлечённый том вернулся в ту же точку монтирования — слежка находит его по пропавшему файлу', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-remount-');
    addTearDown(() => dir.deleteSync(recursive: true));
    var changes = 0;
    final watch = FolderWatch(
      () => changes++,
      settle: const Duration(milliseconds: 50),
      lookFor: const Duration(milliseconds: 50),
    )..follow([dir.path], missing: ['${dir.path}/a.flac']);
    addTearDown(watch.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final before = changes;
    File('${dir.path}/a.flac').writeAsStringSync('1');
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(changes, greaterThan(before));
    expect(watch.polling, isFalse);
  });

  test('скрытые файлы — не треки: корзина Android, ._ от macOS', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-hidden-');
    addTearDown(() => dir.deleteSync(recursive: true));
    _wav('${dir.path}/a.wav', 1);
    _wav('${dir.path}/.trashed-1767225600-b.wav', 1);
    _wav('${dir.path}/._a.wav', 1);
    final library = Library(memory: File('${dir.path}/l.json'), enginePath: _built);
    await library.refresh([dir.path]);
    expect(library.tracks.map((t) => t.title), ['a']);
  }, skip: skip);

  test('обход запоминает папки, включая вложенные', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-dirs2-');
    Directory('${dir.path}/a/b').createSync(recursive: true);
    final library = Library(memory: File('${dir.path}/l.json'), enginePath: _built);
    await library.refresh([dir.path]);
    expect(library.folders.toSet(), {dir.path, '${dir.path}/a', '${dir.path}/a/b'});
    dir.deleteSync(recursive: true);
  });

  test('без поправки в теге — замер в фоне, запоминается', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-measure-');
    final music = '${dir.path}/music';
    _wav('$music/тихий.wav', 1, level: 0.1);
    final memory = File('${dir.path}/l.json');
    final library = Library(memory: memory, enginePath: _built);
    await library.refresh([music]);
    expect(library.tracks.single.gainDb, isNull);
    final told = <Track>[];
    library.onMeasured = told.add;
    expect(await library.measureMissing(), 1);
    // −20 дБ при 8000 Гц: до −18 поднять на 2
    expect(library.tracks.single.gainDb, closeTo(2.0, 0.2));
    expect(told.single.measuredDb, library.tracks.single.measuredDb, reason: 'играющий узнаёт сразу');
    // Второй раз не меряется
    expect(await library.measureNow(library.tracks.single.path), isFalse);
    // «Перечитать теги всех файлов»: перечитан, замер прежний — файл не менялся
    final measured = library.tracks.single.measuredDb;
    expect(await library.refresh([music], all: true), 1);
    expect(library.tracks.single.measuredDb, measured);
    final again = Library(memory: memory, enginePath: _built)..load();
    expect(again.tracks.single.measuredDb, closeTo(2.0, 0.2));
    expect(await again.measureMissing(), 0);
    dir.deleteSync(recursive: true);
  }, skip: skip);

  test('замер прежней памяти (к −14) не годится — мерится заново', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-old-');
    final memory = File('${dir.path}/l.json')
      ..writeAsStringSync(
        jsonEncode([
          {'path': '/m/a.ogg', 'modified': 1, 'size': 2, 'measuredDb': 6.0},
        ]),
      );
    final library = Library(memory: memory, enginePath: _built)..load();
    expect(library.tracks.single.measuredDb, isNull);
    dir.deleteSync(recursive: true);
  });

  test('FLAC без поправки: замер пишется в сам файл', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-flac-');
    final music = Directory('${dir.path}/music')..createSync();
    final flac = '${music.path}/тон.flac';
    final made = Process.runSync('ffmpeg', [
      '-v',
      'error',
      '-y',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=1000:duration=3',
      '-ac',
      '2',
      flac,
    ]);
    if (made.exitCode != 0) {
      markTestSkipped('нет ffmpeg');
      return;
    }
    // Файл «давно лежит»: только что изменённый плеер не трогает
    File(flac).setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 1)));
    final library = Library(memory: File('${dir.path}/l.json'), enginePath: _built);
    await library.refresh([music.path]);
    expect(await library.measureMissing(), 1);
    final track = library.tracks.single;
    expect(track.info.gainDb, isNotNull, reason: 'поправка в теге');
    expect(track.measuredDb, track.info.gainDb);
    final engine = Engine.open(_built)!;
    expect(engine.info(flac)!.gainDb, track.info.gainDb);
    // Следующий обход видит файл тем же — ничего не перечитывает
    expect(await library.refresh([music.path]), 0);
    dir.deleteSync(recursive: true);
  }, skip: skip);

  test('запись тега, отложенная из-за свежего файла, дописывается после перезапуска', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-later-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final music = Directory('${dir.path}/music')..createSync();
    final flac = '${music.path}/тон.flac';
    final made = Process.runSync('ffmpeg', [
      '-v', 'error', '-y', '-f', 'lavfi', '-i', 'sine=frequency=1000:duration=3', '-ac', '2', flac, //
    ]);
    if (made.exitCode != 0) {
      markTestSkipped('нет ffmpeg');
      return;
    }
    final memory = File('${dir.path}/l.json');
    final first = Library(memory: memory, enginePath: _built);
    await first.refresh([music.path]);
    expect(await first.measureMissing(), 1);
    final engine = Engine.open(_built)!;
    expect(engine.info(flac)!.gainDb, isNull, reason: 'файл только что менялся — тег отложен');
    await first.save();
    // Файл улёгся (ждать 10 с незачем): та же запись в памяти, время файла — давнее
    File(flac).setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 1)));
    final saved = (jsonDecode(memory.readAsStringSync()) as List).cast<Map<String, Object?>>();
    expect(saved.single['writeLater'], isTrue);
    saved.single['modified'] = File(flac).lastModifiedSync().millisecondsSinceEpoch;
    memory.writeAsStringSync(jsonEncode(saved));
    final second = Library(memory: memory, enginePath: _built)..load();
    await second.refresh([music.path]);
    expect(second.tracks.single.measuredDb, isNotNull, reason: 'замер из памяти, не новый');
    await second.measureMissing();
    expect(engine.info(flac)!.gainDb, second.tracks.single.measuredDb);
  }, skip: skip);

  test('чужой тег перемеряется: расходится — переписан, совпадает — файл не тронут', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-retag-');
    final music = Directory('${dir.path}/music')..createSync();
    final flac = '${music.path}/тон.flac';
    final made = Process.runSync('ffmpeg', [
      '-v',
      'error',
      '-y',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=1000:duration=3',
      '-ac',
      '2',
      '-metadata',
      'REPLAYGAIN_TRACK_GAIN=+9.00 dB',
      flac,
    ]);
    if (made.exitCode != 0) {
      markTestSkipped('нет ffmpeg');
      return;
    }
    File(flac).setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 1)));
    final engine = Engine.open(_built)!;
    final right = engine.gainDb(engine.measure(flac)!);
    final library = Library(memory: File('${dir.path}/l.json'), enginePath: _built);
    await library.refresh([music.path]);
    expect(library.tracks.single.gainDb, tagGainCeilingDb, reason: 'до замера — тег, не выше потолка');
    expect(await library.measureMissing(), 1);
    expect(engine.info(flac)!.gainDb, right);
    expect(library.tracks.single.gainDb, right);

    // Тег уже верный: замер есть, файл не переписывается
    final stamp = File(flac).lastModifiedSync();
    final fresh = Library(memory: File('${dir.path}/l2.json'), enginePath: _built);
    await fresh.refresh([music.path]);
    expect(await fresh.measureMissing(), 1);
    expect(File(flac).lastModifiedSync(), stamp);
    expect(fresh.tracks.single.measuredDb, right);
    dir.deleteSync(recursive: true);
  }, skip: skip);

  test('файл заменён с тем же временем, но другого размера — обход его перечитывает', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-samemtime-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final music = '${dir.path}/music';
    _wav('$music/a.wav', 1);
    final stamp = File('$music/a.wav').lastModifiedSync();
    final library = Library(memory: File('${dir.path}/l.json'), enginePath: _built);
    await library.refresh([music]);
    // rsync -t, mv поверх: содержимое другое, время то же
    _wav('$music/a.wav', 2);
    File('$music/a.wav').setLastModifiedSync(stamp);
    expect(await library.refresh([music]), 1);
    expect(library.tracks.single.info.seconds, closeTo(2, 0.01));
  }, skip: skip);

  test('пропавший из живой папки помнится до 90 дней, потом забывается', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-keepgone-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final music = '${dir.path}/music';
    _wav('$music/есть.wav', 1);
    final now = DateTime.now().millisecondsSinceEpoch;
    final day = const Duration(days: 1).inMilliseconds;
    Map<String, Object?> away(String name, int gone) =>
        {'path': '$music/$name.wav', 'modified': 1, 'size': 2, 'title': name, 'away': true, 'gone': gone};
    final memory = File('${dir.path}/l.json')
      ..writeAsStringSync(jsonEncode([away('свежий', now - 89 * day), away('старый', now - 91 * day)]));
    final library = Library(memory: memory, enginePath: _built)..load();
    await library.refresh([music]);
    await library.save();
    final kept = [
      for (final j in jsonDecode(memory.readAsStringSync()) as List)
        if ((j as Map)['away'] == true) j['title'],
    ];
    expect(kept, ['свежий']);
  }, skip: skip);

  test('копия правки тегов моложе часа живая — обход её не трогает, брошенную старше часа убирает', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-tmpkeep-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final music = '${dir.path}/music';
    _wav('$music/a.wav', 1);
    final live = File('$music/.pereliv-tmp-1-0')..writeAsStringSync('идёт запись');
    final left = File('$music/.pereliv-tmp-1-1')..writeAsStringSync('брошена');
    left.setLastModifiedSync(DateTime.now().subtract(const Duration(minutes: 61)));
    live.setLastModifiedSync(DateTime.now().subtract(const Duration(minutes: 59)));
    await Library(memory: File('${dir.path}/l.json'), enginePath: _built).refresh([music]);
    expect(live.existsSync(), isTrue);
    expect(left.existsSync(), isFalse);
  }, skip: skip);

  test('тег расходится с замером на 0,4 дБ — файл не трогается, на 0,6 — переписан', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-tolerance-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final music = Directory('${dir.path}/music')..createSync();
    final engine = Engine.open(_built)!;
    for (final (name, off, kept) in [('близко', 0.4, true), ('далеко', 0.6, false)]) {
      final flac = '${music.path}/$name.flac';
      final made = Process.runSync('ffmpeg', ['-v', 'error', '-y', '-f', 'lavfi', '-i', 'sine=d=3', '-ac', '2', flac]);
      if (made.exitCode != 0) {
        markTestSkipped('нет ffmpeg');
        return;
      }
      final right = engine.gainDb(engine.measure(flac)!);
      File(flac).setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 1)));
      expect(engine.writeGain(flac, right + off), GainWrite.written);
      File(flac).setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 1)));
      final stamp = File(flac).lastModifiedSync();
      final library = Library(memory: File('${dir.path}/$name.json'), enginePath: _built);
      await library.refresh([music.path]);
      await library.measureMissing();
      expect(File(flac).lastModifiedSync() == stamp, kept, reason: '$name: $off дБ');
      File(flac).deleteSync();
    }
  }, skip: skip);

  test('чужой тег +60 дБ — не громче потолка, свой замер как есть', () {
    Track of({double? tag, double? own}) => Track(
      path: '/m/a.wav',
      modified: 1,
      size: 2,
      info: TrackInfo(gainDb: tag),
      measuredDb: own,
    );
    expect(of(tag: 60).gainDb, tagGainCeilingDb);
    expect(of(tag: -9).gainDb, -9);
    expect(of(tag: 60, own: 8).gainDb, 8);
  });

  test('при нескольких сохранениях подряд на диске остаются последние данные', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-save-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final memory = File('${dir.path}/library.json');
    final track = Track(path: '/a', modified: 1, size: 2, info: const TrackInfo(title: 'Один'), measuredDb: 3);
    memory.writeAsStringSync(jsonEncode([track, {...track.toJson(), 'path': '/диск/b', 'away': true}]));
    final library = Library(memory: memory, enginePath: _built)..load();
    final first = library.save();
    library.moved('/a', '/c');
    final next = library.save();
    library.moved('/c', '/d');
    library.forgetGains();
    expect(library.pendingSave, same(first));
    await Future.wait([first, next]);
    expect(library.pendingSave, isNull);
    final restored = Library(memory: memory, enginePath: _built)..load();
    expect(restored.tracks.single.path, '/d');
    expect(restored.tracks.single.measuredDb, isNull);
    expect(restored.waiting, ['/диск/b']);
    expect(File('${memory.path}.tmp').existsSync(), isFalse);
  });

  test('проход без новых замеров не переписывает библиотеку', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-unchanged-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final memory = File('${dir.path}/library.json');
    final track = Track(path: '/a', modified: 1, size: 2, info: const TrackInfo(), measuredDb: 0);
    memory.writeAsStringSync(jsonEncode([track]));
    final library = Library(memory: memory, enginePath: _built)..load();
    memory.setLastModifiedSync(DateTime(2020));
    final stamp = memory.lastModifiedSync();
    expect(await library.measureMissing(), 0);
    expect(memory.lastModifiedSync(), stamp);
  });

  test('сбой фоновой записи оставляет старую библиотеку, следующий проход повторяет запись', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-retry-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final memory = File('${dir.path}/library.json');
    final track = Track(path: '/a', modified: 1, size: 2, info: const TrackInfo(), measuredDb: 0);
    final original = jsonEncode([track]);
    memory.writeAsStringSync(original);
    final library = Library(memory: memory, enginePath: _built)..load();
    library.moved('/a', '/c');
    final blocked = Directory('${memory.path}.tmp')..createSync();
    await library.save();
    expect(memory.readAsStringSync(), original);
    expect(library.pendingSave, isNull);
    blocked.deleteSync();
    await library.measureMissing();
    expect((jsonDecode(memory.readAsStringSync()) as List).single['path'], '/c');
  });

  test('переименованный файл уносит дату и замер', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-moved-');
    final memory = File('${dir.path}/library.json');
    final good = Track(path: '/m/a.wav', modified: 1, size: 2, info: const TrackInfo(), measuredDb: 3.8, added: 1000);
    memory.writeAsStringSync(jsonEncode([good.toJson()]));
    final library = Library(memory: memory, enginePath: _built)..load();
    library.moved('/m/a.wav', '/m/b.wav');
    final moved = library.tracks.single;
    expect((moved.path, moved.measuredDb, moved.added), ('/m/b.wav', 3.8, 1000));
    dir.deleteSync(recursive: true);
  });

  test('папка с именем не в UTF-8 не роняет обход', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-cp1251-');
    final music = '${dir.path}/music';
    _wav('$music/a.wav', 1);
    expect(Process.runSync('bash', ['-c', r'''mkdir -p "$1/$(printf '\xcf\xe5\xf1')"''', '_', music]).exitCode, 0);
    final library = Library(memory: File('${dir.path}/library.json'), enginePath: _built);
    await library.refresh([music]);
    expect(library.tracks, hasLength(1));
    dir.deleteSync(recursive: true);
  }, skip: skip);

  test('папка музыки: дом и файл не в UTF-8 — запасная, не падение', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-xdg-');
    final dirs = File('${dir.path}/user-dirs.dirs')..writeAsStringSync('XDG_MUSIC_DIR="\$HOME/"\n');
    final env = {'HOME': '/h', 'XDG_CONFIG_HOME': dir.path};
    expect(defaultMusicFolder(environment: env), '/h/Music');
    dirs.writeAsBytesSync([0xcf, 0xe5, 10, ...utf8.encode('XDG_MUSIC_DIR="/h/М"\n')]);
    expect(defaultMusicFolder(environment: env), '/h/М');
    dir.deleteSync(recursive: true);
  });

  test('FIFO с именем трека не встаёт в обходе', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-fifo-');
    final music = '${dir.path}/music';
    _wav('$music/a.wav', 1);
    expect(Process.runSync('mkfifo', ['$music/b.flac']).exitCode, 0);
    final library = Library(memory: File('${dir.path}/library.json'), enginePath: _built);
    await library.refresh([music]).timeout(const Duration(seconds: 5));
    expect(library.tracks, hasLength(1));
    dir.deleteSync(recursive: true);
  }, skip: skip);

  test('поправка Infinity в памяти — как незамеренный', () {
    final track = Track.fromJson({'path': '/a', 'modified': 1, 'size': 2, 'ownGainDb': double.infinity});
    expect(track.measuredDb, isNull);
  });

  test('«перечитать все»: файл без прав на миг остаётся в библиотеке с прежними данными', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-reread-');
    final music = '${dir.path}/music';
    _wav('$music/a.wav', 1);
    final library = Library(memory: File('${dir.path}/l.json'), enginePath: _built);
    await library.refresh([music]);
    final added = library.tracks.single.addedAt;
    Process.runSync('chmod', ['000', '$music/a.wav']);
    await library.refresh([music], all: true);
    Process.runSync('chmod', ['644', '$music/a.wav']);
    expect(library.tracks.single.addedAt, added);
    expect(library.unreadable, isEmpty);
    dir.deleteSync(recursive: true);
  }, skip: skip);

  test('настоящий знак U+FFFD в имени — не «имя не в UTF-8»', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-fffd-');
    final music = '${dir.path}/music';
    _wav('$music/a\uFFFDb.wav', 1);
    final library = Library(memory: File('${dir.path}/l.json'), enginePath: _built);
    await library.refresh([music]);
    expect(library.tracks.map((t) => fileName(t.path)), ['a\uFFFDb.wav']);
    expect(library.unreadable, isEmpty);
    dir.deleteSync(recursive: true);
  }, skip: skip);

  test('дата добавления из будущего (обход при убежавших часах) прижимается к сегодня', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-added-');
    final music = '${dir.path}/music';
    _wav('$music/a.wav', 1);
    final memory = File('${dir.path}/l.json');
    final first = Library(memory: memory, enginePath: _built);
    await first.refresh([music]);
    final t = first.tracks.single;
    final later = DateTime(2099).millisecondsSinceEpoch;
    memory.writeAsStringSync(jsonEncode([{...t.toJson(), 'added': later}]));
    final again = Library(memory: memory, enginePath: _built)..load();
    expect(again.tracks.single.addedAt, later);
    await again.refresh([music]);
    expect(again.tracks.single.addedAt, lessThanOrEqualTo(DateTime.now().millisecondsSinceEpoch));
    dir.deleteSync(recursive: true);
  }, skip: skip);

  test('корзина и другие скрытые папки — не библиотека; ссылка выше — тоже', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-hidden-');
    final music = '${dir.path}/music';
    _wav('$music/a.wav', 1);
    _wav('$music/.Trash-1000/files/b.wav', 1);
    _wav('$music/\$RECYCLE.BIN/S-1-5/\$R0Q2X.wav', 1);
    _wav('$music/System Volume Information/d.wav', 1);
    _wav('${dir.path}/чужое/c.wav', 1);
    Link('$music/up').createSync(dir.path);
    final library = Library(memory: File('${dir.path}/l.json'), enginePath: _built);
    await library.refresh([music]);
    expect(library.tracks.map((t) => t.title), ['a']);
    dir.deleteSync(recursive: true);
  }, skip: skip);

  test('папка и ссылка на неё: путь — настоящий, как бы ни лежали в каталоге', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-link-');
    final music = '${dir.path}/music';
    _wav('$music/z-album/a.wav', 1);
    Link('$music/a-best').createSync('$music/z-album');
    final library = Library(memory: File('${dir.path}/l.json'), enginePath: _built);
    await library.refresh([music]);
    expect(library.tracks.single.path, '$music/z-album/a.wav');
    dir.deleteSync(recursive: true);
  }, skip: skip);

  test('нечитаемая подпапка: треки ждут, папка названа', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-eacces-');
    final music = '${dir.path}/music';
    _wav('$music/a.wav', 1);
    _wav('$music/закрыта/b.wav', 1);
    final library = Library(memory: File('${dir.path}/l.json'), enginePath: _built);
    await library.refresh([music]);
    Process.runSync('chmod', ['000', '$music/закрыта']);
    await library.refresh([music]);
    expect(library.unreadable, contains('$music/закрыта'));
    Process.runSync('chmod', ['755', '$music/закрыта']);
    await library.refresh([music]);
    expect(library.tracks, hasLength(2));
    dir.deleteSync(recursive: true);
  }, skip: skip);

  test('файл без тегов: исполнитель и название из имени', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-name-');
    final music = '${dir.path}/music';
    _wav('$music/Кино - Группа крови.wav', 1);
    final library = Library(memory: File('${dir.path}/l.json'), enginePath: _built);
    await library.refresh([music]);
    final t = library.tracks.single;
    expect((t.info.artist, t.title), ('Кино', 'Группа крови'));
    dir.deleteSync(recursive: true);
  }, skip: skip);
}
