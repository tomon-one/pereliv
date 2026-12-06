part of '../side.dart';

class ListsPanel extends StatefulWidget {
  const ListsPanel({super.key, required this.playback, required this.lists, required this.covers, this.initialTab = 0});

  final Playback playback;
  final Lists lists;
  final Covers covers;
  final int initialTab;

  @override
  State<ListsPanel> createState() => _ListsPanelState();
}

class _ListsPanelState extends State<ListsPanel> {
  final _queueScroll = SmoothWheel();
  final _favoritesScroll = SmoothWheel();
  final _playlistsScroll = SmoothWheel();
  final _tracksScroll = SmoothWheel();

  @override
  void dispose() {
    for (final scroll in [_queueScroll, _favoritesScroll, _playlistsScroll, _tracksScroll]) {
      scroll.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ListsPanel(:playback, :lists, :covers, :initialTab) = widget;
    final tone = Tone.of(context);
    final panel = DefaultTabController(
      length: 3,
      initialIndex: initialTab,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 2),
            child: Container(
              height: 36,
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(color: tone.hover, borderRadius: BorderRadius.circular(10)),
              child: Builder(
                builder: (context) {
                  final tabs = DefaultTabController.of(context);
                  // Жирность — скачком при смене вкладки: TabBar вёл её через w500, и на ПК каждое начертание искалось в шрифтах системы (кадр 140–180 мс)
                  return ListenableBuilder(
                    listenable: tabs,
                    builder: (context, _) => TabBar(
                      dividerHeight: 0,
                      indicatorSize: TabBarIndicatorSize.tab,
                      indicator: BoxDecoration(color: tone.press, borderRadius: BorderRadius.circular(8)),
                      labelColor: tone.fg,
                      unselectedLabelColor: tone.mute,
                      labelStyle: const TextStyle(fontSize: 13),
                      unselectedLabelStyle: const TextStyle(fontSize: 13),
                      labelPadding: const EdgeInsets.symmetric(horizontal: 4),
                      splashBorderRadius: BorderRadius.circular(8),
                      // Крупный шрифт системы — надпись ужимается в своей вкладке, не наезжая на соседнюю
                      tabs: [
                        for (final (i, name) in const ['Очередь', 'Избранное', 'Плейлисты'].indexed)
                          Tab(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                name,
                                style: TextStyle(fontWeight: i == tabs.index ? FontWeight.w600 : FontWeight.w400),
                              ),
                            ),
                          ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
          if (framesOn) const _Flip(),
          Expanded(
            child: ListenableBuilder(
              listenable: Listenable.merge([playback, lists]),
              // Вкладки держатся собранными, пока панель открыта: иначе каждое переключение собирало список заново (кадр 56–67 мс)
              builder: (context, _) => TabBarView(
                children: [
                  _Kept(
                    child: _QueueTab(playback: playback, covers: covers, scroll: _queueScroll),
                  ),
                  _Kept(
                    child: _FavoritesTab(playback: playback, lists: lists, covers: covers, scroll: _favoritesScroll),
                  ),
                  _Kept(
                    child: _PlaylistsTab(
                      playback: playback, lists: lists, covers: covers, scroll: _playlistsScroll, tracksScroll: _tracksScroll,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
    final phone = onPhone;
    final top = phone ? 8.0 : (WindowChrome.of(context) ? 44.0 : 12.0);
    return Drawer(
      width: (MediaQuery.sizeOf(context).width - 56).clamp(280.0, 400.0),
      backgroundColor: Colors.transparent,
      elevation: 0,
      shape: const RoundedRectangleBorder(),
      // SafeArea: на телефоне вкладки не уходят под строку состояния
      child: SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(0, top, phone ? 8 : 12, phone ? 8 : 12),
          child: Glass(child: panel),
        ),
      ),
    );
  }
}

/// Замер кадров: вкладки листаются сами раз в 1,5 с (на телефоне касаться вслепую нельзя).
class _Flip extends StatefulWidget {
  const _Flip();

  @override
  State<_Flip> createState() => _FlipState();
}

class _FlipState extends State<_Flip> {
  Timer? _timer;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final tabs = DefaultTabController.of(context);
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(milliseconds: 1500), (_) {
      final next = (tabs.index + 1) % tabs.length;
      // ignore: avoid_print
      print('ВКЛАДКА $next');
      tabs.animateTo(next);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

/// Страница вкладки, которую не разбирают, когда она уходит из виду.
class _Kept extends StatefulWidget {
  const _Kept({required this.child});

  final Widget child;

  @override
  State<_Kept> createState() => _KeptState();
}

class _KeptState extends State<_Kept> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}

class _QueueTab extends StatelessWidget {
  const _QueueTab({required this.playback, required this.covers, required this.scroll});

  final Playback playback;
  final Covers covers;
  final ScrollController scroll;

  @override
  Widget build(BuildContext context) {
    final queue = playback.queue;
    final at = playback.index;
    if (queue.isEmpty) return const EmptyNote('Очередь пуста');
    final played = at ?? 0;
    final upcoming = at == null ? queue.length : queue.length - at - 1;
    final source = playback.source ?? 'библиотеки';
    final finishing = playback.finishingOutsideSource;
    final first = at == null ? 0 : at + 1;
    // Открывается на играющем, отыгранное — выше, листать вверх (до играющего было 159 строк). Над центром списки идут снизу вверх
    const now = ValueKey('играет');
    return CustomScrollView(
      controller: scroll,
      center: at == null ? null : now,
      slivers: [
        if (played > 0) ...[
          SliverToBoxAdapter(child: _section(context, 'Отыграно')),
          SliverList.builder(
            itemCount: played,
            itemBuilder: (context, i) => _Line(
              title: queue[played - 1 - i].title,
              track: queue[played - 1 - i],
              covers: covers,
              dim: 0.6,
              onTap: () => playback.playAt(played - 1 - i),
            ),
          ),
        ],
        if (at != null) ...[
          SliverToBoxAdapter(key: now, child: _section(context, finishing ? 'Сейчас играет' : 'Играет из: $source')),
          SliverToBoxAdapter(
            child: _NowCard(playback: playback, track: queue[at], covers: covers),
          ),
        ],
        SliverToBoxAdapter(
          child: _section(
            context,
            finishing ? 'Дальше из: $source' : 'Дальше',
            meta: '${tracksLabel(upcoming)} · ${duration(_total(queue.skip(first)))}',
            action: upcoming < 2
                ? null
                : Knob(
                    icon: Glyph.shuffle,
                    tip: 'Перемешать то, что дальше',
                    kick: Kick.turn,
                    size: 32,
                    iconSize: 18,
                    onTap: playback.shuffleUpcoming,
                  ),
          ),
        ),
        SliverReorderableList(
          itemCount: upcoming,
          onReorderItem: (from, to) => playback.moveInQueue(first + from, first + to),
          // Тянутая строка без своей подложки: у неё уже есть оформление
          proxyDecorator: (child, _, _) => child,
          itemBuilder: (context, i) {
            final track = queue[first + i];
            return ReorderableDelayedDragStartListener(
              key: ValueKey(track.path),
              index: i,
              child: Material(
                type: MaterialType.transparency,
                child: _Line(
                  title: track.title,
                  track: track,
                  covers: covers,
                  onTap: () => playback.playAt(first + i),
                  trailing: RemoveKnob(tip: 'Убрать из очереди', onTap: () => playback.removeFromQueue(first + i)),
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}

class _FavoritesTab extends StatefulWidget {
  const _FavoritesTab({required this.playback, required this.lists, required this.covers, required this.scroll});

  final Playback playback;
  final Lists lists;
  final Covers covers;
  final ScrollController scroll;

  @override
  State<_FavoritesTab> createState() => _FavoritesTabState();
}

class _FavoritesTabState extends State<_FavoritesTab> {
  /// Убранные, пока панель открыта, остаются на месте приглушёнными: случайное нажатие вернуть одним касанием.
  final _gone = <String, int>{};

  Lists get lists => widget.lists;

  void _toggle(String path) {
    if (lists.isFavorite(path)) {
      _gone[path] = lists.favorites.indexOf(path);
      lists.toggleFavorite(path);
    } else {
      lists.toggleFavorite(path, at: _gone.remove(path));
    }
  }

  @override
  Widget build(BuildContext context) {
    final playback = widget.playback;
    final covers = widget.covers;
    final tone = Tone.of(context);
    final byPath = {for (final t in playback.library) t.path: t};
    final paths = lists.favorites;
    _gone.removeWhere((path, _) => lists.isFavorite(path));
    var shown = [...paths];
    for (final MapEntry(key: path, value: at) in _gone.entries.toList()..sort((a, b) => a.value - b.value)) {
      shown.insert(at.clamp(0, shown.length), path);
    }
    if (shown.isEmpty) return const EmptyNote('Отметьте трек сердечком');
    // Порядок «Избранного»: как отмечали или по выбору; убранный остаётся на своём месте
    final order = playback.listOrder;
    if (order != LibraryOrder.own) {
      final sorted = sortTracks(_present(shown, byPath), order, down: playback.listDown);
      shown = [for (final t in sorted) t.path, ...shown.where((p) => !byPath.containsKey(p))];
    }
    final present = _present(shown.where(lists.isFavorite), byPath);
    return ListView(
      controller: widget.scroll,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: Row(
            children: [
              Expanded(child: Text('${tracksLabel(present.length)}, ${duration(_total(present))}')),
              FilledButton.tonal(
                onPressed: present.isEmpty ? null : () => playback.playList(present, 'Избранное'),
                child: const Text('Включить'),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 16, 8),
          child: Align(
            alignment: Alignment.centerLeft,
            child: OrderChoice(
              order: order,
              down: playback.listDown,
              ownName: 'Дата отметки',
              size: 13,
              onOrder: playback.setListOrder,
              onFlip: () => playback.setListOrder(order, down: !playback.listDown),
            ),
          ),
        ),
        for (final path in shown)
          if (_gone.containsKey(path))
            _Line(
              title: byPath[path]?.title ?? fileName(path),
              track: byPath[path],
              covers: covers,
              dim: 0.4,
              onTap: () => _toggle(path),
              trailing: Knob(
                tip: 'Вернуть в избранное',
                kick: Kick.beat,
                icon: Glyph.heart,
                color: tone.faint,
                onTap: () => _toggle(path),
              ),
            )
          else
            _Line(
              title: byPath[path]?.title ?? fileName(path),
              track: byPath[path],
              covers: covers,
              current: playback.current?.path == path,
              onTap: () => playback.playList(present, 'Избранное', i: present.indexWhere((t) => t.path == path)),
              trailing: Knob(
                tip: 'Убрать из избранного',
                kick: Kick.beat,
                icon: Glyph.heartFull,
                color: tone.fg,
                onTap: () => _toggle(path),
              ),
            ),
      ],
    );
  }
}

class _PlaylistsTab extends StatefulWidget {
  const _PlaylistsTab({
    required this.playback, required this.lists, required this.covers, required this.scroll, required this.tracksScroll,
  });

  final Playback playback;
  final Lists lists;
  final Covers covers;
  final ScrollController scroll;
  final ScrollController tracksScroll;

  @override
  State<_PlaylistsTab> createState() => _PlaylistsTabState();
}

class _PlaylistsTabState extends State<_PlaylistsTab> {
  Playlist? _open;

  Lists get lists => widget.lists;

  bool _naming = false;

  bool _renaming = false;

  Future<void> _delete(Playlist list, List<Track> present) async {
    final yes = await askSheet(
      context,
      title: 'Удалить «${list.name}»?',
      text: '${tracksLabel(present.length)} · файлы останутся',
      picture: _Collage(
        items: [for (final t in present.take(4)) (path: t.path, title: t.title)],
        covers: widget.covers,
        own: lists.coverOf(list),
      ),
      yes: 'Удалить',
      danger: true,
    );
    if (!yes) return;
    lists.delete(list);
    setState(() => _open = null);
  }

  Future<void> _cover(Playlist list, BuildContext anchor) async {
    if (lists.coverOf(list) != null) {
      final pick = await pickFrom<bool>(
        context,
        title: 'Обложка плейлиста',
        options: const {true: 'Выбрать картинку', false: 'Убрать свою'},
        anchor: anchor,
      );
      if (pick == null) return;
      if (!pick) return lists.setCover(list, null);
    }
    final file = await chooseFile(title: 'Обложка', kinds: pictures);
    if (file == null) return;
    final Uint8List bytes;
    try {
      bytes = await readCoverFile(file);
    } on FileSystemException catch (e) {
      trouble('Картинка не читается: ${e.osError?.message ?? e.message}', asked: true);
      return;
    }
    final jpeg = await shrinkCover(bytes, 600);
    if (jpeg == null) {
      trouble('Картинка не годится для обложки: ${fileName(file)}', asked: true);
      return;
    }
    try {
      lists.setCover(list, jpeg);
    } on FileSystemException catch (e) {
      trouble('Обложка не записалась: ${e.osError?.message ?? e.message}', asked: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final open = _open;
    if (open != null && lists.playlists.contains(open)) return _detail(open);
    final byPath = {for (final t in widget.playback.library) t.path: t};
    return ListView(
      controller: widget.scroll,
      padding: const EdgeInsets.only(top: 8, bottom: 8),
      children: [
        if (_naming)
          _NewTile(
            onDone: (name) => setState(() {
              _naming = false;
              _open = lists.create(name);
            }),
            onCancel: () => setState(() => _naming = false),
          )
        else
          _ListTile(
            pictureOf: (hover) => _AddPicture(hover: hover),
            title: 'Новый плейлист',
            onTap: () => setState(() => _naming = true),
          ),
        for (final list in lists.playlists)
          () {
            final present = _present(list.paths, byPath);
            return _ListTile(
              picture: _Collage(
                items: [for (final t in present.take(4)) (path: t.path, title: t.title)],
                covers: widget.covers,
                own: lists.coverOf(list),
              ),
              title: list.name,
              under: present.isEmpty ? tracksLabel(0) : '${tracksLabel(present.length)} · ${duration(_total(present))}',
              onTap: () => setState(() => _open = list),
            );
          }(),
      ],
    );
  }

  Widget _detail(Playlist list) {
    final playback = widget.playback;
    final byPath = {for (final t in playback.library) t.path: t};
    final order = playback.listOrder;
    final present = sortTracks(_present(list.paths, byPath), order, down: playback.listDown);
    final source = 'Плейлист «${list.name}»';
    return Column(
      children: [
        ListTile(
          leading: IconButton(
            tooltip: 'Ко всем плейлистам',
            icon: const GlyphIcon(Glyph.back),
            onPressed: () => setState(() {
              _open = null;
              _renaming = false;
            }),
          ),
          title: _renaming
              ? _NameField(
                  start: list.name,
                  onDone: (name) {
                    lists.rename(list, name);
                    playback.renameSource(source, 'Плейлист «${list.name}»');
                    setState(() => _renaming = false);
                  },
                  onCancel: () => setState(() => _renaming = false),
                )
              : Text(list.name),
          trailing: _renaming
              ? null
              : IconButton(
                  tooltip: 'Переименовать',
                  icon: const GlyphIcon(Glyph.edit, size: 20),
                  onPressed: () => setState(() => _renaming = true),
                ),
          subtitle: Text('${tracksLabel(present.length)}, ${duration(_total(present))}'),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              Builder(
                builder: (anchor) => Tooltip(
                  message: 'Обложка плейлиста',
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () => _cover(list, anchor),
                    child: SizedBox.square(
                      dimension: 56,
                      child: _Collage(
                        items: [for (final t in present.take(4)) (path: t.path, title: t.title)],
                        covers: widget.covers,
                        own: lists.coverOf(list),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Wrap(
                  spacing: 8,
                  children: [
                    FilledButton.tonal(
                      onPressed: present.isEmpty ? null : () => playback.playList(present, source),
                      child: const Text('Включить'),
                    ),
                    TextButton(onPressed: () => _delete(list, present), child: const Text('Удалить')),
                  ],
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 16, 0),
          child: Align(
            alignment: Alignment.centerLeft,
            child: OrderChoice(
              order: order,
              down: playback.listDown,
              ownName: 'Как в плейлисте',
              size: 13,
              onOrder: playback.setListOrder,
              onFlip: () => playback.setListOrder(order, down: !playback.listDown),
            ),
          ),
        ),
        const SizedBox(height: 8),
        _ListTile(
          picture: const _AddPicture(),
          title: 'Добавить треки',
          onTap: () => showAddTracks(context, list, lists, playback.library, widget.covers),
        ),
        Expanded(
          child: list.paths.isEmpty
              ? const EmptyNote('Пусто: «Добавить треки» или «В плейлист…» в меню трека')
              : ReorderableListView.builder(
                  scrollController: widget.tracksScroll,
                  buildDefaultDragHandles: false,
                  // Тянутая строка без своей подложки: у неё уже есть оформление
                  proxyDecorator: (child, _, _) => child,
                  itemCount: present.length,
                  onReorderItem: (from, to) {
                    if (order != LibraryOrder.own) {
                      // Тянули в отсортированном виде: показанный порядок становится порядком плейлиста,
                      // а пропавшие с диска остаются в конце.
                      final moved = [for (final t in present) t.path];
                      final path = moved.removeAt(from);
                      moved.insert(to.clamp(0, moved.length), path);
                      final shown = moved.toSet();
                      lists.replace(list, [...moved, ...list.paths.where((p) => !shown.contains(p))]);
                      playback.setListOrder(LibraryOrder.own);
                      return;
                    }
                    lists.move(list, list.paths.indexOf(present[from].path), list.paths.indexOf(present[to].path));
                  },
                  itemBuilder: (context, i) {
                    final track = present[i];
                    final path = track.path;
                    final row = _Line(
                      title: track.title,
                      track: track,
                      covers: widget.covers,
                      current: playback.current?.path == path,
                      onTap: () => playback.playList(present, source, i: i),
                      trailing: RemoveKnob(tip: 'Убрать из плейлиста', onTap: () => lists.removeAt(list, list.paths.indexOf(path))),
                    );
                    // Мышь тянет сразу, палец — с удержания: тап по строке должен включать трек.
                    return onPhone
                        ? ReorderableDelayedDragStartListener(key: ValueKey(path), index: i, child: row)
                        : ReorderableDragStartListener(key: ValueKey(path), index: i, child: row);
                  },
                ),
        ),
      ],
    );
  }
}

class _NameField extends StatefulWidget {
  const _NameField({this.start = '', this.doneLabel = 'Сохранить', required this.onDone, required this.onCancel});

  final String start;
  final String doneLabel;
  final ValueChanged<String> onDone;
  final VoidCallback onCancel;

  @override
  State<_NameField> createState() => _NameFieldState();
}

class _NameFieldState extends State<_NameField> {
  late final _text = TextEditingController(text: widget.start)
    ..selection = TextSelection(baseOffset: 0, extentOffset: widget.start.length);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): widget.onCancel},
      child: TextField(
        controller: _text,
        autofocus: true,
        textInputAction: TextInputAction.done,
        style: const TextStyle(fontSize: 14),
        decoration: InputDecoration(
          isDense: true,
          hintText: 'Имя плейлиста',
          suffixIconConstraints: const BoxConstraints(minWidth: 36, minHeight: 36),
          suffixIcon: IconButton(
            tooltip: widget.doneLabel,
            icon: const GlyphIcon(Glyph.check, size: 18),
            onPressed: () => widget.onDone(_text.text),
          ),
        ),
        onSubmitted: widget.onDone,
        onTapOutside: (_) => widget.onCancel(),
      ),
    );
  }
}

class _NewTile extends StatelessWidget {
  const _NewTile({required this.onDone, required this.onCancel});

  final ValueChanged<String> onDone;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      // Высотой плитки, которой стало: при 72 против 64 плюс съезжал
      child: Container(
        height: 64,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(color: tone.hover, borderRadius: BorderRadius.circular(10)),
        child: Row(
          children: [
            SizedBox.square(
              dimension: 48,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: tone.run.last, width: 1.5),
                ),
                child: Center(child: GlyphIcon(Glyph.note, size: 22, color: tone.fg)),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(child: _NameField(doneLabel: 'Создать плейлист', onDone: onDone, onCancel: onCancel)),
          ],
        ),
      ),
    );
  }
}
