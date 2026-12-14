import 'dart:math' show max;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import 'kit.dart';
import 'shapes.dart';

/// Окна плеера — один раз: как открывается и во что одето. Телефон: ничего не проявляется прозрачностью (слабая видеокарта роняет кадры), стекло цельное, сверху выезжает из-под строки состояния.

/// Шторка снизу быстрая: выезд 180 мс, уход 140; так же вопросы и выезд сверху.
const sheetMotion = AnimationStyle(duration: Duration(milliseconds: 180), reverseDuration: Duration(milliseconds: 140));

const menuMotion = AnimationStyle(duration: Duration(milliseconds: 110), reverseDuration: Duration(milliseconds: 80));

const scrim = Color(0x66000000);

const lightScrim = Color.from(alpha: 0.15, red: 0, green: 0, blue: 0);

enum PhoneAs {
  sheet,

  page,

  top,
}

Future<T?> openWindow<T>(BuildContext context, WidgetBuilder builder, {PhoneAs phone = PhoneAs.sheet}) {
  // ПК: окно проявляется и чуть вырастает: штатное затухание 150 мс на стекле было не видно.
  if (!onPhone) {
    return showGeneralDialog<T>(
      context: context,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: scrim,
      transitionDuration: const Duration(milliseconds: 200),
      pageBuilder: (context, _, _) => SafeArea(child: Builder(builder: builder)),
      transitionBuilder: (context, a, _, child) {
        final eased = CurvedAnimation(parent: a, curve: Curves.easeOutCubic, reverseCurve: Curves.easeInCubic);
        return FadeTransition(
          opacity: eased,
          child: ScaleTransition(scale: Tween(begin: 0.94, end: 1.0).animate(eased), child: child),
        );
      },
    );
  }
  return switch (phone) {
    PhoneAs.sheet => showGlassSheet<T>(context, tall: true, builder: builder),
    PhoneAs.page => Navigator.of(context).push<T>(MaterialPageRoute(builder: builder)),
    PhoneAs.top => _fromTop<T>(context, builder, scrim: scrim),
  };
}

class SwipeAway extends StatelessWidget {
  const SwipeAway({super.key, required this.onAway});

  final VoidCallback onAway;

  @override
  Widget build(BuildContext context) =>
      GestureDetector(behavior: HitTestBehavior.opaque, onTap: onAway, onPanStart: (_) => onAway());
}

/// Окно поверх: под ним [SwipeAway], вокруг запас [margin], где промах пальцем ничего не закрывает.
Widget _awayAround(BuildContext context, {required EdgeInsets margin, required Widget window}) => Stack(
  children: [
    Positioned.fill(child: SwipeAway(onAway: () => Navigator.maybePop(context))),
    GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {},
      child: Padding(padding: margin, child: window),
    ),
  ],
);

/// Окно с телом и главной кнопкой: ПК — стекло по центру шириной до [width], «Отмена» ([cancel]) и [action] справа внизу; телефон — содержимое шторки, [action] во всю ширину ([phoneAction] — нужна ли, шторку закрывает и свайп).
class GlassWindow extends StatelessWidget {
  const GlassWindow({
    super.key,
    required this.body,
    this.action,
    this.cancel = false,
    this.width = 380,
    this.phoneAction = true,
  });

  final Widget body;
  final Widget? action;
  final bool cancel;
  final double width;
  final bool phoneAction;

