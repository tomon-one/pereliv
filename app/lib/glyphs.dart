import 'dart:math';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/animation.dart';
import 'package:flutter/painting.dart';

import 'shapes.dart';

/// Движение значков; рисунки — `assets/glyphs/*.svg` (shapes.dart). [state] 0…1 плавно, [kick] — отклик на нажатие.
typedef GlyphPaint = void Function(Canvas canvas, Size size, Color color, double state, double kick);

Paint _line(Color color, double width) => Paint()
  ..color = color
  ..style = PaintingStyle.stroke
  ..strokeWidth = width
  ..strokeCap = StrokeCap.round
  ..strokeJoin = StrokeJoin.round;

void _grid(Canvas canvas, Size size, VoidCallback draw) {
  canvas.save();
  canvas.scale(size.shortestSide / 24);
  draw();
  canvas.restore();
}

double _there(double t) => sin(pi * t.clamp(0.0, 1.0));

Path _part(Path path, double share) {
  final out = Path();
  for (final m in path.computeMetrics()) {
    out.addPath(m.extractPath(0, m.length * share.clamp(0.0, 1.0)), Offset.zero);
  }
  return out;
}

/// Толщина линии не меняется.
Path _moved(Path path, {double sx = 1, double sy = 1, double dx = 0, double dy = 0}) =>
    path.transform(Float64List.fromList([sx, 0, 0, 0, 0, sy, 0, 0, 0, 0, 1, 0, dx, dy, 0, 1]));

/// Толщина линии не меняется.
Path _scaled(Path path, double s, Offset center) =>
    _moved(path, sx: s, sy: s, dx: center.dx * (1 - s), dy: center.dy * (1 - s));

void _head(Canvas canvas, Offset at, double angle, Paint line, double size) {
  for (final side in [-1, 1]) {
    final a = angle + pi + side * 0.75;
    canvas.drawLine(at, at + Offset(cos(a), sin(a)) * size, line);
  }
}

void playPause(Canvas canvas, Size size, Color color, double state, double kick) => _grid(canvas, size, () {
  final t = Curves.easeInOutCubic.transform(state);
  final play = Shapes.of(Glyph.play), pause = Shapes.of(Glyph.pause);
  for (final id in ['left', 'right']) {
    // Обводка тем же цветом — углы скруглены.
    play[id].paint(canvas, color, Part.lerp(play[id], pause[id], t));
  }
});

void skipNext(Canvas canvas, Size size, Color color, double state, double kick) =>
    _skip(canvas, size, color, kick, Shapes.of(Glyph.skipNext), 1);

void skipPrevious(Canvas canvas, Size size, Color color, double state, double kick) =>
    _skip(canvas, size, color, kick, Shapes.of(Glyph.skipPrevious), -1);

void _skip(Canvas canvas, Size size, Color color, double kick, Shape shape, double dir) => _grid(canvas, size, () {
  final push = _there(kick);
  final arrow = shape['arrow'];
  final base = arrow.points.first.dx;
  final squeeze = 1 - 0.05 * push;
  arrow.paint(canvas, color, _moved(arrow.path, sx: squeeze, dx: base * (1 - squeeze) + dir * 3 * push));
  final bar = shape['bar'];
  bar.paint(canvas, color, _moved(bar.path, dx: dir * 1.2 * _there((kick - 0.15) / 0.85)));
});

void shuffle(Canvas canvas, Size size, Color color, double state, double kick) => _grid(canvas, size, () {
  final shape = Shapes.of(Glyph.shuffle);
  shape.paint(canvas, color);
  if (kick > 0 && kick < 1) {
    final k = Curves.easeInOutCubic.transform(kick);
    final at = state >= 0.5 ? k : 1 - k;
    final bead = _line(color, 3.4);
    for (final id in ['a', 'b']) {
      final m = shape[id].path.computeMetrics().first;
      final mid = m.length * at;
      canvas.drawPath(m.extractPath((mid - 2.5).clamp(0, m.length), (mid + 2.5).clamp(0, m.length)), bead);
    }
  }
});

