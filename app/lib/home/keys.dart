part of '../screen.dart';

/// Клавиши плеера одним списком: по нему и работают, и показываются в таблице.
List<({List<ShortcutActivator> keys, String shown, String what, VoidCallback run})> playerKeys(
  Playback playback, {
  required VoidCallback lists,
  required VoidCallback find,
}) => [
  (
    keys: [const SingleActivator(LogicalKeyboardKey.space)],
    shown: 'Пробел',
    what: 'Играть или пауза',
    run: playback.togglePause,
  ),
  (
    keys: [const SingleActivator(LogicalKeyboardKey.arrowRight)],
    shown: '→',
    what: 'Вперёд на ${playback.seekStep} с',
    run: () => playback.nudge(forward: true),
  ),
  (
    keys: [const SingleActivator(LogicalKeyboardKey.arrowLeft)],
    shown: '←',
    what: 'Назад на ${playback.seekStep} с',
    run: () => playback.nudge(forward: false),
  ),
  (
    keys: [const SingleActivator(LogicalKeyboardKey.arrowRight, control: true)],
    shown: 'Ctrl + →',
    what: 'Следующий трек',
    run: playback.next,
  ),
  (
    keys: [const SingleActivator(LogicalKeyboardKey.arrowLeft, control: true)],
    shown: 'Ctrl + ←',
    what: 'Прошлый трек',
    run: playback.previous,
  ),
  (
    keys: [const SingleActivator(LogicalKeyboardKey.arrowUp)],
    shown: '↑',
    what: 'Громче',
    run: () => playback.slider = playback.slider + 0.05,
  ),
  (
    keys: [const SingleActivator(LogicalKeyboardKey.arrowDown)],
    shown: '↓',
    what: 'Тише',
    run: () => playback.slider = playback.slider - 0.05,
  ),
  (
    keys: [const _Physical(PhysicalKeyboardKey.keyM)],
    shown: 'M',
    what: 'Без звука и обратно',
    run: playback.toggleMute,
  ),
  (
    keys: [const _Physical(PhysicalKeyboardKey.keyS)],
    shown: 'S',
    what: 'Вперемешку',
    run: () => playback.shuffle = !playback.shuffle,
  ),
  (
    keys: [const _Physical(PhysicalKeyboardKey.keyR)],
    shown: 'R',
    what: 'Повтор: выключен, очередь, трек',
    run: () => playback.repeat = Repeat.values[(playback.repeat.index + 1) % Repeat.values.length],
  ),
  (
    keys: [const _Physical(PhysicalKeyboardKey.keyQ)],
    shown: 'Q',
    what: 'Очередь, избранное и плейлисты',
    run: lists,
  ),
  (
    keys: [
      const _Physical(PhysicalKeyboardKey.keyF, control: true),
      const _Physical(PhysicalKeyboardKey.slash),
      // «/» в другом месте раскладки (в русской — Shift+\)
      const CharacterActivator('/'),
    ],
    shown: 'Ctrl+F или /',
    what: 'Поиск по библиотеке (Esc — закрыть)',
    run: find,
  ),
];

/// Клавиша по месту на клавиатуре, а не по букве: работает в любой раскладке и с Caps Lock.
class _Physical extends ShortcutActivator {
  const _Physical(this.key, {this.control = false});

  final PhysicalKeyboardKey key;
  final bool control;

  @override
  Iterable<LogicalKeyboardKey>? get triggers => null;

  @override
  bool accepts(KeyEvent event, HardwareKeyboard state) =>
      event is! KeyUpEvent &&
      event.physicalKey == key &&
      state.isControlPressed == control &&
      !state.isShiftPressed &&
      !state.isAltPressed &&
      !state.isMetaPressed;

  @override
  String debugDescribeKeys() => key.debugName ?? '$key';
}

/// Клавиши главного окна. Пока печатают в поле, клавиши — полю.
class _PlayerKeys extends StatelessWidget {
  const _PlayerKeys({required this.playback, required this.lists, required this.find, required this.child});

