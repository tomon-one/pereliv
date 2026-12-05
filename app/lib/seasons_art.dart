part of 'seasons.dart';

// Рисунки праздников: фон окна и украшения на верхнем краю панели проигрывания, окон и образца. [seed]: 0 — панель, 1 — образец в настройках, дальше — прочие окна.

double _spot(int i, int salt) => _spots[i * 7919 + salt] ??= Random(i * 7919 + salt).nextDouble();
final _spots = <int, double>{};

Paint _fill(Color c, [double a = 1]) => Paint()..color = c.withValues(alpha: c.a * a);

/// Главное сидит справа у панели и в настройках (слева над образцом — подпись «Облик»); в прочих окнах — то справа, то слева.
double _seat(Size size, int seed, double from) => switch (seed) {
  0 || 1 => size.width - from,
  _ => seed.isEven ? size.width - from : from,
};

void _turn(Canvas canvas, Offset at, double turn) => canvas
  ..save()
  ..translate(at.dx, at.dy)
  ..rotate(turn);

/// Мелким окнам — не каждому: каждому третьему.
bool _skip(int seed) => seed >= 2 && seed % 3 != 2;

void _scatter(Size size, double step, double keep, void Function(Offset at, int i) draw) {
  var i = 0;
  for (var y = step * 0.5; y < size.height + step; y += step) {
    for (var x = step * 0.4; x < size.width + step; x += step, i++) {
      if (_spot(i, 1) > keep) continue;
      draw(Offset(x + (_spot(i, 2) - 0.5) * step * 0.7, y + (_spot(i, 3) - 0.5) * step * 0.7), i);
    }
  }
}


void _snow(Canvas canvas, Size size, double t, bool dark) {
  final flake = _fill(dark ? Colors.white : const Color(0xFF7FA7C9), dark ? 0.35 : 0.45);
  final count = (size.width * size.height / 9000).clamp(20, 140).round();
  for (var i = 0; i < count; i++) {
    final r = 1.2 + 2.2 * _spot(i, 5);
    // Крупные — ближе и быстрее
    final fall = (14 + 22 * r) * t;
    final y = (_spot(i, 6) * (size.height + 20) + fall) % (size.height + 20) - 10;
    final x = _spot(i, 7) * size.width + 10 * sin(t * 0.8 + i);
    canvas.drawCircle(Offset(x, y), r, flake);
  }
}

void _snowCap(Canvas canvas, Size size, int seed) {
  if (size.width < 120) return;
  const inset = 14.0;
  final path = Path()..moveTo(inset, 1);
  final bumps = (size.width / 80).ceil();
  final step = (size.width - 2 * inset) / bumps;
  for (var i = 0; i < bumps; i++) {
    final h = 2.5 + 3 * _spot(i, seed + 11);
    final x = inset + step * i;
    path.cubicTo(x + step * 0.3, -h * 1.4, x + step * 0.7, -h * 1.4, x + step, 0.5);
  }
  path.close();
  canvas.drawPath(path, Paint()..color = const Color(0xFFF4FAFF));
  canvas.drawPath(
    path,
    Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = const Color(0x3363A4D6),
  );
  if (!_skip(seed)) _flake(canvas, Offset(_seat(size, seed, 40), -14), 7);
}

void _flake(Canvas canvas, Offset c, double r) {
  final line = Paint()
    ..color = const Color(0xFF8CCBF0)
    ..strokeWidth = 1.6
    ..strokeCap = StrokeCap.round;
  for (var k = 0; k < 6; k++) {
    final a = k * pi / 3;
    final end = c + Offset(cos(a), sin(a)) * r;
    canvas.drawLine(c, end, line);
    final mid = c + Offset(cos(a), sin(a)) * r * 0.55;
    for (final s in [-1, 1]) {
      canvas.drawLine(mid, mid + Offset(cos(a + s * 0.7), sin(a + s * 0.7)) * r * 0.35, line);
    }
  }
}


Path _heart(Offset c, double s) => Path()
  ..moveTo(c.dx, c.dy + s * 0.35)
  ..cubicTo(c.dx - s * 1.1, c.dy - s * 0.25, c.dx - s * 0.45, c.dy - s * 1.0, c.dx, c.dy - s * 0.45)
  ..cubicTo(c.dx + s * 0.45, c.dy - s * 1.0, c.dx + s * 1.1, c.dy - s * 0.25, c.dx, c.dy + s * 0.35);