void repeat(Canvas canvas, Size size, Color color, double state, double kick) => _grid(canvas, size, () {
  final track = Shapes.of(Glyph.repeat)['track'];
  final line = _line(color, track.stroke);
  final metric = track.path.computeMetrics().first;
  final half = metric.length / 2;
  final run = kick > 0 && kick < 1 ? Curves.easeInOutCubic.transform(kick) * half : 0.0;
  const gap = 4.5;
  for (final start in [run, run + half]) {
    final from = start % metric.length;
    final to = from + half - gap;
    final seg = Path();
    if (to <= metric.length) {
      seg.addPath(metric.extractPath(from, to), Offset.zero);
    } else {
      seg
        ..addPath(metric.extractPath(from, metric.length), Offset.zero)
        ..addPath(metric.extractPath(0, to - metric.length), Offset.zero);
    }
    canvas.drawPath(seg, line);
    final tip = metric.getTangentForOffset(to % metric.length)!;
    _head(canvas, tip.position, atan2(tip.vector.dy, tip.vector.dx), line, 2.8);
  }
  if (state > 0) {
    final s = Curves.easeOutBack.transform(state);
    final one = Shapes.of(Glyph.repeatOne)['one'];
    one.paint(canvas, color, _scaled(one.path, s, const Offset(12, 12)));
  }
});

void heart(Canvas canvas, Size size, Color color, double state, double kick) => _grid(canvas, size, () {
  final shape = Shapes.of(Glyph.heart)['heart'];
  final level = Curves.easeInOutCubic.transform(state);
  // Залито до верха — просто форма: вырез по сердцу на ПК (Impeller, SDF) временами собирался криво.
  if (level >= 1) {
    canvas.drawPath(shape.path, Paint()..color = color);
  } else if (level > 0) {
    canvas.save();
    canvas.clipPath(shape.path);
    final top = 21 - 18 * level;
    final wave = Path()..moveTo(0, top);
    for (var x = 0.0; x <= 24; x += 1) {
      wave.lineTo(x, top + 1.2 * sin(x / 3 + level * 8) * (1 - level));
    }
    wave
      ..lineTo(24, 24)
      ..lineTo(0, 24)
      ..close();
    canvas.drawPath(wave, Paint()..color = color);
    canvas.restore();
  }
  shape.paint(canvas, color);
  if (state > 0.5 && kick > 0 && kick < 1) {
    final k = Curves.easeOutCubic.transform(kick);
    final spark = _line(color.withValues(alpha: color.a * (1 - k)), 1.6);
    for (var i = 0; i < 6; i++) {
      final a = -pi / 2 + i * pi / 3;
      final from = const Offset(12, 12) + Offset(cos(a), sin(a)) * (9 + 4 * k);
      canvas.drawLine(from, from + Offset(cos(a), sin(a)) * 2.5 * (1 - k), spark);
    }
  }
});

void volume(Canvas canvas, Size size, Color color, double state, double kick) => _grid(canvas, size, () {
  final shape = Shapes.of(Glyph.volume);
  shape['speaker'].paint(canvas, color);
  const center = Offset(10.5, 12);
  final pulse = kick > 0 && kick < 1 ? _there(kick) : 0.0;
  for (var i = 0; i < 3; i++) {
    final shown = ((state - i / 3) * 3 + 0.02).clamp(0.0, 1.0);
    if (shown <= 0.02) continue;
    final wave = shape['wave-${i + 1}'];
    final radius = (wave.points.first - center).distance;
    final s = (radius + pulse * (0.8 + i * 0.6)) / radius;
    wave.paint(canvas, color.withValues(alpha: color.a * shown), _scaled(wave.path, s, center));
  }
  final muted = (1 - state * 30).clamp(0.0, 1.0);
  if (muted > 0) {
    final cross = Shapes.of(Glyph.mute)['cross'];
    cross.paint(canvas, color, _part(cross.path, Curves.easeOutCubic.transform(muted)));
  }
});

/// Остальные — общий отклик (`kicked` в kit.dart).
final motions = <Glyph, GlyphPaint>{
  Glyph.search: _search,
  Glyph.settings: _settings,
  Glyph.grid: _grid4,
  Glyph.playlist: _playlist,
  Glyph.album: _album,
  Glyph.close: _close,
  Glyph.back: _back,
  Glyph.add: _add,
  Glyph.refresh: _refresh,
  Glyph.download: _download,
};

void _turn(Canvas canvas, double angle) {
  canvas
    ..translate(12, 12)
    ..rotate(angle)
    ..translate(-12, -12);
}

void _search(Canvas canvas, Size size, Color color, double state, double kick) => _grid(canvas, size, () {
  final a = 2 * pi * Curves.easeInOutCubic.transform(kick.clamp(0.0, 1.0));
  canvas.translate(1.6 * sin(a), 1.6 * (cos(a) - 1));
  Shapes.of(Glyph.search).paint(canvas, color);
});

