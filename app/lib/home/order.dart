part of '../screen.dart';

const orderNames = {
  LibraryOrder.title: 'Название',
  LibraryOrder.artist: 'Исполнитель',
  LibraryOrder.album: 'Альбом',
  LibraryOrder.added: 'Дата добавления',
  LibraryOrder.own: 'Свой',
};

/// Одна сортировка на всех: после главного поля — исполнитель, альбом, название; «Ё» рядом с «е», «Å» и «É» — у «a» и «e»; дата добавления — новые первыми; [down] — наоборот; «Свой» — как есть.
List<Track> sortTracks(Iterable<Track> tracks, LibraryOrder by, {bool down = false}) {
  if (by == LibraryOrder.own) return tracks.toList();
  String key(String? s) => foldText(s ?? '');
  final fields = <String Function(Track)>[
    if (by == LibraryOrder.title) (t) => key(t.title),
    if (by == LibraryOrder.album) (t) => key(t.info.album),
    (t) => key(t.info.albumArtist ?? t.info.artist),
    (t) => key(t.info.album),
    (t) => key(t.title),
  ];
  // Ключи — один раз на трек и только когда понадобились: на 30 000 треков считать их в каждом сравнении — секунда,
  // а «Дата добавления» до полей доходит лишь при равных датах
  final keyed = [for (final t in tracks) _Keyed(t)];
  String keyAt(_Keyed k, int i) => (k.keys ??= List<String?>.filled(fields.length, null))[i] ??= fields[i](k.track);
  keyed.sort((a, b) {
    if (by == LibraryOrder.added) {
      final c = b.track.addedAt.compareTo(a.track.addedAt);
      if (c != 0) return c;
    }
    for (var i = 0; i < fields.length; i++) {
      final c = keyAt(a, i).compareTo(keyAt(b, i));
      if (c != 0) return c;
    }
    return a.track.path.compareTo(b.track.path);
  });
  final sorted = [for (final k in keyed) k.track];
  return down ? sorted.reversed.toList() : sorted;
}

List<Track> libraryOrder(Iterable<Track> tracks) => sortTracks(tracks, LibraryOrder.artist);

/// Библиотека в выбранном порядке. «Свой» — по [own]; трек с пропавшим путём (переименовали) находит место по тегам, новые — в конце.
List<Track> arrange(Iterable<Track> tracks, LibraryOrder order, List<OwnPlace> own, {bool down = false}) {
  if (order != LibraryOrder.own) return sortTracks(tracks, order, down: down);
  final sorted = libraryOrder(tracks);
  if (own.isEmpty) return sorted;
  final byPath = {for (final t in sorted) t.path: t};
  final known = {for (final p in own) p.path};
  final byTags = <String, Track>{
    for (final t in sorted)
      if (!known.contains(t.path)) OwnPlace.tagsOf(t): t,
  };
  final placed = <String>{};
  final out = <Track>[];
  for (final place in own) {
    final track = byPath[place.path] ?? byTags.remove(place.tags);
    if (track != null && placed.add(track.path)) out.add(track);
  }
  return out..addAll(sorted.where((t) => !placed.contains(t.path)));
}

String tracksLabel(int n) {
  final word = switch ((n % 10, n % 100)) {
    (1, != 11) => 'трек',
    (2 || 3 || 4, < 12 || > 14) => 'трека',
    _ => 'треков',
  };
  return '$n $word';
}

/// Выбор порядка: меню «по чему» и стрелка направления (у «Своего» её нет).
class OrderChoice extends StatelessWidget {
  const OrderChoice({
    super.key,
    required this.order,
    required this.down,
    required this.onOrder,
    required this.onFlip,
    this.ownName = 'Свой',
    this.size = 14,
  });

  final LibraryOrder order;
  final bool down;
  final ValueChanged<LibraryOrder> onOrder;
  final VoidCallback onFlip;

  final String ownName;
  final double size;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final names = {...orderNames, LibraryOrder.own: ownName};
    // Тесно (крупный шрифт телефона) — название порядка с многоточием, кнопки на месте
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Tooltip(
            message: onPhone ? '' : 'Порядок в списке',
            child: Builder(
              builder: (chip) => InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () async {
                  final chosen = await pickFrom(
                    context,
                    title: 'Порядок',
                    options: names,
                    value: order,
                    top: true,
                    anchor: chip,
                  );
                  if (chosen != null) onOrder(chosen);
                },
                child: Container(
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          names[order]!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: size, fontWeight: FontWeight.w600, color: tone.fg),
                        ),
                      ),
                      const SizedBox(width: 4),
                      GlyphIcon(Glyph.expand, size: 16, color: tone.mute),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        if (order != LibraryOrder.own)
          Knob(
            icon: down ? Glyph.arrowDown : Glyph.arrowUp,
            tip: switch ((order, down)) {
              (LibraryOrder.added, false) => 'Новые первыми',
              (LibraryOrder.added, true) => 'Старые первыми',
              (_, false) => 'От А до Я',
              (_, true) => 'От Я до А',
            },
            size: 32,
            iconSize: 18,
            onTap: onFlip,
          ),
      ],
    );
  }
}

class _Keyed {
  _Keyed(this.track);

  final Track track;
  List<String?>? keys;
}
