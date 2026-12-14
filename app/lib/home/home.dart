part of '../screen.dart';

/// Уже этого — раскладка под палец: короткая шапка, панель в два ряда.
const narrowBelow = 600.0;

/// Уже этого окна в «Прослушивании» — только список, без обложки.
const _listOnlyBelow = 1000.0;

/// Прогрев окон кончился (или его не было) — заставку можно убирать.
final windowsWarm = Completer<void>();

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.playback,
    required this.covers,
    required this.lists,
    this.onReread,
    this.onRescan,
    this.keeper,
    this.musicFolder,
    this.onEdited,
    this.collected = const [],
    this.discord,
    this.discordConsent,
    this.look,
    this.data,
    this.onResetAll,
    this.onQuit,
    this.warm = false,
    this.updates,
  });

  /// Обновления; null — без них (проверки).
  final Updates? updates;

  /// Под заставкой открыть и закрыть окна ([windowsWarm]): телефон.
  final bool warm;

  /// Где память плеера; null — без раздела «Данные плеера» (проверки).
  final DataPlace? data;

  final List<Collected> collected;

  final VoidCallback? onResetAll;

  final Future<void> Function()? onQuit;

  final Playback playback;

  final Look? look;
  final Covers covers;
  final Lists lists;

  final String? musicFolder;

  final void Function(List<Saved> saved)? onEdited;

  /// Что уходит в Discord; null — Discord нет (телефон).
  final DiscordSettings? discord;

  final ValueListenable<bool>? discordConsent;

  final Future<int> Function()? onReread;

  final Future<void> Function()? onRescan;

  final Keeper? keeper;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with RestorationMixin {
  final _glide = _Glide();
  final _scaffold = GlobalKey<ScaffoldState>();

  bool _dropping = false;
  final _grid = SmoothWheel();
  final _list = SmoothWheel();

  double _width = 0;

  Playback get playback => widget.playback;
  late LibraryView _shownView;

  bool _searching = false;
  final _searchText = RestorableTextEditingController();
  TextEditingController get _search => _searchText.value;

  /// Что было открыто, для возврата после смерти процесса на Android: «settings:раздел», «lists», «edit:путь». Обычный выход не возвращает.
  final _open = RestorableStringN(null);
  final _searchOn = RestorableBool(false);

  @override
  String get restorationId => 'home';

  @override
  void restoreState(RestorationBucket? oldBucket, bool initialRestore) {
    registerForRestoration(_searchText, 'search text');
    registerForRestoration(_searchOn, 'searching');
    registerForRestoration(_open, 'open');
    if (_searchOn.value && !_searching) _searching = true;
    // Память восстановления может прийти дважды — открыть один раз.
    if (_open.value case final open? when !_reopened) {
      _reopened = true;
      unawaited(_reopen(open));
    }
  }

  bool _reopened = false;

  /// Открыть прежнее; прогрев окон закрывает всё, поэтому после него.
  Future<void> _reopen(String open) async {
    if (!windowsWarm.isCompleted) await windowsWarm.future;
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || ModalRoute.of(context)?.isCurrent == false) return;
    final (kind, rest) = switch (open.indexOf(':')) {
      -1 => (open, ''),
      final i => (open.substring(0, i), open.substring(i + 1)),
    };
    switch (kind) {
      case 'settings':
        unawaited(_openSettings(section: rest.isEmpty ? null : rest));
      case 'lists':
        _scaffold.currentState?.openEndDrawer();
      case 'edit':
        final track = playback.library.where((t) => t.path == rest).firstOrNull;
        if (track != null && widget.onEdited != null) unawaited(_edit(context, track, widget.onEdited!));
    }
  }

  Future<void> _keep(String what, Future<void> Function() open) async {
    final kind = what.split(':').first;
    _open.value = what;
    try {
      await open();
    } finally {
      if (mounted && _open.value?.split(':').first == kind) _open.value = null;
    }
  }

  Future<void> _edit(BuildContext context, Track track, void Function(List<Saved>) onEdited) => _keep(
    'edit:${track.path}',
    () => openWindow<void>(
      context,
      (_) => EditTrack(track: track, covers: widget.covers, onSaved: (s) => onEdited([s]), lists: widget.lists),
      phone: PhoneAs.page,
    ),
  );

  /// Фокус явно: autofocus поля не срабатывает, пока фокус у главного экрана; закрыли — фокус обратно, иначе клавиши плеера не слышны.
  final _searchFocus = FocusNode();
  final _homeFocus = FocusNode();

  Playlist? get _playlist => widget.lists.selectedPlaylist;

  List<int>? _visible(Playlist? playlist, {bool search = true}) {
    final words = search && _searching ? searchWords(_search.text) : const <String>[];
    final tracks = playback.library;
    if (playlist != null) {
      final byPath = {for (final (i, track) in tracks.indexed) track.path: i};
      return [
        for (final path in playlist.paths)
          if (byPath[path] case final i? when words.isEmpty || trackMatches(tracks[i], words)) i,
      ];
    }
    if (words.isEmpty) return null;
    return [
      for (final (i, t) in tracks.indexed)
        if (trackMatches(t, words)) i,
    ];
  }

  Future<void> _pickSource(BuildContext anchor) async {
    final choice = await pickFrom<(Playlist?,)>(
      anchor,
      value: (_playlist,),
      scrollable: true,
      options: {
        (null,): 'Библиотека',
        for (final playlist in widget.lists.playlists) (playlist,): playlist.name,
      },
    );
    if (!mounted || choice == null || choice.$1 == _playlist) return;
    final playlist = choice.$1;
    if (playlist != null && !widget.lists.playlists.contains(playlist)) return;
    widget.lists.selectedPlaylist = playlist;
    _toTop();
    playback.continueFrom(_visible(playlist, search: false), _sourceName(playlist));
  }

  String? _sourceName(Playlist? playlist) => playlist == null ? null : 'Плейлист «${playlist.name}»';

  void _toggleSearch() {
    // Пустой поиск список не менял: место прокрутки остаётся
    final filtered = _search.text.isNotEmpty;
    setState(() {
      _searching = !_searching;
      _searchOn.value = _searching;
      _search.clear();
    });
    if (filtered) _toTop();
    WidgetsBinding.instance.addPostFrameCallback((_) => (_searching ? _searchFocus : _homeFocus).requestFocus());
  }

  void _toTop() {
    for (final c in [_grid, _list]) {
      if (c.hasClients) c.jumpTo(0);
    }
  }

  @override
  void initState() {
    super.initState();
    _shownView = playback.view;
    playback.addListener(_viewChanged);
    widget.discordConsent?.addListener(_askDiscord);
    widget.updates?.addListener(_updatesChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _askDiscord());
    WidgetsBinding.instance.addPostFrameCallback((_) => _showPlaying(jump: true));
    if (widget.warm) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _warm());
    } else if (!windowsWarm.isCompleted) {
      windowsWarm.complete();
    }
  }

  /// Прогрев телефона: первое открытие окна рвалось (шейдеры, буквы, обложки). Под заставкой окна открываются и закрываются; после первого кадра видеокарты хватает трёх кадров. «Сейчас играет» не входит.
  Future<void> _warm() async {
    try {
      final navigator = Navigator.of(context);
      final scaffold = _scaffold.currentState;
      await WidgetsBinding.instance.waitUntilFirstFrameRasterized;
      if (!mounted) return;
      unawaited(_openSettings(instant: true));
      scaffold?.openEndDrawer();
      for (var i = 0; i < 3; i++) {
        await WidgetsBinding.instance.endOfFrame;
      }
      if (!mounted) return;
      navigator.popUntil((route) => route.isFirst);
      scaffold?.closeEndDrawer();
    } finally {
      if (!windowsWarm.isCompleted) windowsWarm.complete();
    }
  }

  bool _stripSaid = false;

  Future<void> _updatesChanged() async {
    final updates = widget.updates;
    if (updates == null || !mounted) return;
    final news = updates.news;
    if (news == null) return;
    if (updates.ring) {
      _stripSaid = true;
      updates.rang();
      final yes = await askSheet(
        context,
        title: 'Вышло срочное обновление',
        text: news.notes.isEmpty ? news.version : '${news.version}: ${news.notes}',
        yes: 'К обновлению',
      );
      if (yes && mounted) unawaited(_openSettings(section: 'Обновления'));
    } else if (updates.strip && !_stripSaid) {
      _stripSaid = true;
      say(
        'Вышло обновление ${news.version}',
        icon: Glyph.arrowUp,
        action: 'Обновить',
        onAction: () {
          updates.closeStrip();
          unawaited(_openSettings(section: 'Обновления'));
        },
      );
    }
  }

  bool _askingDiscord = false;

  /// Первая карточка в Discord — только с согласия: друзья увидят, что играет.
  Future<void> _askDiscord() async {
    final settings = widget.discord;
    if (_askingDiscord || settings == null || settings.asked || widget.discordConsent?.value != true) return;
    _askingDiscord = true;
    final yes = await askSheet(
      context,
      title: 'Показывать в Discord, что играет?',
      text: 'Друзья в Discord увидят название трека и исполнителя. Переключается в настройках, раздел «Discord».',
      yes: 'Показывать',
    );
    settings.update((s) {
      s.asked = true;
      s.show = yes;
    });
    _askingDiscord = false;
  }

  void _viewChanged() {
    if (playback.view == _shownView) return;
    _shownView = playback.view;
    // При первом открытии сразу строим строки у трека. После разметки уточняем границу прокрутки.
    if (!onPhone && _shownView == LibraryView.listening && !_list.hasClients) _showPlaying(jump: true);
    WidgetsBinding.instance.addPostFrameCallback((_) => _showPlaying(jump: true));
  }

  @override
  void dispose() {
    playback.removeListener(_viewChanged);
    widget.discordConsent?.removeListener(_askDiscord);
    widget.updates?.removeListener(_updatesChanged);
    _grid.dispose();
    _list.dispose();
    _searchText.dispose();
    _searchOn.dispose();
    _open.dispose();
    _searchFocus.dispose();
    _homeFocus.dispose();
    super.dispose();
  }

  void _showPlaying({bool jump = false}) {
    final path = playback.current?.path;
    if (path == null) return;
    final inLibrary = playback.library.indexWhere((t) => t.path == path);
    if (inLibrary < 0) return;
    final playlist = _playlist;
    final i = _visible(playlist)?.indexOf(inLibrary) ?? inLibrary;
    // Если трек скрыт, дождаться смены списка, прежде чем прокручивать.
    if (i < 0) {
      if (jump) return;
      if (playlist != null && !playlist.paths.contains(path)) {
        widget.lists.selectedPlaylist = null;
      } else {
        _toggleSearch();
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _showPlaying(jump: jump);
      });
      return;
    }
    final SmoothWheel controller;
    final double offset;
    if (playback.view == LibraryView.grid) {
      final inner = _width - 2 * _gridPad;
      final columns = playback.columns > 0 ? playback.columns : (inner / (_gridTile + _gridGap)).ceil().clamp(1, 1000);
      final tile = (inner - _gridGap * (columns - 1)) / columns;
      offset = (i ~/ columns) * (_tileHeight(tile, MediaQuery.textScalerOf(context)) + _gridRowGap);
      controller = _grid;
    } else {
      offset = (i - 2) * playback.rowHeight;
      controller = _list;
    }
    if (!controller.hasClients) {
      if (jump && !onPhone) controller.startAt = math.max(0, offset);
      return;
    }
    final to = offset.clamp(0.0, controller.position.maxScrollExtent);
    if (jump) {
      controller.jumpTo(to);
    } else {
      controller.animateTo(to, duration: const Duration(milliseconds: 300), curve: Curves.easeOutCubic);
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    if (!onPhone && (size.width < miniBelow.width || size.height < miniBelow.height)) {
      return Scaffold(
        body: SafeArea(
          child: _PlayerKeys(
            playback: playback,
            lists: () {},
            find: () {},
            child: Focus(
              autofocus: true,
              child: _Mini(playback: playback, covers: widget.covers),
            ),
          ),
        ),
      );
    }
    final lists = widget.lists;
    final onEdited = widget.onEdited;
    return TrackEditing(
      folder: () => !onPhone && playback.showFolder,
      remove: onEdited == null ? null : (context, track) => _remove(context, track, onEdited),
      put: (track, {required next}) {
        if (track.path == playback.current?.path) return say('Этот трек играет сейчас');
        next ? playback.playNext(track) : playback.addToEnd(track);
        say(next ? 'Играет следующим: ${track.title}' : 'В конце очереди: ${track.title}');
      },
      edit: (context, track) {
        if (onEdited == null) return;
        unawaited(_edit(context, track, onEdited));
      },
      child: DropTarget(
        enable: widget.musicFolder != null,
        onDragEntered: (_) => setState(() => _dropping = true),
        onDragExited: (_) => setState(() => _dropping = false),
        onDragDone: (details) => _dropped([for (final f in details.files) f.path]),
        child: _PlayerKeys(
          playback: playback,
          lists: _toggleLists,
          find: () {
            if (!_searching) _toggleSearch();
          },
          child: Focus(
            focusNode: _homeFocus,
            autofocus: true,
            // Фокус на детали (Tab): стрелки — к соседней, Esc — снять фокус или закрыть панель списков.
            child: Shortcuts(
              shortcuts: const {
                SingleActivator(LogicalKeyboardKey.arrowUp): _MoveIntent(TraversalDirection.up),
                SingleActivator(LogicalKeyboardKey.arrowDown): _MoveIntent(TraversalDirection.down),
                SingleActivator(LogicalKeyboardKey.arrowLeft): _MoveIntent(TraversalDirection.left),
                SingleActivator(LogicalKeyboardKey.arrowRight): _MoveIntent(TraversalDirection.right),
                SingleActivator(LogicalKeyboardKey.escape): _HomeIntent(),
              },
              child: Actions(
                actions: {
                  _MoveIntent: _MoveAction(_homeFocus),
                  _HomeIntent: _HomeAction(() {
                    final scaffold = _scaffold.currentState;
                    if (scaffold != null && scaffold.isEndDrawerOpen) {
                      scaffold.closeEndDrawer();
                    } else {
                      _homeFocus.requestFocus();
                    }
                  }),
                },
                child: Scaffold(
                  key: _scaffold,
                  // Клавиатура поверх: иначе на каждом кадре её подъёма главный экран раскладывается заново.
                  resizeToAvoidBottomInset: false,
                  drawerScrimColor: Colors.transparent,
                  endDrawer: ListsPanel(
                    key: ValueKey(_listsTab),
                    playback: playback,
                    lists: lists,
                    covers: widget.covers,
                    initialTab: _listsTab,
                  ),
                  onEndDrawerChanged: (open) {
                    Notes.instance.drawerOpen = open;
                    if (open) {
                      _open.value = 'lists';
                    } else if (_open.value == 'lists') {
                      _open.value = null;
                    }
                  },
                  body: _DropShade(
                    show: _dropping,
                    move: playback.moveDropped,
                    child: SafeArea(
                      child: LayoutBuilder(builder: (_, box) => _layout(size, box.maxWidth)),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _layout(Size size, double available) {
    final wide = !onPhone && size.width >= _nowFrom;
    final width = onPhone ? available : available - _railWidth;
    final panel = wide ? _nowWidth : 0.0;
    final lists = widget.lists;
    final header = ListenableBuilder(
      listenable: Listenable.merge([playback, lists]),
      builder: (context, _) => _Header(
        playback: playback,
        playlist: _playlist,
        count: _visible(_playlist, search: false)?.length ?? playback.library.length,
        onSource: lists.playlists.isEmpty ? null : _pickSource,
        onLists: () => _toggleLists(tab: 2),
        onOrder: _setOrder,
        onFlip: () => _setOrder(playback.order, down: !playback.down),
        search: _searching ? _search : null,
        searchFocus: _searchFocus,
        onSearch: _toggleSearch,
        onQuery: () {
          setState(() {});
          _toTop();
        },
        onSettings: _openSettings,
        updates: widget.updates,
      ),
    );
    final content = _Floor(
      space: _floorOf(size),
      child: LayoutBuilder(
        builder: (context, box) {
          _width = box.maxWidth - panel;
          // До первой разметки уже известна ширина плиток. Сразу читаем обложки около текущего трека.
          if (!onPhone && playback.view == LibraryView.grid && !_grid.hasClients) _showPlaying(jump: true);
          return ListenableBuilder(
            listenable: Listenable.merge([playback, lists, ?widget.look]),
            builder: (context, _) {
              final playlist = _playlist;
              final found = _visible(playlist);
              final source = _sourceName(playlist);
              final empty = _searching && searchWords(_search.text).isNotEmpty ? 'Ничего не нашлось' : 'Плейлист пуст';
              return MiddleScroll(
                controller: playback.view == LibraryView.grid ? _grid : _list,
                on: widget.look?.wheel ?? true,
                // Оба вида живут, смена — без пересборки (_Views)
                child: _Views(
                  view: playback.view,
                  source: playlist,
                  build: (view) => switch (view) {
                    LibraryView.grid => Padding(
                      padding: EdgeInsets.only(right: panel),
                      child: _LibraryStop(
                        child: _Grid(
                          glide: _glide,
                          playback: playback,
                          covers: widget.covers,
                          lists: lists,
                          controller: _grid,
                          onMove: _move,
                          only: found,
                          source: source,
                          empty: empty,
                          musicFolder: widget.musicFolder,
                        ),
                      ),
                    ),
                    LibraryView.listening => _Listening(
                      sourceChoice: _SourceChoice(
                        playlist: playlist,
                        onTap: lists.playlists.isEmpty ? null : _pickSource,
                        wide: true,
                      ),
                      glide: _glide,
                      playback: playback,
                      covers: widget.covers,
                      lists: lists,
                      onMove: playlist == null
                          ? _move
                          : _searching && searchWords(_search.text).isNotEmpty
                          ? null
                          : (from, to) => lists.move(
                              playlist,
                              playlist.paths.indexOf(playback.library[found![from]].path),
                              playlist.paths.indexOf(playback.library[found[to]].path),
                            ),
                      controller: _list,
                      listOnly: box.maxWidth < _listOnlyBelow,
                      only: found,
                      source: source,
                      empty: empty,
                      musicFolder: widget.musicFolder,
                    ),
                  },
                ),
              );
            },
          );
        },
      ),
    );
    final bar = PlayerBar(playback: playback, covers: widget.covers, lists: lists, onShowPlaying: _showPlaying);
    final stage = Stack(
      children: [
        // Панель открывается поверх края списка. Сетка и список сохраняют свою ширину
        // весь переход, поэтому обложкам не нужны промежуточные размеры.
        Positioned(top: 0, bottom: 0, left: 0, width: width, child: content),
        if (onPhone)
          Positioned(left: 8, right: 8, bottom: 8, child: bar)
        else
          Positioned(
            left: 16,
            right: 16,
            bottom: 12,
            child: Center(
              child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 880), child: bar),
            ),
          ),
      ],
    );
    final middle = Column(
      children: [
        header,
        Expanded(child: stage),
      ],
    );
    if (onPhone) return middle;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Tab — по областям: полоса, середина, «Сейчас играет».
        FocusTraversalGroup(
          child: ListenableBuilder(
            listenable: playback,
            builder: (context, _) => _Rail(
              playback: playback,
              onLists: _toggleLists,
              searching: _searching,
              onSearch: _toggleSearch,
              onSettings: _openSettings,
              updates: widget.updates,
            ),
          ),
        ),
        Expanded(child: FocusTraversalGroup(child: middle)),
        FocusTraversalGroup(
          child: ListenableBuilder(
            listenable: playback,
            builder: (context, _) => _NowSlot(
              on: playback.view == LibraryView.grid,
              wide: wide,
              child: _NowPlaying(
                playback: playback,
                covers: widget.covers,
                onBig: () => playback.view = LibraryView.listening,
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// Настройки; прогрев ([instant]) не запоминается — он закрывается сам.
  Future<void> _openSettings({bool instant = false, String? section}) {
    Future<void> open() => showSettings(
      context,
      playback,
      reread: widget.onReread,
      rescan: widget.onRescan,
      onRenamed: widget.onEdited,
      collected: widget.collected,
      discord: widget.discord,
      look: widget.look,
      data: widget.data,
      resetAll: widget.onResetAll,
      covers: widget.covers,
      updates: widget.updates,
      instant: instant,
      section: section,
      onSection: instant ? null : (name) => _open.value = 'settings:$name',
      keeper: widget.keeper,
      quit: widget.onQuit,
    );
    return instant ? open() : _keep(section == null ? 'settings' : 'settings:$section', open);
  }

  Future<void> _remove(BuildContext context, Track track, void Function(List<Saved>) onEdited) async {
    final name = fileName(track.path);
    final erase = playback.eraseNow;
    final yes = await askSheet(
      context,
      title: 'Удалить файл?',
      text: erase ? '«$name» сотрётся насовсем.' : '«$name» уйдёт в корзину.',
      yes: 'Удалить',
      danger: true,
    );
    if (!yes) return;
    switch (await removeFile(track.path, erase: erase)) {
      case (Removed.done, _):
        playback.fileDeleted(track.path);
        onEdited([(from: track.path, to: null)]);
        say(erase ? 'Удалено: $name' : 'В корзине: $name');
      case (Removed.cancelled, _):
        break;
      case (Removed.failed, final why):
        trouble('Не удалилось: $name${why == null ? '' : ' — $why'}', asked: true);
    }
  }

  /// Файлы бросили в окно: копировать (или перенести) в папку музыки.
  Future<void> _dropped(List<String> paths) async {
    setState(() => _dropping = false);
    final music = widget.musicFolder;
    if (music == null || paths.isEmpty) return;
    final move = playback.moveDropped;
    final result = await _bringInLater(paths, music, move);
    if (!mounted) return;
    // Перенесённое могло играть: очередь и списки — за новым путём
    if (result.moved.isNotEmpty) widget.onEdited?.call([for (final (from, to) in result.moved) (from: from, to: to)]);
    say('Добавлено: ${tracksLabel(result.added)}${result.skipped == 0 ? '' : ', пропущено: ${result.skipped}'}');
  }

  void _setOrder(LibraryOrder order, {bool? down}) {
    _glide.before(playback.library);
    playback.order = order;
    if (down != null) playback.down = down;
    playback.setLibrary(arrange(playback.library, order, widget.lists.own, down: playback.down));
  }

  void _move(int from, int to) {
    final tracks = [...playback.library];
    tracks.insert(to.clamp(0, tracks.length - 1), tracks.removeAt(from));
    widget.lists.setOwn(tracks);
    playback.setLibrary(tracks);
  }

  int _listsTab = 0;

  void _toggleLists({int tab = 0}) {
    final scaffold = _scaffold.currentState;
    if (scaffold == null) return;
    if (scaffold.isEndDrawerOpen) {
      scaffold.closeEndDrawer();
    } else {
      if (_listsTab != tab) setState(() => _listsTab = tab);
      scaffold.openEndDrawer();
    }
  }
}

/// Сетка и «Прослушивание» живут оба: вид строится при первом показе и дальше прячется (Offstage) — новый с нуля дорог.
/// Обёртки у вида всегда одни — иначе Flutter пересоздал бы его и потерял прокрутку.
class _Views extends StatefulWidget {
  const _Views({required this.view, required this.source, required this.build});

  static const change = Duration(milliseconds: 260);

  final LibraryView view;
  final Playlist? source;
  final Widget Function(LibraryView view) build;

  @override
  State<_Views> createState() => _ViewsState();
}

class _ViewsState extends State<_Views> with SingleTickerProviderStateMixin {
  late final _change = AnimationController(vsync: this, duration: _Views.change, value: 1);
  late LibraryView _shown = widget.view;
  LibraryView? _leaving;
  final _built = <LibraryView>{};

  @override
  void didUpdateWidget(_Views old) {
    super.didUpdateWidget(old);
    final viewChanged = widget.view != _shown;
    if (!viewChanged && (widget.source == old.source || _leaving != null)) return;
    _leaving = viewChanged ? _shown : null;
    _shown = widget.view;
    if (!Tone.of(context).motion || MediaQuery.disableAnimationsOf(context)) {
      _leaving = null;
      _change.value = 1;
      return;
    }
    _change.forward(from: 0).whenComplete(() {
      if (mounted) setState(() => _leaving = null);
    });
  }

  @override
  void dispose() {
    _change.dispose();
    super.dispose();
  }

  Widget _layer(LibraryView view) {
    final on = view == _shown || view == _leaving;
    return Offstage(
      offstage: !on,
      child: TickerMode(
        enabled: on,
        // Спрятанный вид — мимо клавиатуры: стрелки и Tab его не находят
        child: ExcludeFocus(
          excluding: view != _shown,
          child: IgnorePointer(
            ignoring: view != _shown,
            child: AnimatedBuilder(
              animation: _change,
              builder: (context, child) {
                final moving = _leaving != null;
                final coming = view == _shown;
                final t = Curves.easeInOutCubic.transform(_change.value);
                final from = (_shown == LibraryView.grid ? -1.0 : 1.0) * (onPhone ? 1 : 0.035);
                final dx = moving ? (coming ? from * (1 - t) : -from * t) : 0.0;
                final opacity = moving
                    ? (onPhone ? 1.0 : (coming ? t : 1 - t))
                    : 0.68 + 0.32 * Curves.easeOutCubic.transform(_change.value);
                return FractionalTranslation(
                  translation: Offset(dx, 0),
                  child: Opacity(opacity: opacity, child: child),
                );
              },
              child: widget.build(view),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    _built.add(_shown);
    return ClipRect(
      child: Stack(
        fit: StackFit.expand,
        children: [
          for (final view in LibraryView.values)
            if (_built.contains(view)) KeyedSubtree(key: ValueKey(view), child: _layer(view)),
        ],
      ),
    );
  }
}

/// Боковая «Сейчас играет» отдаёт место синхронно со сменой вида.
class _NowSlot extends StatelessWidget {
  const _NowSlot({required this.on, required this.wide, required this.child});

  final bool on;
  final bool wide;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!wide) return const SizedBox.shrink();
    return TweenAnimationBuilder<double>(
      tween: Tween(end: on ? 1 : 0),
      duration: Tone.of(context).motion && !MediaQuery.disableAnimationsOf(context) ? _Views.change : Duration.zero,
      curve: Curves.easeInOutCubic,
      builder: (context, t, child) => Offstage(
        offstage: t == 0,
        child: ExcludeFocus(
          excluding: !on,
          child: ClipRect(
            child: Align(
              alignment: Alignment.centerRight,
              widthFactor: t,
              child: Opacity(opacity: t, child: child),
            ),
          ),
        ),
      ),
      child: child,
    );
  }
}

/// Брошенное — в фоновом потоке, вне виджета: замыкание в методе утянуло бы виджет, а его в другой поток не передать.
Future<DropResult> _bringInLater(List<String> paths, String music, bool move) =>
    Isolate.run(() => bringIn(paths, music, move: move));

/// Пока над окном держат файлы: окно темнеет, посередине стеклянная карточка.
class _DropShade extends StatelessWidget {
  const _DropShade({required this.show, required this.move, required this.child});

  final bool show;

  final bool move;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    return Stack(
      fit: StackFit.expand,
      children: [
        child,
        IgnorePointer(
          child: AnimatedOpacity(
            opacity: show ? 1 : 0,
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOut,
            child: ColoredBox(
              color: tone.bg.withValues(alpha: 0.45),
              child: Center(
                child: Glass(
                  perch: 0,
                  padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      GlyphIcon(Glyph.download, size: 28, color: tone.fg),
                      const SizedBox(height: 10),
                      Text(
                        'Отпустите — в библиотеку',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: tone.fg),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        move ? 'Файлы перенесутся в папку музыки' : 'Файлы скопируются в папку музыки',
                        style: TextStyle(fontSize: 12, color: tone.mute),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({
    required this.playback,
    required this.playlist,
    required this.count,
    required this.onSource,
    required this.onLists,
    required this.onOrder,
    required this.onFlip,
    required this.onSettings,
    required this.onSearch,
    required this.onQuery,
    this.search,
    this.searchFocus,
    this.updates,
  });

  final TextEditingController? search;
  final FocusNode? searchFocus;
  final VoidCallback onSearch;
  final VoidCallback onQuery;

  final Playback playback;
  final Playlist? playlist;
  final int count;
  final ValueChanged<BuildContext>? onSource;
  final VoidCallback onLists;
  final ValueChanged<LibraryOrder> onOrder;
  final VoidCallback onFlip;
  final VoidCallback onSettings;

  final Updates? updates;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final narrow = MediaQuery.sizeOf(context).width < narrowBelow;
    final grid = playback.view == LibraryView.grid;
    final compactGrid = onPhone && narrow && grid;
    final shortOrder = compactGrid && playlist == null && playback.order == LibraryOrder.own;
    final motion = tone.motion && !MediaQuery.disableAnimationsOf(context) ? _Views.change : Duration.zero;
    final order = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: playlist == null
              ? OrderChoice(order: playback.order, down: playback.down, onOrder: onOrder, onFlip: onFlip)
              : Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Text(
                    onPhone && narrow && grid ? 'По списку' : 'Как в плейлисте',
                    semanticsLabel: 'Как в плейлисте',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: tone.fg),
                  ),
                ),
        ),
        if (!narrow) ...[
          const SizedBox(width: 4),
          Text(tracksLabel(count), style: TextStyle(fontSize: 12, color: tone.faint)),
        ],
      ],
    );
    final search = this.search;
    // Растёт с масштабом текста: при 1,5× строка 22 пт в ящике 28 обрезалась снизу
    final searchHeight = MediaQuery.textScalerOf(context).scale(onPhone ? 36.0 : 28.0);
    final searchBox = search == null
        ? null
        : Padding(
            padding: const EdgeInsets.only(right: 8),
            child: CallbackShortcuts(
              bindings: {const SingleActivator(LogicalKeyboardKey.escape): onSearch},
              child: TextField(
                controller: search,
                focusNode: searchFocus,
                onChanged: (_) => onQuery(),
                style: onPhone ? null : const TextStyle(fontSize: 14),
                decoration: InputDecoration(
                  hintText: 'Название, исполнитель, альбом',
                  isDense: true,
                  contentPadding: onPhone ? null : const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                  prefixIconConstraints: onPhone ? null : const BoxConstraints(minWidth: 32, minHeight: 28),
                  prefixIcon: const GlyphIcon(Glyph.search, size: 18),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                ),
              ),
            ),
          );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: Theme.of(context).brightness == Brightness.dark ? 0.14 : 0.03),
        border: Border(bottom: BorderSide(color: tone.line)),
      ),
      child: Padding(
        padding: EdgeInsets.fromLTRB(compactGrid ? 4 : (onPhone ? 8 : 12), 6, narrow ? 4 : 12, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 36,
                    child: LayoutBuilder(
                      builder: (context, box) => Row(
                        children: [
                          Flexible(child: order),
                          AnimatedSwitcher(
                            duration: motion,
                            switchInCurve: Curves.easeInOutCubic,
                            switchOutCurve: Curves.easeInOutCubic,
                            layoutBuilder: (current, previous) => Stack(
                              alignment: Alignment.centerLeft,
                              children: [
                                for (final item in previous) IgnorePointer(child: ExcludeFocus(child: item)),
                                ?current,
                              ],
                            ),
                            transitionBuilder: (child, animation) => SizeTransition(
                              axis: Axis.horizontal,
                              alignment: Alignment.centerLeft,
                              sizeFactor: animation,
                              child: FadeTransition(opacity: animation, child: child),
                            ),
                            child: grid
                                ? ConstrainedBox(
                                    key: ValueKey(playlist?.name),
                                    constraints: BoxConstraints(maxWidth: box.maxWidth * (shortOrder ? 0.63 : 0.5)),
                                    child: _SourceChoice(playlist: playlist, onTap: onSource),
                                  )
                                : null,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                // ПК — значки в полосе слева, здесь только порядок и название
                if (onPhone) ...[
                  for (final view in LibraryView.values) _viewKnob(playback, view),
                  if (!compactGrid) SizedBox(width: narrow ? 4 : 12),
                  // «Найти и скачать» — в поле поиска: шестая кнопка не помещается в ширину телефона.
                  Knob(
                    icon: search != null ? Glyph.close : Glyph.search,
                    tip: search != null ? 'Закрыть поиск' : 'Поиск по библиотеке',
                    onTap: onSearch,
                  ),
                  Knob(icon: Glyph.playlist, tip: 'Управление плейлистами', onTap: onLists),
                  UpdateDot(
                    updates: updates,
                    child: Knob(icon: Glyph.settings, tip: 'Настройки', onTap: onSettings),
                  ),
                ],
              ],
            ),
            TweenAnimationBuilder<double>(
              tween: Tween(end: searchBox != null ? searchHeight : 0),
              duration: motion,
              curve: Curves.easeInOutCubic,
              builder: (context, height, child) => ClipRect(
                child: SizedBox(
                  height: height,
                  child: OverflowBox(
                    alignment: Alignment.topLeft,
                    minHeight: searchHeight,
                    maxHeight: searchHeight,
                    child: Opacity(opacity: (height / searchHeight).clamp(0, 1), child: child),
                  ),
                ),
              ),
              child: searchBox,
            ),
          ],
        ),
      ),
    );
  }
}

class _SourceChoice extends StatelessWidget {
  const _SourceChoice({required this.playlist, required this.onTap, this.wide = false});

  final Playlist? playlist;
  final ValueChanged<BuildContext>? onTap;
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final pick = onTap;
    final compact = onPhone && !wide;
    final label = Padding(
      padding: EdgeInsets.symmetric(horizontal: compact ? 4 : 8),
      child: Row(
        mainAxisSize: wide ? MainAxisSize.max : MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              playlist?.name ?? 'Библиотека',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: tone.fg),
            ),
          ),
          if (pick != null) ...[
            SizedBox(width: compact ? 2 : 4),
            GlyphIcon(Glyph.expand, size: compact ? 14 : 16, color: tone.mute),
          ],
        ],
      ),
    );
    final height = MediaQuery.textScalerOf(context).scale(28);
    return SizedBox(
      height: height,
      child: pick == null
          ? label
          : Press(
              onTap: () => pick(context),
              sink: null,
              builder: (context, hover, _) => DecoratedBox(
                decoration: BoxDecoration(color: hover ? tone.hover : null, borderRadius: BorderRadius.circular(8)),
                child: label,
              ),
            ),
    );
  }
}

Widget _viewKnob(Playback playback, LibraryView view, {double size = 36}) {
  final grid = view == LibraryView.grid;
  return Knob(
    icon: grid ? Glyph.grid : Glyph.album,
    tip: grid ? 'Сетка' : 'Прослушивание',
    size: size,
    on: playback.view == view,
    onTap: () => playback.view = view,
  );
}

const _floorPhone = 164.0;
const _floorDesk = 104.0;

/// На ПК узкое окно: панель в два ряда, как на телефоне; большое — панель выше.
double _floorOf(Size window) =>
    onPhone || window.width < narrowBelow ? _floorPhone : _floorDesk + (_tallBar(window) ? 20 : 0);

/// С этой ширины окна в сетке справа — «Сейчас играет».
const _nowFrom = 1100.0;
const _railWidth = 56.0;
const _nowWidth = 272.0;

class _Floor extends InheritedWidget {
  const _Floor({required this.space, required super.child});

  final double space;

  static double of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<_Floor>()?.space ?? 0;

  @override
  bool updateShouldNotify(_Floor old) => space != old.space;
}

class _Rail extends StatelessWidget {
  const _Rail({
    required this.playback,
    required this.onLists,
    required this.onSettings,
    required this.searching,
    required this.onSearch,
    this.updates,
  });

  final Playback playback;
  final bool searching;
  final VoidCallback onSearch;
  final VoidCallback onLists;
  final VoidCallback onSettings;
  final Updates? updates;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    return Container(
      width: _railWidth,
      padding: const EdgeInsets.symmetric(vertical: 10),
      decoration: BoxDecoration(
        border: Border(right: BorderSide(color: tone.line)),
      ),
      child: Column(
        children: [
          if (WindowChrome.of(context))
            SizedBox(
              height: 28,
              child: Center(
                child: CustomPaint(size: const Size(18, 12), painter: WaveMark(tone.run)),
              ),
            ),
          for (final view in LibraryView.values) ...[_viewKnob(playback, view, size: 40), const SizedBox(height: 4)],
          Knob(
            icon: searching ? Glyph.close : Glyph.search,
            tip: searching ? 'Закрыть поиск (Esc)' : 'Поиск по библиотеке (Ctrl+F)',
            size: 40,
            onTap: onSearch,
          ),
          const SizedBox(height: 4),
          Knob(icon: Glyph.playLast, tip: 'Очередь, избранное и плейлисты (Q)', size: 40, onTap: onLists),
          const Spacer(),
          UpdateDot(
            updates: updates,
            child: Knob(icon: Glyph.settings, tip: 'Настройки', size: 40, onTap: onSettings),
          ),
        ],
      ),
    );
  }
}

/// Точка на шестерёнке: вышел выпуск (срочный — цветом беды) или есть непрочитанные файлы.
class UpdateDot extends StatelessWidget {
  const UpdateDot({super.key, required this.updates, required this.child});

  final Updates? updates;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([?updates, unreadableFiles]),
      builder: (context, child) {
        final mark = unreadableFiles.value.isNotEmpty ? Urgency.urgent : updates?.mark;
        if (mark == null) return child!;
        final tone = Tone.of(context);
        return Stack(
          clipBehavior: Clip.none,
          children: [
            child!,
            Positioned(
              top: 7,
              right: 7,
              child: IgnorePointer(
                child: Container(
                  width: 9,
                  height: 9,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: mark == Urgency.urgent ? tone.bad : null,
                    gradient: mark == Urgency.urgent ? null : LinearGradient(colors: tone.run),
                    border: Border.all(color: tone.bg, width: 1.5),
                  ),
                ),
              ),
            ),
          ],
        );
      },
      child: child,
    );
  }
}
