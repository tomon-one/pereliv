import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show AppExitType;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'kit.dart';
import 'look.dart';
import 'shapes.dart';

/// Окно под Linux: своя полоса заголовка, края, размер при запуске. Системную рамку возвращает `PERELIV_SYSTEM_DECOR=1`; на X11 она всегда системная.
class AppWindow extends ChangeNotifier {
  static const _channel = MethodChannel('pereliv/window');

  bool own = false;
  bool maximized = false;

  /// Жетон активации Wayland для окна другой программы: с ним GNOME открывает её поверх плеера, а не позади.
  /// Нет его (GTK-запускатель, X11, композитор молчит) — пустая строка.
  static Future<String> activationToken() async {
    try {
      return await _channel.invokeMethod<String>('activationToken').timeout(const Duration(seconds: 1)) ?? '';
    } on Object {
      return '';
    }
  }

  /// Второй запуск принёс файлы (запускатель без GTK): пришли до назначения — ждут его.
  set onOpen(void Function(List<String> paths)? handler) {
    _onOpen = handler;
    if (handler != null && _early.isNotEmpty) {
      final paths = [..._early];
      _early.clear();
      handler(paths);
    }
  }

  void Function(List<String> paths)? _onOpen;
  final _early = <String>[];

  /// Файлы второго запуска (ПК) или «Открыть с помощью» (телефон, `MainActivity`).
  void received(Object? arguments) {
    final paths = [...?(arguments as List?)?.whereType<String>()];
    if (_onOpen case final handler?) {
      handler(paths);
    } else {
      _early.addAll(paths);
    }
  }

  Future<void> start(Look look) async {
    if (!Platform.isLinux) return;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'maximized':
          maximized = call.arguments as bool? ?? false;
          notifyListeners();
        case 'open':
          received(call.arguments);
      }
      return null;
    });
    final size = look.size;
    final max = switch (look.opening) {
      Opening.left => look.maximized,
      Opening.maximized => true,
      Opening.normal => false,
    };
    try {
      own = await _channel.invokeMethod<bool>('start', [size?.width ?? 0.0, size?.height ?? 0.0, max]) ?? false;
      maximized = max;
    } on PlatformException catch (e) {
      debugPrint('окно: $e');
    } on MissingPluginException {
      // Проверки без запускателя
    }
  }

  Future<(Size?, bool)> geometry() async {
    try {
      final g = await _channel.invokeListMethod<num>('geometry');
      if (g != null && g.length == 3) {
        final max = g[2] != 0;
        // Запускатель без GTK размера не знает (0): обычное окно — каким его видно
        if (g[0] > 0) return (Size(g[0].toDouble(), g[1].toDouble()), max);
        if (max) return (null, true);
        final view = WidgetsBinding.instance.platformDispatcher.implicitView;
        return (view == null ? null : view.physicalSize / view.devicePixelRatio, false);
      }
    } on Object {
      // Нет запускателя — помнится прежнее
    }
    return (null, maximized);
  }

  void _ask(String what, [Object? arg]) => unawaited(_channel.invokeMethod<void>(what, arg).catchError((_) {}));

  void move() => _ask('move');

  /// Край по `GdkWindowEdge`: 0 — левый верхний угол … 7 — правый нижний.
  void resize(int edge) => _ask('resize', edge);
  void minimize() => _ask('minimize');
  void toggleMaximized() => _ask('maximize');

  void close() => unawaited(ServicesBinding.instance.exitApplication(AppExitType.cancelable));
}

const miniBelow = Size(520, 340);

/// Своя полоса без отдельной полосы: кнопки в углу поверх плеера, тащат за пустое место сверху, края — растягивать; не своя — одно содержимое.
class WindowFrame extends StatelessWidget {
  const WindowFrame({super.key, required this.window, required this.child});

  final AppWindow window;
  final Widget child;

