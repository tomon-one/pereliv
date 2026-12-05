import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/catalog.dart' show Net;
import 'package:pereliv/discord.dart';
import 'package:pereliv/engine.dart';
import 'package:pereliv/library.dart';
import 'package:pereliv/playback.dart';

import 'playback_test.dart' show FakeSound;

Track _track(String title) => Track(
  path: '/m/$title.flac',
  modified: 0,
  size: 0,
  info: TrackInfo(title: title, artist: 'Кто-то', album: 'Альбом', seconds: 200),
);

/// Discord понарошку: сокет во временной папке, кадры складывает в список.
class FakeDiscord {
  FakeDiscord._(this.server, this.dir);

  final ServerSocket server;
  final Directory dir;
  final frames = <(int, Object?)>[];
  Socket? client;
  var connections = 0;

  static Future<FakeDiscord> start() async {
    final dir = Directory.systemTemp.createTempSync('pereliv-discord-');
    final server = await ServerSocket.bind(
      InternetAddress('${dir.path}/discord-ipc-0', type: InternetAddressType.unix),
      0,
    );
    final fake = FakeDiscord._(server, dir);
    server.listen((socket) {
      fake.connections++;
      fake.client = socket;
      var buffer = <int>[];
      socket.listen((data) {
        buffer = [...buffer, ...data];
        while (buffer.length >= 8) {
          final head = ByteData.sublistView(Uint8List.fromList(buffer.sublist(0, 8)));
          final op = head.getUint32(0, Endian.little);
          final len = head.getUint32(4, Endian.little);
          if (buffer.length < 8 + len) break;
          final body = jsonDecode(utf8.decode(buffer.sublist(8, 8 + len)));
          buffer = buffer.sublist(8 + len);
          fake.frames.add((op, body));
          // На приветствие — READY
          if (op == 0) socket.add(encodeFrame(1, {'cmd': 'DISPATCH', 'evt': 'READY'}));
        }
      }, onError: (Object _) {});
    });
    return fake;
  }

  List<Map<String, dynamic>> get activities => [
    for (final (op, body) in frames)
      if (op == 1 && body is Map && body['cmd'] == 'SET_ACTIVITY')
        (body['args'] as Map)['activity'] as Map<String, dynamic>? ?? {},
  ];

  Future<void> close() async {
    await server.close();
    dir.deleteSync(recursive: true);
  }
}

