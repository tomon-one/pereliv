import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/engine.dart';
import 'package:pereliv/library.dart';
import 'package:pereliv/lists.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('pereliv-lists-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('число среди путей плейлиста стоит только себя, порча замечена', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-lists-num-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/lists.json')
      ..writeAsStringSync(jsonEncode({
        'favorites': <String>[],
        'playlists': [
          {'name': 'Лето', 'paths': ['/m/a.flac', 7, '/m/b.flac']},
        ],
      }));
    final lists = Lists(file)..load();
    expect(lists.playlists.single.paths, ['/m/a.flac', '/m/b.flac']);
    expect(lists.broken, isTrue);
  });

  test('убранное из избранного возвращается на своё место', () {
    final lists = Lists(File('${dir.path}/lists.json'));
    for (final p in ['/m/a.flac', '/m/b.flac', '/m/c.flac']) {
      lists.toggleFavorite(p);
    }
    final at = lists.favorites.indexOf('/m/b.flac');
    lists.toggleFavorite('/m/b.flac');
    expect(lists.favorites, ['/m/a.flac', '/m/c.flac']);
    lists.toggleFavorite('/m/b.flac', at: at);
    expect(lists.favorites, ['/m/a.flac', '/m/b.flac', '/m/c.flac']);
  });

  test('избранное и плейлисты запоминаются', () {
    final file = File('${dir.path}/lists.json');
    final lists = Lists(file)..load();
    lists.toggleFavorite('/m/a.flac');
    lists.toggleFavorite('/m/b.flac');
    lists.toggleFavorite('/m/a.flac');
    final road = lists.create('В дорогу');
    lists.toggleIn(road, '/m/a.flac');
    lists.toggleIn(road, '/m/b.flac');
    lists.toggleIn(road, '/m/c.flac');
    lists.move(road, 2, 0);
    lists.removeAt(road, 1);

    final again = Lists(file)..load();
    expect(again.favorites, ['/m/b.flac']);
    expect(again.playlists.single.name, 'В дорогу');
    expect(again.playlists.single.paths, ['/m/c.flac', '/m/b.flac']);
  });

  test('имя обложки из файла с путём не принимается: удаление не уходит из папки обложек', () {
    final outside = File('${dir.path}/важное.txt')..writeAsStringSync('x');
    final file = File('${dir.path}/lists.json')
      ..writeAsStringSync(
        '{"favorites":[],"playlists":[{"name":"А","paths":[],"cover":"../важное.txt"},{"name":"Б","paths":[],"cover":".."}]}',
      );
    final lists = Lists(file)..load();
    expect(lists.playlists.map((p) => p.cover), [null, null]);
    lists.delete(lists.playlists.first);
    expect(outside.existsSync(), isTrue);
  });

  test('своя обложка плейлиста: копия в памяти плеера, помнится; смена и удаление убирают файл', () {
    final file = File('${dir.path}/lists.json');
    final lists = Lists(file)..load();
    final road = lists.create('В дорогу');
    final other = lists.create('Другой');
    expect(lists.coverOf(road), isNull);
    lists.setCover(road, Uint8List.fromList([1, 2, 3]));
    final first = lists.coverOf(road)!;
    expect(first.parent.path, '${dir.path}/playlist-covers');
    expect(first.readAsBytesSync(), [1, 2, 3]);
    final again = Lists(file)..load();
    expect(again.coverOf(again.playlists.first)!.path, first.path);
    expect(again.coverOf(again.playlists.last), isNull);
    // Сменили — прежний файл убран, имя новое
    lists.setCover(road, Uint8List.fromList([4]));
    expect(first.existsSync(), isFalse);
    expect(lists.coverOf(road)!.readAsBytesSync(), [4]);
    lists.setCover(other, Uint8List.fromList([5]));
    lists.setCover(road, null);
    expect(lists.coverOf(road), isNull);
    lists.delete(other);
    expect(lists.covers.listSync(), isEmpty);
  });

  Track track(String path, String title, {String artist = 'Кто'}) => Track(
    path: path,
    modified: 0,
    size: 0,
    info: TrackInfo(title: title, artist: artist),
  );

  test('файл переименовали другой программой — сердечко и плейлист за ним, по тегам', () {
    final file = File('${dir.path}/lists.json');
    final lists = Lists(file)..load();
    lists.toggleFavorite('/m/a.flac');
    lists.toggleIn(lists.create('В дорогу'), '/m/a.flac');
    lists.relink([track('/m/a.flac', 'Песня'), track('/m/b.flac', 'Другая')]);
    // Перезапуск: теги помнятся
    final again = Lists(file)..load();
    again.relink([track('/m/Кто - Песня.flac', 'Песня'), track('/m/b.flac', 'Другая')]);
    expect(again.favorites, ['/m/Кто - Песня.flac']);
    expect(again.playlists.single.paths, ['/m/Кто - Песня.flac']);
  });

  test('отмеченный до запоминания тегов — узнаётся по своему порядку', () {
    final lists = Lists(File('${dir.path}/lists.json'))..load();
    lists.toggleFavorite('/m/a.flac');
    lists.setOwn([track('/m/a.flac', 'Песня')]);
    lists.relink([track('/m/Кто - Песня.flac', 'Песня')]);
    expect(lists.favorites, ['/m/Кто - Песня.flac']);
    expect(lists.own.single.path, '/m/Кто - Песня.flac');
  });

  test('двое с теми же тегами — не угадывать; файл просто пропал — отметка остаётся', () {
    final lists = Lists(File('${dir.path}/lists.json'))..load();
    lists.toggleFavorite('/m/a.flac');
    lists.toggleFavorite('/m/c.flac');
    lists.relink([track('/m/a.flac', 'Песня'), track('/m/c.flac', 'Третья')]);
    lists.relink([track('/m/1.flac', 'Песня'), track('/m/2.flac', 'Песня')]);
    expect(lists.favorites, ['/m/a.flac', '/m/c.flac']);
  });

  test('одинаковые имена получают число; пустое имя — «Плейлист»', () {
    final lists = Lists(File('${dir.path}/l.json'));
    expect(lists.create('Утро').name, 'Утро');
    expect(lists.create('Утро').name, 'Утро 2');
    expect(lists.create('  ').name, 'Плейлист');
    final evening = lists.create('Вечер');
    lists.rename(evening, 'Утро');
    expect(evening.name, 'Утро 3');
    lists.delete(evening);
    expect(lists.playlists.map((p) => p.name), ['Утро', 'Утро 2', 'Плейлист']);
  });

  test('трек в плейлисте один раз: повторная галочка убирает', () {
    final lists = Lists(File('${dir.path}/l.json'));
    final list = lists.create('А');
    lists.toggleIn(list, '/m/a.flac');
    lists.toggleIn(list, '/m/a.flac');
    expect(list.paths, isEmpty);
  });

  test('испорченная память — пустые списки, без падения', () {
    final file = File('${dir.path}/l.json')..writeAsStringSync('{не json');
    final lists = Lists(file)..load();
    expect(lists.favorites, isEmpty);
    expect(lists.playlists, isEmpty);
  });

  test('испорченная запись стоит только её: остальное цело, файл отложен', () {
    final file = File('${dir.path}/lists.json')
      ..writeAsStringSync(
        '{"favorites":["/m/a.flac",7],"playlists":[{"name":"П","paths":["/m/b.flac"]},{"name":1}]}',
      );
    final lists = Lists(file)..load();
    expect(lists.favorites, ['/m/a.flac']);
    expect(lists.playlists.map((p) => p.name), ['П']);
    expect(lists.broken, isTrue);
    expect(File('${file.path}.broken').existsSync(), isTrue);
  });

  test('целая память и отсутствие файла — не порча', () {
    final file = File('${dir.path}/lists.json');
    expect((Lists(file)..load()).broken, isFalse);
    Lists(file).toggleFavorite('/m/a.flac');
    expect((Lists(file)..load()).broken, isFalse);
  });

  test('удалённый файл уходит из избранного и плейлистов', () {
    final lists = Lists(File('${dir.path}/lists.json'));
    lists.toggleFavorite('/m/a.flac');
    lists.toggleFavorite('/m/b.flac');
    final list = lists.create('П');
    lists.toggleIn(list, '/m/a.flac');
    lists.setOwn([track('/m/a.flac', 'Песня'), track('/m/b.flac', 'Другая')]);
    lists.forget('/m/a.flac');
    expect(lists.favorites, ['/m/b.flac']);
    expect(list.paths, isEmpty);
    // И в своём порядке с тегами его нет — ни сейчас, ни после перезапуска
    expect(lists.own.map((o) => o.path), ['/m/b.flac']);
    expect(File('${dir.path}/lists.json').readAsStringSync(), isNot(contains('/m/a.flac')));
  });

  test('переименование на имя, уже бывшее в списке, — без дубля', () {
    final lists = Lists(File('${dir.path}/lists.json'));
    lists.toggleFavorite('/m/a.flac');
    lists.toggleFavorite('/m/b.flac');
    lists.moved('/m/a.flac', '/m/b.flac');
    expect(lists.favorites, ['/m/b.flac']);
  });

  test('первый запуск без избранного: после приветствия файл списков есть, второй раз не первый', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-lists-');
    final file = File('${dir.path}/lists.json');
    Lists(file)
      ..load()
      ..keepEmpty();
    expect(file.existsSync(), isTrue);
    final again = Lists(file)..load();
    expect(again.broken, isFalse);
    // Уже есть — не переписывается
    file.writeAsStringSync('{"favorites":["/m/a.flac"]}');
    Lists(file)
      ..load()
      ..keepEmpty();
    expect(file.readAsStringSync(), contains('/m/a.flac'));
    dir.deleteSync(recursive: true);
  });
}
