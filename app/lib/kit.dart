import 'dart:async' show Timer;
import 'dart:io' show Platform;
import 'dart:math' show cos, exp, max, min, pi, pow, sin;
import 'dart:ui' show ImageFilter;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter/services.dart';

import 'glyphs.dart';
import 'windows.dart';
import 'shapes.dart';

export 'windows.dart';

/// Сетка с шагом 4; плеер почти бесцветный, цвет — только в переливчатой линии.

/// Телефон: окно не сжимают, меню — шторкой. Переменная, а не платформа Flutter: в проверках та всегда «Android».
var onPhone = Platform.isAndroid;

/// Замер кадров: `--dart-define=PERELIV_FRAMES=true` или `PERELIV_FRAMES=1` в окружении.
final framesOn = const bool.fromEnvironment('PERELIV_FRAMES') || Platform.environment['PERELIV_FRAMES'] == '1';

const monthsGenitive = [
  'января', 'февраля', 'марта', 'апреля', 'мая', 'июня', //
  'июля', 'августа', 'сентября', 'октября', 'ноября', 'декабря',
];

String two(int n) => n.toString().padLeft(2, '0');

String clock(num seconds) {
  final s = seconds.isFinite ? seconds.floor().clamp(0, 359999) : 0;
  if (s >= 3600) return '${s ~/ 3600}:${two(s ~/ 60 % 60)}:${two(s % 60)}';
  return '${s ~/ 60}:${two(s % 60)}';
}

class Tone extends ThemeExtension<Tone> {
  const Tone({
    required this.bg,
    required this.raise,
    required this.line,
    required this.hover,
    required this.press,
    required this.fg,
    required this.mute,
    required this.faint,
    required this.bad,
    required this.run,
    this.runStops,
    this.veil = 1,
    this.blur = true,
    this.motion = true,
    this.perch,
  });

  static const dark = Tone(
    bg: Color(0xFF141518),
    raise: Color(0xFF1C1D21),
    line: Color(0x14FFFFFF),
    hover: Color(0x0FFFFFFF),
    press: Color(0x1AFFFFFF),
    fg: Color(0xFFEBEBEE),
    // Свои ступени у каждой темы (WCAG): текст 15:1, приглушённый 7:1, бледный не ниже 4,5:1 и на подложке
    mute: Color(0xFFA3A5AF),
    faint: Color(0xFF83858F),
    bad: Color(0xFFEC7A82),
    run: [Color(0xFF6FA8DC), Color(0xFF8B7CF6)],
    motion: false,
  );

  static const light = Tone(
    bg: Color(0xFFF7F6F3),
    raise: Color(0xFFFFFFFF),
    line: Color(0x17000000),
    hover: Color(0x0D000000),
    press: Color(0x17000000),
    fg: Color(0xFF1C1D21),
    mute: Color(0xFF56585F),
    faint: Color(0xFF6E6F77),
    bad: Color(0xFFC9424C),
    run: [Color(0xFF3D72B8), Color(0xFF7354E0)],
    motion: false,
  );

  final Color bg, raise;

  final Color line, hover, press;

  final Color fg, mute, faint, bad;

  final List<Color> run;
  final List<double>? runStops;

  final double veil;

  final bool blur;

  /// Выключены — само ничего не движется. Без темы плеера (проверки) — тоже.
  final bool motion;

  final void Function(Canvas canvas, Size size, int seed)? perch;

  LinearGradient get gradient => LinearGradient(colors: run, stops: runStops);

  static Tone of(BuildContext context) => Theme.of(context).extension<Tone>() ?? dark;

  @override
  Tone copyWith({
    Color? bg,
    Color? raise,
    List<Color>? run,
    double? veil,
    bool? blur,
    bool? motion,
    void Function(Canvas, Size, int)? perch,
    Color? fg,
    Color? mute,
  }) => Tone(
    bg: bg ?? this.bg,
    raise: raise ?? this.raise,
    line: line,
    hover: hover,
    press: press,
    fg: fg ?? this.fg,
    mute: mute ?? this.mute,
    faint: faint,
    bad: bad,
    run: run ?? this.run,
    runStops: run == null ? runStops : null,
    veil: veil ?? this.veil,
    blur: blur ?? this.blur,
    motion: motion ?? this.motion,
    perch: perch ?? this.perch,
  );

  @override
  Tone lerp(Tone? other, double t) {
    if (other == null || t == 0) return this;
    if (t == 1) return other;
    final mode = t < 0.5 ? this : other;
    final shine = LinearGradient.lerp(gradient, other.gradient, t)!;
    return Tone(
      bg: Color.lerp(bg, other.bg, t)!,
      raise: Color.lerp(raise, other.raise, t)!,
      line: Color.lerp(line, other.line, t)!,
      hover: Color.lerp(hover, other.hover, t)!,
      press: Color.lerp(press, other.press, t)!,
      fg: Color.lerp(fg, other.fg, t)!,
      mute: Color.lerp(mute, other.mute, t)!,
      faint: Color.lerp(faint, other.faint, t)!,
      bad: Color.lerp(bad, other.bad, t)!,
      run: shine.colors,
      runStops: shine.stops,
      veil: mode.veil,
      blur: mode.blur,
      motion: mode.motion,
      perch: mode.perch,
    );
  }
}

class RunLine extends StatelessWidget {
  const RunLine({super.key, this.width, this.height = 2, this.vertical = false});

  final double? width;
  final double height;
  final bool vertical;