void _settings(Canvas canvas, Size size, Color color, double state, double kick) => _grid(canvas, size, () {
  final shape = Shapes.of(Glyph.settings);
  canvas.save();
  _turn(canvas, pi / 3 * Curves.easeInOutBack.transform(kick.clamp(0.0, 1.0)));
  shape['gear'].paint(canvas, color);
  canvas.restore();
  shape['hub'].paint(canvas, color);
});

void _grid4(Canvas canvas, Size size, Color color, double state, double kick) => _grid(canvas, size, () {
  final shape = Shapes.of(Glyph.grid);
  for (final (i, n) in [1, 2, 4, 3].indexed) {
    final tile = shape['tile-$n'];
    final s = 1 - 0.3 * _there((kick - i * 0.15) / 0.55);
    tile.paint(canvas, color, _scaled(tile.path, s, tile.path.getBounds().center));
  }
});

void _playlist(Canvas canvas, Size size, Color color, double state, double kick) => _grid(canvas, size, () {
  final shape = Shapes.of(Glyph.playlist);
  for (var i = 0; i < 3; i++) {
    final line = shape['line-${i + 1}'];
    line.paint(canvas, color, _moved(line.path, dx: 2.5 * _there((kick - i * 0.12) / 0.6)));
  }
  final hop = -2.5 * _there((kick - 0.2) / 0.8);
  for (final id in ['head', 'stem']) {
    shape[id].paint(canvas, color, _moved(shape[id].path, dy: hop));
  }
});

void _album(Canvas canvas, Size size, Color color, double state, double kick) => _grid(canvas, size, () {
  final shape = Shapes.of(Glyph.album);
  shape['disc'].paint(canvas, color);
  shape['hole'].paint(canvas, color);
  canvas.save();
  _turn(canvas, 2 * pi * Curves.easeInOutCubic.transform(kick.clamp(0.0, 1.0)));
  shape['groove'].paint(canvas, color);
  canvas.restore();
});

void _close(Canvas canvas, Size size, Color color, double state, double kick) => _grid(canvas, size, () {
  _turn(canvas, pi / 2 * Curves.easeInOutCubic.transform(kick.clamp(0.0, 1.0)));
  final s = 1 - 0.2 * _there(kick);
  canvas
    ..translate(12, 12)
    ..scale(s)
    ..translate(-12, -12);
  Shapes.of(Glyph.close).paint(canvas, color);
});

void _back(Canvas canvas, Size size, Color color, double state, double kick) => _grid(canvas, size, () {
  final shape = Shapes.of(Glyph.back);
  final lead = -3 * _there(kick);
  final tail = -3 * _there((kick - 0.12) / 0.88);
  final head = shape['head'], shaft = shape['shaft'];
  head.paint(canvas, color, _moved(head.path, dx: lead));
  final xs = shaft.points.map((p) => p.dx);
  final left = xs.reduce(min), right = xs.reduce(max);
  final sx = (right + tail - left - lead) / (right - left);
  shaft.paint(canvas, color, _moved(shaft.path, sx: sx, dx: left + lead - left * sx));
});

void _add(Canvas canvas, Size size, Color color, double state, double kick) => _grid(canvas, size, () {
  _turn(canvas, pi / 2 * Curves.easeOutBack.transform(kick.clamp(0.0, 1.0)));
  Shapes.of(Glyph.add).paint(canvas, color);
});

void _refresh(Canvas canvas, Size size, Color color, double state, double kick) => _grid(canvas, size, () {
  _turn(canvas, 2 * pi * Curves.easeInOutCubic.transform(kick.clamp(0.0, 1.0)));
  Shapes.of(Glyph.refresh).paint(canvas, color);
});

void _download(Canvas canvas, Size size, Color color, double state, double kick) => _grid(canvas, size, () {
  final shape = Shapes.of(Glyph.download);
  final drop = 2.5 * _there(kick);
  shape['arrow'].paint(canvas, color, _moved(shape['arrow'].path, dy: drop));
  final sag = 1.2 * _there((kick - 0.2) / 0.8);
  shape['tray'].paint(canvas, color, Path()
    ..moveTo(5, 19.5)
    ..quadraticBezierTo(12, 19.5 + 2 * sag, 19, 19.5));
});