void _hearts(Canvas canvas, Size size, double t, bool dark) {
  for (var i = 0; i < 16; i++) {
    final s = 6 + 8 * _spot(i, 21);
    final rise = (12 + 10 * _spot(i, 22)) * t;
    final y = size.height + 20 - (_spot(i, 23) * (size.height + 40) + rise) % (size.height + 40);
    final x = _spot(i, 24) * size.width + 12 * sin(t * 0.6 + i);
    final fade = (y / size.height).clamp(0.0, 1.0);
    canvas.drawPath(_heart(Offset(x, y), s), _fill(const Color(0xFFFF5C8A), (dark ? 0.18 : 0.22) * fade));
  }
}

void _heartsPerch(Canvas canvas, Size size, int seed) {
  if (size.width < 120 || _skip(seed)) return;
  final x = _seat(size, seed, 44);
  canvas.drawPath(_heart(Offset(x, -8), 12), _fill(const Color(0xFFE91E63)));
  canvas.drawPath(_heart(Offset(x - 6, -10), 4), _fill(Colors.white, 0.5));
  _turn(canvas, Offset(x + (x < size.width / 2 ? 20 : -20), -6), x < size.width / 2 ? 0.35 : -0.35);
  canvas.drawPath(_heart(Offset.zero, 8), _fill(const Color(0xFFFF8FB1)));
  canvas.restore();
}


void _sun(Canvas canvas, Size size, double t, bool dark) {
  final c = Offset(size.width * 0.85, size.height * 0.12);
  final r = size.shortestSide * 0.22;
  canvas.drawCircle(
    c,
    r * 2.4,
    Paint()
      ..shader = RadialGradient(
        colors: [
          const Color(0xFFFFB300).withValues(alpha: dark ? 0.16 : 0.20),
          const Color(0x00FFB300),
        ],
      ).createShader(Rect.fromCircle(center: c, radius: r * 2.4)),
  );
  final ray = Paint()
    ..color = const Color(0xFFFFC107).withValues(alpha: dark ? 0.14 : 0.2)
    ..strokeWidth = 6
    ..strokeCap = StrokeCap.round;
  for (var k = 0; k < 14; k++) {
    final a = k * 2 * pi / 14 + t * 0.05;
    canvas.drawLine(c + Offset(cos(a), sin(a)) * r * 1.2, c + Offset(cos(a), sin(a)) * r * 1.7, ray);
  }
  canvas.drawCircle(c, r, _fill(const Color(0xFFFFC107), dark ? 0.12 : 0.18));
}

void _pancakes(Canvas canvas, Size size, int seed) {
  if (size.width < 120 || _skip(seed)) return;
  final x = _seat(size, seed, 46);
  for (var k = 0; k < 4; k++) {
    final y = -4.0 - k * 4.5;
    final w = 40.0 - k * 1.5;
    final r = Rect.fromCenter(center: Offset(x + (k.isEven ? 0 : 1.5), y), width: w, height: 8);
    canvas.drawOval(r, _fill(const Color(0xFFD9862B)));
    canvas.drawOval(r.deflate(1.5).translate(0, -1), _fill(const Color(0xFFF2B65A)));
  }
  canvas.drawRRect(
    RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(x + 2, -24), width: 12, height: 7),
      const Radius.circular(2),
    ),
    _fill(const Color(0xFFFFF3B0)),
  );
}


void _petals(Canvas canvas, Size size, double t, bool dark) {
  for (var i = 0; i < 22; i++) {
    final fall = (16 + 14 * _spot(i, 31)) * t;
    final y = (_spot(i, 32) * (size.height + 20) + fall) % (size.height + 20) - 10;
    final x = _spot(i, 33) * size.width + 18 * sin(t * 0.7 + i);
    _turn(canvas, Offset(x, y), t * 0.8 + i);
    final color = i.isEven ? const Color(0xFFF06292) : const Color(0xFFFFD54F);
    canvas.drawOval(Rect.fromCenter(center: Offset.zero, width: 9, height: 5), _fill(color, dark ? 0.22 : 0.3));
    canvas.restore();
  }
}

