import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'data.dart';
import 'library.dart';
import 'memory.dart';
import 'journal.dart';

class Playlist {
  Playlist(this.name, [List<String>? paths, this.cover]) : paths = paths ?? [];

  String name;
  final List<String> paths;

  /// Своя обложка — имя файла в [Lists.covers]; null — коллаж из треков.
  String? cover;
}

/// Место трека в своём порядке: путь и по чему узнать после переименования.
class OwnPlace {
  const OwnPlace(this.path, this.tags);

  OwnPlace.of(Track track) : this(track.path, tagsOf(track));

  final String path;
  final String tags;

  static String tagsOf(Track t) => [t.title, t.info.artist ?? '', t.info.album ?? ''].join('\u0000');
}

/// Избранное, плейлисты и свой порядок (`lists.json`). Треки по путям: пропавший файл остаётся в списке.
class Lists extends ChangeNotifier {
  Lists(this.memory);

  final File memory;

  final List<String> _favorites = [];
  final List<Playlist> _playlists = [];
  Playlist? _selectedPlaylist;

  Playlist? get selectedPlaylist => _selectedPlaylist;

  set selectedPlaylist(Playlist? playlist) {
    if (_selectedPlaylist == playlist || (playlist != null && !_playlists.contains(playlist))) return;
    _selectedPlaylist = playlist;
    _changed();
  }
  final List<OwnPlace> _own = [];

  /// Теги треков из избранного и плейлистов: по ним находят файл, переименованный другой программой ([relink]).
  final Map<String, String> _tags = {};

  final Map<String, ({String source, DateTime at})> _origins = {};

  ({String source, DateTime at})? originOf(String path) => _origins[path];

  void setOrigin(String path, String source, {DateTime? at}) {
    _origins[path] = (source: source, at: at ?? DateTime.now());
    _changed();
  }

  List<OwnPlace> get own => List.unmodifiable(_own);

  void setOwn(List<Track> tracks) {
    _own
      ..clear()
      ..addAll(tracks.map(OwnPlace.of));
    _changed();
  }

  List<String> get favorites => List.unmodifiable(_favorites);
  List<Playlist> get playlists => List.unmodifiable(_playlists);

  bool isFavorite(String path) => _favorites.contains(path);

  void toggleFavorite(String path, {int? at}) {
    if (!_favorites.remove(path)) _favorites.insert((at ?? _favorites.length).clamp(0, _favorites.length), path);
    _changed();
  }

  Playlist create(String name) {
    final list = Playlist(_free(name.trim().isEmpty ? 'Плейлист' : name.trim()));
    _playlists.add(list);
    _changed();
    return list;
  }

  void rename(Playlist list, String name) {
    final wanted = name.trim();
    if (wanted.isEmpty || wanted == list.name) return;
    list.name = _free(wanted);
    _changed();
  }

  void clearFavorites() {
    _favorites.clear();
    _changed();
  }

  // Файл обложки стирается после записи списка: оборвётся между — останется лишний файл, а не ссылка в пустоту
  void clearPlaylists() {
    final gone = [..._playlists];
    _selectedPlaylist = null;
    _playlists.clear();
    _changed();
    gone.forEach(_dropCover);
  }

  void delete(Playlist list) {
    _playlists.remove(list);
    if (_selectedPlaylist == list) _selectedPlaylist = null;
    _changed();
    _dropCover(list);
  }

  /// Свои обложки плейлистов — копии рядом с памятью плеера: удалят картинку из галереи — обложка останется.
  Directory get covers => Directory('${memory.parent.path}/playlist-covers');

  File? coverOf(Playlist list) => switch (list.cover) {
    final name? when File('${covers.path}/$name').existsSync() => File('${covers.path}/$name'),
    _ => null,
  };

