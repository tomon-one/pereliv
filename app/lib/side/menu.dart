part of '../side.dart';

typedef _TrackAction = (String, Glyph, String);

const _queueActions = <_TrackAction>[
  ('next', Glyph.playNext, 'Играть следующим'),
  ('last', Glyph.playLast, 'В конец очереди'),
];

/// Меню трека: на телефоне шторка снизу, на ПК — у курсора.
Future<void> showTrackMenu(BuildContext context, Offset at, Track track, Lists lists, {Covers? covers}) async {
  final editing = TrackEditing.maybeOf(context);
  final put = editing?.put;
  final favorite = lists.isFavorite(track.path);
  final groups = <List<_TrackAction>>[
    if (editing != null) [('edit', Glyph.edit, 'Изменить трек…')],
    [
      if (!onPhone)
        ('favorite', favorite ? Glyph.heartFull : Glyph.heart, favorite ? 'Убрать из избранного' : 'В избранное'),
      ('playlist', Glyph.playlistAdd, 'В плейлист…'),
      if (put != null) ('queue', Glyph.playlist, 'Очередь'),
      if (editing?.folder?.call() ?? false) ('folder', Glyph.folderOpen, 'Показать в папке'),
      if (Net.shops && Net.on) ('shop', Glyph.store, 'Где поддержать исполнителя'),
    ],
    if (editing?.remove != null) [('remove', Glyph.trash, 'Удалить файл…')],
  ];
  final choice = onPhone
      ? await showGlassSheet<String>(
          context,
          builder: (context) => _TrackSheet(track: track, lists: lists, covers: covers, groups: groups),
        )
      : await _trackPopup(context, at, [track.title, ?track.info.artist].join(' — '), groups);
  if (!context.mounted) return;
  switch (choice) {
    case 'favorite':
      lists.toggleFavorite(track.path);
    case 'next' || 'last':
      put?.call(track, next: choice == 'next');
    case 'edit':
      // Страница — когда шторка уехала и снята: иначе она видна сквозь въезжающую,
      // а прежняя страница не обрезается (переход привязывается к соседней странице)
      if (onPhone) await Future<void>.delayed(sheetMotion.reverseDuration! + const Duration(milliseconds: 60));
      if (context.mounted) editing?.edit(context, track);
    case 'shop':
      final artist = track.info.artist ?? '';
      final found = catalogMatch(track.title, artist, await searchCatalogs('$artist ${track.title}'));
      if (found?.page case final page?) {
        await openOutside(Uri.parse(page));
      } else if (context.mounted) {
        say('В каталогах трек не нашёлся', bad: true);
      }
    case 'playlist':
      await openWindow<void>(context, (_) => _ToPlaylist(track: track, lists: lists, covers: covers));
    case 'folder':
      await showInFolder(track.path);
    case 'remove':
      if (onPhone) await Future<void>.delayed(sheetMotion.reverseDuration! + const Duration(milliseconds: 60));
      if (context.mounted) await editing?.remove?.call(context, track);
  }
}

/// Открыть папку трека и выделить файл (FileManager1: Dolphin, Nautilus, Thunar…); не умеет — просто папку; не вышло — сказать.
Future<void> showInFolder(String path) async {
  final token = await AppWindow.activationToken();
  final bus = DBusClient.session();
  try {
    await bus.callMethod(
      destination: 'org.freedesktop.FileManager1',
      path: DBusObjectPath('/org/freedesktop/FileManager1'),
      interface: 'org.freedesktop.FileManager1',
      name: 'ShowItems',
      values: [
        DBusArray.string([Uri.file(path).toString()]),
        DBusString(token),
      ],
    );
    return;
  } on Object {
    // Нет такого — откроется просто папка
  } finally {
    await bus.close();
  }
  final opened = await openOutside(Uri.directory(folderOf(path)), token: token);
  if (!opened) say('Папка не открылась: ${folderOf(path)}', bad: true);
}

