part of '../side.dart';

String duration(double seconds) {
  final minutes = (seconds / 60).round();
  if (minutes < 60) return '$minutes мин';
  return '${minutes ~/ 60} ч ${minutes % 60} мин';
}

double _total(Iterable<Track> tracks) => tracks.fold(0.0, (sum, t) => sum + (t.info.seconds ?? 0));

class _ListTile extends StatefulWidget {
  const _ListTile({this.picture, this.pictureOf, required this.title, this.under, this.trailing, required this.onTap})
    : assert(picture != null || pictureOf != null);

  final Widget? picture;

  final Widget Function(bool hover)? pictureOf;
  final String title;
  final String? under;

  final Widget? trailing;
  final VoidCallback onTap;

  @override
  State<_ListTile> createState() => _ListTileState();
}

class _ListTileState extends State<_ListTile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final under = widget.under;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Material(
        type: MaterialType.transparency,
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: widget.onTap,
          onHover: widget.pictureOf == null ? null : (hover) => setState(() => _hover = hover),
          child: SizedBox(
            height: 64,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                children: [
                  SizedBox.square(dimension: 48, child: widget.pictureOf?.call(_hover) ?? widget.picture),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TwoLines(
                      widget.title,
                      under,
                      size: 14,
                      color: under == null ? (_hover ? tone.fg : tone.mute) : null,
                    ),
                  ),
                  if (widget.trailing case final trailing?)
                    trailing
                  else if (under != null)
                    GlyphIcon(Glyph.chevron, size: 20, color: tone.faint),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Collage extends StatelessWidget {
  const _Collage({required this.items, required this.covers, this.own});

  final List<({String path, String? title})> items;
  final Covers? covers;

  final File? own;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    Widget one(({String path, String? title}) t, double size) =>
        CoverImage(path: t.path, title: t.title, covers: covers, size: size);
    final own = this.own;
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: own != null
          ? Image.file(own, fit: BoxFit.cover, cacheWidth: 192)
          : switch (items.length) {
              0 => ColoredBox(
                color: tone.hover,
                child: GlyphIcon(Glyph.playlist, size: 22, color: tone.faint),
              ),
              < 4 => one(items.first, 48),
              _ => Column(
                children: [
                  for (final row in [items.sublist(0, 2), items.sublist(2, 4)])
                    Expanded(
                      child: Row(children: [for (final t in row) Expanded(child: one(t, 24))]),
                    ),
                ],
              ),
            },
    );
  }
}

/// Строка трека, как в «Прослушивании». Пропавший с диска — тусклый, не нажимается. [dim] — приглушить цветом, не слоем: слой на строку телефон не тянет.
class _Line extends StatelessWidget {
  const _Line({
    required this.title,
    this.track,
    this.covers,
    this.onTap,
    this.trailing,
    this.current,
    this.dim = 1,
  });

  final String title;
  final Track? track;
  final Covers? covers;
  final VoidCallback? onTap;
  final Widget? trailing;
  // В очереди текущий трек вынесен в карточку. Строкам не нужна анимация отметки.
  final bool? current;
  final double dim;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final missing = track == null;
    final selected = current ?? false;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Opacity(
        opacity: missing ? 0.45 : 1,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 220),
          decoration: BoxDecoration(
            color: selected ? tone.hover : tone.hover.withValues(alpha: 0),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Material(
            type: MaterialType.transparency,
            borderRadius: BorderRadius.circular(8),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: missing ? null : onTap,
              child: SizedBox(
                height: 52,
                child: Stack(
                  alignment: AlignmentDirectional.centerStart,
                  children: [
                    if (current != null)
                      Positioned(
                        left: 0,
                        top: 14,
                        bottom: 14,
                        child: AnimatedScale(
                          duration: const Duration(milliseconds: 260),
                          curve: Curves.easeOutBack,
                          scale: selected ? 1 : 0,
                          child: const RunLine(width: 2, height: double.infinity, vertical: true),
                        ),
                      ),
                    Padding(
                      padding: const EdgeInsets.only(left: 8, right: 4),
                      child: Row(
                        children: [
                          SizedBox.square(
                            dimension: 36,
                            child: DecoratedBox(
                              position: DecorationPosition.foreground,
                              decoration: BoxDecoration(
                                color: dim < 1 ? tone.raise.withValues(alpha: 1 - dim) : null,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: missing || covers == null
                                  ? GlyphIcon(Glyph.noteOff, size: 20, color: tone.faint)
                                  : CoverImage(path: track!.path, title: track!.title, covers: covers!, size: 36),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: TwoLines(
                              title,
                              missing ? 'Файла больше нет' : track!.info.artist,
                              weight: selected ? FontWeight.w600 : FontWeight.w400,
                              color: tone.fg.withValues(alpha: dim),
                              underColor: tone.mute.withValues(alpha: dim),
                            ),
                          ),
                          ?trailing,
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Widget _section(BuildContext context, String text, {String? meta, Widget? action}) => Padding(
  padding: EdgeInsets.fromLTRB(16, action == null ? 16 : 8, action == null ? 16 : 8, action == null ? 8 : 4),
  child: SizedBox(
    height: action == null ? 16 : 32,
    child: Row(
      children: [
        Expanded(child: Caption(text, top: 0, bottom: 0)),
        if (meta != null)
          Text(
            meta,
            style: TextStyle(fontSize: 12, height: 16 / 12, color: Tone.of(context).faint),
          ),
        if (action != null) ...[const SizedBox(width: 8), action],
      ],
    ),
  ),
);

class _NowCard extends StatelessWidget {
  const _NowCard({required this.playback, required this.track, required this.covers});

  final Playback playback;
  final Track track;
  final Covers covers;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(color: tone.hover, borderRadius: BorderRadius.circular(12)),
        child: Row(
          children: [
            SizedBox.square(
              dimension: 52,
              child: CoverImage(path: track.path, title: track.title, covers: covers, size: 52),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TrackTitles(track, album: false),
                  const SizedBox(height: 8),
                  PlaceLine(playback: playback, track: track),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Пропавшие с диска пропускаются при игре.
List<Track> _present(Iterable<String> paths, Map<String, Track> byPath) => [for (final p in paths) ?byPath[p]];

class _AddPicture extends StatelessWidget {
  const _AddPicture({this.hover = false});

  final bool hover;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 150),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: hover ? tone.run.last : tone.line, width: 1.5),
      ),
      child: Center(child: GlyphIcon(Glyph.add, size: 22, color: hover ? tone.fg : tone.mute)),
    );
  }
}