  /// Поставить свою обложку ([jpeg] — ужатая) или убрать (null). Имя каждый раз новое: со старым картинка осталась бы в памяти показа.
  void setCover(Playlist list, Uint8List? jpeg) {
    String? name;
    if (jpeg != null) {
      covers.createSync(recursive: true);
      name = '${DateTime.now().microsecondsSinceEpoch}.jpg';
      writeAtomic(File('${covers.path}/$name'), jpeg);
    }
    final old = list.cover;
    list.cover = name;
    _changed();
    _dropName(old);
  }

  void _dropCover(Playlist list) => _dropName(list.cover);

  void _dropName(String? name) {
    if (name == null) return;
    try {
      File('${covers.path}/$name').deleteSync();
    } on FileSystemException {
      // Уже нет
    }
  }

  void toggleIn(Playlist list, String path) {
    if (!list.paths.remove(path)) list.paths.add(path);
    _changed();
  }

  void removeAt(Playlist list, int i) {
    list.paths.removeAt(i);
    _changed();
  }

  void move(Playlist list, int from, int to) {
    final path = list.paths.removeAt(from);
    list.paths.insert(to.clamp(0, list.paths.length), path);
    _changed();
  }

  /// Порядок целиком — когда тянули в отсортированном виде: показанное становится порядком плейлиста.
  void replace(Playlist list, List<String> paths) {
    list.paths
      ..clear()
      ..addAll(paths);
    _changed();
  }

  /// Библиотеку перечитали: файл, переименованный другой программой, находится по единственному треку с теми же названием, исполнителем и альбомом; двое таких — не угадывать.
  void relink(List<Track> tracks) {
    final here = {for (final t in tracks) t.path: t};
    final listed = {..._favorites, for (final p in _playlists) ...p.paths};
    final free = <String, List<Track>>{};
    for (final t in tracks) {
      // Без тегов совпадение — лишь имя файла: «01.flac» из чужой папки не тот трек
      if (!listed.contains(t.path) && t.info.title != null) (free[OwnPlace.tagsOf(t)] ??= []).add(t);
    }
    // Отмеченные до того, как теги стали помниться, — теги из своего порядка
    final ownTags = {for (final o in _own) o.path: o.tags};
    var touched = false;
    for (final path in listed) {
      final tags = _tags[path] ?? ownTags[path];
      if (here.containsKey(path) || tags == null) continue;
      if (free.remove(tags) case [final track]) touched = _move(path, track.path) || touched;
    }
    final now = {..._favorites, for (final p in _playlists) ...p.paths};
    final tags = {
      for (final path in now)
        if (here[path] case final t?) path: OwnPlace.tagsOf(t) else path: ?(_tags[path] ?? ownTags[path]),
    };
    if (!mapEquals(tags, _tags)) {
      _tags
        ..clear()
        ..addAll(tags);
      touched = true;
    }
    if (touched) _changed();
  }

  /// Файл стёрт: ни в избранном, ни в плейлистах, ни в своём порядке, ни в тегах его больше нет.
  void forget(String path) {
    final before = _favorites.length + _playlists.fold(0, (n, p) => n + p.paths.length) + _own.length + _tags.length;
    _favorites.remove(path);
    for (final p in _playlists) {
      p.paths.removeWhere((x) => x == path);
    }
    _own.removeWhere((o) => o.path == path);
    _tags.remove(path);
    if (before != _favorites.length + _playlists.fold(0, (n, p) => n + p.paths.length) + _own.length + _tags.length) {
      _changed();
    }
  }

  void moved(String from, String to) {
    if (_move(from, to)) _changed();
  }

  bool _move(String from, String to) {
    var touched = false;
    void swap(List<String> paths) {
      final taken = paths.contains(to);
      for (var i = paths.length - 1; i >= 0; i--) {
        if (paths[i] != from) continue;
        touched = true;
        if (taken) {
          paths.removeAt(i);
        } else {
          paths[i] = to;
        }
      }
    }

    swap(_favorites);
    for (final p in _playlists) {
      swap(p.paths);
    }
    for (var i = 0; i < _own.length; i++) {
      if (_own[i].path == from) {
        _own[i] = OwnPlace(to, _own[i].tags);
        touched = true;
      }
    }
    if (_origins.remove(from) case final origin?) {
      _origins[to] = origin;
      touched = true;
    }
    if (_tags.remove(from) case final tags?) _tags[to] = tags;
    return touched;
  }