  final Playback playback;
  final VoidCallback lists;
  final VoidCallback find;
  final Widget child;

  @override
  Widget build(BuildContext context) => Shortcuts(
    shortcuts: {
      for (final k in playerKeys(playback, lists: lists, find: find))
        for (final key in k.keys) key: _KeyIntent(k.run),
    },
    child: Actions(
      actions: {_KeyIntent: _KeyAction()},
      // После клика мимо поля фокус возвращается сюда, внутри клавиш плеера.
      child: FocusScope(child: child),
    ),
  );
}

class _KeyIntent extends Intent {
  const _KeyIntent(this.run);

  final VoidCallback run;
}

class _KeyAction extends Action<_KeyIntent> {
  /// Фокус в поле ввода — клавиша его: Focus внутри поля, ищется среди предков.
  static bool get _typing =>
      FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>() != null;

  @override
  bool consumesKey(_KeyIntent intent) => !_typing;

  @override
  Object? invoke(_KeyIntent intent) {
    if (!_typing) intent.run();
    return null;
  }
}

Future<void> showPlayerKeys(BuildContext context, Playback playback) => openWindow<void>(context, (context) {
  final tone = Tone.of(context);
  Widget row(String shown, String what) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: Row(
      children: [
        Container(
          constraints: const BoxConstraints(minWidth: 84),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: tone.hover,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: tone.line),
          ),
          child: Text(
            shown,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: tone.fg),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Text(what, style: TextStyle(fontSize: 14, color: tone.fg)),
        ),
      ],
    ),
  );
  return GlassWindow(
    body: SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Caption('Клавиши', top: 0),
          const SizedBox(height: 4),
          for (final k in playerKeys(playback, lists: () {}, find: () {})) row(k.shown, k.what),
          const Caption('По окну'),
          row('Tab', 'К следующей кнопке или области; библиотека — одной остановкой'),
          row('Стрелки', 'По кнопкам, плиткам и строкам, когда на них фокус'),
          row('Enter, пробел', 'Нажать то, что в фокусе; трек — включить'),
          row('Меню, Shift+F10', 'Меню трека в фокусе'),
          row('Esc', 'Снять фокус — стрелки и пробел снова управляют проигрыванием; закрыть окно'),
        ],
      ),
    ),
    action: FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Понятно')),
  );
});

/// Стрелки на детали главного окна — к ближайшей детали в эту сторону; сдвиг вбок вдвое дороже. Без фокуса на детали — перемотка и громкость.
class _MoveIntent extends Intent {
  const _MoveIntent(this.to);

  final TraversalDirection to;
}

class _MoveAction extends Action<_MoveIntent> {
  _MoveAction(this.area);

  final FocusNode area;

  @override
  bool isEnabled(_MoveIntent intent) => !_KeyAction._typing;

  @override
  Object? invoke(_MoveIntent intent) {
    final from = FocusManager.instance.primaryFocus;
    final here = from == null ? null : _rect(from);
    if (from == null || here == null) return null;
    // Внутри библиотеки — сперва по её плиткам и строкам: кнопка порядка над сеткой «ближе» соседней плитки,
    // и стрелка уводила из библиотеки. Наружу — только когда в эту сторону плиток нет
    final library = from.ancestors.whereType<_LibraryFocusNode>().firstOrNull;
    final best = (library == null ? null : _nearest(_targets(library), from, here, intent)) ??
        _nearest(_targets(area), from, here, intent);
    final context = best?.context;
    if (best == null || context == null) return null;
    best.requestFocus();
    Scrollable.ensureVisible(
      context,
      duration: const Duration(milliseconds: 120),
      alignmentPolicy: intent.to == TraversalDirection.up || intent.to == TraversalDirection.left
          ? ScrollPositionAlignmentPolicy.keepVisibleAtStart
          : ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
    );
    return null;
  }

