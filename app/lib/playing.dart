import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'glyphs.dart' as glyphs;
import 'kit.dart';
import 'library.dart';
import 'playback.dart';
import 'screen.dart' show CoverImage, Covers;

/// Что играет — одними деталями везде (мини-вид, панель, «Сейчас играет», очередь, образец в настройках); места задают только размеры.

String underOf(Track? track, {bool album = true}) =>
    [?track?.info.artist, if (album) ?track?.info.album].where((s) => s.isNotEmpty).join(' · ');

class TrackTitles extends StatelessWidget {
  const TrackTitles(
    this.track, {
    super.key,
    this.size = 13,
    this.underSize = 12,
    this.weight = FontWeight.w600,
    this.lines = 1,
    this.album = true,
    this.color,
    this.underColor,
  });

  final Track? track;
  final double size;
  final double underSize;
  final FontWeight weight;
  final int lines;
  final bool album;
  final Color? color;
  final Color? underColor;

  @override
  Widget build(BuildContext context) => TwoLines(
    track?.title ?? 'Ничего не играет',
    underOf(track, album: album),
    size: size,
    underSize: underSize,
    weight: weight,
    lines: lines,
    color: color,
    underColor: underColor,
  );
}

/// Обложка играющего: сменился трек — новая проявляется поверх.
class PlayingCover extends StatelessWidget {
  const PlayingCover({super.key, required this.track, required this.covers, this.size = 900, this.radius = 8});

  final Track? track;
  final Covers covers;

  final double size;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final track = this.track;
    if (track == null) {
      return DecoratedBox(
        decoration: BoxDecoration(color: Tone.of(context).hover, borderRadius: BorderRadius.circular(radius)),
      );
    }
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 250),
      // Во всё место: по умолчанию смена держала обложку по её размеру
      layoutBuilder: (current, previous) => Stack(fit: StackFit.expand, children: [...previous, ?current]),
      child: KeyedSubtree(
        key: ValueKey(track.path),
        child: CoverImage(path: track.path, title: track.title, covers: covers, size: size),
      ),
    );
  }
}

class TrackChange extends StatelessWidget {
  const TrackChange({super.key, required this.track, required this.child});

  final Track? track;
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
    duration: const Duration(milliseconds: 260),
    switchInCurve: Curves.easeOutCubic,
    switchOutCurve: Curves.easeInCubic,
    layoutBuilder: (current, previous) =>
        Stack(alignment: AlignmentDirectional.centerStart, children: [...previous, ?current]),
    transitionBuilder: (child, a) {
      final coming = child.key == ValueKey(track?.path);
      return FadeTransition(
        opacity: a,
        child: SlideTransition(
          position: Tween(begin: Offset(0, coming ? 0.35 : -0.35), end: Offset.zero).animate(a),
          child: child,
        ),
      );
    },
    child: KeyedSubtree(key: ValueKey(track?.path), child: child),
  );
}

/// Кнопки проигрывания: [side] — вперемешку и повтор, [skip] — назад и дальше, [disc] — играть.
({Widget shuffle, Widget previous, Widget play, Widget next, Widget repeat}) transport(
  Playback playback, {
  ({double size, double icon}) side = (size: 36, icon: 20),
  ({double size, double icon}) skip = (size: 36, icon: 20),
  double disc = 40,
}) {
  final idle = playback.current == null;
  return (
    shuffle: Knob(
      glyph: glyphs.shuffle,
      state: playback.shuffle ? 1 : 0,
      tip: playback.shuffle ? 'Вперемешку' : 'По порядку',
      on: playback.shuffle,
      size: side.size,
      iconSize: side.icon,
      onTap: () => playback.shuffle = !playback.shuffle,
    ),
    previous: Knob(
      glyph: glyphs.skipPrevious,
      tip: 'Назад',
      size: skip.size,
      iconSize: skip.icon,
      onTap: idle ? null : playback.previous,
    ),
    play: PlayDisc(playing: playback.playing, size: disc, onTap: playback.queue.isEmpty ? null : playback.togglePause),
    next: Knob(
      glyph: glyphs.skipNext,
      tip: 'Дальше',
      size: skip.size,
      iconSize: skip.icon,
      onTap: idle ? null : playback.next,
    ),
    repeat: Knob(
      glyph: glyphs.repeat,
      state: playback.repeat == Repeat.one ? 1 : 0,
      tip: switch (playback.repeat) {
        Repeat.off => 'Повтор выключен',
        Repeat.all => 'Повтор очереди',
        Repeat.one => 'Повтор трека',
      },
      on: playback.repeat != Repeat.off,
      size: side.size,
      iconSize: side.icon,
      onTap: () => playback.repeat = Repeat.values[(playback.repeat.index + 1) % 3],
    ),
  );
}

