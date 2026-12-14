import 'dart:convert';
import 'dart:io';
import 'dart:math' show max, min;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show timeDilation;

import 'kit.dart';
import 'memory.dart';
import 'seasons.dart';
import 'journal.dart';

class Palette {
  const Palette(this.name, this.colors, {this.seedAt = 0});

  final String name;
  final List<Color> colors;
  final int seedAt;

  Color get seed => colors[seedAt.clamp(0, colors.length - 1)];

  Iterable<Color> get backgroundColors => seedAt * 2 >= colors.length ? colors.reversed : colors;

  Map<String, Object> toJson() => {
    'name': name,
    'colors': [for (final c in colors) c.toARGB32()],
    'seedAt': seedAt,
  };

  /// [own] — из списка своих тем: имя готовой или сезонной там не подменяет цвета кодовыми (0.1.x такое имя
  /// разрешала), тема остаётся своей и получает отличное имя.
  static Palette? fromJson(Object? j, {bool own = false}) {
    if (j is! Map) return null;
    final name = j['name'];
    final numbers = j['colors'];
    if (name is! String || name.trim().isEmpty || numbers is! List) return null;
    final colors = [
      for (final n in numbers.take(paletteMost))
        if (n is int) Color(0xFF000000 | n),
    ];
    if (colors.isEmpty) return null;
    // Цвета готовых и сезонных — из кода, не из файла.
    for (final p in [...readyPalettes, for (final s in seasons) s.palette]) {
      if (p.name == name.trim()) {
        if (!own) return p;
        final at = j['seedAt'];
        return Palette('${name.trim()} (своя)', colors, seedAt: at is int ? at : 0);
      }
    }
    // Старое имя «закат» читается как «Cloudless».
    if (name == 'закат') return cloudless;
    final at = j['seedAt'];
    return Palette(name.trim(), colors, seedAt: at is int ? at : 0);
  }

  @override
  bool operator ==(Object other) =>
      other is Palette && other.name == name && other.seedAt == seedAt && listEquals(other.colors, colors);

  @override
  int get hashCode => Object.hash(name, seedAt, Object.hashAll(colors));
}

/// На шести переход — каша.
const paletteMost = 5;

const themesMost = 13;

const paletteOwn = 'своя';

const pereliv = Palette('Перелив', [Color(0xFF6FA8DC), Color(0xFF8B7CF6)]);

const readyPalettes = <Palette>[
  pereliv,
  Palette('янтарный', [Color(0xFFFFB020)]),
  Palette('бирюзовый', [Color(0xFF12B886)]),
  Palette('лавандовый', [Color(0xFF8B5CF6)]),
  Palette('малиновый', [Color(0xFFF0476B)]),
  Palette('графит', [Color(0xFF8E8E93)]),
  // Средний главный: светлый край пропал бы на светлой теме, тёмный — на тёмной.
  Palette('монохром', [Color(0xFFE6E6E6), Color(0xFFA6A6A6), Color(0xFF5C5C5C)], seedAt: 1),
  Palette('северное', [Color(0xFF12B886), Color(0xFF4C9AFF), Color(0xFF8B5CF6)]),
  // Закат: фиолетовый → пурпурный → роза → тёплый коричневый
  Palette(
    'Vice',
    [Color(0xFF6B3FBE), Color(0xFF7C3F92), Color(0xFF8E5163), Color(0xFF9C6A45)],
    seedAt: 2,
  ),
  cloudless,
];

const cloudless = Palette('Cloudless', [Color(0xFFF58031), Color(0xFFCB5985), Color(0xFFA132D9)], seedAt: 2);

bool isGrey(Color c) => HSVColor.fromColor(c).saturation < 0.08;

Color? colorFromHex(String text) {
  final clean = text.trim().replaceFirst('#', '');
  if (clean.length != 6) return null;
  final v = int.tryParse(clean, radix: 16);
  return v == null ? null : Color(0xFF000000 | v);
}

