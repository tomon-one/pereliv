import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/catalog.dart' show Net;
import 'package:pereliv/discord.dart';
import 'package:pereliv/engine.dart';
import 'package:pereliv/library.dart';
import 'package:pereliv/playback.dart';
import 'package:pereliv/upload.dart';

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
  bool acknowledge = true;

  static Future<FakeDiscord> start({bool ready = true}) async {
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
          final payload = buffer.sublist(8, 8 + len);
          Object? body;
          try {
            body = jsonDecode(utf8.decode(payload));
          } on FormatException {
            body = payload;
          }
          buffer = buffer.sublist(8 + len);
          fake.frames.add((op, body));
          // На приветствие — READY
          if (op == 0 && ready) socket.add(encodeFrame(1, {'cmd': 'DISPATCH', 'evt': 'READY'}));
          if (op == 1 && body is Map && body['cmd'] == 'SET_ACTIVITY' && body['nonce'] != 'bye' && fake.acknowledge) {
            socket.add(encodeFrame(1, {'cmd': 'SET_ACTIVITY', 'evt': null, 'nonce': body['nonce']}));
          }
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
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(discord.consent.value, isTrue);
    expect(fake.activities, everyElement(isEmpty));
    settings.update((s) => s.asked = true);
    await Future<void>.delayed(const Duration(milliseconds: 150));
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
    await Future<void>.delayed(const Duration(milliseconds: 150));
    playback.togglePause();
    await Future<void>.delayed(const Duration(milliseconds: 450));
    // Выключено — остаётся с пометкой
    expect(fake.activities.last['state'], startsWith('⏸ На паузе'));
    settings.update((s) => s.hideOnPause = true);
    await Future<void>.delayed(const Duration(milliseconds: 450));
    expect(fake.activities.last, isEmpty);
    playback.togglePause();
    await Future<void>.delayed(const Duration(milliseconds: 150));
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

  test('готовность только по READY, молчащий сокет уступает следующему', () async {
    final silent = await FakeDiscord.start(ready: false);
    final next = await ServerSocket.bind(
      InternetAddress('${silent.dir.path}/discord-ipc-1', type: InternetAddressType.unix), 0,
    );
    next.listen((socket) {
      socket.listen((_) {}, onError: (Object _) {});
      socket.add(encodeFrame(1, {'cmd': 'DISPATCH', 'evt': 'READY'}));
    });
    final playback = Playback(sound: FakeSound(), memory: File('${silent.dir.path}/s.json'));
    final discord = Discord(
      playback, environment: {'XDG_RUNTIME_DIR': silent.dir.path},
      retry: const Duration(milliseconds: 50), responseTimeout: const Duration(milliseconds: 350),
    );
    addTearDown(() async {
      await discord.close();
      await next.close();
      await silent.close();
    });
    await Future<void>.delayed(const Duration(milliseconds: 100));
    silent.client!.add(encodeFrame(1, {'cmd': 'DISPATCH', 'evt': 'CURRENT_USER_UPDATE'}));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(discord.connected, isFalse);
    expect(silent.activities, isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(discord.connected, isTrue);
    expect(silent.connections, 1);
  });

  test('нет ответа и ERROR: отправляется последняя карточка, повтор ограничен', () async {
    final fake = (await FakeDiscord.start())..acknowledge = false;
    final playback = Playback(sound: FakeSound(), memory: File('${fake.dir.path}/s.json'))
      ..setLibrary([_track('Первый'), _track('Второй')])
      ..playAt(0);
    final discord = Discord(
      playback, environment: {'XDG_RUNTIME_DIR': fake.dir.path}, responseTimeout: const Duration(milliseconds: 500),
    );
    addTearDown(() async {
      await discord.close();
      await fake.close();
    });
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(fake.activities.single['details'], 'Первый');
    playback.playAt(1);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(fake.activities.map((card) => card['details']), ['Первый', 'Второй']);

    void rejectLatest() {
      final request = fake.frames.last.$2 as Map;
      fake.client!.add(encodeFrame(1, {'cmd': 'SET_ACTIVITY', 'evt': 'ERROR', 'nonce': request['nonce']}));
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(fake.activities.map((card) => card['details']), ['Первый', 'Второй', 'Второй']);
    rejectLatest();
    await Future<void>.delayed(const Duration(milliseconds: 550));
    expect(fake.activities, hasLength(3));
  });

  test('подтверждённая карточка обновляется без действий пользователя', () async {
    final fake = await FakeDiscord.start();
    final playback = Playback(sound: FakeSound(), memory: File('${fake.dir.path}/s.json'))
      ..setLibrary([_track('Первый'), _track('Второй')])
      ..playAt(0);
    final discord = Discord(
      playback, environment: {'XDG_RUNTIME_DIR': fake.dir.path}, activityInterval: const Duration(milliseconds: 350),
    );
    addTearDown(() async {
      await discord.close();
      await fake.close();
    });
    await Future<void>.delayed(const Duration(milliseconds: 150));
    playback.playAt(1);
    fake.client!.add(encodeFrame(3, {'ping': 7}));
    await Future<void>.delayed(const Duration(milliseconds: 450));
    expect(fake.frames.where((frame) => frame.$1 == 4).single.$2, {'ping': 7});
    expect(fake.activities.map((card) => card['details']), ['Первый', 'Второй', 'Второй']);
  });

  test('отвечающий на PING сокет переподключается после двух тайм-аутов карточки', () async {
    final fake = (await FakeDiscord.start())..acknowledge = false;
    final playback = Playback(sound: FakeSound(), memory: File('${fake.dir.path}/s.json'))
      ..setLibrary([_track('Песня')])
      ..playAt(0);
    final discord = Discord(
      playback,
      environment: {'XDG_RUNTIME_DIR': fake.dir.path},
      responseTimeout: const Duration(milliseconds: 280),
      retry: const Duration(milliseconds: 50),
    );
    addTearDown(() async {
      await discord.close();
      await fake.close();
    });
    await Future<void>.delayed(const Duration(milliseconds: 120));
    fake.client!.add(encodeFrame(3, {'ping': 8}));
    await Future<void>.delayed(const Duration(milliseconds: 270));
    expect(fake.frames.where((frame) => frame.$1 == 4).single.$2, {'ping': 8});
    expect(fake.activities, hasLength(2));
    fake.acknowledge = true;
    await Future<void>.delayed(const Duration(milliseconds: 360));
    expect(fake.connections, 2);
    expect(fake.activities.map((card) => card['details']), ['Песня', 'Песня', 'Песня']);
  });

  test('карточка берёт сохранённую обложку каталога при наличии двух ссылок', () async {
    final fake = await FakeDiscord.start();
    Track track(String title, String album) => Track(
      path: '/m/$title.flac',
      modified: 0,
      size: 0,
      info: TrackInfo(title: title, artist: 'Кто-то', album: album, hasCover: true),
    );
    final tracks = [track('Первая', 'Один'), track('Вторая', 'Два')];
    final playback = Playback(sound: FakeSound(), memory: File('${fake.dir.path}/state.json'))
      ..setLibrary(tracks)
      ..playAt(0);
    final settings = DiscordSettings(File('${fake.dir.path}/discord.json'))
      ..asked = true
      ..covers = true
      ..host = CoverHost.catbox;
    final memory = File('${fake.dir.path}/covers.json');
    final at = DateTime.now().toIso8601String();
    String catalogUrl(int index) => 'https://cdn-images.dzcdn.net/${index + 1}.jpg';
    memory.writeAsStringSync(jsonEncode({
      for (final (i, t) in tracks.indexed) ...{
        'catalog|кто-то|${t.info.album!.toLowerCase()}': {'url': catalogUrl(i), 'host': 'catalog', 'at': at},
        '${t.path}|${t.modified}': {'url': 'https://files.catbox.moe/$i.jpg', 'host': 'catbox', 'at': at},
      },
    }));
    final share = CoverShare(
      memory,
      settings: settings,
      coverOf: (_) async => fail('обложка из файла вытеснила каталог'),
      upload: (_, _, {imgurKey}) async => fail('запустилась повторная загрузка'),
      catalog: (_) async => fail('кэш каталога не использован'),
    )..load();
    final discord = Discord(
      playback, environment: {'XDG_RUNTIME_DIR': fake.dir.path}, share: share, settings: settings,
    );
    addTearDown(() async {
      await discord.close();
      await fake.close();
    });
    await Future<void>.delayed(const Duration(milliseconds: 200));
    playback.playAt(1);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(fake.activities.map((card) => card['details']), ['Первая', 'Вторая']);
    expect(fake.activities.map((card) => (card['assets'] as Map)['large_image']), [catalogUrl(0), catalogUrl(1)]);
  });

  test('переход на другой трек не публикует краткую паузу', () async {
    final fake = await FakeDiscord.start();
    final settings = DiscordSettings(File('${fake.dir.path}/discord.json'))
      ..asked = true
      ..hideOnPause = true;
    final playback = Playback(sound: FakeSound(), memory: File('${fake.dir.path}/state.json'))
      ..setLibrary([_track('Первый'), _track('Второй')])
      ..playAt(0);
    final discord = Discord(
      playback,
      environment: {'XDG_RUNTIME_DIR': fake.dir.path},
      settings: settings,
      pauseHide: const Duration(milliseconds: 50),
    );
    addTearDown(() async {
      await discord.close();
      await fake.close();
    });

    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(fake.activities.single['details'], 'Первый');
    playback.togglePause();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(fake.activities.single['details'], 'Первый');
    playback.playAt(1);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(fake.activities.map((card) => card['details']), ['Первый', 'Второй']);
  });

  test('повторы не занимают лимит, после всплеска отправляется последний трек', () async {
    final fake = await FakeDiscord.start();
    final playback = Playback(sound: FakeSound(), memory: File('${fake.dir.path}/s.json'))
      ..setLibrary([for (var i = 0; i < 8; i++) _track('Песня $i')])
      ..playAt(0);
    final discord = Discord(
      playback, environment: {'XDG_RUNTIME_DIR': fake.dir.path}, sendWindow: const Duration(milliseconds: 900),
    );
    addTearDown(() async {
      await discord.close();
      await fake.close();
    });

    await Future<void>.delayed(const Duration(milliseconds: 100));
    for (var i = 0; i < 8; i++) {
      discord.refresh();
    }
    for (var i = 1; i < 8; i++) {
      playback.playAt(i);
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(fake.activities.map((card) => card['details']), [for (var i = 0; i < 5; i++) 'Песня $i']);
    await Future<void>.delayed(const Duration(milliseconds: 900));
    expect(fake.activities.map((card) => card['details']), [for (var i = 0; i < 5; i++) 'Песня $i', 'Песня 7']);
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

  test('связь: CLOSE, сломанный FRAME, огромная длина, поток PING — один новый звонок, не лавина', () async {
    final fake = await FakeDiscord.start();
    final dir = Directory.systemTemp.createTempSync('pereliv-dsc-');
    final playback = Playback(sound: FakeSound(), memory: File('${dir.path}/s.json'));
    const retry = Duration(milliseconds: 100);
    final discord = Discord(playback, environment: {'XDG_RUNTIME_DIR': fake.dir.path}, retry: retry);
    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 400));
    await settle();
    expect(fake.connections, 1);

    final ping = Uint8List.fromList([3, 0, 0, 0, 3, 0, 0, 0, 0xff, 0, 0x7f]);
    fake.client!.add(ping);
    await settle();
    expect(fake.frames.where((frame) => frame.$1 == 4).single.$2, [0xff, 0, 0x7f]);
    fake.frames.clear();

    final bad = <Uint8List Function()>[
      () => encodeFrame(2, {'code': 1000}),
      () {
        final b = utf8.encode('не json');
        return Uint8List.fromList([...encodeFrame(1, null).sublist(0, 4), ...(ByteData(4)..setUint32(0, b.length, Endian.little)).buffer.asUint8List(), ...b]);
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