void _mimosa(Canvas canvas, Size size, int seed) {
  if (size.width < 140 || _skip(seed)) return;
  final x = _seat(size, seed, 70);
  final dir = x > size.width / 2 ? -1.0 : 1.0;
  final stem = Paint()
    ..color = const Color(0xFF6B8E23)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 2
    ..strokeCap = StrokeCap.round;
  canvas.drawPath(
    Path()
      ..moveTo(x - dir * 40, -2)
      ..quadraticBezierTo(x, -14, x + dir * 40, -6),
    stem,
  );
  for (var k = 0; k < 5; k++) {
    final at = Offset(x - dir * 30 + dir * k * 15, -9 - 4 * sin(k * 0.9));
    canvas.drawOval(
      Rect.fromCenter(center: at + const Offset(0, 4), width: 10, height: 3),
      _fill(const Color(0xFF7CB342)),
    );
    for (var b = 0; b < 4; b++) {
      final o = Offset(_spot(k * 4 + b, seed + 41) * 10 - 5, -_spot(k * 4 + b, seed + 42) * 9);
      canvas.drawCircle(at + o, 3.2, _fill(const Color(0xFFFFD54F)));
      canvas.drawCircle(at + o + const Offset(-0.8, -0.8), 1.2, _fill(const Color(0xFFFFF3A0)));
    }
  }
}


const _party = [Color(0xFF00C853), Color(0xFFFFC400), Color(0xFFFF3D00), Color(0xFF2979FF), Color(0xFFD500F9)];

void _confetti(Canvas canvas, Size size, double t, bool dark) {
  for (var i = 0; i < 34; i++) {
    final fall = (20 + 20 * _spot(i, 51)) * t;
    final y = (_spot(i, 52) * (size.height + 20) + fall) % (size.height + 20) - 10;
    final x = _spot(i, 53) * size.width + 8 * sin(t + i);
    _turn(canvas, Offset(x, y), t * 2 + i);
    canvas.drawRect(
      Rect.fromCenter(center: Offset.zero, width: 6, height: 3 + 2 * cos(t * 3 + i).abs()),
      _fill(_party[i % _party.length], dark ? 0.3 : 0.4),
    );
    canvas.restore();
  }
}

void _partyHat(Canvas canvas, Size size, int seed) {
  if (size.width < 120 || _skip(seed)) return;
  final x = _seat(size, seed, 42);
  _turn(canvas, Offset(x, 0), x < size.width / 2 ? -0.3 : 0.3);
  final hat = Path()
    ..moveTo(-12, 0)
    ..lineTo(0, -32)
    ..lineTo(12, 0)
    ..close();
  canvas.drawPath(hat, _fill(const Color(0xFF2979FF)));
  canvas.save();
  canvas.clipPath(hat);
  for (var k = 0; k < 4; k++) {
    canvas.drawRect(Rect.fromLTWH(-14, -6.0 - k * 8, 28, 3.5), _fill(const Color(0xFFFFC400)));
  }
  canvas.restore();
  canvas.drawCircle(const Offset(0, -33), 4, _fill(const Color(0xFFFF3D00)));
  canvas.restore();
  final nose = Offset(x + (x < size.width / 2 ? 26 : -26), -7);
  canvas.drawCircle(nose, 7, _fill(const Color(0xFFE53935)));
  canvas.drawCircle(nose + const Offset(-2.2, -2.4), 2, _fill(Colors.white, 0.7));
}


const _eggColors = [Color(0xFF80DEEA), Color(0xFFF48FB1), Color(0xFFFFF59D), Color(0xFFB39DDB), Color(0xFFA5D6A7)];

void _egg(Canvas canvas, Offset c, double h, Color color, int pattern, [double a = 1]) {
  final r = Rect.fromCenter(center: c, width: h * 0.76, height: h);
  canvas.save();
  canvas.clipPath(Path()..addOval(r));
  canvas.drawRect(r, _fill(color, a));
  final band = _fill(Colors.white, 0.75 * a);
  if (pattern.isEven) {
    canvas.drawRect(Rect.fromLTWH(r.left, c.dy - h * 0.08, r.width, h * 0.16), band);
  } else {
    for (var k = -1; k <= 1; k++) {
      canvas.drawCircle(c + Offset(k * h * 0.2, k.isEven ? 0 : -h * 0.15), h * 0.07, band);
    }
  }
  canvas.restore();
}

void _eggs(Canvas canvas, Size size, double t, bool dark) {
  _scatter(size, max(140.0, size.shortestSide / 3), 0.45, (at, i) {
    _turn(canvas, at, 0.3 * sin(t * 0.5 + i));
    _egg(canvas, Offset.zero, 18 + 8 * _spot(i, 4), _eggColors[i % _eggColors.length], i, dark ? 0.16 : 0.24);
    canvas.restore();
  });
}