  static const grip = 44.0;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: window,
      builder: (context, _) {
        if (!window.own) return WindowChrome(own: false, child: child);
        final size = MediaQuery.sizeOf(context);
        final mini = size.width < miniBelow.width || size.height < miniBelow.height;
        return Stack(
          children: [
            Positioned.fill(child: WindowChrome(own: true, child: child)),
            Positioned(left: 0, right: 0, top: 0, height: grip, child: _Grip(window: window)),
            Positioned(top: mini ? 8 : 10, right: 8, child: _Buttons(window: window, onCover: mini)),
            if (!window.maximized) ..._edges(),
          ],
        );
      },
    );
  }

  List<Widget> _edges() {
    const e = 5.0;
    const c = 12.0;
    Widget grab(int edge, MouseCursor cursor) => MouseRegion(
      cursor: cursor,
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (d) {
          if (d.buttons == kPrimaryButton) window.resize(edge);
        },
      ),
    );
    return [
      Positioned(left: c, right: c, top: 0, height: e, child: grab(1, SystemMouseCursors.resizeUp)),
      Positioned(left: c, right: c, bottom: 0, height: e, child: grab(6, SystemMouseCursors.resizeDown)),
      Positioned(top: c, bottom: c, left: 0, width: e, child: grab(3, SystemMouseCursors.resizeLeft)),
      Positioned(top: c, bottom: c, right: 0, width: e, child: grab(4, SystemMouseCursors.resizeRight)),
      Positioned(left: 0, top: 0, width: c, height: e, child: grab(0, SystemMouseCursors.resizeUpLeft)),
      Positioned(left: 0, top: 0, width: e, height: c, child: grab(0, SystemMouseCursors.resizeUpLeft)),
      Positioned(right: 0, top: 0, width: c, height: e, child: grab(2, SystemMouseCursors.resizeUpRight)),
      Positioned(right: 0, top: 0, width: e, height: c, child: grab(2, SystemMouseCursors.resizeUpRight)),
      Positioned(left: 0, bottom: 0, width: c, height: e, child: grab(5, SystemMouseCursors.resizeDownLeft)),
      Positioned(left: 0, bottom: 0, width: e, height: c, child: grab(5, SystemMouseCursors.resizeDownLeft)),
      Positioned(right: 0, bottom: 0, width: c, height: e, child: grab(7, SystemMouseCursors.resizeDownRight)),
      Positioned(right: 0, bottom: 0, width: e, height: c, child: grab(7, SystemMouseCursors.resizeDownRight)),
    ];
  }
}

/// Своя ли полоса окна: тогда справа сверху кнопки окна, слева — знак плеера.
class WindowChrome extends InheritedWidget {
  const WindowChrome({super.key, required this.own, required super.child});

  final bool own;

  static bool of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<WindowChrome>()?.own ?? false;

  @override
  bool updateShouldNotify(WindowChrome old) => own != old.own;
}

/// Верх окна: потащили с пустого места — окно едет, двойной щелчок — развернуть. Сквозной: кнопки и меню под ним нажимаются.
class _Grip extends StatefulWidget {
  const _Grip({required this.window});

  final AppWindow window;

  @override
  State<_Grip> createState() => _GripState();
}

class _GripState extends State<_Grip> {
  Duration? _last;
  Offset _at = Offset.zero;

  bool _onButton(Offset global) {
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(result, global, View.of(context).viewId);
    for (final entry in result.path) {
      if (entry.target case RenderMouseRegion(cursor: final c) when c == SystemMouseCursors.click) return true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (d) {
        if (d.buttons != kPrimaryButton || _onButton(d.position)) return;
        final last = _last;
        if (last != null && d.timeStamp - last < kDoubleTapTimeout && (d.position - _at).distance < kDoubleTapSlop) {
          _last = null;
          widget.window.toggleMaximized();
          return;
        }
        _last = d.timeStamp;
        _at = d.position;
      },
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onPanStart: (d) {
          if (!_onButton(d.globalPosition)) widget.window.move();
        },
      ),
    );
  }
}