  @override
  Widget build(BuildContext context) {
    final run = Tone.of(context).run;
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(1),
        gradient: LinearGradient(
          colors: run,
          begin: vertical ? Alignment.topCenter : Alignment.centerLeft,
          end: vertical ? Alignment.bottomCenter : Alignment.centerRight,
        ),
      ),
    );
  }
}

class _MenuIntent extends Intent {
  const _MenuIntent();
}

/// Tab приводит фокус, кольцо видно только при клавишах (мышь его не зажигает). Обе null — деталь недоступна.
class KeyTarget extends StatefulWidget {
  const KeyTarget({
    super.key,
    required this.child,
    this.onActivate,
    this.onMenu,
    this.radius = 8,
    this.label,
    this.ringGap,
  });

  final Widget child;
  final VoidCallback? onActivate;
  final void Function(Offset at)? onMenu;

  final double radius;
  final double? ringGap;

  final String? label;

  @override
  State<KeyTarget> createState() => _KeyTargetState();
}

class _KeyTargetState extends State<KeyTarget> {
  bool _ring = false;
  late final _focus = FocusNode(debugLabel: widget.label);

  @override
  void didUpdateWidget(KeyTarget old) {
    super.didUpdateWidget(old);
    _focus.debugLabel = widget.label;
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  static const _keys = <ShortcutActivator, Intent>{
    SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
    SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
    SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
    SingleActivator(LogicalKeyboardKey.contextMenu): _MenuIntent(),
    SingleActivator(LogicalKeyboardKey.f10, shift: true): _MenuIntent(),
  };

  void _menu() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    widget.onMenu?.call(box.localToGlobal(box.size.center(Offset.zero)));
  }

  @override
  Widget build(BuildContext context) {
    final onActivate = widget.onActivate;
    final onMenu = widget.onMenu;
    final tone = Tone.of(context);
    final gap = widget.ringGap;
    const ringWidth = 2.0;
    return FocusableActionDetector(
      enabled: onActivate != null || onMenu != null,
      focusNode: _focus,
      mouseCursor: MouseCursor.defer,
      shortcuts: _keys,
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => onActivate?.call()),
        _MenuIntent: CallbackAction<_MenuIntent>(onInvoke: (_) => onMenu == null ? null : _menu()),
      },
      onShowFocusHighlight: (on) => setState(() => _ring = on),
      // Кольцо поверх, раскладку не трогает: анимации детали не сбиваются.
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(widget.radius),
          border: _ring
              ? Border.all(
                  color: tone.fg.withValues(alpha: 0.85),
                  width: ringWidth,
                  strokeAlign: gap == null
                      ? BorderSide.strokeAlignInside
                      : BorderSide.strokeAlignOutside + 2 * gap / ringWidth,
                )
              : null,
        ),
        child: widget.child,
      ),
    );
  }
}

/// Нажатая проседает до [sink] и пружинит обратно; недоступная ([onTap] null) — бледная.
class Press extends StatefulWidget {
  const Press({super.key, required this.onTap, required this.builder, this.sink = 0.88, this.radius = 8});

  final VoidCallback? onTap;
  final Widget Function(BuildContext context, bool hover, bool down) builder;
  final double? sink;
  final double radius;

  @override
  State<Press> createState() => _PressState();
}

const deadOpacity = 0.35;

class _PressState extends State<Press> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final onTap = widget.onTap;
    final dead = onTap == null;
    final sink = widget.sink;
    Widget child = widget.builder(context, _hover && !dead, _down);
    if (sink != null) {
      child = AnimatedScale(
        scale: _down ? sink : 1,
        duration: _down ? const Duration(milliseconds: 80) : const Duration(milliseconds: 220),
        curve: _down ? Curves.easeOut : Curves.easeOutBack,
        child: child,
      );
    }
    return MouseRegion(
      cursor: dead ? MouseCursor.defer : SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: dead || sink == null ? null : (_) => setState(() => _down = true),
        onTapCancel: dead || sink == null ? null : () => setState(() => _down = false),
        onTap: dead
            ? null
            : () {
                setState(() => _down = false);
                onTap();
              },
        child: KeyTarget(
          onActivate: onTap,
          radius: widget.radius,
          child: AnimatedOpacity(duration: _quick, opacity: dead ? deadOpacity : 1, child: child),
        ),
      ),
    );
  }
}

class Knob extends StatefulWidget {
  const Knob({
    super.key,
    this.icon,
    this.glyph,
    this.state = 0,
    this.tip,
    this.onTap,
    this.on = false,
    this.size = 36,
    this.iconSize = 20,
    this.color,
    this.kick = Kick.pop,
  }) : assert(icon != null || glyph != null, 'Кнопке нужен рисунок');

  final Glyph? icon;

  final GlyphPaint? glyph;
  final double state;
  final String? tip;

  final VoidCallback? onTap;
  final bool on;
  final double size;
  final double iconSize;

  final Color? color;

  final Kick kick;

  @override
  State<Knob> createState() => _KnobState();
}

enum Kick { pop, turn, beat }

Widget kicked(Kick kick, Animation<double> run, Widget child) => AnimatedBuilder(
  animation: run,
  child: child,
  builder: (context, child) {
    final t = run.value;
    if (t <= 0 || t >= 1) return child!;
    final out = t < 0.3 ? Curves.easeOut.transform(t / 0.3) : 1 - Curves.easeInOut.transform((t - 0.3) / 0.7);
    return switch (kick) {
      Kick.pop => Transform.scale(scale: 1 + 0.2 * out, child: child),
      Kick.turn => Transform.rotate(angle: 2 * pi * Curves.easeInOutCubic.transform(t), child: child),
      Kick.beat => Transform.scale(scale: 1 + 0.3 * sin(2 * pi * t).abs() * (1 - t), child: child),
    };
  },
);