void _eggsPerch(Canvas canvas, Size size, int seed) {
  if (size.width < 120 || _skip(seed)) return;
  final x = _seat(size, seed, 46);
  _egg(canvas, Offset(x - 16, -9), 20, _eggColors[(seed + 1) % 5], 0);
  _egg(canvas, Offset(x + 16, -9), 20, _eggColors[(seed + 3) % 5], 2);
  _turn(canvas, Offset(x, -11), 0.25);
  _egg(canvas, Offset.zero, 24, _eggColors[seed % 5], 1);
  canvas.restore();
}


/// Цифра [bit] с прозрачностью [level] из восьми — раскладывается раз и помнится: раскладка букв на кадре дорога.
final _bits = <int, TextPainter>{};

TextPainter _bit(int bit, int level, bool dark) => _bits.putIfAbsent(
  bit * 100 + level * 2 + (dark ? 1 : 0),
  () => TextPainter(
    text: TextSpan(
      text: '$bit',
      style: TextStyle(
        fontFamily: 'monospace',
        fontSize: 14,
        color: (dark ? const Color(0xFF00E676) : const Color(0xFF00A152)).withValues(
          alpha: (dark ? 0.24 : 0.32) * (1 - level / 8),
        ),
      ),
    ),
    textDirection: TextDirection.ltr,
  )..layout(),
);

/// Лист цифр: 0 и 1 в восьми прозрачностях, нарисован раз (вдвое крупнее — чёткость на плотных экранах).
/// Весь дождь — одним drawAtlas: ~140 абзацев на кадр держали тему на 6–9 % ядра (D32-2).
final _sheets = <bool, ui.Image>{};
const _cell = Size(12, 20);
const _sharp = 2.0;

ui.Image _sheet(bool dark) => _sheets[dark] ??= () {
  final record = ui.PictureRecorder();
  final canvas = Canvas(record)..scale(_sharp);
  for (var bit = 0; bit < 2; bit++) {
    for (var level = 0; level < 8; level++) {
      _bit(bit, level, dark).paint(canvas, Offset(bit * _cell.width, level * _cell.height));
    }
  }
  return record.endRecording().toImageSync((2 * _cell.width * _sharp).ceil(), (8 * _cell.height * _sharp).ceil());
}();

void _digits(Canvas canvas, Size size, double t, bool dark) {
  final columns = (size.width / 36).ceil();
  final places = <RSTransform>[];
  final cuts = <Rect>[];
  for (var c = 0; c < columns; c++) {
    if (_spot(c, 61) < 0.5) continue;
    final speed = 20 + 30 * _spot(c, 62);
    final head = (_spot(c, 63) * (size.height + 200) + speed * t) % (size.height + 200);
    for (var k = 0; k < 8; k++) {
      final y = head - k * 18;
      if (y < -20 || y > size.height) continue;
      final bit = (c * 31 + k + (t * 2).floor()) % 2;
      places.add(RSTransform.fromComponents(
        rotation: 0,
        scale: 1 / _sharp,
        anchorX: 0,
        anchorY: 0,
        translateX: c * 36.0 + 10,
        translateY: y,
      ));
      cuts.add(Rect.fromLTWH(bit * _cell.width * _sharp, k * _cell.height * _sharp, _cell.width * _sharp, _cell.height * _sharp));
    }
  }
  if (places.isEmpty) return;
  canvas.drawAtlas(_sheet(dark), places, cuts, null, null, null, Paint()..filterQuality = FilterQuality.medium);
}

void _coffee(Canvas canvas, Size size, int seed) {
  if (size.width < 120 || _skip(seed)) return;
  final x = _seat(size, seed, 44);
  final cup = RRect.fromRectAndCorners(
    Rect.fromLTWH(x - 11, -22, 22, 22),
    bottomLeft: const Radius.circular(6),
    bottomRight: const Radius.circular(6),
    topLeft: const Radius.circular(2),
    topRight: const Radius.circular(2),
  );
  canvas.drawRRect(cup, _fill(const Color(0xFF37474F)));
  canvas.drawRect(Rect.fromLTWH(x - 9, -20, 18, 3), _fill(const Color(0xFF6D4C41)));
  canvas.drawArc(
    Rect.fromLTWH(x + 7, -17, 11, 11),
    -pi / 2,
    pi,
    false,
    Paint()
      ..color = const Color(0xFF37474F)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3,
  );
  final steam = Paint()
    ..color = const Color(0x99B0BEC5)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.6
    ..strokeCap = StrokeCap.round;
  for (final dx in [-4.0, 3.0]) {
    canvas.drawPath(
      Path()
        ..moveTo(x + dx, -26)
        ..quadraticBezierTo(x + dx - 4, -31, x + dx, -35)
        ..quadraticBezierTo(x + dx + 4, -39, x + dx, -43),
      steam,
    );
  }
  final code = TextPainter(
    text: const TextSpan(
      text: '</>',
      style: TextStyle(fontFamily: 'monospace', fontSize: 13, fontWeight: FontWeight.w700, color: Color(0xFF00E676)),
    ),
    textDirection: TextDirection.ltr,
  )..layout();
  code.paint(canvas, Offset(x + (x < size.width / 2 ? 22 : -22 - code.width), -code.height - 1));
}


