import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Color;

import 'package:crypto/crypto.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/carry.dart';
import 'package:pereliv/engine.dart' show TrackInfo;
import 'package:pereliv/library.dart';
import 'package:pereliv/lists.dart';
import 'package:pereliv/look.dart';

Track _track(String path, String title) => Track(
  path: path,
  modified: 0,
  size: 0,
  info: TrackInfo(title: title, artist: 'Кто-то', album: 'Лето'),
);

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('pereliv-carry-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('файл переноса: туда и обратно; правленый руками или чужой — не принимается', () {
    const carry = Carry(collected: {'Хэллоуин'}, lists: {'favorites': []});
    final back = Carry.read(carry.pack())!;
    expect(back.collected, {'Хэллоуин'});
    final text = carry.pack();
    final forged = '${text.substring(0, 10)}x${text.substring(11)}';
    expect(Carry.read(forged), isNull);
    expect(Carry.read('не перенос'), isNull);
  });

  test('перенос на другое устройство: пути другие — треки находятся по тегам, своё не пропадает', () {
    // Там: избранное и плейлист с путями телефона
    final there = Lists(File('${dir.path}/там/lists.json'));
    final phone = [_track('/storage/emulated/0/Music/a.flac', 'А'), _track('/storage/emulated/0/Music/b.flac', 'Б')];
    there.relink(phone);
    there.toggleFavorite(phone[0].path);
    final list = there.create('Дорога');
    there.toggleIn(list, phone[0].path);
    there.toggleIn(list, phone[1].path);
    there.relink(phone);

    // Здесь: свой плейлист, своё избранное, файлы — по путям ПК
    final here = Lists(File('${dir.path}/здесь/lists.json'));
    final pc = [
      _track('/home/u/Музыка/a.flac', 'А'),
      _track('/home/u/Музыка/b.flac', 'Б'),
      _track('/home/u/Музыка/c.flac', 'В'),
    ];
    here.toggleFavorite(pc[2].path);
    here.create('Своё');
    here.relink(pc);

    final added = here.takeCarry(Carry(collected: const {}, lists: there.carryJson()).lists);
    expect(added, (tracks: 3, playlists: 1, skipped: 0));
    here.relink(pc);
    expect(here.favorites, ['/home/u/Музыка/c.flac', '/home/u/Музыка/a.flac']);
    expect(here.playlists.map((p) => p.name), ['Своё', 'Дорога']);
    expect(here.playlists.last.paths, ['/home/u/Музыка/a.flac', '/home/u/Музыка/b.flac']);
    // Второй раз — ничего нового
    expect(here.takeCarry(there.carryJson()), (tracks: 0, playlists: 0, skipped: 0));
  });

  test('новая установка: коллекция и списки — из копии Android; копия — по флажку, выключили — убрана', () {
    final data = Directory('${dir.path}/data')..createSync();
    final look = Look(File('${data.path}/look.json'))..load();
    final lists = Lists(File('${data.path}/lists.json'));
    final keeper = Keeper(look: look, lists: lists, data: data, relink: () {});
    // Копии нет — ничего
    expect(keeper.restoreIfFresh(fresh: true), isNull);
    final old = Lists(File('${dir.path}/old.json'))..toggleFavorite('/m/a.flac');
    expect(Carry(collected: const {'Новый год'}, lists: old.carryJson()).writeFile(androidCopy(data)), isNull);
    expect(keeper.restoreIfFresh(fresh: false), isNull, reason: 'не новая установка — копию не трогать');
    expect(keeper.restoreIfFresh(fresh: true), 'тем: 1, треков: 1');
    expect(look.collected, contains('Новый год'));
    expect(lists.favorites, ['/m/a.flac']);

    look.update((l) => l.keepAndroid = false);
    keeper.keep();
    expect(androidCopy(data).existsSync(), isFalse);
    look.update((l) => l.keepAndroid = true);
    keeper.keep();
    expect(Carry.readFile(androidCopy(data))!.collected, contains('Новый год'));
  });

  test('испорчен collection.dat или lists.json — {}: копия не перезаписывается пустым, коллекция возвращается', () {
    final data = Directory('${dir.path}/data')..createSync();
    final first = Look(File('${data.path}/look.json'))
      ..load()
      ..update((l) => l..collect('Новый год')..collect('Хэллоуин')..keepAndroid = true);
    final firstLists = Lists(File('${data.path}/lists.json'))..load()..toggleFavorite('/m/a.flac');
    Keeper(look: first, lists: firstLists, data: data, relink: () {}).keep();
    expect(Carry.readFile(androidCopy(data))!.collected, {'Новый год', 'Хэллоуин'});

    File('${data.path}/collection.dat').writeAsStringSync('мусор');
    File('${data.path}/lists.json').writeAsStringSync('{}');
    final look = Look(File('${data.path}/look.json'))..load();
    final lists = Lists(File('${data.path}/lists.json'))..load();
    expect(look.collectionBroken, isTrue);
    expect(lists.broken, isTrue);
    final keeper = Keeper(look: look, lists: lists, data: data, relink: () {})..keep();
    final copy = Carry.readFile(androidCopy(data))!;
    expect(copy.collected, {'Новый год', 'Хэллоуин'});
    expect(File('${data.path}/collection.dat.broken').readAsStringSync(), 'мусор');

    expect(keeper.restoreIfFresh(fresh: look.collectionBroken || lists.broken), isNotNull);
    expect(look.collected, {'Новый год', 'Хэллоуин'});
    expect(lists.favorites, ['/m/a.flac']);
  });

  test('новая установка: look.json нет, копия Android есть — вернулась и осталась; пропал look.json — копия цела', () {
    final data = Directory('${dir.path}/data')..createSync();
    final old = Lists(File('${dir.path}/old.json'))..toggleFavorite('/m/a.flac');
    Carry(collected: const {'Новый год'}, lists: old.carryJson()).writeFile(androidCopy(data));
    final look = Look(File('${data.path}/look.json'))..load();
    final lists = Lists(File('${data.path}/lists.json'));
    final keeper = Keeper(look: look, lists: lists, data: data, relink: () {});
    expect(keeper.restoreIfFresh(fresh: true), isNotNull);
    keeper.keep();
    expect(androidCopy(data).existsSync(), isTrue);
    expect(look.keepAndroid, isTrue);

    // Следующий запуск: look.json пропал — флажка нет, но копию никто не выключал
    File('${data.path}/look.json').deleteSync();
    final bare = Look(File('${data.path}/look.json'))..load();
    Keeper(look: bare, lists: lists, data: data, relink: () {}).keep();
    expect(androidCopy(data).existsSync(), isTrue);
  });

  test('флаг проверочной сборки: все темы видны, но не помнятся и не переносятся', () {
    final data = Directory('${dir.path}/flag')..createSync();
    final look = Look(File('${data.path}/look.json'))..load();
    look.update((l) => l.collect('Хэллоуин'));
    final again = Look(File('${data.path}/look.json'))..load();
    expect(again.ownCollected, {'Хэллоуин'});
    final keeper = Keeper(look: again, lists: Lists(File('${data.path}/lists.json')), data: data, relink: () {});
    expect(keeper.carry.collected, {'Хэллоуин'});
  });

  test('перенос: новая версия файла — отказ с причиной; чужие записи стоят только себя и считаются', () {
    String signed(Map<String, Object?> json) {
      final body = base64Url.encode(utf8.encode(jsonEncode(json)));
      return '$body.${Hmac(sha256, utf8.encode('pereliv-carry-1')).convert(utf8.encode(body))}';
    }

    expect(Carry.read(signed({'v': 2, 'collected': [], 'lists': {}}))!.newer, isTrue);
    final carry = Carry.read(signed({
      'v': 1,
      'collected': ['Хэллоуин', 5],
      'lists': {
        'favorites': [{'path': '/m/a.flac'}, 5, {'path': '/m/b.flac'}],
        'playlists': [
          {'name': 'Дорога', 'tracks': [{'path': '/m/a.flac'}, 'x']},
          {'name': 7},
        ],
      },
    }))!;
    expect(carry.newer, isFalse);
    expect(carry.collected, {'Хэллоуин'});
    final lists = Lists(File('${dir.path}/lists.json'))..load();
    expect(lists.takeCarry(carry.lists), (tracks: 3, playlists: 1, skipped: 3));
    expect(lists.favorites, ['/m/a.flac', '/m/b.flac']);
    // Избранное строкой — одна пропущенная запись, а не «всё уже есть»
    expect(lists.takeCarry({'favorites': 'x'}).skipped, 1);
  });

  test('перенос: поддельный файл с мусорными именами собирает только настоящие сезоны', () {
    final here = Look(File('${dir.path}/c/look.json'))..load();
    final keeper = Keeper(look: here, lists: Lists(File('${dir.path}/c/lists.json'))..load(), data: Directory('${dir.path}/c'), relink: () {});
    // Подпись — ключом из исходников, как сделал бы подделывающий
    final body = base64Url.encode(utf8.encode(jsonEncode({
      'v': 1,
      'collected': ['Хэллоуин', for (var i = 0; i < 500; i++) 'мусор $i'],
      'lists': {},
    })));
    final fake = Carry.read('$body.${Hmac(sha256, utf8.encode('pereliv-carry-1')).convert(utf8.encode(body))}')!;
    expect(keeper.take(fake), 'тем: 1');
    expect(here.collected, {'Хэллоуин'});
  });

  test('перенос: свои темы едут в файле и встают на новой памяти без повторов', () {
    final there = Look(File('${dir.path}/a/look.json'))..load();
    there.saveTheme('Моя тема', const [Color(0xFF112233), Color(0xFF445566)]);
    final keeperThere = Keeper(look: there, lists: Lists(File('${dir.path}/a/lists.json'))..load(), data: Directory('${dir.path}/a'), relink: () {});
    final file = Carry.read(keeperThere.carry.pack())!;
    final here = Look(File('${dir.path}/b/look.json'))..load();
    final keeperHere = Keeper(look: here, lists: Lists(File('${dir.path}/b/lists.json'))..load(), data: Directory('${dir.path}/b'), relink: () {});
    expect(keeperHere.take(file), contains('своих тем: 1'));
    expect(here.themes.map((t) => t.name), ['Моя тема']);
    expect(keeperHere.take(file), isNot(contains('своих тем')));
  });

  test('охранные условия: свой порядок не дописывается чужим; избранное на месте не прыгает на копию; очистка', () {
    final here = Lists(File('${dir.path}/h/lists.json'));
    final a = _track('/m/a.flac', 'А');
    final copy = _track('/m/копия/a.flac', 'А');
    here.setOwn([a]);
    final ownBefore = [...here.own.map((o) => o.path)];
    final there = Lists(File('${dir.path}/t/lists.json'))..setOwn([_track('/x/b.flac', 'Б')]);
    here.takeCarry(there.carryJson());
    expect(here.own.map((o) => o.path), ownBefore, reason: 'свой порядок уже есть — чужой не дописывается');

    here.toggleFavorite(a.path);
    here.relink([a, copy]);
    expect(here.favorites, [a.path], reason: 'файл на месте — на копию с теми же тегами не уходит');

    here.create('Дорога');
    here.clearFavorites();
    expect(here.favorites, isEmpty);
    here.clearPlaylists();
    expect(here.playlists, isEmpty);
    expect(Lists(File('${dir.path}/h/lists.json'))..load(), isA<Lists>().having((l) => l.favorites.length, 'избранного', 0));
  });

  test('вернулись из копии при испорченных списках — копии снова пишутся, не ждут перезапуска', () {
    final data = Directory('${dir.path}/d')..createSync();
    final look = Look(File('${data.path}/look.json'))..load();
    File('${data.path}/lists.json').writeAsStringSync('{"мусор"');
    final lists = Lists(File('${data.path}/lists.json'))..load();
    expect(lists.broken, isTrue);
    final old = Lists(File('${dir.path}/old.json'))..toggleFavorite('/m/a.flac');
    expect(Carry(collected: const {}, lists: old.carryJson()).writeFile(androidCopy(data)), isNull);
    final keeper = Keeper(look: look, lists: lists, data: data, relink: () {});
    expect(keeper.restoreIfFresh(fresh: true), isNotNull);
    expect(lists.broken, isFalse);
    lists.toggleFavorite('/m/b.flac');
    keeper.keep();
    expect(Carry.readFile(androidCopy(data))!.lists['favorites'], hasLength(2));
  });
}