Future<String?> _trackPopup(
  BuildContext context,
  Offset at,
  String title,
  List<List<_TrackAction>> groups,
) {
  final tone = Tone.of(context);
  (String, Widget) row(_TrackAction action) {
    final (value, icon, label) = action;
    final danger = value == 'remove' ? tone.bad : null;
    return (
      value,
      Row(
        children: [
          GlyphIcon(icon, size: 18, color: danger ?? tone.mute),
          const SizedBox(width: 12),
          Expanded(child: Text(label, style: TextStyle(color: danger))),
          if (value == 'queue')
            RotatedBox(quarterTurns: 1, child: GlyphIcon(Glyph.chevron, size: 14, color: tone.mute)),
        ],
      ),
    );
  }

  return glassMenu<String>(
    context,
    at: at,
    minWidth: 220,
    sections: {'queue': _queueActions.map(row).toList()},
    items: [
      (
        null,
        Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 12, color: tone.mute),
        ),
      ),
      for (final (i, group) in groups.indexed) ...[
        if (i != 0) (null, Divider(height: 8, indent: 8, endIndent: 8, color: tone.line)),
        ...group.map(row),
      ],
    ],
  );
}

class _TrackSheet extends StatefulWidget {
  const _TrackSheet({required this.track, required this.lists, required this.covers, required this.groups});

  final Track track;
  final Lists lists;
  final Covers? covers;
  final List<List<_TrackAction>> groups;

  @override
  State<_TrackSheet> createState() => _TrackSheetState();
}

