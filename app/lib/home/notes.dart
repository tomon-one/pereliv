part of '../screen.dart';

/// Пилюля сообщений над панелью: одна на виду, уходит через 3 с (с кнопкой — 5), смахивается. Над всем окном.
class NoteHost extends StatefulWidget {
  const NoteHost({super.key});

  @override
  State<NoteHost> createState() => _NoteHostState();
}

class _NoteHostState extends State<NoteHost> {
  final _notes = Notes.instance;
  Timer? _timer;
  int _seen = 0;

  @override
  void initState() {
    super.initState();
    _notes.addListener(_changed);
    appRoutes.depth.addListener(_changed);
    _changed();
  }

  void _changed() {
    // Пока сообщения ждут (приветствие) — отсчёт не начинать.
    if (_notes.said != _seen && !_notes.waiting) {
      _seen = _notes.said;
      _timer?.cancel();
      final note = _notes.saying ? _notes.shown : null;
      if (note != null) {
        final which = _seen;
        _timer = Timer(Duration(seconds: note.action == null ? 3 : 5), () => _notes.dismiss(which));
      }
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _timer?.cancel();
    _notes.removeListener(_changed);
    appRoutes.depth.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Постоянное — только на главном экране и когда ничего не закрывает; на лежачем телефоне места нет —
    // кроме беды («Нет доступа к музыке» с «Разрешить»): другого входа к ней нет, и прятать её нельзя
    final size = MediaQuery.sizeOf(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final lying = onPhone && size.width > size.height && !(_notes.shown?.bad ?? false);
    final covered = appRoutes.depth.value > 1 || _notes.drawerOpen || keyboard > 0 || lying;
    final note = _notes.waiting || (_notes.showingLasting && covered) ? null : _notes.shown;
    // Клавиатура открыта (поиск) — над ней: под ней сообщение было не видно
    final bottom = keyboard > 0 ? keyboard + 8 : _floorOf(size) + 4 + MediaQuery.paddingOf(context).bottom;
    return Padding(
      padding: EdgeInsets.only(left: 16, right: 16, bottom: bottom),
      child: Align(
        alignment: Alignment.bottomCenter,
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          transitionBuilder: (child, a) => FadeTransition(
            opacity: a,
            child: SlideTransition(
              position: Tween(begin: const Offset(0, 0.5), end: Offset.zero).animate(a),
              child: child,
            ),
          ),
          child: note == null
              ? const SizedBox.shrink()
              : GestureDetector(
                  key: _notes.saying ? ValueKey(_seen) : ValueKey(_notes.showingLasting ? 'lasting' : 'held'),
                  onVerticalDragEnd: (d) => (d.primaryVelocity ?? 0) > 0 ? _notes.close() : null,
                  onHorizontalDragEnd: (_) => _notes.close(),
                  child: _Pill(note: note, closable: _notes.showingLasting),
                ),
        ),
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({required this.note, this.closable = false});

  final Note note;

  final bool closable;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final progress = note.progress;
    final action = note.action;
    final Widget mark = progress != null
        ? SizedBox.square(
            dimension: 20,
            child: CircularProgressIndicator(
              value: progress > 0 ? progress : null,
              strokeWidth: 3,
              color: tone.run.last,
              backgroundColor: tone.hover,
            ),
          )
        : Container(
            width: 24,
            height: 24,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: note.bad ? tone.bad : null,
              gradient: note.bad ? null : LinearGradient(colors: tone.run),
            ),
            child: GlyphIcon(
              note.bad ? Glyph.alert : note.icon ?? Glyph.check,
              size: 15,
              color: const Color(0xFF0B0B0D),
            ),
          );
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 560),
      child: Glass(
        radius: 22,
        child: Stack(
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(11, 0, action == null && !closable ? 18 : 6, 0),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 44),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    mark,
                    const SizedBox(width: 10),
                    Flexible(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Text(
                          note.text,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 14, color: tone.fg),
                        ),
                      ),
                    ),
                    if (action != null)
                      TextButton(
                        onPressed: () {
                          note.onAction?.call();
                          Notes.instance.dismiss();
                        },
                        style: TextButton.styleFrom(
                          foregroundColor: legible(tone.run.last, Theme.of(context).colorScheme.surface),
                        ),
                        child: Text(action, style: const TextStyle(fontWeight: FontWeight.w600)),
                      ),
                    // Без подсказки: пилюля над навигатором, Overlay для неё тут нет
                    if (closable)
                      Semantics(
                        button: true,
                        label: 'Закрыть',
                        child: InkResponse(
                          key: const ValueKey('закрыть сообщение'),
                          onTap: Notes.instance.close,
                          radius: 18,
                          child: SizedBox.square(
                            dimension: 32,
                            child: Center(child: GlyphIcon(Glyph.close, size: 16, color: tone.mute)),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            if (progress != null && progress > 0)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: FractionallySizedBox(
                  alignment: Alignment.centerLeft,
                  widthFactor: progress.clamp(0.0, 1.0),
                  child: Container(
                    height: 3,
                    decoration: BoxDecoration(gradient: LinearGradient(colors: tone.run)),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// «Не прочитались»: файлы, которые обход не смог прочесть (испорчены, пусты, без прав) — в библиотеке их нет.
Future<void> showUnreadable(BuildContext context, List<String> paths) =>
    openWindow<void>(context, (context) => _Unreadable(paths: paths));

class _Unreadable extends StatelessWidget {
  const _Unreadable({required this.paths});

  final List<String> paths;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    String why(String path) {
      // Dart не передаёт такой путь обратно в систему; файл цел
      if (path.contains('\uFFFD')) return 'имя файла не в UTF-8, переименуйте файл';
      if (isUnsupported(path)) return '${splitName(fileName(path)).ext.substring(1).toUpperCase()} не поддерживается';
      // Предел системы — 4095 байт на путь: дальше и файл, и папка — «нет доступа», хотя права ни при чём
      if (utf8.encode(path).length >= pathMost - 1) return 'путь длиннее ${pathMost - 1} байт, сократите имена папок';
      try {
        return File(path).lengthSync() == 0 ? 'пустой файл' : 'не читается';
      } on FileSystemException {
        return 'нет доступа';
      }
    }

    return GlassWindow(
      width: 460,
      phoneAction: false,
      action: FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Готово')),
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Padding(padding: EdgeInsets.fromLTRB(20, 0, 20, 4), child: Caption('Не прочитались', top: 0)),
          Flexible(
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.symmetric(horizontal: 20),
              children: [
                for (final path in paths)
                  SizedBox(
                    height: 52,
                    child: TwoLines(
                      fileName(path),
                      '${why(path)} · ${shortPath(File(path).parent.path)}',
                      weight: FontWeight.w600,
                      underColor: tone.bad,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
