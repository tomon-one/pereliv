import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/engine.dart';

/// Движок, собранный `tool/build_engine.sh linux`.
const _built = 'linux/engine/${Engine.fileName}';

/// WAV: стерео, f32, синус 1 кГц с амплитудой [level].
File _sine(Directory dir, {required int rate, required double seconds, required double level}) {
  final frames = (rate * seconds).round();
  final data = ByteData(frames * 8);
  for (var i = 0; i < frames; i++) {
    final v = level * math.sin(2 * math.pi * 1000 * i / rate);
    data.setFloat32(i * 8, v, Endian.little);
    data.setFloat32(i * 8 + 4, v, Endian.little);
  }
  final head = ByteData(44);
  void tag(int at, String s) {
    for (var i = 0; i < 4; i++) {
      head.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  head.setUint32(4, 36 + frames * 8, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  head.setUint32(16, 16, Endian.little);
  head.setUint16(20, 3, Endian.little);
  head.setUint16(22, 2, Endian.little);
  head.setUint32(24, rate, Endian.little);
  head.setUint32(28, rate * 8, Endian.little);
  head.setUint16(32, 8, Endian.little);
  head.setUint16(34, 32, Endian.little);
  tag(36, 'data');
  head.setUint32(40, frames * 8, Endian.little);
  final file = File('${dir.path}/sine.wav');
  file.writeAsBytesSync([...head.buffer.asUint8List(), ...data.buffer.asUint8List()]);
  return file;
}

void main() {
  final engine = File(_built).existsSync() ? Engine.open(_built) : null;
  final skip = engine == null ? 'движок не собран: tool/build_engine.sh linux' : false;
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('pereliv-engine-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('теги: длина есть, обложки и названия нет', () {
    final file = _sine(dir, rate: 48000, seconds: 2, level: 0.1);
    final info = engine!.info(file.path)!;
    expect(info.seconds, closeTo(2.0, 1e-6));
    expect(info.title, isNull);
    expect(info.hasCover, isFalse);
    expect(engine.cover(file.path), isNull);
  }, skip: skip);

  test('замер громкости и поправка — по правилу движка', () {
    // −20 дБ в обоих каналах — −20 LUFS (EBU Tech 3341)
    final file = _sine(dir, rate: 48000, seconds: 3, level: 0.1);
    final m = engine!.measure(file.path)!;
    expect(m.lufs, closeTo(-20.0, 0.1));
    expect(m.peakDb, closeTo(-20.0, 0.2));
    // До −18 поднять на 2; запаса в −1 дБ до предела хватает
    expect(engine.gainDb(m), 2.0);
  }, skip: skip);

  test('обложки — из одного фонового потока, те же байты', () async {
    final flac = '${dir.path}/с обложкой.flac';
    final png = '${dir.path}/красная.png';
    final picture = Process.runSync('ffmpeg', [
      '-v',
      'error',
      '-y',
      '-f',
      'lavfi',
      '-i',
      'color=c=red:s=16x16',
      '-frames:v',
      '1',
      png,
    ]);
    final made = Process.runSync('ffmpeg', [
      '-v',
      'error',
      '-y',
      '-f',
      'lavfi',
      '-i',
      'sine=duration=1',
      '-i',
      png,
      '-map',
      '0',
      '-map',
      '1',
      '-c:v',
      'copy',
      '-disposition:v',
      'attached_pic',
      flac,
    ]);
    if (picture.exitCode != 0 || made.exitCode != 0) {
      markTestSkipped('нет ffmpeg');
      return;
    }
    final reader = CoverReader(_built);
    final plain = _sine(dir, rate: 8000, seconds: 1, level: 0.1);
    final both = await Future.wait([reader.cover(flac), reader.cover(plain.path), reader.cover('${dir.path}/нет')]);
    expect(both[0], engine!.cover(flac));
    expect(both[0], isNotEmpty);
    expect(both[1], isNull);
    expect(both[2], isNull);
  }, skip: skip);

  test('миниатюры: ужимаются один раз, лежат на диске, «нет обложки» помнится, лишние убираются', () async {
    final flac = '${dir.path}/big.flac';
    final png = '${dir.path}/big.png';
    final picture = Process.runSync('ffmpeg', [
      '-v',
      'error',
      '-y',
      '-f',
      'lavfi',
      '-i',
      'color=c=blue:s=1600x1600',
      '-frames:v',
      '1',
      png,
    ]);
    final made = Process.runSync('ffmpeg', [
      '-v',
      'error',
      '-y',
      '-f',
      'lavfi',
      '-i',
      'sine=duration=1',
      '-i',
      png,
      '-map',
      '0',
      '-map',
      '1',
      '-c:v',
      'copy',
      '-disposition:v',
      'attached_pic',
      flac,
    ]);
    if (picture.exitCode != 0 || made.exitCode != 0) {
      markTestSkipped('нет ffmpeg');
      return;
    }
    final thumbs = Directory('${dir.path}/thumbs');
    final reader = CoverReader(_built, thumbs);
    final plain = _sine(dir, rate: 8000, seconds: 1, level: 0.1);
    final small = await reader.thumb(flac);
    expect(small, isNotNull);
    expect(small!.length, lessThan(engine!.cover(flac)!.length));
    expect(await reader.thumb(plain.path), isNull);
    expect(await reader.thumb('${dir.path}/нет'), isNull);
    // Ужатая и «нет обложки» — на диске; пропавший файл не запоминается
    expect(thumbs.listSync().length, 2);
    // Второй раз — с диска, тот же JPEG
    expect(await CoverReader(_built, thumbs).thumb(flac), small);
    // Оборванная запись (пустой файл после отключения питания) — ужимается заново, а не «обложки нет»
    final saved = thumbs.listSync().whereType<File>().firstWhere((f) => f.lengthSync() == small.length);
    saved.writeAsBytesSync(const []);
    expect(await CoverReader(_built, thumbs).thumb(flac), small);
    // Трек ждёт отключённый диск — его запись остаётся
    await reader.warm([flac], waiting: [plain.path]);
    expect(thumbs.listSync().length, 2);
    // Прогрев по списку без «без обложки» — её запись уходит
    await reader.warm([flac]);
    expect(thumbs.listSync().length, 1);
    // Лимит: готовим только первую — вторая остаётся без записи, а уборка её не трогает
    await reader.warm([flac, plain.path], limit: 1);
    expect(thumbs.listSync().length, 1);
    expect(await reader.thumb(plain.path), isNull);
    expect(thumbs.listSync().length, 2);

    // У строки и плитки по одному размеру на диске. Повторный запуск и изменение ширины.
    final tile = await reader.sized(flac, 160);
    final row = await reader.sized(flac, 36);
    expect(tile, engine.prepareCover(small, side: 160));
    expect(row, engine.prepareCover(small, side: 36));
    final next = CoverReader(_built, thumbs);
    expect(await next.sized(flac, 160), tile);
    expect(await next.sized(flac, 180), engine.prepareCover(small, side: 180));
    expect(await next.sized(flac, 36), row);
    await next.warm([flac, plain.path]);
    expect(thumbs.listSync().length, 4);
    await next.warm([plain.path]);
    expect(thumbs.listSync().length, 1);
    await next.warm([flac], gridSide: () => 180);
    expect(thumbs.listSync().single.path, endsWith('.tile'));
    final prepared = await next.sized(flac, 180);
    expect(prepared, engine.prepareCover(engine.cover(flac)!, side: 180));
    (thumbs.listSync().single as File).writeAsBytesSync([0, 180, 0]);
    expect(await next.sized(flac, 180), prepared);
  }, skip: skip);

  test(
    'обложка из папки альбома: в файле нет — Cover.png папки; без разрешения — нет; положили позже — видна',
    () async {
      final album = Directory('${dir.path}/альбом')..createSync();
      final track = _sine(album, rate: 8000, seconds: 1, level: 0.1).path;
      final thumbs = Directory('${dir.path}/thumbs-папки');
      final reader = CoverReader(_built, thumbs);
      // Картинки ещё нет: «обложки нет» запомнилось
      expect(await reader.thumb(track, folder: true), isNull);
      final png = '${album.path}/Cover.PNG';
      if (Process.runSync('ffmpeg', [
            '-v',
            'error',
            '-y',
            '-f',
            'lavfi',
            '-i',
            'color=c=red:s=64x64',
            '-frames:v',
            '1',
            png,
          ]).exitCode !=
          0) {
        markTestSkipped('нет ffmpeg');
        return;
      }
      expect(await reader.cover(track, folder: true), File(png).readAsBytesSync());
      expect(await reader.cover(track), isNull);
      // Положили позже — прежнее «нет» не мешает
      expect(await reader.thumb(track, folder: true), isNotNull);
      expect(await reader.thumb(track), isNull);
      final second = File(track).copySync('${album.path}/второй.wav');
      await reader.thumb(second.path, folder: true);
      // Прогрев плейлиста сохраняет кэш всего альбома, убирает прежнюю запись без картинки.
      Future<void> warm() => reader.warm([track], waiting: [second.path], albumDirs: {album.path});
      await warm();
      expect(thumbs.listSync(), hasLength(2));
      second.writeAsBytesSync([0], mode: FileMode.append);
      await warm();
      expect(thumbs.listSync(), hasLength(1));
      expect(await reader.thumb(track, folder: true), isNotNull);
      expect(thumbs.listSync(), hasLength(1));
    },
    skip: skip,
  );

  test('огромная обложка, которую движок не ужал, не показывается ни миниатюрой, ни крупно', () async {
    final album = Directory('${dir.path}/огромная')..createSync();
    final track = _sine(album, rate: 8000, seconds: 1, level: 0.1).path;
    // Заголовок прогрессивного JPEG 9000×9000: файл крошечный, расшифровка — сотни мегабайт
    File('${album.path}/cover.jpg').writeAsBytesSync([
      0xFF, 0xD8, 0xFF, 0xC2, 0x00, 0x11, 0x08, 0x23, 0x28, 0x23, 0x28, 0x03, //
      0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01, 0xFF, 0xD9,
    ]);
    final reader = CoverReader(_built, Directory('${dir.path}/thumbs-огромная'));
    expect(await reader.thumb(track, folder: true), isNull);
    expect(await reader.cover(track, folder: true), isNull);
  }, skip: skip);

  test('телефон: правленая копия — «в сторону», оригинал не тронут', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-aside-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = _sine(dir, rate: 8000, seconds: 1, level: 0.1);
    final before = file.readAsBytesSync();
    final aside = Directory('${dir.path}/aside')..createSync();
    final engine = Engine.open(_built)!;
    engine.tagsAside(aside.path);
    addTearDown(() => engine.tagsAside(null));
    expect(engine.writeTags(file.path, title: 'Тон'), GainWrite.written);
    expect(file.readAsBytesSync(), before);
    expect(engine.info('${aside.path}/sine.wav.pereliv-tmp')?.title, 'Тон');
  });

  test('нечитаемый файл — null и понятная причина', () {
    final bad = File('${dir.path}/bad.flac')..writeAsStringSync('не звук');
    expect(engine!.info(bad.path), isNull);
    expect(engine.lastError(), isNotEmpty);
    expect(engine.info('${dir.path}/нет.flac'), isNull);
    expect(engine.lastError(), contains('не открылся'));
  }, skip: skip);

  test('движок не открылся — причина загрузчика сохраняется, а не «не найден»', () {
    expect(Engine.open('/нет/такого/libpereliv_engine.so'), isNull);
    expect(Engine.openError, contains('/нет/такого'));
  });
}