void _halloween(Canvas canvas, Size size, double t, bool dark) {
  final glow = Rect.fromLTWH(0, size.height * 0.45, size.width, size.height * 0.55);
  canvas.drawRect(
    glow,
    Paint()
      ..shader = LinearGradient(
        begin: Alignment.bottomCenter,
        end: Alignment.topCenter,
        colors: [
          const Color(0xFFFF7A1A).withValues(alpha: dark ? 0.16 : 0.10),
          const Color(0x00FF7A1A),
        ],
      ).createShader(glow),
  );
  _scatter(size, max(150.0, size.shortestSide / 3), 0.5, (at, i) {
    if (i.isEven) {
      _pumpkin(canvas, at, 9 + 9 * _spot(i, 4), 0.75 + 0.25 * sin(t * 2.2 + i), dark ? 0.32 : 0.42);
    } else {
      _candy(canvas, at, 8 + 3 * _spot(i, 5), _spot(i, 6) * pi, _party[i % _party.length], dark ? 0.28 : 0.38);
    }
  });
  for (var b = 0; b < 3; b++) {
    final phase = t * (0.05 + 0.03 * b) + b * 2.1;
    final at = Offset(
      size.width * (0.5 + 0.38 * sin(phase + b)),
      size.height * (0.12 + 0.06 * b) + 14 * sin(phase * 3),
    );
    _bat(
      canvas,
      at,
      10.0 + 3 * b,
      sin(t * 6 + b * 1.7),
      (dark ? const Color(0xFF9B4DCA) : const Color(0xFF3A2150)),
      0.35,
    );
  }
}

void _pumpkinPerch(Canvas canvas, Size size, int seed) {
  if (size.width < 120 || _skip(seed)) return;
  final x = _seat(size, seed, 40);
  _pumpkin(canvas, Offset(x, -12), 14, 1, 1);
  final side = x > size.width / 2 ? -1.0 : 1.0;
  _candy(canvas, Offset(x + side * 30, -5), 9, 0.3, _party[seed % _party.length], 1);
  if (seed <= 1) _candy(canvas, Offset(x + side * 50, -4), 8, -0.5, _party[(seed + 2) % _party.length], 1);
}

void _pumpkin(Canvas canvas, Offset c, double r, double flame, double a) {
  final body = _fill(const Color(0xFFFF7A1A), a);
  final rib = _fill(const Color(0xFFD9600F), a);
  canvas.drawOval(Rect.fromCenter(center: c + Offset(-0.45 * r, 0), width: r * 1.3, height: r * 1.7), rib);
  canvas.drawOval(Rect.fromCenter(center: c + Offset(0.45 * r, 0), width: r * 1.3, height: r * 1.7), rib);
  canvas.drawOval(Rect.fromCenter(center: c, width: r * 1.35, height: r * 1.75), body);
  canvas.drawRRect(
    RRect.fromRectAndRadius(
      Rect.fromCenter(center: c + Offset(r * 0.1, -r * 0.95), width: r * 0.28, height: r * 0.5),
      Radius.circular(r * 0.1),
    ),
    _fill(const Color(0xFF6B8E23), a),
  );
  final light = _fill(const Color(0xFFFFE08A), a * flame);
  for (final side in [-1.0, 1.0]) {
    canvas.drawPath(
      Path()
        ..moveTo(c.dx + side * r * 0.45, c.dy - r * 0.12)
        ..lineTo(c.dx + side * r * 0.18, c.dy - r * 0.12)
        ..lineTo(c.dx + side * r * 0.32, c.dy - r * 0.4)
        ..close(),
      light,
    );
  }
  canvas.drawPath(
    Path()
      ..moveTo(c.dx - r * 0.5, c.dy + r * 0.15)
      ..quadraticBezierTo(c.dx, c.dy + r * 0.7, c.dx + r * 0.5, c.dy + r * 0.15)
      ..quadraticBezierTo(c.dx, c.dy + r * 0.4, c.dx - r * 0.5, c.dy + r * 0.15),
    light,
  );
}

