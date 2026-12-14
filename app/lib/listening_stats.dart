import 'dart:io';
import 'dart:math' as math;

import 'journal.dart';
import 'library.dart';
import 'lists.dart' show OwnPlace;
import 'memory.dart';

/// Местные итоги по дням. Время берётся из кадров звука в пределах одного запуска трека.
class ListeningStats {
  ListeningStats(this.data);

  final Directory data;
  final _days = <String, Map<String, Map<String, int>>>{};
  final _dirty = <String, int>{};
  int _revision = 0;
  String? _latestDay;
  ({int id, int ms})? _previous;
  int? _heardMs = 0;

  void begin() {
    _previous = null;
    _heardMs = 0;
  }

  void tick(({int id, double seconds})? now, Track? track) {
    final previous = _previous;
    _previous = null;
    if (now == null ||
        track == null ||
        !now.seconds.isFinite ||
        now.seconds < 0) {
      return;
    }
    final at = (now.seconds * 1000).round();
    _previous = (id: now.id, ms: at);
    // У перемотки и переоткрытия другой ID, но это всё ещё то же прослушивание.
    if (previous == null || previous.id != now.id || at <= previous.ms) return;
    final elapsed = at - previous.ms;
    final length = track.info.seconds;
    final threshold = length != null && length.isFinite && length > 0
        ? math.min(240000, length * 500)
        : 240000;
    final heard = _heardMs;
    final counted = heard != null && heard + elapsed >= threshold;
    if (heard != null) _heardMs = counted ? null : heard + elapsed;

    final day = DateTime.now().toIso8601String().substring(0, 10);
    _latestDay = day;
    final tracks = _days.putIfAbsent(day, () => _load(day));
    final stats = tracks.putIfAbsent(
      OwnPlace.tagsOf(track),
      () => {'ms': 0, 'plays': 0},
    );
    stats['ms'] = stats['ms']! + elapsed;
    if (counted) stats['plays'] = stats['plays']! + 1;
    final year = int.tryParse(track.info.year ?? '', radix: 10);
    if (year != null && year >= 1000 && year <= 9999) stats['year'] = year;
    _dirty[day] = (_dirty[day] ?? 0) + 1;
  }

  File _file(String day) => File('${data.path}/listening/$day.json');

  Map<String, Map<String, int>> _load(String day) {
    final (json, kept) = readKept(
      _file(day),
      (j) =>
          j is Map<String, Object?> &&
          j.values.every(
            (row) =>
                row is Map<String, Object?> &&
                row['ms'] is int &&
                (row['ms'] as int) >= 0 &&
                row['plays'] is int &&
                (row['plays'] as int) >= 0,
          ),
    );
    if (kept == Kept.lost) trouble('Статистика за $day не прочиталась');
    return (json as Map<String, Object?>?)?.map((key, row) {
          final stats = row as Map<String, Object?>;
          return MapEntry(key, {
            'ms': stats['ms'] as int,
            'plays': stats['plays'] as int,
            if (stats['year'] case final int year
                when year >= 1000 && year <= 9999)
              'year': year,
          });
        }) ??
        {};
  }

  Future<void> saveLater() async {
    final revision = ++_revision;
    for (final entry in _dirty.entries.toList()) {
      final day = entry.key;
      final failed = await saveViewJson(_file(day), _days[day]!, revision, () => revision == _revision);
      if (revision != _revision) return;
      if (failed != null) {
        trouble('Статистика за $day не сохранилась: ${whyNot(failed)}');
      } else if (_dirty[day] == entry.value) {
        // Пока шла запись, могло прибавиться время прослушивания.
        _dirty.remove(day);
      }
    }
    _forgetSavedDays();
  }

  void save() {
    _revision++;
    for (final day in _dirty.keys.toList()) {
      final failed = saveJson(_file(day), _days[day]);
      if (failed != null) {
        trouble('Статистика за $day не сохранилась: ${whyNot(failed)}');
        continue;
      }
      _dirty.remove(day);
    }
    _forgetSavedDays();
  }

  void _forgetSavedDays() => _days.removeWhere((day, _) => day != _latestDay && !_dirty.containsKey(day));
}