  @override
  Widget build(BuildContext context) {
    Widget column(Widget? foot) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Flexible(child: body),
        if (foot != null) Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 0), child: foot),
      ],
    );
    final action = this.action;
    if (onPhone) {
      return Padding(padding: const EdgeInsets.only(bottom: 12), child: column(phoneAction ? action : null));
    }
    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: width, maxHeight: 520),
        child: Glass(
          padding: const EdgeInsets.only(top: 16, bottom: 12),
          child: column(
            action == null
                ? null
                : Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      if (cancel) TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
                      const SizedBox(width: 6),
                      action,
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}

/// Шторка телефона на общем стекле: ручка сверху, свайп вниз или мимо — закрыть. [tall] — выше половины.
Future<T?> showGlassSheet<T>(BuildContext context, {required WidgetBuilder builder, bool tall = false}) {
  return showModalBottomSheet<T>(
    context: context,
    useSafeArea: true,
    isScrollControlled: tall,
    backgroundColor: Colors.transparent,
    elevation: 0,
    // Без рамки темы: шторка прозрачная, её рамка проступала по краям экрана.
    shape: const RoundedRectangleBorder(),
    barrierColor: lightScrim,
    sheetAnimationStyle: sheetMotion,
    builder: (context) => SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
        child: Glass(
          radius: 22,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  margin: const EdgeInsets.symmetric(vertical: 10),
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(color: Tone.of(context).faint, borderRadius: BorderRadius.circular(2)),
                ),
              ),
              Flexible(child: builder(context)),
            ],
          ),
        ),
      ),
    ),
  );
}

/// Выбор из [options]: телефон — шторкой (снизу или, [top], сверху от кнопки), ПК — меню под [anchor]. Отмечено — жирным и галочкой.
Future<T?> pickFrom<T>(
  BuildContext context, {
  required Map<T, String> options,
  T? value,
  String? title,
  bool top = false,
  BuildContext? anchor,
  bool scrollable = false,
  Widget Function(BuildContext, T)? preview,
}) {
  if (onPhone) return pickInSheet<T>(context, options: options, value: value, title: title, top: top, preview: preview);
  final tone = Tone.of(context);
  final box = (anchor ?? context).findRenderObject()! as RenderBox;
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  final at = box.localToGlobal(Offset(0, box.size.height + 4), ancestor: overlay);
  return glassMenu<T>(
    context,
    at: at,
    minWidth: box.size.width,
    maxWidth: max(300, box.size.width),
    initialFocus: value,
    scrollable: scrollable,
    items: [
      for (final MapEntry(:key, value: label) in options.entries)
        (
          key,
          Row(
            children: [
              if (preview != null) ...[preview(context, key), const SizedBox(width: 10)],
              Expanded(
                child: Text(
                  label,
                  maxLines: scrollable ? 1 : null,
                  overflow: scrollable ? TextOverflow.ellipsis : null,
                  style: TextStyle(fontWeight: key == value ? FontWeight.w600 : FontWeight.w400),
                ),
              ),
              if (key == value) ...[
                const SizedBox(width: 8),
                GlyphIcon(Glyph.check, size: 16, color: tone.fg),
              ],
            ],
          ),
        ),
    ],
  );
}

/// Меню ПК — на стекле, как прочие окна: у showMenu подложка плотная, без размытия.
/// [items]: значение и строка; null — подпись или разделитель. Стрелки, Enter, Esc — как у меню.
Future<T?> glassMenu<T>(
  BuildContext context, {
  required Offset at,
  required List<(T?, Widget)> items,
  double minWidth = 0,
  double maxWidth = 300,
  Map<T, List<(T, Widget)>>? sections,
  T? initialFocus,
  bool scrollable = false,
}) => Navigator.of(context).push<T>(_GlassMenu<T>(at, items, minWidth, maxWidth, sections, initialFocus, scrollable));

class _GlassMenu<T> extends PopupRoute<T> {
  _GlassMenu(this.at, this.items, this.minWidth, this.maxWidth, this.sections, this.initialFocus, this.scrollable);

  final Offset at;
  final List<(T?, Widget)> items;
  final double minWidth, maxWidth;
  final Map<T, List<(T, Widget)>>? sections;
  final T? initialFocus;
  final bool scrollable;

  @override
  Color? get barrierColor => null;

  @override
  bool get barrierDismissible => true;

  @override
  String get barrierLabel => 'Закрыть меню';

  @override
  Duration get transitionDuration => menuMotion.duration!;