class _TrackSheetState extends State<_TrackSheet> {
  bool _queueOpen = false;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final track = widget.track;
    final under = underOf(track);
    Widget tile(_TrackAction action) {
      final (value, icon, label) = action;
      final danger = value == 'remove' ? tone.bad : null;
      final queue = value == 'queue';
      return Semantics(
        expanded: queue ? _queueOpen : null,
        child: ListTile(
          leading: GlyphIcon(icon, color: danger),
          title: Text(label, style: TextStyle(fontSize: 15, color: danger)),
          trailing: queue
              ? RotatedBox(quarterTurns: _queueOpen ? 3 : 1, child: GlyphIcon(Glyph.chevron, size: 16, color: tone.mute))
              : null,
          onTap: queue ? () => setState(() => _queueOpen = !_queueOpen) : () => Navigator.pop(context, value),
        ),
      );
    }

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 4, 0),
                child: Row(
                  children: [
                    SizedBox.square(
                      dimension: 52,
                      child: CoverImage(path: track.path, title: track.title, covers: widget.covers, size: 52),
                    ),
                    const SizedBox(width: 14),
                    Expanded(child: TwoLines(track.title, under, size: 16, underSize: 13, weight: FontWeight.w600)),
                    Heart(path: track.path, lists: widget.lists, size: 24),
                  ],
                ),
              ),
              Divider(height: 24, color: tone.line),
              for (final (i, group) in widget.groups.indexed) ...[
                if (i != 0) Divider(height: 12, indent: 12, endIndent: 12, color: tone.line),
                for (final action in group) ...[
                  tile(action),
                  if (action.$1 == 'queue' && _queueOpen)
                    for (final option in _queueActions)
                      Padding(padding: const EdgeInsets.only(left: 16), child: tile(option)),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _ToPlaylist extends StatefulWidget {
  const _ToPlaylist({required this.track, required this.lists, this.covers});

  final Track track;
  final Lists lists;
  final Covers? covers;

  @override
  State<_ToPlaylist> createState() => _ToPlaylistState();
}

class _ToPlaylistState extends State<_ToPlaylist> {
  bool _naming = false;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final track = widget.track;
    final covers = widget.covers;
    final lists = widget.lists;
    final body = ListenableBuilder(
      listenable: lists,
      builder: (context, _) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Row(
              children: [
                SizedBox.square(
                  dimension: 44,
                  child: CoverImage(path: track.path, title: track.title, covers: covers, size: 44),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Caption('В плейлист', top: 0),
                      Text(
                        track.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: tone.fg),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Flexible(
            child: ListView(
              shrinkWrap: true,
              children: [
                if (_naming)
                  _NewTile(
                    onDone: (name) {
                      lists.toggleIn(lists.create(name), track.path);
                      setState(() => _naming = false);
                    },
                    onCancel: () => setState(() => _naming = false),
                  )
                else
                  _ListTile(
                    picture: const _AddPicture(),
                    title: 'Новый плейлист',
                    onTap: () => setState(() => _naming = true),
                  ),
                for (final list in lists.playlists)
                  _ListTile(
                    picture: _Collage(
                      items: [for (final p in list.paths.take(4)) (path: p, title: null)],
                      covers: covers,
                      own: lists.coverOf(list),
                    ),
                    title: list.name,
                    under: tracksLabel(list.paths.length),
                    trailing: _Tick(on: list.paths.contains(track.path)),
                    onTap: () => lists.toggleIn(list, track.path),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
    return GlassWindow(
      body: body,
      action: _naming ? null : FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Готово')),
      phoneAction: false,
    );
  }
}

Future<void> showAddTracks(BuildContext context, Playlist list, Lists lists, List<Track> library, Covers covers) =>
    openWindow<void>(context, (_) => _AddTracks(list: list, lists: lists, library: library, covers: covers));

class _AddTracks extends StatefulWidget {
  const _AddTracks({required this.list, required this.lists, required this.library, required this.covers});

  final Playlist list;
  final Lists lists;
  final List<Track> library;
  final Covers covers;

  @override
  State<_AddTracks> createState() => _AddTracksState();
}

class _AddTracksState extends State<_AddTracks> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final list = widget.list;
    final lists = widget.lists;
    final words = searchWords(_search.text);
    final shown = words.isEmpty
        ? widget.library
        : [
            for (final t in widget.library)
              if (trackMatches(t, words)) t,
          ];
    final body = ListenableBuilder(
      listenable: lists,
      builder: (context, _) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Caption('Добавить в «${list.name}»', top: 0),
                Text(
                  'В плейлисте: ${tracksLabel(list.paths.length)}',
                  style: TextStyle(fontSize: 13, color: Tone.of(context).mute),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  height: 40,
                  child: TextField(
                    controller: _search,
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(
                      hintText: 'Название, исполнитель, альбом',
                      isDense: true,
                      prefixIcon: const GlyphIcon(Glyph.search, size: 18),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Flexible(
            child: shown.isEmpty
                ? const EmptyNote('Ничего не нашлось')
                : ListView.builder(
                    itemCount: shown.length,
                    itemExtent: 52,
                    itemBuilder: (context, i) {
                      final track = shown[i];
                      return _Line(
                        title: track.title,
                        track: track,
                        covers: widget.covers,
                        onTap: () => lists.toggleIn(list, track.path),
                        trailing: _Tick(on: list.paths.contains(track.path)),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
    return GlassWindow(
      body: body,
      width: 460,
      action: FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Готово')),
      phoneAction: false,
    );
  }
}

class _Tick extends StatelessWidget {
  const _Tick({required this.on});

  final bool on;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 160),
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: on ? LinearGradient(colors: tone.run) : null,
        border: on ? null : Border.all(color: tone.faint, width: 1.5),
      ),
      child: on ? GlyphIcon(Glyph.check, size: 15, color: onRun(tone.run)) : null,
    );
  }
}

class Heart extends StatelessWidget {
  const Heart({super.key, required this.path, required this.lists, this.size = 20});

  final String path;
  final Lists lists;
  final double size;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: lists,
      builder: (context, _) {
        final on = lists.isFavorite(path);
        final tone = Tone.of(context);
        return Knob(
          tip: on ? 'Убрать из избранного' : 'В избранное',
          iconSize: size,
          glyph: glyphs.heart,
          state: on ? 1 : 0,
          onTap: () => lists.toggleFavorite(path),
          // Избранное — сплошное белое (цвет текста), нет — тихий контур: белым было и то и другое
          color: on ? tone.fg : tone.faint,
        );
      },
    );
  }
}
