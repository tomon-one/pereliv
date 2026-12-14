import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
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

  const pause = AndroidAudioFocus.lossTransient;
  const duck = AndroidAudioFocus.lossTransientCanDuck;
  test('Android: игра началась до службы, голосовое, запись и отключение наушников', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('com.ryanheise.android_audio_manager');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Future<void> send(int? focus) async {
      final call = focus == null ? const MethodCall('onBecomingNoisy', []) : MethodCall('onAudioFocusChanged', [focus]);
      await messenger.handlePlatformMessage(channel.name, channel.codec.encodeMethodCall(call), (_) {});
    }

    playback.playAt(0);
    playback.slider = 0.7;
    PhoneMedia(playback, (_) async => null).connectAudioFocus();
    expect(calls.single.method, 'requestAudioFocus');
    expect(calls.single.arguments[0]['willPauseWhenDucked'], isTrue);
    final sound = playback.sound as FakeSound;
    await send(-3);
    expect(sound.lastVolume, closeTo(perceivedVolume(0.7) * 0.3, 1e-8));
    await send(1);
    expect(sound.lastVolume, perceivedVolume(0.7));
    await send(-2);
    expect(sound.lastPaused, isTrue);
    await send(1);
    expect(sound.lastPaused, isFalse);
    expect(calls, hasLength(1));
    await send(-2);
    await send(null);
    await send(1);
    expect(playback.playing, isFalse);
    expect(calls.last.method, 'abandonAudioFocus');
  });

  for (final sequence in [
    [pause],
    [duck],
    [pause, duck],
    [duck, pause],
    [pause, pause],
  ]) {
    test('возврат фокуса снимает паузу и приглушение после ${sequence.map((f) => f.index)}', () {
      final media = PhoneMedia(playback, (_) async => null);
      final sound = playback.sound as FakeSound;
      playback.playAt(0);
      playback.slider = 0.8;
      for (final type in sequence) {
        media.focusChanged(type);
        if (type == pause) {
          expect(sound.lastPaused, isTrue);
          expect(media.playbackState.value.playing, isTrue);
          expect(media.playbackState.value.speed, 0);
        } else {
          expect(sound.lastVolume, closeTo(perceivedVolume(0.8) * 0.3, 1e-8));
        }
      }
      playback.slider = 0.6;
      media.focusChanged(AndroidAudioFocus.gain);
      expect(sound.lastPaused, isFalse);
      expect(sound.lastVolume, perceivedVolume(0.6));
      expect(media.playbackState.value.speed, 1);
      expect(sound.log.where((s) => s.startsWith('play ')), hasLength(1));
    });
  }

  test('ручная пауза или постоянная потеря фокуса отменяют возврат', () async {
    final media = PhoneMedia(playback, (_) async => null);
    for (final manual in [true, false]) {
      playback.playAt(0);
      media.focusChanged(pause);
      if (manual) {
        await media.pause();
      } else {
        media.focusChanged(AndroidAudioFocus.loss);
      }
      media.focusChanged(AndroidAudioFocus.gain);
      expect(media.playbackState.value.playing, isFalse);
      expect((playback.sound as FakeSound).lastPaused, isTrue);
    }
  });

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