  @override
  Duration get reverseTransitionDuration => menuMotion.reverseDuration!;

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) {
    final selected = initialFocus == null ? -1 : items.indexWhere((item) => item.$1 == initialFocus);
    final first = selected < 0 ? items.indexWhere((item) => item.$1 != null) : selected;
    T? openSection;
    final contents = StatefulBuilder(builder: (context, setState) {
      return DefaultTextStyle.merge(
        style: const TextStyle(fontSize: 14),
        child: IntrinsicWidth(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (i, (value, child)) in items.indexed)
                if (value == null && child is Divider)
                  child
                else if (value == null)
                  Container(height: 36, padding: const EdgeInsets.symmetric(horizontal: 12), alignment: Alignment.centerLeft, child: child)
                else ...[
                  if (scrollable && i > 0) const SizedBox(height: 3),
                  _MenuRow(
                    key: ValueKey(value),
                    value: value,
                    autofocus: i == first,
                    scrollable: scrollable,
                    onTap: sections?.containsKey(value) == true
                        ? () => setState(() => openSection = openSection == value ? null : value)
                        : null,
                    child: child,
                  ),
                  if (sections?[value] case final options?)
                    TweenAnimationBuilder<double>(
                      key: ValueKey(('section', value)),
                      tween: Tween(begin: 0, end: openSection == value ? 1 : 0),
                      duration: Tone.of(context).motion && !MediaQuery.disableAnimationsOf(context)
                          ? menuMotion.duration!
                          : Duration.zero,
                      curve: Curves.easeOutCubic,
                      builder: (context, height, child) => Offstage(
                        offstage: height == 0,
                        child: ClipRect(child: Align(alignment: Alignment.topCenter, heightFactor: height, child: child)),
                      ),
                      child: ExcludeFocus(
                        excluding: openSection != value,
                        child: IgnorePointer(
                          ignoring: openSection != value,
                          child: Padding(
                            padding: const EdgeInsets.only(left: 14),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                for (final (option, label) in options)
                                  _MenuRow(value: option, autofocus: false, child: label),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
            ],
          ),
        ),
      );
    });
    final tone = Tone.of(context);
    return CustomSingleChildLayout(
      delegate: _MenuPlace(at, clampBelow: sections != null || scrollable),
      child: FadeTransition(
        opacity: animation,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minWidth: minWidth.clamp(0, maxWidth),
            maxWidth: maxWidth,
            maxHeight: scrollable ? 320 : double.infinity,
          ),
          child: sections == null
              ? Glass(
                  radius: 12,
                  padding: const EdgeInsets.all(4),
                  child: scrollable ? SingleChildScrollView(primary: false, child: contents) : contents,
                )
              : Material(
                  color: tone.raise.withValues(alpha: 1),
                  elevation: 8,
                  surfaceTintColor: Colors.transparent,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: tone.line)),
                  child: Padding(padding: const EdgeInsets.all(4), child: contents),
                ),
        ),
      ),
    );
  }
}

class _MenuRow<T> extends StatelessWidget {
  const _MenuRow({
    super.key,
    required this.value,
    required this.autofocus,
    required this.child,
    this.onTap,
    this.scrollable = false,
  });

  final T value;
  final bool autofocus;
  final Widget child;
  final VoidCallback? onTap;
  final bool scrollable;

  @override
  Widget build(BuildContext context) => InkWell(
    autofocus: autofocus,
    borderRadius: BorderRadius.circular(8),
    focusColor: scrollable ? Tone.of(context).hover : null,
    hoverColor: scrollable ? Tone.of(context).hover : null,
    onFocusChange: scrollable
        ? (focused) {
            if (!focused) return;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!context.mounted) return;
              Scrollable.ensureVisible(context, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart);
              Scrollable.ensureVisible(context, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd);
            });
          }
        : null,
    onTap: onTap ?? () => Navigator.of(context).pop(value),
    child: Container(height: 36, padding: const EdgeInsets.symmetric(horizontal: 12), alignment: Alignment.centerLeft, child: child),
  );
}