const kickTime = Duration(milliseconds: 420);

const _quick = Duration(milliseconds: 120);
const _swap = Duration(milliseconds: 180);

Widget _iconSwap(Widget child, Animation<double> a) => FadeTransition(
  opacity: a,
  child: ScaleTransition(
    scale: Tween(begin: 0.6, end: 1.0).chain(CurveTween(curve: Curves.easeOutBack)).animate(a),
    child: child,
  ),
);

class _KnobState extends State<Knob> with TickerProviderStateMixin {
  late final _kick = AnimationController(vsync: this, duration: kickTime);
  late final _state = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 320),
    value: widget.state,
  );

  @override
  void didUpdateWidget(Knob old) {
    super.didUpdateWidget(old);
    if (widget.state != old.state) _state.animateTo(widget.state);
  }

  @override
  void dispose() {
    _kick.dispose();
    _state.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final onTap = widget.onTap;
    final dead = onTap == null;
    Widget knob = Press(
      onTap: dead
          ? null
          : () {
              _kick.forward(from: 0);
              onTap();
            },
      builder: (context, hover, down) => AnimatedContainer(
        duration: _quick,
        width: widget.size,
        height: widget.size,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(8),
          color: dead
              ? tone.hover.withValues(alpha: 0)
              : down
              ? tone.press
              : hover
              ? tone.hover
              : tone.hover.withValues(alpha: 0),
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            TweenAnimationBuilder<Color?>(
              tween: ColorTween(end: widget.color ?? (widget.on || hover ? tone.fg : tone.mute)),
              duration: _quick,
              builder: (context, color, _) => switch (widget.glyph ?? motions[widget.icon]) {
                final glyph? => CustomPaint(
                  size: Size.square(widget.iconSize),
                  painter: _GlyphPainter(glyph, color ?? tone.mute, _state, _kick),
                ),
                null => kicked(
                  widget.kick,
                  _kick,
                  AnimatedSwitcher(
                    duration: _swap,
                    transitionBuilder: _iconSwap,
                    child: GlyphIcon(widget.icon!, key: ValueKey(widget.icon), size: widget.iconSize, color: color),
                  ),
                ),
              },
            ),
            Positioned(
              left: widget.size / 3,
              right: widget.size / 3,
              bottom: 4,
              child: AnimatedOpacity(
                duration: _swap,
                opacity: widget.on ? 1 : 0,
                child: AnimatedScale(
                  duration: _swap,
                  curve: Curves.easeOutCubic,
                  scale: widget.on ? 1 : 0.2,
                  child: const RunLine(),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    knob = Semantics(button: true, label: widget.tip, toggled: widget.on ? true : null, child: knob);
    return widget.tip == null ? knob : Tooltip(message: widget.tip!, child: knob);
  }
}

class _GlyphPainter extends CustomPainter {
  _GlyphPainter(this.glyph, this.color, this.state, this.kick) : super(repaint: Listenable.merge([state, kick]));

  final GlyphPaint glyph;
  final Color color;
  final Animation<double> state;
  final Animation<double> kick;

  @override
  void paint(Canvas canvas, Size size) => glyph(canvas, size, color, state.value, kick.value);

  @override
  bool shouldRepaint(_GlyphPainter old) => old.glyph != glyph || old.color != color;
}

class PlayDisc extends StatefulWidget {
  const PlayDisc({super.key, required this.playing, this.onTap, this.size = 40});

  final bool playing;
  final VoidCallback? onTap;
  final double size;

  @override
  State<PlayDisc> createState() => _PlayDiscState();
}

class _PlayDiscState extends State<PlayDisc> with SingleTickerProviderStateMixin {
  late final _morph = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 220),
    value: widget.playing ? 1 : 0,
  );

  @override
  void didUpdateWidget(PlayDisc old) {
    super.didUpdateWidget(old);
    if (widget.playing != old.playing) widget.playing ? _morph.forward() : _morph.reverse();
  }

  @override
  void dispose() {
    _morph.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    return Tooltip(
      message: widget.playing ? 'Пауза' : 'Играть',
      child: Semantics(
        button: true,
        label: widget.playing ? 'Пауза' : 'Играть',
        child: Press(
          onTap: widget.onTap,
          sink: 0.9,
          builder: (context, hover, _) => AnimatedContainer(
            duration: _quick,
            width: widget.size,
            height: widget.size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: hover ? Color.lerp(tone.fg, tone.bg, 0.12) : tone.fg,
            ),
            child: Center(
              child: CustomPaint(
                size: Size.square(widget.size * 0.5),
                painter: _GlyphPainter(playPause, tone.bg, _morph, const AlwaysStoppedAnimation(0)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Квадратик, а не круг: язык кнопок-квадратов.
class Toggle extends StatelessWidget {
  const Toggle({super.key, required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final on = value;
    final onChanged = this.onChanged;
    return Semantics(
      toggled: on,
      enabled: onChanged != null,
      child: Press(
        onTap: onChanged == null ? null : () => onChanged(!on),
        sink: null,
        builder: (context, hover, _) => TweenAnimationBuilder<double>(
          tween: Tween(end: on ? 1 : 0),
          duration: const Duration(milliseconds: 150),
          curve: Curves.easeOutCubic,
          builder: (context, progress, _) => Container(
            width: 40,
            height: 22,
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(7),
              gradient: progress == 0 ? null : LinearGradient.lerp(null, tone.gradient, progress),
              color: progress == 0 ? (hover ? tone.press : tone.line) : null,
            ),
            child: Align(
              alignment: Alignment(2 * progress - 1, 0),
              child: Container(
                width: 16,
                height: 16,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(5),
                  color: Color.lerp(tone.mute, onRun(tone.run), progress),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// На светлом (графит и монохром в тёмной теме — почти белые) — тёмное: белый квадратик тумблера там пропадал.
/// Из двух — тот, у кого худший контраст по цветам перелива выше: порог яркости 0,45 давал белый там, где чёрный читается вдвое лучше.
Color onRun(List<Color> run) {
  const dark = Color(0xFF15171B);
  double worst(Color sign) {
    final l = sign.computeLuminance();
    return run.map((c) {
      final x = c.computeLuminance();
      return (max(x, l) + 0.05) / (min(x, l) + 0.05);
    }).reduce(min);
  }

  return worst(dark) > worst(Colors.white) ? dark : Colors.white;
}

class LineSlider extends StatefulWidget {
  const LineSlider({
    super.key,
    required this.value,
    required this.onChanged,
    this.min = 0,
    this.max = 1,
    this.divisions,
    this.onChangeEnd,
    this.onChangeCancel,
    this.height = 20,
    this.label,
    this.always = false,
    this.thin = false,
    this.wave,
    this.wavePosition,
  });

  final double value;
  final double min;
  final double max;
  final int? divisions;

  final ValueChanged<double>? onChanged;
  final ValueChanged<double>? onChangeEnd;
  final VoidCallback? onChangeCancel;

  final double height;

  final String Function(double)? label;

  final bool always;

  final bool thin;

  /// null — всегда прямая (не полоса времени).
  final bool? wave;

  /// Двигаем шарик вместе с волной без перекладки панели.
  final double Function()? wavePosition;

  @override
  State<LineSlider> createState() => _LineSliderState();
}

class _LineSliderState extends State<LineSlider> {
  bool _hover = false;
  bool _drag = false;
  bool _cancelled = false;
  double? _dragValue;

  double _at(double dx, double width) {
    var share = width <= 0 ? 0.0 : (dx / width).clamp(0.0, 1.0);
    if (widget.divisions case final n? when n > 0) share = (share * n).round() / n;
    return widget.min + share * (widget.max - widget.min);
  }

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final dead = widget.onChanged == null;
    final span = widget.max - widget.min;
    final share = span <= 0 ? 0.0 : ((widget.value - widget.min) / span).clamp(0.0, 1.0);
    final thin = widget.thin;
    final knob = !dead && (!thin || widget.always || _hover || _drag);
    final track = thin ? 2.0 : 4.0;
    final ball = thin ? 10.0 : (_drag ? 16.0 : 14.0);
    final slider = Semantics(
      slider: true,
      value: widget.label?.call(widget.value),
      child: MouseRegion(
        cursor: dead ? MouseCursor.defer : SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: Opacity(
          opacity: dead ? deadOpacity : 1,
          child: LayoutBuilder(
            builder: (context, box) {
              final w = box.maxWidth;
              void set(double dx) {
                final value = _at(dx, w);
                if (_drag) _dragValue = value;
                widget.onChanged?.call(value);
              }
              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: dead ? null : (d) => set(d.localPosition.dx),
                onTapUp: dead ? null : (d) => widget.onChangeEnd?.call(_at(d.localPosition.dx, w)),
                onTapCancel: dead || widget.onChangeCancel == null
                    ? null
                    : () {
                        if (!_drag) widget.onChangeCancel!();
                      },
                onHorizontalDragStart: dead
                    ? null
                    : (d) {
                        setState(() => _drag = true);
                        set(d.localPosition.dx);
                      },
                onHorizontalDragUpdate: dead ? null : (d) => set(d.localPosition.dx),
                onHorizontalDragEnd: dead
                    ? null
                    : (_) {
                        setState(() => _drag = false);
                        if (_cancelled) {
                          _cancelled = false;
                          widget.onChangeCancel?.call();
                        } else {
                          widget.onChangeEnd?.call(_dragValue ?? widget.value);
                        }
                      },
                child: SizedBox(
                  height: widget.height,
                  width: w,
                  child: Stack(
                    alignment: Alignment.centerLeft,
                    clipBehavior: Clip.none,
                    children: [
                      Container(
                        height: track,
                        decoration: BoxDecoration(color: tone.line, borderRadius: BorderRadius.circular(track / 2)),
                      ),
                      if (widget.wave case final playing?)
                        SizedBox(
                          width: widget.wavePosition == null ? w * share : w,
                          height: 12,
                          child: _WaveFill(
                            alive: playing && tone.motion,
                            run: tone.run,
                            thick: track,
                            position: widget.wavePosition,
                            showKnob: knob,
                          ),
                        )
                      else
                        Container(
                          width: w * share,
                          height: track,
                          decoration: BoxDecoration(
                            gradient: tone.gradient,
                            borderRadius: BorderRadius.circular(track / 2),
                          ),
                        ),
                      if (!dead && widget.wavePosition == null)
                        Positioned(
                          // Шарик внутри полосы: у края панели вылезал за скругление.
                          left: thin
                              ? (w * share - ball / 2).clamp(0.0, w > ball ? w - ball : 0.0)
                              : (w - ball) * share,
                          child: AnimatedScale(
                            scale: knob ? 1 : 0,
                            duration: const Duration(milliseconds: 180),
                            curve: Curves.easeOutCubic,
                            child: Container(
                              width: ball,
                              height: ball,
                              decoration: BoxDecoration(shape: BoxShape.circle, color: tone.fg),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
    if (dead || widget.onChangeCancel == null) return slider;
    return Listener(
      // Принятый жест при системной отмене иногда заканчивается через onHorizontalDragEnd.
      onPointerCancel: (_) => _cancelled = _drag,
      child: slider,
    );
  }
}

/// Свёрнутое или скрытое окно стоит; без фокуса, но на виду идёт: замершее выглядит сломанным.
bool get inFront => switch (SchedulerBinding.instance.lifecycleState) {
  AppLifecycleState.hidden || AppLifecycleState.paused || AppLifecycleState.detached => false,
  _ => true,
};

/// 30 раз в секунду, а не каждый кадр: с часами кадров плеер рисовал весь экран 90 раз в секунду, и поворот экрана рвался.
class Pulse extends ChangeNotifier {
  Pulse._(this._step);

  /// Каждый шаг — кадр всего окна: 19 кадров/с вместо 30.
  static final bar = Pulse._(const Duration(milliseconds: 52));

  final Duration _step;

  final _clock = Stopwatch()..start();
  Timer? _timer;

  double get seconds => _clock.elapsedMicroseconds / 1e6;

  /// Окно спрятано — таймер стоит: проверка inFront в тике будила плеер 19 раз в секунду впустую.
  AppLifecycleListener? _life;

  @visibleForTesting
  bool get running => _timer != null;

  void _run() {
    if (hasListeners && inFront) {
      _timer ??= Timer.periodic(_step, (_) {
        if (inFront) notifyListeners();
      });
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    _life ??= AppLifecycleListener(onStateChange: (_) => _run());
    _run();
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    _run();
  }
}

/// Мелочь ниже порога волну не трогает; громкость подстраивается по пику последних секунд.
abstract final class Beat {
  static double Function()? source;

  static double _shown = 0;
  static double _top = 0.05;
  static double _at = 0;
  static Duration? _frame;

  static const _quiet = 0.45;

  static double read() {
    // Движок отдаёт пик и сбрасывает его. Волна и значок делят один замер на кадр.
    final frame = SchedulerBinding.instance.currentFrameTimeStamp;
    if (_frame == frame) return _shown;
    _frame = frame;
    final raw = source?.call() ?? 0;
    final now = Pulse.bar.seconds;
    final dt = (now - _at).clamp(0.0, 0.2);
    _at = now;
    _top = max(max(raw, _top * exp(-dt / 4)), 0.02);
    final hit = pow(((raw / _top - _quiet) / (1 - _quiet)).clamp(0.0, 1.0), 2).toDouble();
    _shown += (hit - _shown) * (1 - exp(-dt / (hit > _shown ? 0.12 : 0.5)));
    return _shown;
  }
}

class _WaveFill extends StatefulWidget {
  const _WaveFill({
    required this.alive,
    required this.run,
    required this.thick,
    required this.position,
    required this.showKnob,
  });

  final bool alive;
  final bool showKnob;
  final double Function()? position;
  final List<Color> run;
  final double thick;

  @override
  State<_WaveFill> createState() => _WaveFillState();
}

class _WaveFillState extends State<_WaveFill> with SingleTickerProviderStateMixin {
  late final _calm = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 500),
    value: widget.alive ? 1 : 0,
  );

  late bool _flowing = widget.alive;

  @override
  void didUpdateWidget(_WaveFill old) {
    super.didUpdateWidget(old);
    if (widget.alive == old.alive) return;
    if (widget.alive) {
      setState(() => _flowing = true);
      _calm.forward();
    } else {
      _calm.reverse().whenComplete(() {
        if (mounted && !widget.alive) setState(() => _flowing = false);
      });
    }
  }

  @override
  void dispose() {
    _calm.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: TweenAnimationBuilder<double>(
      tween: Tween(end: widget.showKnob ? 1 : 0),
      duration: Tone.of(context).motion ? const Duration(milliseconds: 180) : Duration.zero,
      curve: Curves.easeOutCubic,
      builder: (context, scale, _) => CustomPaint(
        size: Size.infinite,
        painter: _WavePaint(
          repaint: _flowing ? Listenable.merge([Pulse.bar, _calm]) : _calm,
          calm: _calm,
          run: widget.run,
          thick: widget.thick,
          position: widget.position,
          knob: Tone.of(context).fg,
          scale: scale,
        ),
      ),
    ),
  );
}

class _WavePaint extends CustomPainter {
  _WavePaint({
    required Listenable repaint,
    required this.calm,
    required this.run,
    required this.thick,
    required this.position,
    required this.knob,
    required this.scale,
  }) : super(repaint: repaint);

  final Animation<double> calm;
  final double Function()? position;
  final Color knob;
  final double scale;
  final List<Color> run;
  final double thick;

  static const _fade = 8.0;

  @override
  void paint(Canvas canvas, Size size) {
    final at = position;
    if (at == null) return _paintWave(canvas, size);
    final width = size.width * at();
    canvas.save();
    _paintWave(canvas, Size(width, size.height));
    canvas.restore();
    if (scale == 0) return;
    final radius = min(5.0, size.width / 2);
    final x = width.clamp(radius, size.width - radius);
    canvas.drawCircle(Offset(x, size.height / 2), radius * scale, Paint()..color = knob);
  }

  void _paintWave(Canvas canvas, Size size) {
    final width = size.width;
    if (width <= 0) return;
    final mid = size.height / 2;
    final ease = Curves.easeInOut.transform(calm.value);
    final amp = ease == 0 ? 0.0 : ease * (0.9 + 0.55 * Beat.read());
    final time = Pulse.bar.seconds;
    const mainRate = 2 * pi / 32;
    const rippleRate = 2 * pi / 52;
    final drift = time * 2 * pi / 3.8;
    final rippleDrift = time * 2 * pi / 4.7;
    ({double y, double slope}) at(double x) {
      final main = x * mainRate - drift;
      final ripple = x * rippleRate - rippleDrift;
      return (
        y: mid + amp * (sin(main) + 0.24 * sin(ripple)),
        slope: amp * (mainRate * cos(main) + 0.24 * rippleRate * cos(ripple)),
      );
    }

    canvas.clipRect(Rect.fromLTWH(0, 0, width, size.height));
    final end = width - thick / 2;
    var x = -thick / 2;
    var point = at(x);
    final path = Path()..moveTo(x, point.y);
    // Касательные соединяют участки без углов при прежнем таймере.
    while (x < end) {
      final next = min(x + 8, end);
      final target = at(next);
      final handle = (next - x) / 3;
      path.cubicTo(
        x + handle,
        point.y + point.slope * handle,
        next - handle,
        target.y - target.slope * handle,
        next,
        target.y,
      );
      x = next;
      point = target;
    }
    final fade = (_fade / width).clamp(0.0, 0.5);
    final stops = [for (var i = 0; i < run.length; i++) (1 - fade) * (run.length == 1 ? 0 : i / (run.length - 1)), 1.0];
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = thick
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..shader = LinearGradient(
          colors: [...run, run.last.withValues(alpha: 0)],
          stops: stops,
        ).createShader(Offset.zero & size),
    );
  }

  @override
  bool shouldRepaint(_WavePaint old) =>
      old.run != run || old.thick != thick || old.position != position || old.knob != knob || old.scale != scale;
}

class Choice<T> extends StatelessWidget {
  const Choice({super.key, required this.value, required this.options, required this.onChanged});

  final T value;
  final Map<T, String> options;
  final ValueChanged<T> onChanged;

  Widget _item(BuildContext context, String label, bool chosen, VoidCallback onTap) {
    final tone = Tone.of(context);
    return Semantics(
      button: true,
      selected: chosen,
      child: Press(
        onTap: onTap,
        sink: null,
        builder: (context, hover, _) => IntrinsicWidth(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Spacer(),
              AnimatedDefaultTextStyle(
                duration: _quick,
                // Свой стиль целиком терял шрифт плеера.
                style: DefaultTextStyle.of(context).style.merge(
                  TextStyle(
                    fontSize: 14,
                    fontWeight: chosen ? FontWeight.w600 : FontWeight.w400,
                    color: chosen || hover ? tone.fg : tone.mute,
                  ),
                ),
                child: Text(label, maxLines: 1),
              ),
              const Spacer(),
              AnimatedScale(duration: _swap, curve: Curves.easeOutCubic, scale: chosen ? 1 : 0, child: const RunLine()),
              const SizedBox(height: 4),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 36,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final (i, MapEntry(:key, value: label)) in options.entries.indexed) ...[
          if (i > 0) const SizedBox(width: 16),
          _item(context, label, key == value, () => onChanged(key)),
        ],
      ],
    ),
  );
}

class ValueMenu<T> extends StatefulWidget {
  const ValueMenu({super.key, required this.value, required this.options, required this.onChanged, this.preview});

  final T value;
  final Map<T, String> options;
  final ValueChanged<T> onChanged;
  final Widget Function(BuildContext, T)? preview;

  @override
  State<ValueMenu<T>> createState() => _ValueMenuState<T>();
}

class _ValueMenuState<T> extends State<ValueMenu<T>> {
  Future<void> _open() async {
    final chosen = await pickFrom<T>(
      context,
      options: widget.options,
      value: widget.value,
      anchor: context,
      preview: widget.preview,
    );
    if (chosen != null) widget.onChanged(chosen);
  }

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    return Semantics(
      button: true,
      value: widget.options[widget.value],
      child: Press(
        onTap: _open,
        sink: null,
        builder: (context, hover, _) {
          final ink = hover ? tone.fg : tone.mute;
          return AnimatedContainer(
            duration: _quick,
            height: 36,
            padding: const EdgeInsets.fromLTRB(12, 0, 8, 0),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              color: hover ? tone.hover : tone.hover.withValues(alpha: 0),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.preview case final preview?)
                  preview(context, widget.value)
                else
                  Flexible(
                    child: Text(
                      widget.options[widget.value] ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 14, color: ink),
                    ),
                  ),
                const SizedBox(width: 4),
                GlyphIcon(Glyph.expand, size: 16, color: ink),
              ],
            ),
          );
        },
      ),
    );
  }
}

class SettingRow extends StatelessWidget {
  const SettingRow({
    super.key,
    required this.title,
    this.subtitle,
    this.trailing,
    this.onTap,
    this.last = false,
    this.danger = false,
    this.below,
    this.icon,
    this.lit,
  });

  final String title;
  final String? subtitle;
  final Widget? trailing;

  final Glyph? icon;

  final bool? lit;

  final VoidCallback? onTap;

  final bool last;
  final bool danger;

  final Widget? below;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final tap = onTap;
    final body = Container(
      constraints: const BoxConstraints(minHeight: 44),
      padding: EdgeInsets.symmetric(vertical: below == null ? 4 : 12),
      decoration: BoxDecoration(
        border: last ? null : Border(bottom: BorderSide(color: tone.line)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          LayoutBuilder(
            builder: (context, box) => Row(
              children: [
                if (icon case final icon?) ...[
                  _RowIcon(icon: icon, lit: lit, danger: danger),
                  const SizedBox(width: 14),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        style: TextStyle(fontSize: 14, height: 20 / 14, color: danger ? tone.bad : tone.fg),
                      ),
                      if (subtitle case final s?)
                        Text(
                          s,
                          style: TextStyle(fontSize: 12, height: 16 / 12, color: tone.mute),
                        ),
                    ],
                  ),
                ),
                if (trailing case final t?) ...[
                  const SizedBox(width: 16),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: box.maxWidth * 0.7),
                    child: t,
                  ),
                ],
              ],
            ),
          ),
          if (below case final b?) ...[const SizedBox(height: 8), b],
        ],
      ),
    );
    if (tap == null) return body;
    return Semantics(
      button: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: tap,
          child: KeyTarget(onActivate: tap, radius: 6, child: body),
        ),
      ),
    );
  }
}

class _RowIcon extends StatefulWidget {
  const _RowIcon({required this.icon, required this.lit, required this.danger});

  final Glyph icon;
  final bool? lit;
  final bool danger;

  @override
  State<_RowIcon> createState() => _RowIconState();
}

class _RowIconState extends State<_RowIcon> with SingleTickerProviderStateMixin {
  late final _kick = AnimationController(vsync: this, duration: kickTime);

  @override
  void didUpdateWidget(_RowIcon old) {
    super.didUpdateWidget(old);
    if (widget.lit != old.lit) _kick.forward(from: 0);
  }

  @override
  void dispose() {
    _kick.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final color = widget.danger
        ? tone.bad
        : switch (widget.lit) {
            true => tone.fg,
            false => tone.faint,
            null => tone.mute,
          };
    return TweenAnimationBuilder<Color?>(
      tween: ColorTween(end: color),
      duration: _swap,
      builder: (context, color, _) => kicked(Kick.pop, _kick, GlyphIcon(widget.icon, size: 20, color: color)),
    );
  }
}

class Caption extends StatelessWidget {
  const Caption(this.text, {super.key, this.top = 24, this.bottom = 4});

  final String text;
  final double top;
  final double bottom;

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.only(top: top, bottom: bottom),
    child: Text(
      text.toUpperCase(),
      style: TextStyle(
        fontSize: 12,
        height: 16 / 12,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.7,
        color: Tone.of(context).faint,
      ),
    ),
  );
}

class RunTabIndicator extends Decoration {
  const RunTabIndicator(this.run);

  final List<Color> run;

  @override
  BoxPainter createBoxPainter([VoidCallback? onChanged]) => _RunTabPainter(run);
}

class _RunTabPainter extends BoxPainter {
  _RunTabPainter(this.run);

  final List<Color> run;

  @override
  void paint(Canvas canvas, Offset offset, ImageConfiguration cfg) {
    final size = cfg.size!;
    final rect = Rect.fromLTWH(offset.dx, offset.dy + size.height - 2, size.width, 2);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(1)),
      Paint()..shader = LinearGradient(colors: run).createShader(rect),
    );
  }
}

const holdForMenu = Duration(milliseconds: 300);

class HoldMenu extends StatelessWidget {
  const HoldMenu({super.key, required this.onHold, required this.child});

  final void Function(Offset at)? onHold;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final onHold = this.onHold;
    if (onHold == null) return child;
    return RawGestureDetector(
      gestures: {
        LongPressGestureRecognizer: GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
          () => LongPressGestureRecognizer(duration: holdForMenu, debugOwner: this),
          (r) => r.onLongPressStart = (d) {
            HapticFeedback.selectionClick();
            onHold(d.globalPosition);
          },
        ),
      },
      child: child,
    );
  }
}

class EmptyNote extends StatelessWidget {
  const EmptyNote(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 32),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: TextStyle(color: Tone.of(context).mute),
      ),
    ),
  );
}

class Spinner extends StatelessWidget {
  const Spinner({super.key, this.size = 18});

  final double size;

  @override
  Widget build(BuildContext context) =>
      SizedBox.square(dimension: size, child: const CircularProgressIndicator(strokeWidth: 2));
}

class RemoveKnob extends StatelessWidget {
  const RemoveKnob({super.key, required this.tip, required this.onTap});

  final String tip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Knob(tip: tip, icon: Glyph.close, size: 32, iconSize: 16, onTap: onTap);
}

class TwoLines extends StatelessWidget {
  const TwoLines(
    this.title,
    this.under, {
    super.key,
    this.size = 13,
    this.underSize = 12,
    this.weight = FontWeight.w400,
    this.lines = 1,
    this.color,
    this.underColor,
  });

  final String title;
  final String? under;
  final double size;
  final double underSize;
  final FontWeight weight;

  final int lines;

  final Color? color;
  final Color? underColor;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final under = this.under;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          maxLines: lines,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: size, height: (size + 5) / size, fontWeight: weight, color: color ?? tone.fg),
        ),
        if (under != null && under.isNotEmpty)
          Text(
            under,
            maxLines: lines,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: underSize, height: (underSize + 4) / underSize, color: underColor ?? tone.mute),
          ),
      ],
    );
  }
}

