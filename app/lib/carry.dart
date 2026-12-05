import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'journal.dart' show Journal, trouble;
import 'kit.dart' show onPhone;
import 'lists.dart';
import 'look.dart';
import 'memory.dart';
import 'seasons.dart' show seasons;

/// Файл переноса коллекции: темы, избранное, списки, порядок; без ключей и журнала.
/// Путь трека на другом устройстве иной — находит [Lists.relink]; подпись без привязки к машине.
class Carry {
  const Carry({required this.collected, required this.lists, this.themes = const [], this.version = 1});

  final Set<String> collected;

  final Map<String, Object?> lists;

  /// Свои темы человека (Palette.toJson): настройки обещают «темы» в переносе, а не только собранные сезонные.
  final List<Object?> themes;

  /// Больше [known] — файл новой версии плеера: эта его не разберёт и не делает вид, что нового нет.
  final int version;

  static const known = 1;

  bool get newer => version > known;

  static const fileName = 'Перелив — коллекция.pereliv';

  static final _key = utf8.encode('pereliv-carry-1');

  String pack() {
    final body = base64Url.encode(
      utf8.encode(
        jsonEncode({
          'v': known,
          'collected': [...collected],
          'lists': lists,
          'themes': themes,
        }),
      ),
    );
    return '$body.${Hmac(sha256, _key).convert(utf8.encode(body))}';
  }

  static Carry? read(String text) {
    try {
      final [body, mark] = text.trim().split('.');
      if (Hmac(sha256, _key).convert(utf8.encode(body)).toString() != mark) return null;
      final json = jsonDecode(utf8.decode(base64Url.decode(body))) as Map<String, Object?>;
      final v = json['v'] is int ? json['v'] as int : known;
      if (v > known) return Carry(collected: const {}, lists: const {}, version: v);
      return Carry(
        collected: {for (final n in json['collected'] as List? ?? const []) if (n is String) n},
        lists: json['lists'] is Map ? (json['lists'] as Map).cast<String, Object?>() : const {},
        themes: json['themes'] is List ? json['themes'] as List : const [],
      );
    } on Object {
      return null;
    }
  }

  static Carry? readFile(File file) {
    try {
      return read(file.readAsStringSync());
    } on FileSystemException {
      return null;
    }
  }

  String? writeFile(File file) {
    try {
      file.parent.createSync(recursive: true);
      writeAtomic(file, utf8.encode(pack()));
      return null;
    } on FileSystemException catch (e) {
      return e.osError?.message ?? e.message;
    }
  }
}

/// Копия в «Документах» (телефон): удаление плеера её не трогает.
File documentsCopy() => File('/storage/emulated/0/Documents/Перелив/${Carry.fileName}');

/// Запасное имя копии в «Документах», когда прежний файл чужой (от прошлой установки).
File docsSpare(File main) => File(main.path.replaceFirst('.pereliv', ' (эта установка).pereliv'));

/// Копия для резервной копии Android: только эта папка разрешена правилами (`data_extraction_rules.xml`).
File androidCopy(Directory data) => File('${data.path}/backup/${Carry.fileName}');

/// Держит копии свежими, принимает файл переноса, возвращает коллекцию на новой установке.
class Keeper {
  Keeper({required this.look, required this.lists, required this.data, required this.relink});

  final Look look;
  final Lists lists;

  final Directory data;

  final void Function() relink;

  Carry get carry => Carry(
    collected: look.ownCollected,
    lists: lists.carryJson(),
    themes: [for (final t in look.themes) t.toJson()],
  );

  String take(Carry carry) {
    // Только настоящие сезоны: ключ подписи в исходниках, и поддельный файл собирал бы все темы и мусорные имена
    final known = {for (final s in seasons) s.name};
    final taken = carry.collected.intersection(known);
    final themes = taken.difference(look.ownCollected).length;
    if (themes > 0) {
      look.update((l) {
        for (final name in taken) {
          l.collect(name);
        }
      });
    }
    final mine = look.takeThemes(carry.themes);
    final (:tracks, :playlists, :skipped) = lists.takeCarry(carry.lists);
    relink();
    return [
      if (themes > 0) 'тем: $themes',
      if (mine > 0) 'своих тем: $mine',
      if (playlists > 0) 'плейлистов: $playlists',
      if (tracks > 0) 'треков: $tracks',
      if (skipped > 0) 'не прочитано записей: $skipped',
    ].join(', ');
  }

  /// Новая установка: берётся копия Android или «Документов». «Документы» прошлой установки Android не показывает без «Доступа ко всем файлам» (Google Play) — тогда только руками.
  String? restoreIfFresh({required bool fresh}) {
    if (!fresh) return null;
    for (final file in [androidCopy(data), if (onPhone) documentsCopy()]) {
      final carry = Carry.readFile(file);
      if (carry == null || carry.newer) continue;
      final added = take(carry);
      // Копия была — значит, её держали: флажок новой установки (look.json ещё нет) её не стирает
      look.update((l) => file.path == androidCopy(data).path ? l.keepAndroid = true : l.keepDocs = true);
      _keeping = look.keepAndroid;
      lists.broken = false;
      look.collectionBroken = false;
      return added.isEmpty ? null : added;
    }
    return null;
  }

  Timer? _soon;

  void start() {
    look.addListener(_later);
    lists.addListener(_later);
  }

  void _later() {
    _soon?.cancel();
    _soon = Timer(const Duration(seconds: 2), keep);
  }

  /// Флажок копии Android, каким его видели прошлый раз: убирается копия только когда человек его выключил,
  /// а не когда флажка нет (look.json пропал или испорчен).
  bool? _keeping;

  /// Не записалось — в журнал, без сообщения: копия запасная.
  void keep() {
    // Испорченные списки и коллекцию поверх целой копии не писать
    if (lists.broken || look.collectionBroken) return;
    final copy = androidCopy(data);
    if (look.keepAndroid) {
      if (carry.writeFile(copy) case final why?) Journal.note('Копия Android не записалась: $why');
    } else if (_keeping == true) {
      deleteQuietly(copy);
    }
    _keeping = look.keepAndroid;
    // Файл прошлой установки не перезаписывать: он чужой.
    if (onPhone && look.keepDocs) {
      final main = documentsCopy();
      // Файл прошлой установки Android не даёт перезаписать (он чужой): тогда — рядом, своим именем
      final why = carry.writeFile(main) == null ? null : carry.writeFile(docsSpare(main));
      if (why != null) {
        Journal.note('Копия в «Документах» не записалась: $why');
        if (!_docsSaid) trouble('Копия коллекции в «Документах» не записывается: $why');
        _docsSaid = true;
      } else {
        _docsSaid = false;
      }
    }
  }

  bool _docsSaid = false;
}
