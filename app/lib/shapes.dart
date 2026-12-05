import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter/widgets.dart';

/// Файлы `assets/glyphs/<имя>.svg`: поле 24×24. Имя файла — имя здесь через дефис: [skipNext] — `skip-next.svg`.
enum Glyph {
  play,
  pause,
  skipNext,
  skipPrevious,
  shuffle,
  repeat,
  repeatOne,
  heart,
  volume,
  mute,
  search,
  settings,
  grid,
  playlist,
  album,
  close,
  minimize,
  maximize,
  restore,
  back,
  expand,
  chevron,
  unfold,
  check,
  add,
  arrowUp,
  arrowDown,
  playNext,
  playLast,
  playlistAdd,
  edit,
  folder,
  folderOpen,
  trash,
  store,
  heartFull,
  note,
  noteOff,
  bars,
  alert,
  image,
  globe,
  globeSearch,
  wand,
  download,
  refresh,
  clock,
  stop,
  plusCircle,
  minusCircle,
  lock,
  pauseCircle,
  brush,
  sparkles,
  levels,
  fastForward,
  library,
  lineSpacing,
  fileMove,
  rename,
  openFull,
  hand,
  keyboard,
  bulb,
  animation,
  mouse,
  update,
  chat,
  box,
  contrast,
  bucket,
  gradient,
  arrowOut,
  blur,
  drop,
  palette,
  eye,
  cloudUp,
  key,
  imageAdd,
  badge,
  luggage,
  receipt,
  tune,
  broom,
  reset,
  bell,
  snowflake,
  sun,
  flower,
  smile,
  egg,
  terminal,
  moon,
  tie;

  String get file => 'assets/glyphs/${name.replaceAllMapped(RegExp('[A-Z0-9]'), (m) => '-${m[0]!.toLowerCase()}')}.svg';
}

/// Всё в абсолютных точках: так фигуры перетекают одна в другую точка в точку.
enum _Op { move, line, cubic, close }

class _Seg {
  const _Seg(this.op, [this.points = const []]);

  final _Op op;
  final List<Offset> points;
}

class Part {
  Part._(this.id, this._segs, this.fill, this.stroke);

  final String? id;
  final List<_Seg> _segs;

  final bool fill;

  final double stroke;

  late final Path path = _build(_segs);

  List<Offset> get points => [for (final s in _segs) ...s.points];

  void paint(Canvas canvas, Color color, [Path? as]) {
    final shape = as ?? path;
    if (fill) canvas.drawPath(shape, Paint()..color = color);
    if (stroke > 0) {
      canvas.drawPath(
        shape,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
    }
  }

  /// Устройство контуров должно совпадать, иначе ошибка.
  static Path lerp(Part a, Part b, double t) {
    if (a._segs.length != b._segs.length ||
        [for (var i = 0; i < a._segs.length; i++) a._segs[i].op != b._segs[i].op].any((x) => x)) {
      throw StateError('Части «${a.id}» и «${b.id}» устроены по-разному — не перетекают');
    }
    return _build([
      for (var i = 0; i < a._segs.length; i++)
        _Seg(a._segs[i].op, [
          for (var j = 0; j < a._segs[i].points.length; j++)
            Offset.lerp(a._segs[i].points[j], b._segs[i].points[j], t)!,
        ]),
    ]);
  }
}

Path _build(List<_Seg> segs) {
  final path = Path();
  for (final s in segs) {
    final p = s.points;
    switch (s.op) {
      case _Op.move:
        path.moveTo(p[0].dx, p[0].dy);
      case _Op.line:
        path.lineTo(p[0].dx, p[0].dy);
      case _Op.cubic:
        path.cubicTo(p[0].dx, p[0].dy, p[1].dx, p[1].dy, p[2].dx, p[2].dy);
      case _Op.close:
        path.close();
    }
  }
  return path;
}

class Shape {
  Shape._(this.parts);

  final List<Part> parts;

  Part operator [](String id) =>
      parts.firstWhere((p) => p.id == id, orElse: () => throw StateError('В рисунке нет части «$id»'));

  void paint(Canvas canvas, Color color) {
    for (final p in parts) {
      p.paint(canvas, color);
    }
  }

