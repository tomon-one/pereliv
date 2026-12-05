import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart' show Brightness, Colors, WidgetState;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/catalog.dart' show proxyTrouble;
import 'package:pereliv/discord.dart';
import 'package:pereliv/drop.dart';
import 'package:pereliv/engine.dart' show TrackInfo;
import 'package:pereliv/install.dart';
import 'package:pereliv/kit.dart' show legible, onRun;
import 'package:pereliv/library.dart';
import 'package:pereliv/look.dart';
import 'package:pereliv/playback.dart' show LibraryOrder;
import 'package:pereliv/screen.dart' show sortTracks;
import 'package:pereliv/updates.dart';
import 'package:pereliv/window.dart';

/// Мелкие находки аудита (уровень «Н»): по одному случаю на каждую.
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('pereliv-low-'));
  tearDown(() {
    Process.runSync('chmod', ['-R', '755', dir.path]);
    dir.deleteSync(recursive: true);
  });

  test('п2-13: поле не того типа не сбрасывает следующие (ключ Imgur остаётся)', () {
    final file = File('${dir.path}/discord.json')
      ..writeAsStringSync(jsonEncode({'show': 'да', 'asked': true, 'covers': 1, 'imgurKey': 'ключ', 'heart': false}));
    final s = DiscordSettings(file)..load();
    expect(s.show, isTrue);
    expect(s.imgurKey, 'ключ');
    expect(s.heart, isFalse);
  });

  test('п2-50: сброс настроек Discord снова спросит согласия', () {
    final s = DiscordSettings(File('${dir.path}/discord.json'))
      ..load()
      ..update((s) {
        s.show = false;
        s.asked = true;
      });
    s.reset();
    expect(s.show, isTrue);
    expect(s.asked, isFalse);
  });

  test('п1-13: прокси с логином и паролем отвергнут полем', () {
    expect(proxyTrouble('http://вася:пароль@хост:3128'), isNotNull);
    expect(proxyTrouble('http://хост:3128'), isNull);
    // Из окружения вход законен: иначе падал бы каждый запрос
    expect(proxyTrouble('http://вася:пароль@хост:3128', field: false), isNull);
  });

  test('п1-44: нечитаемая вложенная папка не отменяет остальное', () {
    final music = '${dir.path}/Музыка';
    Directory(music).createSync();
    File('${dir.path}/бросили/a.wav')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('x');
    Directory('${dir.path}/бросили/закрыта').createSync();
    Process.runSync('chmod', ['000', '${dir.path}/бросили/закрыта']);
    final result = bringIn(['${dir.path}/бросили'], music, move: false);
    expect(result.added, 1);
    expect(File('$music/a.wav').existsSync(), isTrue);
  });

  test('п1-62: срок проверки в далёком будущем в update.json сокращается до предела', () {
    final now = DateTime(2026, 10, 18, 12);
    File('${dir.path}/update.json').writeAsStringSync(jsonEncode({'next': DateTime(2030).toIso8601String()}));
    final updates = Updates(File('${dir.path}/update.json'), now: () => now, ask: () async => throw StateError('нет'))..load();
    addTearDown(updates.dispose);
    expect(updates.next!.isAfter(now.add(const Duration(days: 60))), isFalse);
  });

  test('п2-58: остаток прошлой смены регистра не затирается', () {
    final a = File('${dir.path}/x.flac')..writeAsStringSync('музыка');
    final stale = File('${dir.path}/x.flac.pereliv-rename')..writeAsStringSync('остаток');
    renameFile(a.path, '${dir.path}/X.flac');
    expect(stale.readAsStringSync(), 'остаток');
    expect(File('${dir.path}/X.flac').readAsStringSync(), 'музыка');
  });

  test('п2-57: готовый, но не подменённый файл обновления убирается как огрызок', () {
    final ready = File('${dir.path}/$updateDraftName')..writeAsStringSync('сборка');
    ready.setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 1)));
    sweepAfterUpdate(File('${dir.path}/Перелив.AppImage'));
    expect(ready.existsSync(), isFalse);
  });

  test('п2-54: файлы второго запуска до назначения onOpen ждут его', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('pereliv/window');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async => true);
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final window = AppWindow();
    await window.start(Look());
    final message = const StandardMethodCodec().encodeMethodCall(const MethodCall('open', ['/м/a.flac']));
    await ServicesBinding.instance.defaultBinaryMessenger.handlePlatformMessage('pereliv/window', message, (_) {});
    List<String>? got;
    window.onOpen = (paths) => got = paths;
    expect(got, ['/м/a.flac']);
  }, skip: !Platform.isLinux);

  test('испорченный update.json не включает выключенную проверку выпусков', () {
    final file = File('${dir.path}/update.json');
    (Updates(file)..load()).auto = false;
    Updates(file).load();
    file.writeAsStringSync('{"auto": fal');
    expect((Updates(file)..load()).auto, isFalse);
  });

  test('discord-covers.json: чужая запись пропускается, остальные ссылки целы; метка из будущего — сейчас', () {
    final file = File('${dir.path}/discord-covers.json');
    final later = DateTime.now().add(const Duration(days: 400)).toIso8601String();
    file.writeAsStringSync(jsonEncode({
      'format': 2,
      'catalog|кто-то|альбом': {'url': 'https://a/1.jpg', 'host': 'x', 'at': later},
    }));
    final share = CoverShare(file, settings: DiscordSettings(File('${dir.path}/d.json'))..load(), coverOf: (_) async => null)
      ..load();
    final track = Track(
      path: '/m/a.flac',
      modified: 0,
      size: 0,
      info: TrackInfo(title: 'a', artist: 'Кто-то', album: 'Альбом', seconds: 1),
    );
    expect(share.urlFor(track), 'https://a/1.jpg');
  });

  test('поиск и сортировка: без надстрочных знаков, NFC и NFD одинаково, «й» — своя буква', () {
    Track t(String title, String artist) =>
        Track(path: '/m/$title.flac', modified: 0, size: 0, info: TrackInfo(title: title, artist: artist, seconds: 1));
    final edith = t('Non', '\u00c9dith Piaf');
    final nfd = t('Mue\u0301vete', 'Kto');
    final zappa = t('Peaches', 'Zappa');
    final asa = t('Sång', '\u00c5sa');
    final mai = t('Ма\u0438\u0306', 'Кто');
    expect(trackMatches(edith, searchWords('edith')), isTrue);
    expect(trackMatches(nfd, searchWords('muévete')), isTrue);
    expect(trackMatches(nfd, searchWords('muevete')), isTrue);
    expect(trackMatches(mai, searchWords('май')), isTrue);
    expect(trackMatches(mai, searchWords('маи')), isFalse);
    expect([for (final x in sortTracks([zappa, asa, edith], LibraryOrder.artist)) x.title], ['Sång', 'Non', 'Peaches']);
    // Альбом в NFC и в NFD — один альбом: общая обложка папки остаётся
    final a = Track(path: '/m/x/1.flac', modified: 0, size: 0, info: TrackInfo(title: '1', album: 'Caf\u00e9', seconds: 1));
    final b = Track(path: '/m/x/2.flac', modified: 0, size: 0, info: TrackInfo(title: '2', album: 'Cafe\u0301', seconds: 1));
    expect(albumFolders([a, b]), {'/m/x'});
  });

  test('цвет палитры текстом подтягивается до 4,5:1 и на светлом, и на тёмном', () {
    double ratio(Color a, Color b) {
      final (x, y) = (a.computeLuminance(), b.computeLuminance());
      return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
    }

    for (final on in [const Color(0xFFFFFFFF), const Color(0xFFF2F0F5), const Color(0xFF000000), const Color(0xFF1C1B22)]) {
      for (final c in [const Color(0xFFFFC0CB), const Color(0xFFC9424C), const Color(0xFF7FDBFF), const Color(0xFF3A2E6E)]) {
        expect(ratio(legible(c, on), on), greaterThanOrEqualTo(4.5), reason: '$c на $on');
      }
    }
    // Уже читаемый не меняется
    expect(legible(const Color(0xFF000000), const Color(0xFFFFFFFF)), const Color(0xFF000000));
  });

  test('знак на переливе — тот из двух, что читается лучше', () {
    // Средняя яркость ниже 0,45, а чёрный контрастнее белого почти вдвое
    expect(onRun(const [Color(0xFF8A7CFF), Color(0xFF5ECFFF)]), isNot(Colors.white));
    expect(onRun(const [Color(0xFF2B1B5E), Color(0xFF3A2E6E)]), Colors.white);
    expect(onRun(const [Color(0xFFF2F2F2), Color(0xFFDDDDDD)]), isNot(Colors.white));
  });

  test('своя тема 0.1.x с именем сезона остаётся своей, цвета не подменяются', () {
    final json = {'name': 'Хэллоуин', 'colors': [0x112233, 0x445566]};
    final own = Palette.fromJson(json, own: true)!;
    expect(own.name, 'Хэллоуин (своя)');
    expect(own.colors, [const Color(0xFF112233), const Color(0xFF445566)]);
    // Текущая палитра под именем сезона — по-прежнему из кода
    expect(Palette.fromJson(json)!.colors, isNot(own.colors));
  });

  test('вкладки: фокус клавиатуры виден, наведение — без заливки', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-tabs-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final look = Look(File('${dir.path}/look.json'))..load();
    for (final b in Brightness.values) {
      final overlay = themeFor(look, b).tabBarTheme.overlayColor!;
      expect(overlay.resolve({WidgetState.focused})!.a, greaterThan(0), reason: '$b');
      expect(overlay.resolve({WidgetState.hovered}), Colors.transparent);
    }
  });
}
