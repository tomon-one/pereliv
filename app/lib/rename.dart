import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import 'edit.dart';
import 'kit.dart';
import 'library.dart';
import 'phone.dart' show renameTrack, whyNoWrite;
import 'screen.dart' show CoverImage, Covers;

typedef Rename = ({Track track, String to, String? blocked});

/// План «Назвать файлы по тегам»: без названия в тегах или с тем же именем — не в плане; имя занято — в плане, но нельзя.
List<Rename> renamePlan(List<Track> tracks) {
  final plan = <Rename>[];
  final taken = <String>{};
  for (final track in tracks) {
    final title = track.info.title;
    if (title == null || title.trim().isEmpty) continue;
    final name = fileName(track.path);
    final ext = splitName(name).ext;
    final stem = nameByTags(track.info.artist, title);
    if (stem.isEmpty || '$stem$ext' == name) continue;
    final to = '${folderOf(track.path)}/$stem$ext';
    final String? blocked;
    if (looksGarbled(stem)) {
      // Хорошее имя файла не меняется на кашу из тегов в чужой кодировке: обратно его не вернуть
      blocked = 'в тегах испорченные буквы (чужая кодировка)';
    } else if (!taken.add(to.toLowerCase())) {
      blocked = 'то же имя у другого трека';
    } else if (takenBy(track.path, to)) {
      blocked = 'такой файл уже есть';
    } else if (utf8.encode('$stem$ext').length > 255) {
      blocked = 'имя длиннее 255 байт';
    } else if (utf8.encode(to).length >= pathMost || utf8.encode('${track.path}${renameStep}9').length >= pathMost) {
      // Предел пути системы: новое имя или промежуточное (через него идёт смена регистра) не создать
      blocked = 'путь длиннее ${pathMost - 1} байт';
    } else {
      blocked = null;
    }
    plan.add((track: track, to: to, blocked: blocked));
  }
  return plan;
}

/// Теги в чужой кодировке: знак замены, управляющие C1 или кириллица cp1251/KOI8, прочитанная как Latin-1
/// («Ïåñíÿ»): почти все буквы — из À–ÿ. «Café Müller» не такая — там их меньшинство.
bool looksGarbled(String text) {
  if (text.contains('\uFFFD') || RegExp('[\u0080-\u009F]').hasMatch(text)) return true;
  final letters = RegExp(r'\p{L}', unicode: true).allMatches(text).map((m) => m[0]!).toList();
  final latin1 = letters.where((c) => c.codeUnitAt(0) >= 0xC0 && c.codeUnitAt(0) <= 0xFF).length;
  return latin1 >= 3 && latin1 * 2 >= letters.length;
}

/// Было → станет одним рядом: общие начало и конец, между ними убранное и добавленное.
({String head, String gone, String added, String tail}) nameDiff(String from, String to) {
  var a = 0;
  while (a < from.length && a < to.length && from[a] == to[a]) {
    a++;
  }
  var b = 0;
  while (b < from.length - a && b < to.length - a && from[from.length - 1 - b] == to[to.length - 1 - b]) {
    b++;
  }
  // Замена — словом целиком: «Of → of», а не «O → o» посреди «Oof»
  if (a < from.length - b && a < to.length - b) {
    bool cut(String c) => ' -.,()'.contains(c);
    while (a > 0 && !cut(to[a - 1])) {
      a--;
    }
    while (b > 0 && !cut(to[to.length - b])) {
      b--;
    }
  }
  return (
    head: to.substring(0, a),
    gone: from.substring(a, from.length - b),
    added: to.substring(a, to.length - b),
    tail: to.substring(to.length - b),
  );
}

Future<void> showRenameByTags(
  BuildContext context, {
  required List<Track> tracks,
  Covers? covers,
  required void Function(List<Saved> renamed) onDone,
}) => openWindow<void>(context, (_) => RenameByTags(tracks: tracks, covers: covers, onDone: onDone));

/// Нажатие по строке — пропустить; не вышло — остаётся в «Нельзя» с причиной.
class RenameByTags extends StatefulWidget {
  const RenameByTags({super.key, required this.tracks, required this.onDone, this.covers});

  final List<Track> tracks;
  final Covers? covers;

  final void Function(List<Saved> renamed) onDone;

  @override
  State<RenameByTags> createState() => _RenameByTagsState();
}

class _RenameByTagsState extends State<RenameByTags> {
  late final List<Rename> _plan = renamePlan(widget.tracks);

  final Set<String> _skipped = {};

  final Set<String> _gone = {};

  final Map<String, String> _failed = {};
  bool _busy = false;

  Iterable<Rename> get _ready => _plan.where((r) => r.blocked == null && !_failed.containsKey(r.track.path));

  Iterable<Rename> get _todo => _ready.where((r) => !_skipped.contains(r.track.path) && !_gone.contains(r.track.path));