  String _free(String name) {
    final taken = {for (final p in _playlists) p.name};
    if (!taken.contains(name)) return name;
    var n = 2;
    while (taken.contains('$name $n')) {
      n++;
    }
    return '$name $n';
  }

  /// Для файла переноса ([Carry]): треки — путь и теги, чтобы на другом устройстве их нашёл [relink].
  Map<String, Object?> carryJson() {
    final ownTags = {for (final o in _own) o.path: o.tags};
    Map<String, String> track(String path) => {'path': path, 'tags': ?(_tags[path] ?? ownTags[path])};
    return {
      'favorites': [for (final p in _favorites) track(p)],
      'playlists': [
        for (final p in _playlists)
          {
            'name': p.name,
            'tracks': [for (final path in p.paths) track(path)],
          },
      ],
      'own': [
        for (final o in _own) {'path': o.path, 'tags': o.tags},
      ],
    };
  }

  /// Принять перенос: своё не теряется — избранное и плейлисты дополняются без дублей, свой порядок — только если своего нет. Пути чужого устройства поправит [relink]; возвращает, сколько добавлено.
  /// Каждая запись разбирается сама: чужая или испорченная стоит только себя и считается в [skipped].
  ({int tracks, int playlists, int skipped}) takeCarry(Map<String, Object?> json) {
    var tracks = 0;
    var lists = 0;
    var skipped = 0;
    final ownTags = {for (final o in _own) o.path: o.tags};
    String? tagsOf(String path) => _tags[path] ?? ownTags[path];
    ({String path, String? tags})? read(Object? t) {
      if (t is! Map || t['path'] is! String || (t['tags'] != null && t['tags'] is! String)) {
        skipped++;
        return null;
      }
      return (path: t['path'] as String, tags: t['tags'] as String?);
    }

    List<Object?> many(Object? v) {
      if (v == null) return const [];
      if (v is List) return v;
      skipped++;
      return const [];
    }

    // Пути и теги каждого списка — множествами: перебор списка на каждый трек был квадратичным,
    // 30 000 избранных держали окно 13 с
    final index = Map<List<String>, ({Set<String> paths, Set<String> tags})>.identity();
    ({Set<String> paths, Set<String> tags}) indexOf(List<String> paths) =>
        index[paths] ??= (paths: {...paths}, tags: {for (final p in paths) ?tagsOf(p)});
    bool known(List<String> paths, ({String path, String? tags}) t) {
      final i = indexOf(paths);
      return i.paths.contains(t.path) || (t.tags != null && i.tags.contains(t.tags));
    }

    void put(List<String> paths, ({String path, String? tags})? t) {
      if (t == null || known(paths, t)) return;
      paths.add(t.path);
      if (t.tags case final tags?) _tags[t.path] ??= tags;
      final i = indexOf(paths)..paths.add(t.path);
      if (tagsOf(t.path) case final tags?) i.tags.add(tags);
      tracks++;
    }

    for (final t in many(json['favorites'])) {
      put(_favorites, read(t));
    }
    for (final p in many(json['playlists'])) {
      if (p is! Map || p['name'] is! String) {
        skipped++;
        continue;
      }
      final name = p['name'] as String;
      var list = _playlists.where((l) => l.name == name).firstOrNull;
      if (list == null) {
        list = Playlist(name);
        _playlists.add(list);
        lists++;
      }
      for (final t in many(p['tracks'])) {
        put(list.paths, read(t));
      }
    }
    if (_own.isEmpty) {
      for (final o in many(json['own'])) {
        if (o is Map && o['path'] is String && o['tags'] is String) {
          _own.add(OwnPlace(o['path'] as String, o['tags'] as String));
        } else {
          skipped++;
        }
      }
    }
    _changed();
    return (tracks: tracks, playlists: lists, skipped: skipped);
  }