/// «Свернуть», «развернуть», «закрыть»; на обложке (мини-вид) — на тёмной подложке.
class _Buttons extends StatelessWidget {
  const _Buttons({required this.window, required this.onCover});

  final AppWindow window;
  final bool onCover;

  @override
  Widget build(BuildContext context) {
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _BarButton(tip: 'Свернуть', icon: Glyph.minimize, onTap: window.minimize, onCover: onCover),
        _BarButton(
          tip: window.maximized ? 'Вернуть размер' : 'Развернуть',
          icon: window.maximized ? Glyph.restore : Glyph.maximize,
          onTap: window.toggleMaximized,
          onCover: onCover,
        ),
        _BarButton(tip: 'Закрыть', icon: Glyph.close, onTap: window.close, close: true, onCover: onCover),
      ],
    );
    // Material — ради стиля значков: кнопки стоят над окнами плеера
    return Material(
      type: MaterialType.transparency,
      child: onCover
          ? DecoratedBox(
              decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.45), borderRadius: BorderRadius.circular(8)),
              child: row,
            )
          : row,
    );
  }
}

/// Знак «Перелива»: период синусоиды с подъёмом вправо, как в значке приложения.
class WaveMark extends CustomPainter {
  const WaveMark(this.colors);

  final List<Color> colors;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = size.height * 0.24;
    final w = size.width - stroke;
    final a = (size.height - stroke) * 0.36;
    final tilt = (size.height - stroke) * 0.14;
    double y(double t) => size.height / 2 - a * math.sin(2 * math.pi * t) - tilt * (t - 0.5) * 2;
    double dy(double t) => -a * 2 * math.pi * math.cos(2 * math.pi * t) - tilt * 2;
    const n = 8;
    final path = Path()..moveTo(stroke / 2, y(0));
    for (var i = 0; i < n; i++) {
      final t0 = i / n, t1 = (i + 1) / n, h = 1 / n;
      path.cubicTo(
        stroke / 2 + w * (t0 + h / 3),
        y(t0) + dy(t0) * h / 3,
        stroke / 2 + w * (t1 - h / 3),
        y(t1) - dy(t1) * h / 3,
        stroke / 2 + w * t1,
        y(t1),
      );
    }
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round
        ..shader = LinearGradient(colors: colors).createShader(Offset.zero & size),
    );
  }

  @override
  bool shouldRepaint(WaveMark old) => !listEquals(old.colors, colors);
}

class _BarButton extends StatefulWidget {
  const _BarButton({
    required this.tip,
    required this.icon,
    required this.onTap,
    this.close = false,
    this.onCover = false,
  });

  final String tip;
  final Glyph icon;
  final VoidCallback onTap;
  final bool close;
  final bool onCover;

  @override
  State<_BarButton> createState() => _BarButtonState();
}

class _BarButtonState extends State<_BarButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    // Без подсказки: полоса — над окнами плеера, их слоя подсказок у неё нет
    return Semantics(
      label: widget.tip,
      button: true,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: Container(
            width: 40,
            height: 28,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(6),
              color: _hover
                  ? (widget.close ? const Color(0xFFC42B1C) : (widget.onCover ? Colors.white24 : tone.hover))
                  : null,
            ),
            child: GlyphIcon(
              widget.icon,
              size: 16,
              color: widget.onCover ? Colors.white : (_hover ? (widget.close ? Colors.white : tone.fg) : tone.mute),
            ),
          ),
        ),
      ),
    );
  }
}

/// Список с плавным колесом: щелчок задаёт цель, к ней идёт короткая кривая.
class SmoothWheel extends ScrollController {
  /// Откуда строить список при первом присоединении.
  double? startAt;

  @override
  void attach(ScrollPosition position) {
    super.attach(position);
    startAt = null;
  }