  /// `transform` нет: в Inkscape — «Разгруппировать» и «Применить». Чужое — явная ошибка с [name], не пустой значок.
  factory Shape.parse(String svg, String name) {
    Never bad(String why) => throw FormatException('$name: $why');
    final tags = RegExp(r'<([a-zA-Z][\w:.-]*)((?:[^>"]|"[^"]*")*)>').allMatches(svg);
    Map<String, String> attrs(String text) {
      final out = <String, String>{
        for (final m in RegExp(r'([\w:.-]+)\s*=\s*"([^"]*)"').allMatches(text)) m[1]!: m[2]!,
      };
      for (final rule in (out.remove('style') ?? '').split(';')) {
        final [key, value] = rule.contains(':') ? rule.split(':') : ['', ''];
        if (key.trim().isNotEmpty) out[key.trim()] = value.trim();
      }
      return out;
    }

    var root = <String, String>{};
    final parts = <Part>[];
    var inDefs = false;
    for (final tag in tags) {
      final kind = tag[1]!;
      final a = attrs(tag[2]!);
      final closed = tag[2]!.trimRight().endsWith('/');
      if (a.containsKey('transform')) bad('сдвиг (transform) у <$kind> — применить его в Inkscape');
      if (kind == 'svg') {
        if (a['viewBox']?.split(RegExp(r'[\s,]+')).map(double.tryParse).toList().toString() != '[0.0, 0.0, 24.0, 24.0]') {
          bad('поле не 24×24 (viewBox="${a['viewBox']}")');
        }
        root = a;
        continue;
      }
      if (kind == 'defs') {
        inDefs = !closed;
        continue;
      }
      if (inDefs || const {'g', 'title', 'desc', 'metadata'}.contains(kind) || kind.contains(':')) continue;
      final look = {...root, ...a};
      double n(String key) => double.tryParse(a[key] ?? '0') ?? bad('<$kind $key="${a[key]}">');
      final List<_Seg> segs = switch (kind) {
        'path' => _parsePath(a['d'] ?? bad('<path> без d'), (why) => bad('d у ${a['id'] ?? 'path'}: $why')),
        'circle' => _ellipse(n('cx'), n('cy'), n('r'), n('r')),
        'rect' => _rect(n('x'), n('y'), n('width'), n('height'), a.containsKey('rx') ? n('rx') : n('ry')),
        'line' => [
          _Seg(_Op.move, [Offset(n('x1'), n('y1'))]),
          _Seg(_Op.line, [Offset(n('x2'), n('y2'))]),
        ],
        'polyline' || 'polygon' => _poly(a['points'] ?? bad('<$kind> без points'), kind == 'polygon'),
        _ => bad('незнакомый элемент <$kind>'),
      };
      final fill = (look['fill'] ?? 'black') != 'none';
      final stroke = (look['stroke'] ?? 'none') == 'none'
          ? 0.0
          : double.tryParse((look['stroke-width'] ?? '1').replaceAll('px', '')) ?? bad('stroke-width');
      parts.add(Part._(a['id'], segs, fill, stroke));
    }
    if (parts.isEmpty) bad('пустой рисунок');
    return Shape._(parts);
  }
}

abstract final class Shapes {
  static final _all = <Glyph, Shape>{};

  static Future<void> load() async {
    await Future.wait([
      for (final g in Glyph.values) rootBundle.loadString(g.file).then((svg) => _all[g] = Shape.parse(svg, g.file)),
    ]);
  }

  static void loadFiles() {
    for (final g in Glyph.values) {
      _all[g] = Shape.parse(File(g.file).readAsStringSync(), g.file);
    }
  }

  static Shape of(Glyph g) => _all[g] ?? (throw StateError('Значок ${g.file} не загружен'));
}

class GlyphIcon extends StatelessWidget {
  const GlyphIcon(this.glyph, {super.key, this.size, this.color});

  final Glyph glyph;
  final double? size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final theme = IconTheme.of(context);
    final side = size ?? theme.size ?? 24;
    final ink = color ?? theme.color ?? const Color(0xFF000000);
    return SizedBox.square(
      dimension: side,
      child: Center(
        child: CustomPaint(
          size: Size.square(side),
          painter: _Still(glyph, ink.withValues(alpha: ink.a * (theme.opacity ?? 1))),
        ),
      ),
    );
  }
}