  Future<void> _apply() async {
    if (_busy) return;
    setState(() => _busy = true);
    final renamed = <Saved>[];
    final todo = [..._todo];
    // Телефон: одно окно системы на все файлы
    final noWrite = await whyNoWrite([for (final r in todo) r.track.path]);
    if (noWrite != null) {
      for (final r in todo) {
        _failed[r.track.path] = 'не тронут: $noWrite';
      }
      todo.clear();
    }
    for (final r in todo) {
      try {
        await renameTrack(r.track.path, r.to);
        final one = (from: r.track.path, to: r.to);
        renamed.add(one);
        _gone.add(r.track.path);
        // Сразу, а не после всех: плеер, закрытый посреди, не оставит избранное и плейлисты на старых путях
        widget.onDone([one]);
      } on FileSystemException catch (e) {
        _failed[r.track.path] = 'не вышло: ${e.osError?.message ?? e.message}';
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 450));
    if (!mounted) return;
    setState(() => _busy = false);
    if (_failed.isNotEmpty) return;
    Navigator.pop(context);
    say('Переименовано: ${renamed.length}');
  }

  Widget _cover(Track track) => SizedBox.square(
    dimension: 28,
    child: CoverImage(path: track.path, title: track.title, covers: widget.covers, size: 28),
  );

  Widget _row(Rename r) {
    final tone = Tone.of(context);
    final from = fileName(r.track.path);
    final to = fileName(r.to);
    final d = nameDiff(from, to);
    final dot = to.lastIndexOf('.');
    final ext = dot > 0 && d.tail.length >= to.length - dot ? to.substring(dot) : '';
    final base = TextStyle(fontSize: 13, height: 18 / 13, color: tone.fg);
    final skipped = _skipped.contains(r.track.path);
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: _busy ? null : () => setState(() => skipped ? _skipped.remove(r.track.path) : _skipped.add(r.track.path)),
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 160),
        opacity: skipped ? 0.38 : 1,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            children: [
              _cover(r.track),
              const SizedBox(width: 12),
              Expanded(
                child: Text.rich(
                  TextSpan(
                    style: base,
                    children: [
                      TextSpan(text: d.head),
                      if (d.gone.isNotEmpty)
                        TextSpan(
                          text: d.gone,
                          style: TextStyle(color: tone.faint, decoration: TextDecoration.lineThrough),
                        ),
                      if (d.added.isNotEmpty)
                        TextSpan(
                          text: d.added,
                          style: TextStyle(
                            color: legible(tone.run.last, Theme.of(context).colorScheme.surface),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      TextSpan(text: d.tail.substring(0, d.tail.length - ext.length)),
                      TextSpan(
                        text: ext,
                        style: TextStyle(color: tone.faint),
                      ),
                    ],
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _blockedRow(Track track, String why) {
    final tone = Tone.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: Row(
        children: [
          _cover(track),
          const SizedBox(width: 12),
          Expanded(child: TwoLines(fileName(track.path), why, lines: 2, underColor: tone.bad)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final blocked = [
      for (final r in _plan)
        if ((r.blocked ?? _failed[r.track.path]) case final why?) (track: r.track, why: why),
    ];
    final count = _todo.length;
    final done = _failed.isNotEmpty && count == 0;
    final head = Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Caption('Назвать файлы по тегам', top: 0),
          Text(
            _plan.isEmpty
                ? 'Вид «Исполнитель - Название»'
                : onPhone
                ? 'Нажатие по строке — пропустить'
                : 'Вид «Исполнитель - Название» · нажатие по строке — пропустить',
            style: TextStyle(fontSize: 12, height: 16 / 12, color: tone.mute),
          ),
        ],
      ),
    );
    final list = _plan.isEmpty
        ? const EmptyNote('Все файлы уже названы по тегам')
        : ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            children: [
              for (final r in _ready)
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 300),
                  transitionBuilder: (child, t) => SizeTransition(
                    sizeFactor: CurvedAnimation(parent: t, curve: Curves.easeOutCubic),
                    child: FadeTransition(opacity: t, child: child),
                  ),
                  child: _gone.contains(r.track.path)
                      ? const SizedBox(key: ValueKey('gone'), width: double.infinity)
                      : KeyedSubtree(key: ValueKey(r.track.path), child: _row(r)),
                ),
              if (blocked.isNotEmpty) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Caption('Нельзя · ${blocked.length}', top: 12),
                ),
                for (final b in blocked) _blockedRow(b.track, b.why),
              ],
            ],
          );
    final Widget action = _plan.isEmpty || done
        ? FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Готово'))
        : FilledButton(onPressed: count == 0 || _busy ? null : _apply, child: Text('Переименовать $count'));
    final body = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        head,
        Flexible(child: list),
      ],
    );
    return GlassWindow(body: body, action: action, cancel: !done && _plan.isNotEmpty, width: 600);
  }
}