  @override
  ScrollPosition createScrollPosition(ScrollPhysics physics, ScrollContext context, ScrollPosition? oldPosition) =>
      _SmoothPosition(
        physics: physics,
        context: context,
        initialPixels: startAt ?? initialScrollOffset,
        keepScrollOffset: keepScrollOffset,
        oldPosition: oldPosition,
        debugLabel: debugLabel,
      );
}

class _SmoothPosition extends ScrollPositionWithSingleContext {
  _SmoothPosition({
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
  });

  /// Куда едем: следующий щелчок прибавляется к цели, а не к месту посреди пути.
  double? _aim;

  // На ПК декодируем миниатюры ещё за краем окна, даже при быстрой прокрутке.
  @override
  bool recommendDeferredLoading(BuildContext context) => onPhone && super.recommendDeferredLoading(context);

  @override
  void pointerScroll(double delta) {
    if (delta == 0.0) return super.pointerScroll(delta);
    final aim = ((_aim ?? pixels) + delta).clamp(minScrollExtent, maxScrollExtent);
    _aim = aim;
    if (aim == pixels) return;
    unawaited(
      animateTo(aim, duration: const Duration(milliseconds: 200), curve: Curves.easeOutCubic).whenComplete(() {
        if (_aim == aim) _aim = null;
      }),
    );
  }
}

/// Листание зажатым колесом: метка по средней кнопке, чем дальше мышь — тем быстрее. Щелчок — до следующего нажатия, тащили — до отпускания.
class MiddleScroll extends StatefulWidget {
  const MiddleScroll({super.key, required this.controller, required this.on, required this.child});

  final ScrollController controller;
  final bool on;
  final Widget child;

  @override
  State<MiddleScroll> createState() => _MiddleScrollState();
}

class _MiddleScrollState extends State<MiddleScroll> {
  Offset? _mark;
  Offset _at = Offset.zero;
  bool _dragged = false;

  /// Таймер, не кадры: при выключенном движении часы кадров ускорены.
  Timer? _timer;
  static const _tick = Duration(milliseconds: 16);

  /// Около метки — покой: рука не удержит мышь точно на месте.
  static const _rest = 12.0;

  void _down(PointerDownEvent e) {
    if (_mark != null) return _stop();
    if (!widget.on || e.buttons != kMiddleMouseButton) return;
    _mark = _at = e.localPosition;
    _dragged = false;
    _timer = Timer.periodic(_tick, (_) => _step());
    setState(() {});
  }

  void _moved(Offset at) {
    _at = at;
    if (_mark != null && (at - _mark!).distance > _rest * 2) _dragged = true;
  }

  void _up(PointerUpEvent e) {
    if (_mark != null && _dragged) _stop();
  }

  void _step() {
    final c = widget.controller;
    if (!c.hasClients || _mark == null) return;
    final dy = _at.dy - _mark!.dy;
    final away = dy.abs() - _rest;
    if (away <= 0) return;
    final speed = 4 * away + away * away / 25;
    final p = c.position;
    c.jumpTo((p.pixels + dy.sign * speed * _tick.inMicroseconds / 1e6).clamp(p.minScrollExtent, p.maxScrollExtent));
  }

  void _stop() {
    _timer?.cancel();
    _timer = null;
    setState(() => _mark = null);
  }

  @override
  void didUpdateWidget(MiddleScroll old) {
    super.didUpdateWidget(old);
    if (!widget.on && _mark != null) _stop();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mark = _mark;
    return Listener(
      onPointerDown: _down,
      onPointerUp: _up,
      onPointerMove: (e) => _moved(e.localPosition),
      onPointerHover: (e) => _moved(e.localPosition),
      child: MouseRegion(
        cursor: mark == null ? MouseCursor.defer : SystemMouseCursors.allScroll,
        child: Stack(
          children: [
            widget.child,
            if (mark != null)
              Positioned(
                left: mark.dx - 14,
                top: mark.dy - 14,
                child: IgnorePointer(
                  child: Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha: 0.9),
                    ),
                    child: const GlyphIcon(Glyph.unfold, size: 20),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
