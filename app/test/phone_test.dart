import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/engine.dart';
import 'package:pereliv/library.dart';
import 'package:pereliv/phone.dart';
import 'package:pereliv/playback.dart';

import 'playback_test.dart' show FakeSound;

void main() {
  late Directory dir;
  late Playback playback;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('pereliv-phone-');
    playback = Playback(sound: FakeSound(), memory: File('${dir.path}/state.json'))
      ..setLibrary([Track(path: '/m/a.flac', modified: 0, size: 0, info: TrackInfo(title: 'a'))]);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  /// Что карточка получала: путь обложки или null — без неё. Время поддельное: под нагрузкой настоящее опаздывало.
  List<String?> shown(Duration artTakes) {
    final seen = <String?>[];
    fakeAsync((time) {
      final media = PhoneMedia(playback, (t) => Future.delayed(artTakes, () => '/art/${t.title}.jpg'));
      media.mediaItem.where((m) => m != null).listen((m) => seen.add(m!.artUri?.path));
      playback.playAt(0);
      time.elapse(artTakes + PhoneMedia.artWait + const Duration(milliseconds: 100));
    });
    return seen;
  }

  test('карточка: обложка быстро — одним разом, без «пустой» перед ней', () {
    // Пустая следом за ней порой приходила позже и стирала обложку
    expect(shown(const Duration(milliseconds: 10)), ['/art/a.jpg']);
  });

  test('карточка: обложка долго — сначала название, потом она', () {
    expect(shown(PhoneMedia.artWait * 2), [null, '/art/a.jpg']);
  });
}