  static FocusNode? _nearest(Iterable<FocusNode> nodes, FocusNode from, Rect here, _MoveIntent intent) {
    FocusNode? best;
    var score = double.infinity;
    for (final node in nodes) {
      if (node == from) continue;
      final rect = _rect(node);
      if (rect == null) continue;
      final d = rect.center - here.center;
      final (along, aside) = switch (intent.to) {
        TraversalDirection.up => (-d.dy, d.dx.abs()),
        TraversalDirection.down => (d.dy, d.dx.abs()),
        TraversalDirection.left => (-d.dx, d.dy.abs()),
        TraversalDirection.right => (d.dx, d.dy.abs()),
      };
      if (along <= 1) continue;
      final s = along + 2 * aside;
      if (s < score) {
        score = s;
        best = node;
      }
    }
    return best;
  }

  /// Цели стрелок: самые внешние (сердце внутри плитки не цель); остановка библиотеки — не деталь.
  static Iterable<FocusNode> _targets(FocusNode area) {
    bool target(FocusNode n) => n.canRequestFocus && n is! FocusScopeNode && n is! _LibraryFocusNode;
    return area.descendants.where((node) {
      if (!target(node)) return false;
      for (final up in node.ancestors) {
        if (up == area) break;
        if (target(up)) return false;
      }
      return true;
    });
  }

  static Rect? _rect(FocusNode node) {
    final box = node.context?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize || box.size.isEmpty) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }
}

/// Esc на детали: открыта панель списков — закрыть; иначе снять фокус.
class _HomeIntent extends Intent {
  const _HomeIntent();
}

class _HomeAction extends Action<_HomeIntent> {
  _HomeAction(this.run);

  final VoidCallback run;

  @override
  bool isEnabled(_HomeIntent intent) => !_KeyAction._typing;

  @override
  Object? invoke(_HomeIntent intent) {
    run();
    return null;
  }
}

/// Библиотека — одна остановка Tab: фокус на первой видимой плитке, Tab изнутри — к следующей области.
class _LibraryStop extends StatefulWidget {
  const _LibraryStop({required this.child});

  final Widget child;

  @override
  State<_LibraryStop> createState() => _LibraryStopState();
}

class _LibraryStopState extends State<_LibraryStop> {
  final _stop = _LibraryFocusNode();

  @override
  void dispose() {
    _stop.dispose();
    super.dispose();
  }

  void _entered(bool focused) {
    if (!focused || !_stop.hasPrimaryFocus) return;
    final area = _MoveAction._rect(_stop);
    if (area == null) return;
    FocusNode? first;
    Rect? at;
    for (final node in _MoveAction._targets(_stop)) {
      final rect = _MoveAction._rect(node);
      if (rect == null || !area.overlaps(rect) || rect.top < area.top - 1) continue;
      if (at == null || rect.top < at.top - 1 || ((rect.top - at.top).abs() <= 1 && rect.left < at.left)) {
        first = node;
        at = rect;
      }
    }
    first?.requestFocus();
  }

  @override
  Widget build(BuildContext context) => Shortcuts(
    shortcuts: const {
      SingleActivator(LogicalKeyboardKey.tab): _LeaveIntent(forward: true),
      SingleActivator(LogicalKeyboardKey.tab, shift: true): _LeaveIntent(forward: false),
    },
    child: Actions(
      actions: {
        _LeaveIntent: CallbackAction<_LeaveIntent>(
          onInvoke: (intent) => intent.forward ? _stop.nextFocus() : _stop.previousFocus(),
        ),
      },
      child: Focus(
        focusNode: _stop,
        onFocusChange: _entered,
        // Плитки и строки — мимо Tab (их сотни): до них доходят стрелками
        child: FocusTraversalGroup(descendantsAreTraversable: false, child: widget.child),
      ),
    ),
  );
}

class _LibraryFocusNode extends FocusNode {
  _LibraryFocusNode() : super(debugLabel: 'остановка библиотеки');
}

class _LeaveIntent extends Intent {
  const _LeaveIntent({required this.forward});

  final bool forward;
}