class Perch extends StatelessWidget {
  const Perch({super.key, required this.child, this.seed = 2});

  final Widget child;
  final int seed;

  @override
  Widget build(BuildContext context) {
    final perch = Tone.of(context).perch;
    if (perch == null) return child;
    return CustomPaint(foregroundPainter: _PerchPaint(perch, seed), child: child);
  }
}

class _PerchPaint extends CustomPainter {
  _PerchPaint(this.perch, this.seed);

  final void Function(Canvas, Size, int) perch;
  final int seed;

  @override
  void paint(Canvas canvas, Size size) {
    final k = seed <= 1 ? 1.35 : 1.0;
    canvas.save();
    canvas.scale(k);
    perch(canvas, size / k, seed);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_PerchPaint old) => old.perch != perch || old.seed != seed;
}

class Glass extends StatelessWidget {
  const Glass({super.key, required this.child, this.padding = EdgeInsets.zero, this.radius = 18, this.perch = 2});

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;

  final int perch;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final round = BorderRadius.circular(radius);
    final glass = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: round,
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.4), blurRadius: 30, offset: const Offset(0, 10))],
      ),
      child: ClipRRect(
        borderRadius: round,
        child: BackdropFilter(
          enabled: tone.blur,
          // При зеркальном повторе Skia копирует всё окно даже для узкой панели.
          filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20, tileMode: Platform.isLinux ? TileMode.clamp : null),
          child: Container(
            padding: padding,
            decoration: BoxDecoration(
              color: tone.blur ? tone.raise.withValues(alpha: glassAlpha * tone.veil) : tone.raise,
              borderRadius: round,
              border: Border.all(color: tone.line),
            ),
            child: Material(type: MaterialType.transparency, child: tone.blur ? _clear(context, tone) : child),
          ),
        ),
      ),
    );
    return Perch(seed: perch, child: glass);
  }

  /// Текст на стекле — читаемый и тогда, когда под ним просвечивает самое тёмное (светлая тема) или самое светлое.
  Widget _clear(BuildContext context, Tone tone) {
    final under = tone.raise.computeLuminance() > 0.5 ? const Color(0xFF000000) : const Color(0xFFFFFFFF);
    final worst = Color.alphaBlend(tone.raise.withValues(alpha: glassAlpha * tone.veil), under);
    final clear = tone.copyWith(fg: legible(tone.fg, worst), mute: legible(tone.mute, worst));
    if (clear.fg == tone.fg && clear.mute == tone.mute) return child;
    final theme = Theme.of(context);
    final fields = theme.inputDecorationTheme;
    TextStyle? muted(TextStyle? style) => style?.copyWith(color: clear.mute);
    return Theme(
      data: theme.copyWith(
        extensions: [clear],
        inputDecorationTheme: fields.copyWith(
          labelStyle: muted(fields.labelStyle),
          hintStyle: muted(fields.hintStyle),
          floatingLabelStyle: muted(fields.floatingLabelStyle),
        ),
      ),
      child: DefaultTextStyle.merge(style: TextStyle(color: clear.fg), child: child),
    );
  }
}