void _candy(Canvas canvas, Offset c, double s, double turn, Color color, double a) {
  _turn(canvas, c, turn);
  final wrap = _fill(color, a);
  for (final side in [-1.0, 1.0]) {
    canvas.drawPath(
      Path()
        ..moveTo(side * s * 0.45, 0)
        ..lineTo(side * s * 1.05, -s * 0.42)
        ..lineTo(side * s * 1.05, s * 0.42)
        ..close(),
      wrap,
    );
  }
  canvas.drawOval(Rect.fromCenter(center: Offset.zero, width: s * 1.2, height: s * 0.8), wrap);
  canvas.drawLine(
    Offset(-s * 0.2, -s * 0.38),
    Offset(s * 0.1, s * 0.38),
    Paint()
      ..color = Colors.white.withValues(alpha: 0.7 * a)
      ..strokeWidth = s * 0.14,
  );
  canvas.restore();
}

void _bat(Canvas canvas, Offset c, double w, double flap, Color color, double a) {
  final up = w * 0.5 * flap;
  final path = Path()
    ..moveTo(c.dx, c.dy)
    ..quadraticBezierTo(c.dx - w * 0.5, c.dy - up - w * 0.2, c.dx - w, c.dy - up * 0.6)
    ..quadraticBezierTo(c.dx - w * 0.7, c.dy + w * 0.05, c.dx - w * 0.45, c.dy + w * 0.12)
    ..quadraticBezierTo(c.dx - w * 0.25, c.dy + w * 0.02, c.dx, c.dy + w * 0.22)
    ..quadraticBezierTo(c.dx + w * 0.25, c.dy + w * 0.02, c.dx + w * 0.45, c.dy + w * 0.12)
    ..quadraticBezierTo(c.dx + w * 0.7, c.dy + w * 0.05, c.dx + w, c.dy - up * 0.6)
    ..quadraticBezierTo(c.dx + w * 0.5, c.dy - up - w * 0.2, c.dx, c.dy)
    ..close();
  canvas.drawPath(path, _fill(color, a));
}


Path _tiePath(double k) => Path()
  ..moveTo(-2.8 * k, -2 * k)
  ..lineTo(2.8 * k, -2 * k)
  ..lineTo(1.7 * k, 1.6 * k)
  ..lineTo(3.2 * k, 11 * k)
  ..lineTo(0, 15 * k)
  ..lineTo(-3.2 * k, 11 * k)
  ..lineTo(-1.7 * k, 1.6 * k)
  ..close();

void _ties(Canvas canvas, Size size, double t, bool dark) {
  for (var i = 0; i < 16; i++) {
    final fall = (12 + 10 * _spot(i, 71)) * t;
    final y = (_spot(i, 72) * (size.height + 40) + fall) % (size.height + 40) - 20;
    final x = _spot(i, 73) * size.width + 10 * sin(t * 0.5 + i);
    _turn(canvas, Offset(x, y), 0.35 * sin(t * 0.9 + i * 1.7));
    final color = i.isEven ? const Color(0xFF3F6FB5) : const Color(0xFFC9934A);
    canvas.drawPath(_tiePath(0.8 + 0.5 * _spot(i, 74)), _fill(color, dark ? 0.24 : 0.3));
    canvas.restore();
  }
}

void _hat(Canvas canvas, Size size, int seed) {
  if (size.width < 120 || _skip(seed)) return;
  final x = _seat(size, seed, 46);
  const felt = Color(0xFF2F3E56);
  canvas.drawPath(
    Path()
      ..moveTo(x - 13, -5)
      ..lineTo(x - 11, -19)
      ..quadraticBezierTo(x - 6, -23, x, -19)
      ..quadraticBezierTo(x + 6, -23, x + 11, -19)
      ..lineTo(x + 13, -5)
      ..close(),
    _fill(felt),
  );
  canvas.drawRect(Rect.fromLTRB(x - 12.6, -9, x + 12.6, -5.5), _fill(const Color(0xFFC9934A)));
  canvas.drawRRect(
    RRect.fromRectAndRadius(Rect.fromLTRB(x - 24, -6, x + 24, -1), const Radius.circular(3)),
    _fill(felt),
  );
}