String hexOf(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

/// По короткой дуге оттенка: в RGB оранжевый→фиолетовый даёт бурую полосу.
({List<Color> colors, List<double> stops}) arc(List<Color> line, {double step = 30}) {
  if (line.length < 2) {
    final one = line.isEmpty ? pereliv.seed : line.first;
    return (colors: [one, one], stops: [0.0, 1.0]);
  }
  final colors = <Color>[];
  final stops = <double>[];
  final last = line.length - 1;
  for (var i = 0; i < last; i++) {
    final a = HSLColor.fromColor(line[i]);
    final b = HSLColor.fromColor(line[i + 1]);
    var turn = (b.hue - a.hue) % 360;
    if (turn > 180) turn -= 360;
    final parts = isGrey(line[i]) || isGrey(line[i + 1]) ? 1 : (turn.abs() / step).ceil().clamp(1, 6);
    for (var s = 0; s < parts; s++) {
      final k = s / parts;
      colors.add(
        HSLColor.fromAHSL(
          1,
          (a.hue + turn * k) % 360,
          a.saturation + (b.saturation - a.saturation) * k,
          a.lightness + (b.lightness - a.lightness) * k,
        ).toColor(),
      );
      stops.add((i + k) / last);
    }
  }
  colors.add(line[last]);
  stops.add(1);
  return (colors: colors, stops: stops);
}

enum Shade {
  system('Система', ThemeMode.system),
  light('Светлая', ThemeMode.light),
  dark('Тёмная', ThemeMode.dark);

  const Shade(this.label, this.mode);

  final String label;
  final ThemeMode mode;
}

enum Tint {
  none('нет', 0),
  light('слегка', 0.10),
  fair('заметно', 0.22),
  strong('сильно', 0.38);

  const Tint(this.label, this.amount);

  final String label;
  final double amount;
}

enum Slope {
  up('снизу вверх', Alignment.bottomCenter, Alignment.topCenter),
  down('сверху вниз', Alignment.topCenter, Alignment.bottomCenter),
  right('слева направо', Alignment.centerLeft, Alignment.centerRight),
  left('справа налево', Alignment.centerRight, Alignment.centerLeft),
  rise('из угла вверх', Alignment.bottomLeft, Alignment.topRight),
  fall('из угла вниз', Alignment.topLeft, Alignment.bottomRight),
  round('из середины', Alignment.center, Alignment.center);

  const Slope(this.label, this.from, this.to);

  final String label;
  final Alignment from;
  final Alignment to;

  Gradient gradient(List<Color> colors, List<double> stops) => this == round
      ? RadialGradient(colors: colors, stops: stops, radius: 0.9)
      : LinearGradient(colors: colors, stops: stops, begin: from, end: to);
}

enum Opening {
  left('Как при закрытии'),
  maximized('Развёрнутое'),
  normal('Обычное');

  const Opening(this.label);

  final String label;
}

/// Skia легче Impeller (10 % ядра и 178 МБ против 13 % и 384–602); Impeller — запасной при артефактах.
enum Renderer {
  skia('Skia'),
  impeller('Impeller');

  const Renderer(this.label);

  final String label;
}

class Look extends ChangeNotifier {
  Look([this.memory]);

  final File? memory;

  Shade shade = Shade.dark;
  Palette palette = pereliv;

  List<Palette> themes = [];

  Tint tint = Tint.none;

  bool runs = true;
  Slope slope = Slope.up;

  double veil = 1;

  static const minVeil = 0.85;

  /// Слабая видеокарта телефона не тянет (прокрутка 45 кадров вместо 90): там выключено.
  bool blur = !onPhone;
  Opening opening = Opening.left;
  Renderer renderer = Renderer.skia;
  bool tips = true;
  bool motion = true;

  bool wheel = true;

  /// Переживает удаление плеера.
  bool keepDocs = onPhone;

  bool keepAndroid = false;

  bool remindSeasons = true;

  Size? size;
  bool maximized = false;

  /// Лежат отдельно, с подписью ([readCollection]): правкой файла не собрать.
  Set<String> collected = {};

  /// Добавлены флагом проверочной сборки: не помнить и не переносить.
  Set<String> _flagged = {};

  Set<String> get ownCollected => collected.difference(_flagged);

  void collect(String name) {
    collected.add(name);
    _flagged.remove(name);
  }

  File? get _vault => memory == null ? null : File('${memory!.parent.path}/collection.dat');

  String seasonKey = '';
  Palette? beforeSeason;

  /// collection.dat не прочёлся: копии коллекции им не перезаписывать, пока из них не вернулись ([Keeper]).
  bool collectionBroken = false;

  void load() {
    if (_vault case final vault?) {
      final read = readCollection(vault);
      collectionBroken = read == null;
      if (read == null) {
        try {
          vault.copySync('${vault.path}.broken');
        } on FileSystemException {
          // Не отложилась — копия коллекции всё равно не перезапишется
        }
      }
      collected = read ?? {};
    }
    if (allThemes) {
      _flagged = {for (final s in seasons) s.name}.difference(collected);
      collected = {...collected, ..._flagged};
    }
    try {
      final j = jsonDecode(memory!.readAsStringSync()) as Map<String, Object?>;
      // Поле неверного типа — только оно по умолчанию.
      T? read<T>(String key) => switch (j[key]) {
        final T value => value,
        _ => null,
      };
      shade = Shade.values.asNameMap()[j['shade']] ?? shade;
      palette = Palette.fromJson(j['palette']) ?? palette;
      themes = [
        for (final t in (read<List<Object?>>('themes') ?? const []).take(themesMost)) ?Palette.fromJson(t, own: true),
      ];
      tint = Tint.values.asNameMap()[j['tint']] ?? tint;
      runs = read<bool>('runs') ?? runs;
      slope = Slope.values.asNameMap()[j['slope']] ?? slope;
      // Ниже 0,85 текст на стекле не сделать читаемым сразу на тёмном и на светлом, что просвечивает
      veil = (read<num>('veil')?.toDouble() ?? veil).clamp(minVeil, 1.0);
      blur = read<bool>('blur') ?? blur;
      opening = Opening.values.asNameMap()[j['opening']] ?? opening;
      renderer = Renderer.values.asNameMap()[j['renderer']] ?? renderer;
      tips = read<bool>('tips') ?? tips;
      motion = read<bool>('motion') ?? motion;
      wheel = read<bool>('wheel') ?? wheel;
      keepDocs = read<bool>('keepDocs') ?? keepDocs;
      keepAndroid = read<bool>('keepAndroid') ?? keepAndroid;
      remindSeasons = read<bool>('remindSeasons') ?? remindSeasons;
      final w = read<num>('width')?.toDouble();
      final h = read<num>('height')?.toDouble();
      size = w != null && h != null && w >= 240 && h >= 150 && w <= 20000 && h <= 20000 ? Size(w, h) : null;
      maximized = read<bool>('maximized') ?? maximized;
      seasonKey = read<String>('seasonKey') ?? '';
      beforeSeason = Palette.fromJson(j['beforeSeason']);
    } on Object {
      // Нет памяти или испорчена — как по умолчанию
    }
    _applyMotion();
  }

  void update(void Function(Look l) change) {
    change(this);
    _applyMotion();
    _save();
    notifyListeners();
  }

  void tryPalette(Palette p) {
    palette = p;
    notifyListeners();
  }

  void saveTheme(String name, List<Color> colors) {
    final named = Palette(name.trim(), colors);
    update((l) {
      final at = l.themes.indexWhere((t) => t.name.toLowerCase() == named.name.toLowerCase());
      if (at >= 0) {
        l.themes[at] = named;
      } else if (l.themes.length < themesMost) {
        l.themes.add(named);
      }
      l.palette = named;
    });
  }

  /// Свои темы и коллекция остаются.
  void reset() => update((l) {
    l.shade = Shade.dark;
    l.palette = pereliv;
    l.tint = Tint.none;
    l.runs = true;
    l.slope = Slope.up;
    l.veil = 1;
    l.blur = !onPhone;
    l.opening = Opening.left;
    l.renderer = Renderer.skia;
    l.tips = true;
    l.motion = true;
    l.wheel = true;
    l.remindSeasons = true;
    l.keepDocs = onPhone;
    l.keepAndroid = false;
  });

  void forgetTheme(Palette theme) => update((l) => l.themes.remove(theme));

  /// Свои темы из переноса: с тем же именем — не дублируются, сверх [themesMost] — не берутся. Сколько встало.
  int takeThemes(List<Object?> json) {
    var added = 0;
    update((l) {
      for (final one in json) {
        final t = Palette.fromJson(one, own: true);
        if (t == null || l.themes.length >= themesMost) continue;
        if (l.themes.any((have) => have.name.toLowerCase() == t.name.toLowerCase())) continue;
        l.themes.add(t);
        added++;
      }
    });
    return added;
  }

  void rememberWindow(Size? normal, bool max) {
    if (normal != null && normal.width >= 240 && normal.height >= 150) size = normal;
    maximized = max;
    _save();
  }

  /// Всё движущееся доезжает за один кадр.
  void _applyMotion() => timeDilation = motion ? 1 : 0.001;

  void _save() {
    final memory = this.memory;
    if (memory == null) return;
    if (writeCollection(_vault!, ownCollected) case final why?) trouble('Коллекция тем не запомнилась: $why');
    final failed = saveJson(memory, {
      'shade': shade.name,
      'palette': palette.toJson(),
      'themes': [for (final t in themes) t.toJson()],
      'tint': tint.name,
      'runs': runs,
      'slope': slope.name,
      'veil': veil,
      'blur': blur,
      'opening': opening.name,
      'renderer': renderer.name,
      'tips': tips,
      'motion': motion,
      'wheel': wheel,
      'keepDocs': keepDocs,
      'keepAndroid': keepAndroid,
      'remindSeasons': remindSeasons,
      'width': ?size?.width,
      'height': ?size?.height,
      'maximized': maximized,
      'seasonKey': seasonKey,
      'beforeSeason': ?beforeSeason?.toJson(),
    });
    if (failed != null) trouble('Облик не запомнился: ${whyNot(failed)}');
  }
}

class LookShade extends ThemeExtension<LookShade> {
  const LookShade(this.sample, this.backdrop, this.slope);

  final LinearGradient sample;
  final BoxDecoration? backdrop;
  final Slope slope;

  static LinearGradient sampleFor(Palette palette, Color bg) {
    final colors = palette.backgroundColors;
    final run = arc([Color.lerp(bg, colors.first, 0.3)!, ...colors]);
    return LinearGradient(colors: run.colors, stops: run.stops);
  }

  @override
  LookShade copyWith({LinearGradient? sample, BoxDecoration? backdrop, Slope? slope}) =>
      LookShade(sample ?? this.sample, backdrop ?? this.backdrop, slope ?? this.slope);

  @override
  LookShade lerp(LookShade? other, double t) {
    if (other == null || t == 0) return this;
    if (t == 1) return other;
    final a = backdrop?.gradient;
    final b = other.backdrop?.gradient;
    final BoxDecoration? back;
    final aligned = switch ((a, b)) {
      (final LinearGradient from, final LinearGradient to) => from.begin == to.begin && from.end == to.end,
      (RadialGradient(), RadialGradient()) => true,
      _ => false,
    };
    if (a == b) {
      back = other.backdrop;
    } else if (aligned && a != null && b != null && slope == other.slope) {
      // Начало градиента принимает новую палитру раньше его конца.
      final stops = [for (var i = 0; i <= 16; i++) i / 16];
      final colors = [
        for (final stop in stops)
          Color.lerp(_atStop(a, stop), _atStop(b, stop), (1.4 * t - stop).clamp(0, 0.4) / 0.4)!,
      ];
      back = BoxDecoration(gradient: slope.gradient(colors, stops));
    } else {
      back = BoxDecoration.lerp(backdrop, other.backdrop, t);
    }
    return LookShade(LinearGradient.lerp(sample, other.sample, t)!, back, other.slope);
  }

  static Color _atStop(Gradient gradient, double stop) {
    final stops = gradient.stops!;
    final colors = gradient.colors;
    for (var i = 1; i < stops.length; i++) {
      if (stop <= stops[i]) {
        return Color.lerp(colors[i - 1], colors[i], (stop - stops[i - 1]) / (stops[i] - stops[i - 1]))!;
      }
    }
    return colors.last;
  }

  @override
  bool operator ==(Object other) =>
      other is LookShade && other.sample == sample && other.backdrop == backdrop && other.slope == slope;

  @override
  int get hashCode => Object.hash(sample, backdrop, slope);
}

ColorScheme washed(ColorScheme base, Color accent, double amount) {
  if (amount <= 0 || isGrey(accent)) return base;
  final hue = HSLColor.fromColor(accent).hue;
  // Светлота — от Material: контраст с текстом прежний.
  Color wash(Color c) {
    final was = HSLColor.fromColor(c);
    return was.withHue(hue).withSaturation((was.saturation + amount).clamp(0.0, 1.0)).toColor();
  }

  return base.copyWith(
    surface: wash(base.surface),
    surfaceDim: wash(base.surfaceDim),
    surfaceBright: wash(base.surfaceBright),
    surfaceContainerLowest: wash(base.surfaceContainerLowest),
    surfaceContainerLow: wash(base.surfaceContainerLow),
    surfaceContainer: wash(base.surfaceContainer),
    surfaceContainerHigh: wash(base.surfaceContainerHigh),
    surfaceContainerHighest: wash(base.surfaceContainerHighest),
    outlineVariant: wash(base.outlineVariant),
    outline: wash(base.outline),
  );
}

/// Оттенок темы на своей светлоте, но не ценой чтения: не влезает по контрасту с текстом —
/// берём ближе к фону, и так до самого фона.
Color _lit(HSLColor base, double sat, double hue, double target, double share, ColorScheme plain) {
  for (var k = share; k > 0.01; k /= 2) {
    final c = HSLColor.fromAHSL(1, hue, sat, base.lightness + (target - base.lightness) * k).toColor();
    if (_readable(c, plain)) return c;
  }
  return HSLColor.fromAHSL(1, hue, sat, base.lightness).toColor();
}

bool _readable(Color ground, ColorScheme plain) {
  double ratio(Color a, Color b) {
    final x = a.computeLuminance();
    final y = b.computeLuminance();
    return (max(x, y) + 0.05) / (min(x, y) + 0.05);
  }

  return ratio(plain.onSurface, ground) >= 4.5 && ratio(plain.primary, ground) >= 3;
}

BoxDecoration? backdrop(ColorScheme plain, Palette palette, Tint tint, Slope slope) {
  if (tint.amount <= 0) return null;
  final base = HSLColor.fromColor(plain.surface);
  final bright = HSLColor.fromColor(plain.surfaceBright).lightness;
  final dim = HSLColor.fromColor(plain.surfaceDim).lightness;
  final far = (bright - base.lightness).abs() >= (dim - base.lightness).abs() ? bright : dim;
  // При полном размахе светлая тема теряет контраст текста.
  final away = base.lightness + (far - base.lightness) * tint.amount / Tint.strong.amount * 0.75;
  final grey = isGrey(palette.seed);
  final sat = grey ? base.saturation : (base.saturation + tint.amount).clamp(0.0, 1.0);
  // Цвет темы светит своей светлотой: иначе «сильно» — всё равно почти чёрное.
  // Серая палитра — как раньше, без своей светлоты.
  final share = tint.amount / Tint.strong.amount * 0.8;
  final line = [
    for (final c in palette.backgroundColors)
      if (!grey && !isGrey(c))
        (hue: HSLColor.fromColor(c).hue, light: HSLColor.fromColor(c).lightness)
      else
        (hue: base.hue, light: away),
  ];
  if (line.isEmpty) line.add((hue: base.hue, light: base.lightness));
  final ends = [
    for (final (i, p) in line.indexed)
      _lit(
        base,
        sat,
        p.hue,
        base.lightness + (p.light - base.lightness) * (line.length == 1 ? 1 : i / (line.length - 1)),
        grey ? 1 : share,
        plain,
      ),
  ];
  if (ends.length == 1) ends.insert(0, HSLColor.fromAHSL(1, line.first.hue, sat, base.lightness).toColor());
  final run = arc(ends, step: 60);
  return BoxDecoration(gradient: slope.gradient(run.colors, run.stops));
}

ThemeData themeFor(Look look, Brightness brightness) {
  final p = look.palette;
  final dark = brightness == Brightness.dark;
  final seeded = ColorScheme.fromSeed(
    seedColor: p.seed,
    brightness: brightness,
    dynamicSchemeVariant: isGrey(p.seed) ? DynamicSchemeVariant.monochrome : DynamicSchemeVariant.rainbow,
  );
  final base = dark ? Tone.dark : Tone.light;
  final plain = seeded.copyWith(
    surface: base.bg,
    surfaceDim: dark ? const Color(0xFF0F1013) : const Color(0xFFEFEEE9),
    surfaceBright: dark ? const Color(0xFF23242A) : const Color(0xFFFFFFFF),
    surfaceContainerLowest: dark ? const Color(0xFF111215) : const Color(0xFFFFFFFF),
    surfaceContainerLow: dark ? const Color(0xFF18191C) : const Color(0xFFF3F2EF),
    surfaceContainer: base.raise,
    surfaceContainerHigh: dark ? const Color(0xFF212226) : const Color(0xFFEFEEEA),
    surfaceContainerHighest: dark ? const Color(0xFF26272C) : const Color(0xFFE8E7E2),
    onSurface: base.fg,
    onSurfaceVariant: base.mute,
    outline: base.faint,
    outlineVariant: dark ? const Color(0xFF2A2B30) : const Color(0xFFDDDCD7),
    error: base.bad,
  );
  final scheme = washed(plain, p.seed, look.tint.amount);
  final back = look.runs ? backdrop(plain, p, look.tint, look.slope) : null;
  final tone = base.copyWith(
    bg: scheme.surface,
    raise: dark ? scheme.surfaceContainer : base.raise,
    run: p.colors.length > 1 ? arc(p.colors).colors : [scheme.primary, scheme.primary],
    veil: look.veil,
    blur: look.blur,
    motion: look.motion,
    perch: seasonOf(p)?.perch,
  );
  final r8 = BorderRadius.circular(8);
  final framed = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(12),
    side: BorderSide(color: tone.line),
  );
  final field = OutlineInputBorder(borderRadius: r8, borderSide: BorderSide.none);
  // Стиль кнопки заменяет, а не дополняет.
  final label = (dark ? Typography.material2021().white : Typography.material2021().black).labelLarge!.copyWith(
    fontSize: 13,
    fontWeight: FontWeight.w600,
  );
  ButtonStyle button(Color fg, {Color? bg, BorderSide? side}) => ButtonStyle(
    // Выключенная бледнее: иначе «Включить» у пустого плейлиста выглядела живой.
    foregroundColor: WidgetStateProperty.resolveWith(
      (s) => s.contains(WidgetState.disabled) ? fg.withValues(alpha: 0.38) : fg,
    ),
    backgroundColor: WidgetStateProperty.resolveWith(
      (s) => s.contains(WidgetState.disabled) ? bg?.withValues(alpha: 0.3) : bg,
    ),
    overlayColor: WidgetStateProperty.resolveWith(
      (s) => s.contains(WidgetState.pressed)
          ? tone.press
          : s.contains(WidgetState.hovered)
          ? (bg == null ? tone.hover : tone.bg.withValues(alpha: 0.12))
          : null,
    ),
    minimumSize: const WidgetStatePropertyAll(Size(0, 32)),
    padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 16)),
    shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: r8)),
    side: side == null ? null : WidgetStatePropertyAll(side),
    textStyle: WidgetStatePropertyAll(label),
    elevation: const WidgetStatePropertyAll(0),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );
  final built = ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: back == null && seasonOf(p) == null ? scheme.surface : Colors.transparent,
    canvasColor: scheme.surface,
    splashFactory: NoSplash.splashFactory,
    // «Наплыв» Android — два полупрозрачных слоя во весь экран: слабая видеокарта роняет кадры вдвое.
    pageTransitionsTheme: const PageTransitionsTheme(
      builders: {TargetPlatform.android: SlideOver(), TargetPlatform.linux: SlideOver()},
    ),
    hoverColor: tone.hover,
    highlightColor: tone.press,
    focusColor: tone.fg.withValues(alpha: 0.16),
    dividerTheme: DividerThemeData(color: tone.line, thickness: 1, space: 1),
    filledButtonTheme: FilledButtonThemeData(style: button(tone.bg, bg: tone.fg)),
    textButtonTheme: TextButtonThemeData(style: button(tone.fg)),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: button(tone.fg, side: BorderSide(color: tone.line)),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: ButtonStyle(
        foregroundColor: WidgetStatePropertyAll(tone.mute),
        overlayColor: WidgetStatePropertyAll(tone.hover),
        shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: r8)),
        fixedSize: const WidgetStatePropertyAll(Size(36, 36)),
        minimumSize: const WidgetStatePropertyAll(Size(36, 36)),
        iconSize: const WidgetStatePropertyAll(20),
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: tone.hover,
      hoverColor: Colors.transparent,
      isDense: true,
      border: field,
      enabledBorder: field,
      focusedBorder: field.copyWith(borderSide: BorderSide(color: scheme.primary)),
      errorBorder: field.copyWith(borderSide: BorderSide(color: tone.bad)),
      focusedErrorBorder: field.copyWith(borderSide: BorderSide(color: tone.bad)),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      hintStyle: TextStyle(color: tone.mute, fontSize: 14),
      labelStyle: TextStyle(color: tone.mute, fontSize: 14),
      floatingLabelStyle: TextStyle(color: tone.mute, fontSize: 12),
      errorStyle: TextStyle(color: tone.bad, fontSize: 12),
      prefixIconColor: tone.mute,
    ),
    checkboxTheme: CheckboxThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      side: BorderSide(color: tone.faint, width: 1.5),
      fillColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? tone.fg : null),
      checkColor: WidgetStatePropertyAll(tone.bg),
      overlayColor: WidgetStatePropertyAll(tone.hover),
      visualDensity: VisualDensity.compact,
    ),
    listTileTheme: ListTileThemeData(
      minTileHeight: 44,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12),
      titleTextStyle: TextStyle(fontSize: 14, color: tone.fg),
      subtitleTextStyle: TextStyle(fontSize: 12, color: tone.mute),
      iconColor: tone.mute,
      shape: RoundedRectangleBorder(borderRadius: r8),
    ),
    // Без своей тени: на стекле она ложилась тёмной каймой.
    popupMenuTheme: PopupMenuThemeData(
      color: Color.alphaBlend(tone.hover, tone.raise),
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: framed,
      textStyle: TextStyle(fontSize: 14, color: tone.fg),
      menuPadding: const EdgeInsets.all(4),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: tone.raise,
      modalBackgroundColor: tone.raise,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      modalElevation: 0,
      dragHandleColor: tone.faint,
      dragHandleSize: const Size(36, 4),
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
        side: BorderSide(color: tone.line),
      ),
      clipBehavior: Clip.antiAlias,
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: tone.raise,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: tone.line),
      ),
      textStyle: TextStyle(fontSize: 12, color: tone.fg),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      waitDuration: const Duration(milliseconds: 500),
    ),
    tabBarTheme: TabBarThemeData(
      indicator: RunTabIndicator(tone.run),
      indicatorSize: TabBarIndicatorSize.label,
      labelColor: tone.fg,
      unselectedLabelColor: tone.mute,
      labelStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
      unselectedLabelStyle: const TextStyle(fontSize: 14),
      dividerColor: tone.line,
      // Наведение и нажатие — без заливки, а фокус клавиатуры видно: иначе Enter открывал невидимую вкладку
      overlayColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.focused) ? tone.press : Colors.transparent,
      ),
    ),
    drawerTheme: DrawerThemeData(
      backgroundColor: tone.bg,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: const RoundedRectangleBorder(),
      endShape: const RoundedRectangleBorder(),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: tone.run.last, linearTrackColor: tone.line),
    extensions: [LookShade(LookShade.sampleFor(p, tone.bg), back, look.slope), tone],
  );
  // У темы на этом шаге ещё нет размеров шрифта.
  final title = built.textTheme.titleMedium?.copyWith(fontSize: 16, fontWeight: FontWeight.w600, color: tone.fg);
  return built.copyWith(
    dialogTheme: DialogThemeData(
      barrierColor: Colors.black.withValues(alpha: 0.15),
      backgroundColor: tone.bg,
      surfaceTintColor: Colors.transparent,
      shape: framed,
      titleTextStyle: title,
    ),
  );
}