void main() {
  test('сокеты: обычный, flatpak, snap — от XDG_RUNTIME_DIR', () {
    final paths = discordSockets({'XDG_RUNTIME_DIR': '/run/user/1000'});
    expect(paths.take(3), [
      '/run/user/1000/discord-ipc-0',
      '/run/user/1000/app/com.discordapp.Discord/discord-ipc-0',
      '/run/user/1000/snap.discord/discord-ipc-0',
    ]);
    expect(paths, hasLength(30));
  });

  test('карточка: играет — полоса от места; пауза — без полосы, с пометкой', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-act-');
    final sound = FakeSound();
    final playback = Playback(sound: sound, memory: File('${dir.path}/s.json'))
      ..setLibrary([_track('Песня')])
      ..playAt(0, from: 30);
    final playing = activityOf(playback, icon: 'https://x/i.png', nowMs: 100000)!;
    expect(playing['type'], 2);
    expect(playing['details'], 'Песня');
    expect(playing['state'], 'Кто-то');
    expect(playing['timestamps'], {'start': 70000, 'end': 270000});
    expect(playing['assets'], {'large_image': 'https://x/i.png', 'large_text': 'Альбом'});
    playback.togglePause();
    final paused = activityOf(playback, nowMs: 100000)!;
    expect(paused['state'], '⏸ На паузе · Кто-то');
    expect(paused.containsKey('timestamps'), isFalse);
    dir.deleteSync(recursive: true);
  });

  test('связь: приветствие с номером приложения, карточка, PONG на PING, уборка при выходе', () async {
    final fake = await FakeDiscord.start();
    final dir = Directory.systemTemp.createTempSync('pereliv-dsc-');
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))..setLibrary([_track('Песня')]);
    final discord = Discord(playback, environment: {'XDG_RUNTIME_DIR': fake.dir.path});
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(fake.frames.first.$1, 0);
    expect(fake.frames.first.$2, {'v': 1, 'client_id': discordAppId});
    expect(discord.connected, isTrue);

    playback.playAt(0);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    // Только что отправляли (на READY) — новая карточка ждёт срока, а не теряется
    await Future<void>.delayed(minSendGap);
    expect(fake.activities.last['details'], 'Песня');

    fake.client!.add(encodeFrame(3, {'ping': 7}));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(fake.frames.where((f) => f.$1 == 4).single.$2, {'ping': 7});

    await discord.close();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(fake.frames.last.$1, 1);
    expect(((fake.frames.last.$2 as Map)['args'] as Map)['activity'], isNull);
    await fake.close();
    dir.deleteSync(recursive: true);
  });

  test('согласие: до ответа карточки нет, пора спросить; ответил «да» — есть; память старых — ответившие', () async {
    final fake = await FakeDiscord.start();
    final dir = Directory.systemTemp.createTempSync('pereliv-dsc-');
    final settings = DiscordSettings(File('${dir.path}/d.json'))..load();
    expect(settings.asked, isFalse);
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))..setLibrary([_track('Песня')]);
    final discord = Discord(playback, environment: {'XDG_RUNTIME_DIR': fake.dir.path}, settings: settings);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    playback.playAt(0);
    await Future<void>.delayed(minSendGap + const Duration(milliseconds: 100));
    expect(discord.consent.value, isTrue);
    expect(fake.activities, everyElement(isEmpty));
    settings.update((s) => s.asked = true);
    await Future<void>.delayed(minSendGap + const Duration(milliseconds: 100));
    expect(fake.activities.last['details'], 'Песня');
    // Память без «asked», но с выключателем — настройки уже трогали
    File('${dir.path}/old.json').writeAsStringSync('{"show": true}');
    expect((DiscordSettings(File('${dir.path}/old.json'))..load()).asked, isTrue);
    await discord.close();
    await fake.close();
    dir.deleteSync(recursive: true);
  });

  test('пауза: карточка с пометкой; «убирать на паузе» — пропадает через срок, заиграл — вернулась', () async {
    final fake = await FakeDiscord.start();
    final dir = Directory.systemTemp.createTempSync('pereliv-dsc-');
    final settings = DiscordSettings(File('${dir.path}/d.json'))
      ..load()
      ..update((s) => s.asked = true);
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'))..setLibrary([_track('Песня')]);
    final discord = Discord(
      playback,
      environment: {'XDG_RUNTIME_DIR': fake.dir.path},
      settings: settings,
      pauseHide: const Duration(milliseconds: 300),
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    playback.playAt(0);
    await Future<void>.delayed(minSendGap + const Duration(milliseconds: 100));
    playback.togglePause();
    await Future<void>.delayed(minSendGap + const Duration(milliseconds: 400));
    // Выключено — остаётся с пометкой
    expect(fake.activities.last['state'], startsWith('⏸ На паузе'));
    settings.update((s) => s.hideOnPause = true);
    await Future<void>.delayed(minSendGap + const Duration(milliseconds: 400));
    expect(fake.activities.last, isEmpty);
    playback.togglePause();
    await Future<void>.delayed(minSendGap + const Duration(milliseconds: 100));
    expect(fake.activities.last['details'], 'Песня');
    await discord.close();
    await fake.close();
    dir.deleteSync(recursive: true);
  });

  test('Discord не запущен — без ошибок, связи просто нет', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-nod-');
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'));
    final discord = Discord(playback, environment: {'XDG_RUNTIME_DIR': dir.path});
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(discord.connected, isFalse);
    await discord.close();
    dir.deleteSync(recursive: true);
  });

  test('значок: ответ Discord — ссылка на картинку; сеть выключена — не спрашивается', () async {
    final asked = <Uri>[];
    Future<String?> get(Uri uri) async {
      asked.add(uri);
      return '{"id": "7", "icon": "abc"}';
    }

    expect(await discordIcon('7', get: get), 'https://cdn.discordapp.com/app-icons/7/abc.png?size=512');
    expect(asked.single.path, '/api/v10/applications/7/rpc');
    expect(await discordIcon('7', get: (_) async => '{"icon": null}'), isNull);
    Net.on = false;
    addTearDown(() => Net.on = true);
    expect(await discordIcon('7'), isNull);
  });

  test('значок: из сети один раз, дальше из памяти; другое приложение — снова из сети', () async {
    final dir = Directory.systemTemp.createTempSync('pereliv-icon-');
    final memory = File('${dir.path}/discord-icon.txt');
    var asked = 0;
    Future<String?> fetch(String id) async => 'https://cdn/$id/${++asked}.png';
    expect(await rememberedIcon(memory, '1', fetch: fetch), 'https://cdn/1/1.png');
    expect(await rememberedIcon(memory, '1', fetch: fetch), 'https://cdn/1/1.png');
    expect(asked, 1);
    expect(await rememberedIcon(memory, '2', fetch: fetch), 'https://cdn/2/2.png');
    // Сеть не ответила — ничего не запоминается
    memory.deleteSync();
    expect(await rememberedIcon(memory, '1', fetch: (_) async => null), isNull);
    expect(memory.existsSync(), isFalse);
    dir.deleteSync(recursive: true);
  });

  test('связь: CLOSE, сломанный PING, огромная длина, поток PING — один новый звонок, не лавина', () async {
    final fake = await FakeDiscord.start();
    final dir = Directory.systemTemp.createTempSync('pereliv-dsc-');
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'));
    const retry = Duration(milliseconds: 100);
    final discord = Discord(playback, environment: {'XDG_RUNTIME_DIR': fake.dir.path}, retry: retry);
    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 400));
    await settle();
    expect(fake.connections, 1);

    final bad = <Uint8List Function()>[
      () => encodeFrame(2, {'code': 1000}),
      () {
        final b = utf8.encode('не json');
        return Uint8List.fromList([...encodeFrame(3, null).sublist(0, 4), ...(ByteData(4)..setUint32(0, b.length, Endian.little)).buffer.asUint8List(), ...b]);
      },
      () => Uint8List.fromList([3, 0, 0, 0, 0xff, 0xff, 0xff, 0xff, 1, 2, 3]),
      () => Uint8List.fromList([for (var i = 0; i < 50; i++) ...encodeFrame(3, {'ping': i})]),
    ];
    for (final (i, frame) in bad.indexed) {
      fake.client!.add(frame());
      await settle();
      // Каждый плохой кадр — ровно одно новое соединение
      expect(fake.connections, i + 2, reason: 'кадр $i');
      expect(discord.connected, isTrue);
    }
    // Поток PING оборван на одиннадцатом: ответов не 50
    expect(fake.frames.where((f) => f.$1 == 4).length, lessThanOrEqualTo(10));
    await Future<void>.delayed(retry * 5);
    expect(fake.connections, bad.length + 1);

    await discord.close();
    await fake.close();
    dir.deleteSync(recursive: true);
  });
}