class _Still extends CustomPainter {
  _Still(this.glyph, this.color);

  final Glyph glyph;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.shortestSide / 24);
    Shapes.of(glyph).paint(canvas, color);
  }

  @override
  bool shouldRepaint(_Still old) => old.glyph != glyph || old.color != color;
}


final _number = RegExp(r'[-+]?(?:\d*\.\d+|\d+\.?)(?:[eE][-+]?\d+)?');

List<_Seg> _poly(String text, bool close) {
  final n = [for (final m in _number.allMatches(text)) double.parse(m[0]!)];
  return [
    for (var i = 0; i + 1 < n.length; i += 2) _Seg(i == 0 ? _Op.move : _Op.line, [Offset(n[i], n[i + 1])]),
    if (close) const _Seg(_Op.close),
  ];
}

List<_Seg> _ellipse(double cx, double cy, double rx, double ry) => [
  _Seg(_Op.move, [Offset(cx + rx, cy)]),
  ..._arc(Offset(cx + rx, cy), rx, ry, 0, false, true, Offset(cx - rx, cy)),
  ..._arc(Offset(cx - rx, cy), rx, ry, 0, false, true, Offset(cx + rx, cy)),
  const _Seg(_Op.close),
];

List<_Seg> _rect(double x, double y, double w, double h, double r) {
  r = min(r, min(w, h) / 2);
  if (r <= 0) {
    return _poly('$x,$y ${x + w},$y ${x + w},${y + h} $x,${y + h}', true);
  }
  final out = <_Seg>[
    _Seg(_Op.move, [Offset(x + r, y)]),
  ];
  void line(double px, double py) => out.add(_Seg(_Op.line, [Offset(px, py)]));
  void turn(Offset from, Offset to) => out.addAll(_arc(from, r, r, 0, false, true, to));
  line(x + w - r, y);
  turn(Offset(x + w - r, y), Offset(x + w, y + r));
  line(x + w, y + h - r);
  turn(Offset(x + w, y + h - r), Offset(x + w - r, y + h));
  line(x + r, y + h);
  turn(Offset(x + r, y + h), Offset(x, y + h - r));
  line(x, y + r);
  turn(Offset(x, y + r), Offset(x + r, y));
  out.add(const _Seg(_Op.close));
  return out;
}

class _Scan {
  _Scan(this.s);

  final String s;
  var i = 0;

  void _skip() {
    while (i < s.length && ' \t\n\r,'.contains(s[i])) {
      i++;
    }
  }

  bool get done {
    _skip();
    return i >= s.length;
  }

  bool get number {
    _skip();
    return i < s.length && '+-.0123456789'.contains(s[i]);
  }

  String? command() {
    _skip();
    if (i < s.length && RegExp('[MmLlHhVvCcSsQqTtAaZz]').hasMatch(s[i])) return s[i++];
    return null;
  }

  double read() {
    _skip();
    final m = _number.matchAsPrefix(s, i);
    if (m == null) throw FormatException('ждали число у знака $i');
    i = m.end;
    return double.parse(m[0]!);
  }

  bool flag() {
    _skip();
    if (i < s.length && (s[i] == '0' || s[i] == '1')) return s[i++] == '1';
    throw FormatException('ждали флаг дуги у знака $i');
  }
}