/// Плотность стекла при «Непрозрачности» 100 %.
const glassAlpha = 0.88;

class Note {
  const Note(this.text, {this.bad = false, this.action, this.onAction, this.progress, this.icon, this.onClose});

  final VoidCallback? onClose;

  final String text;

  final Glyph? icon;

  final bool bad;

  final String? action;
  final VoidCallback? onAction;

  final double? progress;
}

/// [held] — долгое, [lasting] — постоянное: само не уходит. Когда уходит сказанное — решает пилюля (NoteHost).
class Notes extends ChangeNotifier {
  Notes._();

  static final instance = Notes._();

  Note? _said;
  Note? _held;
  Note? _lasting;

  int said = 0;

  Note? get shown => _said ?? _held ?? _lasting;
  bool get saying => _said != null;

  bool get showingLasting => _said == null && _held == null && _lasting != null;

  bool get drawerOpen => _drawerOpen;
  bool _drawerOpen = false;
  set drawerOpen(bool open) {
    if (_drawerOpen == open) return;
    _drawerOpen = open;
    notifyListeners();
  }

  /// Ждут, пока закроют окно, поверх которого не прочесть (приветствие).
  bool get waiting => _waiting;
  bool _waiting = false;
  set waiting(bool value) {
    if (_waiting == value) return;
    _waiting = value;
    notifyListeners();
  }