/// Меню целиком на экране: не влезает вниз — вверх от точки, вправо — влево.
class _MenuPlace extends SingleChildLayoutDelegate {
  const _MenuPlace(this.at, {this.clampBelow = false});

  final Offset at;
  final bool clampBelow;

  static const _margin = 8.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints.loose(constraints.biggest).deflate(const EdgeInsets.all(_margin));

  @override
  Offset getPositionForChild(Size size, Size child) {
    final x = at.dx + child.width > size.width - _margin ? at.dx - child.width : at.dx;
    final y = !clampBelow && at.dy + child.height > size.height - _margin ? at.dy - child.height : at.dy;
    return Offset(
      x.clamp(_margin, max(_margin, size.width - child.width - _margin)),
      y.clamp(_margin, max(_margin, size.height - child.height - _margin)),
    );
  }

  @override
  bool shouldRelayout(_MenuPlace old) => old.at != at || old.clampBelow != clampBelow;
}

Future<T?> pickInSheet<T>(
  BuildContext context, {
  String? title,
  required Map<T, String> options,
  T? value,
  bool top = false,
  Widget Function(BuildContext, T)? preview,
}) {
  Widget choices(BuildContext context) {
    final tone = Tone.of(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(8, top ? 8 : 0, 8, 8),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (title != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: Text(title, style: TextStyle(fontSize: 13, color: tone.mute)),
              ),
            for (final MapEntry(:key, value: label) in options.entries)
              ListTile(
                leading: preview?.call(context, key),
                title: Text(label, style: TextStyle(fontWeight: key == value ? FontWeight.w600 : FontWeight.w400)),
                trailing: key == value ? GlyphIcon(Glyph.check, color: tone.fg) : null,
                onTap: () => Navigator.pop(context, key),
              ),
          ],
        ),
      ),
    );
  }

  if (!top) return showGlassSheet<T>(context, builder: choices);
  return _fromTop<T>(
    context,
    (context) => SafeArea(
      bottom: false,
      child: Align(
        alignment: Alignment.topCenter,
        child: _awayAround(
          context,
          margin: const EdgeInsets.all(8),
          window: Glass(radius: 22, child: choices(context)),
        ),
      ),
    ),
    scrim: lightScrim,
  );
}

Future<T?> _fromTop<T>(BuildContext context, WidgetBuilder builder, {required Color scrim}) => showGeneralDialog<T>(
  context: context,
  barrierDismissible: true,
  barrierLabel: 'Закрыть',
  barrierColor: scrim,
  transitionDuration: sheetMotion.duration!,
  pageBuilder: (context, _, _) => builder(context),
  transitionBuilder: (context, a, _, child) => ClipRect(
    clipper: _Below(MediaQuery.paddingOf(context).top),
    child: SlideTransition(
      position: Tween(
        begin: const Offset(0, -1),
        end: Offset.zero,
      ).animate(CurvedAnimation(parent: a, curve: Curves.easeOutCubic, reverseCurve: Curves.easeInCubic)),
      child: child,
    ),
  ),
);

class _Below extends CustomClipper<Rect> {
  _Below(this.top);

  final double top;

  @override
  Rect getClip(Size size) => Rect.fromLTRB(0, top, size.width, size.height);

  @override
  bool shouldReclip(_Below old) => old.top != top;
}