  /// Память была испорчена: копии не перезаписывать пустым, пока из них не вернулись ([Keeper]).
  bool broken = false;

  /// Испорченная запись стоит только её; файл откладывается рядом ([DataHome.setAside]).
  void load() {
    _favorites.clear();
    _playlists.clear();
    _selectedPlaylist = null;
    _own.clear();
    _origins.clear();
    _tags.clear();
    if (!memory.existsSync()) return;
    T? one<T>(T Function() read) {
      try {
        return read();
      } on Object {
        broken = true;
        return null;
      }
    }

    try {
      final json = jsonDecode(memory.readAsStringSync()) as Map<String, Object?>;
      // Плеер пишет «favorites» всегда, даже пустым: без него файл не свой или испорчен
      if (!json.containsKey('favorites')) broken = true;
      List<Object?> many(String key) => one<List<Object?>?>(() => json[key] as List?) ?? const [];
      for (final path in many('favorites')) {
        if (one(() => path as String) case final path?) _favorites.add(path);
      }
      for (final p in many('playlists')) {
        final list = one(() {
          p as Map;
          // Чужое в путях стоит только себя, а не всего плейлиста
          final paths = p['paths'] as List;
          final good = [for (final path in paths) if (path is String) path];
          if (good.length != paths.length) broken = true;
          return Playlist(p['name'] as String, good, _plainName(p['cover'] as String?));
        });
        if (list != null) _playlists.add(list);
      }
      _selectedPlaylist = _playlists.where((p) => p.name == json['selectedPlaylist']).firstOrNull;
      for (final p in many('own')) {
        if (one(() => OwnPlace((p as Map)['path'] as String, p['tags'] as String)) case final place?) _own.add(place);
      }
      for (final MapEntry(:key, :value) in (one(() => json['origins'] as Map?) ?? const {}).entries) {
        final origin = one(() {
          value as Map;
          return (source: value['source'] as String, at: DateTime.parse(value['at'] as String).toLocal());
        });
        if (origin != null) _origins[key as String] = origin;
      }
      for (final MapEntry(:key, :value) in (one(() => json['tags'] as Map?) ?? const {}).entries) {
        if (one(() => value as String) case final tag?) _tags[key as String] = tag;
      }
    } on Object {
      broken = true;
    }
    if (broken) DataHome.setAside(memory);
  }

  void _changed() {
    _write();
    notifyListeners();
  }

  /// Первый запуск позади: файл есть и без избранного — иначе приветствие шло при каждом открытии (main.dart, fresh).
  void keepEmpty() {
    if (!memory.existsSync()) _write();
  }

  void _write() {
    final failed = saveJson(memory, {
      'favorites': _favorites,
      'selectedPlaylist': ?_selectedPlaylist?.name,
      'playlists': [
        for (final p in _playlists) {'name': p.name, 'paths': p.paths, 'cover': ?p.cover},
      ],
      'own': [
        for (final p in _own) {'path': p.path, 'tags': p.tags},
      ],
      'origins': {
        for (final MapEntry(:key, :value) in _origins.entries)
          key: {'source': value.source, 'at': value.at.toUtc().toIso8601String()},
      },
      'tags': _tags,
    });
    if (failed != null) trouble('Избранное и плейлисты не запомнились: ${whyNot(failed)}');
  }
}

/// Имя обложки из файла — только имя в папке обложек: «..» или путь увели бы показ и удаление за её пределы.
String? _plainName(String? name) =>
    name == null || name.isEmpty || name == '.' || name == '..' || name.contains('/') || name.contains('\\') ? null : name;