List<_Seg> _parsePath(String d, Never Function(String) bad) {
  final scan = _Scan(d);
  final out = <_Seg>[];
  var at = Offset.zero;
  var start = Offset.zero;
  // Для S и T — отражение опорной точки кривой перед ними.
  Offset? lastCubic;
  Offset? lastQuad;
  String? cmd;
  try {
    while (!scan.done) {
      cmd = scan.command() ?? (scan.number && cmd != null ? cmd : bad('ждали команду у знака ${scan.i}'));
      final rel = cmd.toLowerCase() == cmd && cmd != 'z';
      Offset pt() {
        final x = scan.read(), y = scan.read();
        return rel ? at + Offset(x, y) : Offset(x, y);
      }

      final cubicBefore = lastCubic, quadBefore = lastQuad;
      lastCubic = lastQuad = null;
      switch (cmd.toUpperCase()) {
        case 'M':
          at = start = pt();
          out.add(_Seg(_Op.move, [at]));
          cmd = rel ? 'l' : 'L';
        case 'L':
          at = pt();
          out.add(_Seg(_Op.line, [at]));
        case 'H':
          final x = scan.read();
          at = Offset(rel ? at.dx + x : x, at.dy);
          out.add(_Seg(_Op.line, [at]));
        case 'V':
          final y = scan.read();
          at = Offset(at.dx, rel ? at.dy + y : y);
          out.add(_Seg(_Op.line, [at]));
        case 'C' || 'S':
          final c1 = cmd.toUpperCase() == 'C' ? pt() : (cubicBefore == null ? at : at * 2 - cubicBefore);
          final c2 = pt(), p = pt();
          out.add(_Seg(_Op.cubic, [c1, c2, p]));
          lastCubic = c2;
          at = p;
        case 'Q' || 'T':
          final q = cmd.toUpperCase() == 'Q' ? pt() : (quadBefore == null ? at : at * 2 - quadBefore);
          final p = pt();
          out.add(_Seg(_Op.cubic, [at + (q - at) * (2 / 3), p + (q - p) * (2 / 3), p]));
          lastQuad = q;
          at = p;
        case 'A':
          final rx = scan.read(), ry = scan.read(), turn = scan.read();
          final large = scan.flag(), sweep = scan.flag();
          final p = pt();
          out.addAll(_arc(at, rx, ry, turn, large, sweep, p));
          at = p;
        case 'Z':
          out.add(const _Seg(_Op.close));
          at = start;
          cmd = null;
      }
    }
  } on FormatException catch (e) {
    bad(e.message);
  }
  if (out.isEmpty || out.first.op != _Op.move) bad('контур не начинается с M');
  return out;
}

/// По приложению F.6 стандарта SVG.
List<_Seg> _arc(Offset from, double rx, double ry, double turnDeg, bool large, bool sweep, Offset to) {
  if (from == to) return const [];
  rx = rx.abs();
  ry = ry.abs();
  if (rx == 0 || ry == 0) return [_Seg(_Op.line, [to])];
  final phi = turnDeg * pi / 180;
  final c = cos(phi), s = sin(phi);
  final dx = (from.dx - to.dx) / 2, dy = (from.dy - to.dy) / 2;
  final x1 = c * dx + s * dy, y1 = -s * dx + c * dy;
  final lambda = x1 * x1 / (rx * rx) + y1 * y1 / (ry * ry);
  if (lambda > 1) {
    rx *= sqrt(lambda);
    ry *= sqrt(lambda);
  }
  final top = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1;
  final bottom = rx * rx * y1 * y1 + ry * ry * x1 * x1;
  var k = sqrt(max(0.0, top / bottom));
  if (large == sweep) k = -k;
  final cx1 = k * rx * y1 / ry, cy1 = -k * ry * x1 / rx;
  final center = Offset(c * cx1 - s * cy1 + (from.dx + to.dx) / 2, s * cx1 + c * cy1 + (from.dy + to.dy) / 2);
  double angle(double ux, double uy, double vx, double vy) => atan2(ux * vy - uy * vx, ux * vx + uy * vy);
  final ux = (x1 - cx1) / rx, uy = (y1 - cy1) / ry;
  final t0 = angle(1, 0, ux, uy);
  var span = angle(ux, uy, (-x1 - cx1) / rx, (-y1 - cy1) / ry);
  if (!sweep && span > 0) span -= 2 * pi;
  if (sweep && span < 0) span += 2 * pi;
  final n = max(1, (span.abs() / (pi / 2) - 1e-9).ceil());
  final step = span / n;
  final h = 4 / 3 * tan(step / 4);
  Offset point(double t) {
    final x = rx * cos(t), y = ry * sin(t);
    return center + Offset(c * x - s * y, s * x + c * y);
  }

  Offset slope(double t) {
    final x = -rx * sin(t), y = ry * cos(t);
    return Offset(c * x - s * y, s * x + c * y);
  }

  return [
    for (var i = 0; i < n; i++)
      _Seg(_Op.cubic, [
        point(t0 + i * step) + slope(t0 + i * step) * h,
        point(t0 + (i + 1) * step) - slope(t0 + (i + 1) * step) * h,
        i == n - 1 ? to : point(t0 + (i + 1) * step),
      ]),
  ];
}