/// Вопрос листом снизу: заголовок, текст, «Отмена» и действие; Esc и щелчок мимо — отмена. [picture] — слева от заголовка, [extra] — галочки, [ready] — можно ли нажать действие.
Future<bool> askSheet(
  BuildContext context, {
  required String title,
  String? text,
  Widget? picture,
  Widget? extra,
  required String yes,
  bool danger = false,
  ValueListenable<bool>? ready,
}) async {
  Widget sheet(BuildContext context) {
    final tone = Tone.of(context);
    Widget action(bool can) => FilledButton(
      style: danger
          ? FilledButton.styleFrom(
              backgroundColor: tone.bad.withValues(alpha: 0.18),
              // Красный на розовом в светлой теме — 3,2:1: буквы темнее, подложка та же
              foregroundColor: legible(
                tone.bad,
                Color.alphaBlend(tone.bad.withValues(alpha: 0.18), Theme.of(context).colorScheme.surface),
              ),
            )
          : null,
      onPressed: can ? () => Navigator.pop(context, true) : null,
      child: Text(yes),
    );
    final words = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: tone.fg),
        ),
        if (text case final text?)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              text,
              style: TextStyle(fontSize: 13, height: 19 / 13, color: tone.mute),
            ),
          ),
      ],
    );
    return Glass(
      radius: 16,
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (picture case final picture?)
            Row(
              children: [
                SizedBox.square(dimension: 48, child: picture),
                const SizedBox(width: 12),
                Expanded(child: words),
              ],
            )
          else
            words,
          ?extra,
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                // Фокус на «Отмене»: Enter не соглашается сам
                child: TextButton(
                  autofocus: true,
                  style: TextButton.styleFrom(backgroundColor: tone.hover, foregroundColor: tone.fg),
                  onPressed: () => Navigator.pop(context, false),
                  child: Text(danger ? 'Отмена' : 'Нет'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: ready == null
                    ? action(true)
                    : ValueListenableBuilder<bool>(valueListenable: ready, builder: (_, can, _) => action(can)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  final answer = await showGeneralDialog<bool>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Отмена',
    barrierColor: scrim,
    transitionDuration: sheetMotion.duration!,
    pageBuilder: (context, _, _) => Stack(
      children: [
        Positioned.fill(child: SwipeAway(onAway: () => Navigator.maybePop(context))),
        SafeArea(
          child: Align(
            alignment: Alignment.bottomCenter,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {},
              child: Padding(
                padding: EdgeInsets.all(onPhone ? 8 : 18),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 620),
                  child: Builder(builder: sheet),
                ),
              ),
            ),
          ),
        ),
      ],
    ),
    transitionBuilder: (context, a, _, child) {
      final t = Curves.easeOutCubic.transform(a.value);
      if (onPhone) return FractionalTranslation(translation: Offset(0, 1 - t), child: child);
      return Opacity(
        opacity: t,
        child: Transform.translate(offset: Offset(0, 40 * (1 - t)), child: child),
      );
    },
  );
  return answer ?? false;
}

/// Страница въезжает справа, прежняя обрезается по её левому краю. Фон общий, под всеми: свой фон у въезжающей — лишний градиент на кадр, а без него виден список.
class SlideOver extends PageTransitionsBuilder {
  const SlideOver();

  static const _in = Curves.easeOutCubic;
  static const _out = Curves.easeInCubic;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final under = CurvedAnimation(parent: secondaryAnimation, curve: _in, reverseCurve: _out);
    return AnimatedBuilder(
      animation: under,
      builder: (context, child) =>
          under.value == 0 ? child! : ClipRect(clipper: _LeftPart(1 - under.value), child: child),
      child: _WholePixels(
        shift: Tween(begin: 1.0, end: 0.0).animate(CurvedAnimation(parent: animation, curve: _in, reverseCurve: _out)),
        child: child,
      ),
    );
  }
}

/// Сдвиг вправо на долю [shift] ширины — на целые точки: при дробном видеокарта на каждом кадре раскладывает буквы заново.
class _WholePixels extends AnimatedWidget {
  const _WholePixels({required Animation<double> shift, required this.child}) : super(listenable: shift);

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final shift = (listenable as Animation<double>).value;
    final ratio = MediaQuery.devicePixelRatioOf(context);
    final dx = (shift * MediaQuery.sizeOf(context).width * ratio).roundToDouble() / ratio;
    return Transform.translate(offset: Offset(dx, 0), child: child);
  }
}

class _LeftPart extends CustomClipper<Rect> {
  _LeftPart(this.part);

  final double part;

  @override
  Rect getClip(Size size) => Rect.fromLTWH(0, 0, size.width * part, size.height);

  @override
  bool shouldReclip(_LeftPart old) => old.part != part;
}