  Note? get lasting => _lasting;
  set lasting(Note? note) {
    _lasting = note;
    notifyListeners();
  }

  void close() {
    if (saying) return dismiss();
    if (!showingLasting) return;
    final note = _lasting!;
    _lasting = null;
    notifyListeners();
    note.onClose?.call();
  }

  void say(Note note) {
    _said = note;
    said++;
    notifyListeners();
  }

  void dismiss([int? only]) {
    if (_said == null || (only != null && only != said)) return;
    _said = null;
    notifyListeners();
  }

  Note? get held => _held;
  set held(Note? note) {
    _held = note;
    notifyListeners();
  }
}

final appNavigator = GlobalKey<NavigatorState>();

/// Постоянное сообщение видно только на главном экране.
class RouteDepth extends NavigatorObserver {
  final depth = ValueNotifier<int>(0);

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => depth.value++;

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => depth.value--;

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) => depth.value--;
}

final appRoutes = RouteDepth();

/// Цвет [c] для текста на [on]: тянется к чёрному или к белому, пока контраст не станет [ratio] (4,5 — норма для текста).
/// Цвета палитр и сезонов задуманы для перелива, а не для букв: на светлом фоне иные давали 1,3:1.
Color legible(Color c, Color on, {double ratio = 4.5}) {
  final back = on.computeLuminance();
  double contrast(Color x) {
    final l = x.computeLuminance();
    return (max(l, back) + 0.05) / (min(l, back) + 0.05);
  }

  final toward = back > 0.5 ? const Color(0xFF000000) : const Color(0xFFFFFFFF);
  for (var step = 0; step <= 20; step++) {
    final x = Color.lerp(c, toward, step / 20)!;
    if (contrast(x) >= ratio) return x;
  }
  return toward;
}

void say(String text, {bool bad = false, String? action, VoidCallback? onAction, Glyph? icon}) =>
    Notes.instance.say(Note(text, bad: bad, action: action, onAction: onAction, icon: icon));