class PlaceLine extends StatelessWidget {
  const PlaceLine({super.key, required this.playback, required this.track});

  final Playback playback;
  final Track? track;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final length = track?.info.seconds ?? 0;
    return ValueListenableBuilder<double>(
      valueListenable: playback.place,
      builder: (context, at, _) {
        final part = length > 0 ? (at / length).clamp(0.0, 1.0) : 0.0;
        return ClipRRect(
          borderRadius: BorderRadius.circular(2),
          child: SizedBox(
            height: 3,
            child: Stack(
              children: [
                Positioned.fill(child: ColoredBox(color: tone.line)),
                FractionallySizedBox(
                  widthFactor: part,
                  child: const RunLine(width: double.infinity, height: 3),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Свечение обложки («Сейчас играет»): оттенок фоном сверху, размытая обложка ореолом за ней.
/// Ореол размывается один раз на трек, дальше только проявляется и «дышит» — без размытия на кадре.
class CoverGlow extends StatefulWidget {
  const CoverGlow({super.key, required this.track, required this.covers, required this.playing, required this.builder});

  final Track? track;
  final Covers covers;
  final bool playing;

  final Widget Function(BuildContext context, Widget halo) builder;

  @override
  State<CoverGlow> createState() => _CoverGlowState();
}

typedef _Aura = ({ui.Image halo, Color tint});

class _CoverGlowState extends State<CoverGlow> with SingleTickerProviderStateMixin {
  late final _breath = AnimationController(vsync: this, duration: const Duration(seconds: 4));
  late final _curve = CurvedAnimation(parent: _breath, curve: Curves.easeInOut);
  late final _glow = Tween(begin: 0.6, end: 0.9).animate(_curve);
  late final _size = Tween(begin: _haloScale * 0.97, end: _haloScale * 1.02).animate(_curve);
  final _auras = <String, _Aura?>{};
  String? _path;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _follow();
  }

  @override
  void didUpdateWidget(CoverGlow old) {
    super.didUpdateWidget(old);
    _follow();
  }

  void _follow() {
    final path = widget.track?.path;
    if (path != null && path != _path && !_auras.containsKey(path)) {
      _auras[path] = null;
      widget.covers.thumb(path).then((bytes) async {
        final aura = bytes == null ? null : await _auraOf(bytes);
        if (!mounted) return aura?.halo.dispose();
        setState(() => _auras[path] = aura);
        // Помнить два последних: прежний ещё гаснет под новым
        while (_auras.length > 2) {
          _auras.remove(_auras.keys.first)?.halo.dispose();
        }
      });
    }
    _path = path;
    if (widget.playing && Tone.of(context).motion) {
      if (!_breath.isAnimating) _breath.repeat(reverse: true);
    } else {
      _breath.stop();
    }
  }

  @override
  void dispose() {
    _curve.dispose();
    _breath.dispose();
    for (final aura in _auras.values) {
      aura?.halo.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final aura = _auras[_path];
    final tint = aura == null ? tone.bg : Color.lerp(tone.bg, aura.tint, 0.38)!;
    final halo = AnimatedSwitcher(
      duration: const Duration(milliseconds: 600),
      layoutBuilder: (current, previous) => Stack(fit: StackFit.expand, children: [...previous, ?current]),
      child: aura == null
          ? const SizedBox.expand()
          : KeyedSubtree(
              key: ValueKey(_path),
              // Своим слоем: «дыхание» не перерисовывает обложку и кнопки. Прозрачность —
              // самой картинке, не слоем (Opacity — отдельный проход по всей площади)
              child: RepaintBoundary(
                child: ScaleTransition(
                  scale: _size,
                  child: RawImage(
                    image: aura.halo,
                    fit: BoxFit.fill,
                    filterQuality: FilterQuality.medium,
                    opacity: _glow,
                  ),
                ),
              ),
            ),
    );
    return TweenAnimationBuilder<Color?>(
      tween: ColorTween(end: tint),
      duration: const Duration(milliseconds: 600),
      builder: (context, top, child) => DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [top ?? tone.bg, tone.bg],
            stops: const [0, 0.85],
          ),
        ),
        child: child,
      ),
      child: widget.builder(context, halo),
    );
  }
}

const _haloSide = 96, _haloPad = 16;

/// Ореол крупнее обложки: обложка в нём — средние 64 из 96 точек, на 12 % больше настоящей.
const _haloScale = _haloSide / (_haloSide - 2 * _haloPad) * 1.12;

/// Ореол (размытая маленькая обложка с полями) и оттенок — средний цвет с упором на насыщенное: белое и чёрное оттенка не дают.
Future<_Aura?> _auraOf(Uint8List bytes) async {
  try {
    final codec = await ui.instantiateImageCodec(bytes, targetWidth: 48, targetHeight: 48);
    final small = (await codec.getNextFrame()).image;
    codec.dispose();
    final data = await small.toByteData();
    var (r, g, b, w) = (0.0, 0.0, 0.0, 0.0);
    if (data != null) {
      for (var i = 0; i < data.lengthInBytes; i += 4) {
        final (pr, pg, pb) = (data.getUint8(i), data.getUint8(i + 1), data.getUint8(i + 2));
        final hi = math.max(pr, math.max(pg, pb)), lo = math.min(pr, math.min(pg, pb));
        final weight = (hi - lo) / 255 + 0.02;
        (r, g, b, w) = (r + pr * weight, g + pg * weight, b + pb * weight, w + weight);
      }
    }
    final tint = w == 0 ? const Color(0xFF808080) : Color.fromARGB(255, r ~/ w, g ~/ w, b ~/ w);
    final recorder = ui.PictureRecorder();
    const inner = _haloSide - 2.0 * _haloPad;
    Canvas(recorder).drawImageRect(
      small,
      const Rect.fromLTWH(0, 0, 48, 48),
      const Rect.fromLTWH(_haloPad + 0.0, _haloPad + 0.0, inner, inner),
      Paint()
        ..filterQuality = FilterQuality.medium
        ..imageFilter = ui.ImageFilter.blur(sigmaX: 7, sigmaY: 7, tileMode: TileMode.decal),
    );
    final halo = await recorder.endRecording().toImage(_haloSide, _haloSide);
    small.dispose();
    return (halo: halo, tint: tint);
  } on Object {
    return null;
  }
}

/// Волна плеера: цвета темы, пока играет — гребни скачут под бас ([Beat]); края тише середины.
class RunWave extends StatefulWidget {
  const RunWave({super.key, required this.playing});

  final bool playing;

  @override
  State<RunWave> createState() => _RunWaveState();
}

class _RunWaveState extends State<RunWave> with SingleTickerProviderStateMixin {
  late final _run = AnimationController(vsync: this, duration: const Duration(milliseconds: 2400));
  var _jumping = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _follow();
  }

  @override
  void didUpdateWidget(RunWave old) {
    super.didUpdateWidget(old);
    _follow();
  }

  void _follow() {
    if (widget.playing && Tone.of(context).motion) {
      if (!_jumping) _run.repeat();
      _jumping = true;
    } else if (_jumping) {
      _jumping = false;
      // Стихает из скачка в покой, а не замирает на нём
      _run
        ..value = 0
        ..animateTo(1, duration: const Duration(milliseconds: 700));
    }
  }

  @override
  void dispose() {
    _run.dispose();
    super.dispose();
  }

  // Своим слоем: волна перерисовывается каждый кадр, окно вокруг — нет
  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: SizedBox(
      height: 40,
      width: double.infinity,
      child: CustomPaint(painter: _Wave(_run, Tone.of(context).run)),
    ),
  );
}

class _Wave extends CustomPainter {
  _Wave(this.phase, this.colors) : super(repaint: phase);

  final Animation<double> phase;
  final List<Color> colors;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path();
    final amp = size.height * (0.07 + 0.41 * Beat.read());
    for (var x = 0.0; x <= size.width; x += 3) {
      final y = size.height / 2 + math.sin(x / 22) * amp * math.sin(x / size.width * math.pi);
      x == 0 ? path.moveTo(x, y) : path.lineTo(x, y);
    }
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3
        ..strokeCap = StrokeCap.round
        ..shader = LinearGradient(colors: colors).createShader(Offset.zero & size),
    );
  }

  @override
  bool shouldRepaint(_Wave old) => old.colors != colors;
}
