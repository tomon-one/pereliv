part of '../screen.dart';

/// Отступы и размеры сетки — общие для рисования и прокрутки к треку.
const _gridPad = 16.0;
const _gridGap = 16.0;

const _gridRowGap = 24.0;
const _gridTile = 180.0;
const _gridAspect = 0.76;

double _liftMoved = 0;

const _tileLabel = 50.0;

double _tileHeight(double width, TextScaler text) => math.max(width / _gridAspect, width + text.scale(_tileLabel));

class _NowPlaying extends StatelessWidget {
  const _NowPlaying({required this.playback, required this.covers, required this.onBig});

  final Playback playback;
  final Covers covers;

  final VoidCallback onBig;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final track = playback.current;
    final at = playback.index;
    final queue = playback.queue;
    return LayoutBuilder(
      builder: (context, box) {
        final room = box.maxHeight.isFinite ? ((box.maxHeight - 372) / 44).floor().clamp(3, 100) : 3;
        final next = [
          if (at != null)
            for (var i = at + 1; i < queue.length && i <= at + room; i++) i,
        ];
        return Container(
          width: _nowWidth,
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          decoration: BoxDecoration(
            border: Border(left: BorderSide(color: tone.line)),
          ),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Caption('Сейчас играет', top: 8),
                const SizedBox(height: 4),
                AspectRatio(
                  aspectRatio: 1,
                  child: track == null
                      ? PlayingCover(track: null, covers: covers, radius: 12)
                      : MergeSemantics(
                          child: Tooltip(
                            message: 'Обложка крупно',
                            child: Press(
                              sink: null,
                              radius: 12,
                              onTap: onBig,
                              builder: (context, _, _) =>
                                  PlayingCover(track: track, covers: covers, size: 240, radius: 12),
                            ),
                          ),
                        ),
                ),
                const SizedBox(height: 12),
                TrackTitles(track, size: 16, underSize: 13, lines: 2),
                if (next.isNotEmpty) ...[
                  const Caption('Дальше', top: 20),
                  for (final i in next)
                    Material(
                      type: MaterialType.transparency,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () => playback.playAt(i),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Row(
                            children: [
                              SizedBox.square(
                                dimension: 36,
                                child: CoverImage(path: queue[i].path, title: queue[i].title, covers: covers, size: 36),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      queue[i].title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 13, color: tone.fg),
                                    ),
                                    Text(
                                      queue[i].info.artist ?? '',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 12, color: tone.mute),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Где стоял каждый трек до смены порядка: строки и плитки доезжают со старых мест на новые.
class _Glide {
  Map<String, int> _was = const {};
  int round = 0;
  DateTime _at = DateTime(0);

  void before(List<Track> tracks) {
    _was = {for (final (i, t) in tracks.indexed) t.path: i};
    round++;
    _at = DateTime.now();
  }

  int? wasAt(String path) => DateTime.now().difference(_at) < const Duration(milliseconds: 400) ? _was[path] : null;
}

class _Glider extends StatelessWidget {
  const _Glider({required this.round, required this.from, required this.child});

  final int round;
  final Offset from;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (from == Offset.zero) return child;
    return TweenAnimationBuilder<double>(
      key: ValueKey(round),
      tween: Tween(begin: 1, end: 0),
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) => Transform.translate(offset: from * t, child: child),
      child: child,
    );
  }
}

class _Grid extends StatelessWidget {
  const _Grid({
    required this.glide,
    required this.playback,
    required this.covers,
    required this.lists,
    required this.controller,
    required this.onMove,
    this.only,
    this.source,
    required this.empty,
    this.musicFolder,
  });

  final Playback playback;
  final Covers covers;
  final Lists lists;
  final ScrollController controller;

  final String? musicFolder;
  final void Function(int from, int to) onMove;
  final _Glide glide;

  final List<int>? only;
  final String? source;
  final String empty;

  @override
  Widget build(BuildContext context) {
    final tracks = playback.library;
    if (tracks.isEmpty) return _Empty(folder: musicFolder);
    final only = this.only;
    if (only != null && only.isEmpty) return EmptyNote(empty);
    final current = playback.current?.path;
    final playing = playback.playing && !playback.held && !playback.outputLost;
    return LayoutBuilder(
      builder: (context, box) {
        final inner = box.maxWidth - 2 * _gridPad;
        final columns = playback.columns > 0
            ? playback.columns
            : (inner / (_gridTile + _gridGap)).ceil().clamp(1, 1000);
        final tileWidth = (inner - _gridGap * (columns - 1)) / columns;
        if (!onPhone) covers.gridSide = (tileWidth * MediaQuery.devicePixelRatioOf(context)).round();
        final tileHeight = _tileHeight(tileWidth, MediaQuery.textScalerOf(context));
        final step = Offset(tileWidth + _gridGap, tileHeight + _gridRowGap);
        Offset place(int i) => Offset((i % columns) * step.dx, (i ~/ columns) * step.dy);
        return GridView.builder(
          controller: controller,
          // На ПК готовим ещё ряд плиток. На телефоне оставляем запас для быстрого свайпа.
          scrollCacheExtent: ScrollCacheExtent.pixels(onPhone ? 800 : step.dy.clamp(160, 320)),
          padding: EdgeInsets.fromLTRB(_gridPad, _gridPad, _gridPad, _gridPad + _Floor.of(context)),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisSpacing: _gridRowGap,
            crossAxisSpacing: _gridGap,
            mainAxisExtent: tileHeight,
          ),
          itemCount: only?.length ?? tracks.length,
          itemBuilder: (context, k) {
            final i = only?[k] ?? k;
            // Перетаскивание меняет только полный «Свой порядок».
            final own = playback.order == LibraryOrder.own && only == null;
            final tile = _Tile(
              track: tracks[i],
              current: tracks[i].path == current,
              playing: playing,
              covers: covers,
              lists: lists,
              menuOnLongPress: !own,
              onTap: () => playback.playShown(k, only: only, source: source),
            );
            final was = glide.wasAt(tracks[i].path);
            if (!own) {
              final from = was == null ? Offset.zero : place(was) - place(i);
              final far = box.maxHeight;
              return _Glider(round: glide.round, from: Offset(from.dx, from.dy.clamp(-far, far)), child: tile);
            }
            return DragTarget<int>(
              onWillAcceptWithDetails: (d) => d.data != i,
              onAcceptWithDetails: (d) => onMove(d.data, i),
              builder: (context, hovering, _) => LongPressDraggable<int>(
                data: i,
                // Подержал и отпустил — меню: другого входа в него здесь нет
                onDragStarted: () => _liftMoved = 0,
                onDragUpdate: (d) => _liftMoved += d.delta.distance,
                onDragEnd: (d) {
                  if (_liftMoved < 16) showTrackMenu(context, d.offset, tracks[i], lists, covers: covers);
                },
                feedback: SizedBox.square(
                  dimension: 120,
                  child: Opacity(
                    opacity: 0.85,
                    child: CoverImage(path: tracks[i].path, title: tracks[i].title, covers: covers, size: 120),
                  ),
                ),
                childWhenDragging: Opacity(opacity: 0.3, child: tile),
                child: hovering.isEmpty
                    ? tile
                    : DecoratedBox(
                        position: DecorationPosition.foreground,
                        decoration: BoxDecoration(
                          border: Border(left: BorderSide(color: Theme.of(context).colorScheme.primary, width: 4)),
                        ),
                        child: tile,
                      ),
              ),
            );
          },
        );
      },
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty({this.folder});

  final String? folder;

  @override
  Widget build(BuildContext context) {
    // Папки нет (диск не подключён) — так и сказать: «музыки нет» звучало как потеря
    final folder = this.folder;
    final gone = folder != null && !Directory(folder).existsSync();
    // Нет прав на папку — музыка есть, просто не читается: «пока нет» тут неправда
    var closed = false;
    if (folder != null && !gone) {
      try {
        Directory(folder).listSync();
      } on FileSystemException {
        closed = true;
      }
    }
    return Center(
      child: Text(
        switch (folder) {
          final f? when gone => 'Нет папки музыки: ${shortPath(f)}',
          final f? when closed => 'Папка музыки не читается: ${shortPath(f)}',
          // Какую папку читает плеер, иначе не сказано нигде
          final f? => 'Музыки пока нет в ${shortPath(f)}',
          null => 'Музыки пока нет',
        },
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.titleMedium,
      ),
    );
  }
}

/// Сколько держать строку пальцем, чтобы она поднялась: короче долгого нажатия (500 мс), иначе два жеста спорят.
const _holdToDrag = Duration(milliseconds: 350);

class _HoldToDrag extends ReorderableDragStartListener {
  const _HoldToDrag({super.key, required super.child, required super.index});

  @override
  MultiDragGestureRecognizer createRecognizer() =>
      DelayedMultiDragGestureRecognizer(delay: _holdToDrag, debugOwner: this);
}

/// Строки своего порядка: тянуть за любое место. Пальцем — с удержания, иначе движение таскает строку и список не листается; подержал и отпустил — меню трека.
class _OwnRows extends StatefulWidget {
  const _OwnRows({
    required this.tracks,
    required this.controller,
    required this.extent,
    required this.row,
    required this.lists,
    required this.covers,
    required this.onMove,
  });

  final List<Track> tracks;
  final Covers covers;
  final ScrollController controller;
  final double extent;
  final Widget Function(int i) row;
  final Lists lists;
  final void Function(int from, int to) onMove;

  @override
  State<_OwnRows> createState() => _OwnRowsState();
}

class _OwnRowsState extends State<_OwnRows> {
  int? _lifted;
  Offset _at = Offset.zero;

  @override
  Widget build(BuildContext context) {
    final tracks = widget.tracks;
    return Listener(
      onPointerDown: (e) => _at = e.position,
      child: ReorderableListView.builder(
        scrollController: widget.controller,
        itemExtent: widget.extent,
        padding: EdgeInsets.only(bottom: 8 + _Floor.of(context)),
        buildDefaultDragHandles: false,
        // Тянутая строка без своей подложки: у неё уже есть оформление
        proxyDecorator: (child, _, _) => child,
        itemCount: tracks.length,
        onReorderStart: (i) => _lifted = i,
        onReorderItem: (from, to) {
          if (from != to) widget.onMove(from, to);
        },
        onReorderEnd: (i) {
          final lifted = _lifted;
          _lifted = null;
          if (onPhone && lifted == i) showTrackMenu(context, _at, tracks[i], widget.lists, covers: widget.covers);
        },
        itemBuilder: (context, i) => onPhone
            ? _HoldToDrag(key: ValueKey(tracks[i].path), index: i, child: widget.row(i))
            : ReorderableDragStartListener(key: ValueKey(tracks[i].path), index: i, child: widget.row(i)),
      ),
    );
  }
}

class _Listening extends StatelessWidget {
  const _Listening({
    required this.glide,
    required this.playback,
    required this.covers,
    required this.lists,
    required this.onMove,
    required this.controller,
    required this.listOnly,
    required this.sourceChoice,
    this.only,
    this.source,
    required this.empty,
    this.musicFolder,
  });

  final String? musicFolder;

  final List<int>? only;
  final String? source;
  final String empty;

  final Playback playback;
  final Covers covers;
  final Lists lists;
  final void Function(int from, int to)? onMove;
  final ScrollController controller;
  final bool listOnly;
  final Widget sourceChoice;
  final _Glide glide;

  @override
  Widget build(BuildContext context) {
    final tracks = playback.library;
    final only = this.only;
    final playing = playback.current?.path;
    // В «Своём» удержание поднимает строку — меню там по «подержал и отпустил»
    final digits = '${tracks.length}'.length;
    Widget row(int k, {bool hold = true}) {
      final i = only?[k] ?? k;
      final was = glide.wasAt(tracks[i].path);
      final far = MediaQuery.sizeOf(context).height;
      return _Glider(
        round: glide.round,
        from: Offset(0, was == null ? 0 : ((was - i) * playback.rowHeight).clamp(-far, far)),
        child: _Row(
          hold: hold,
          number: (source == null ? i : k) + 1,
          digits: digits,
          height: playback.rowHeight,
          track: tracks[i],
          current: tracks[i].path == playing,
          covers: covers,
          lists: lists,
          onTap: () => playback.playShown(k, only: only, source: source),
        ),
      );
    }

    // В найденном сохраняются номера библиотеки, в плейлисте — номера списка.
    final Widget list = only != null && only.isEmpty
        ? EmptyNote(empty)
        : tracks.isEmpty
        ? _Empty(folder: musicFolder)
        : onMove != null && (source != null || (playback.order == LibraryOrder.own && only == null))
        ? _OwnRows(
            tracks: only == null ? tracks : [for (final i in only) tracks[i]],
            controller: controller,
            extent: playback.rowHeight,
            row: (i) => row(i, hold: false),
            lists: lists,
            covers: covers,
            onMove: onMove!,
          )
        : ListView.builder(
            controller: controller,
            scrollCacheExtent: ScrollCacheExtent.pixels(onPhone ? 600 : 112),
            itemExtent: playback.rowHeight,
            padding: EdgeInsets.only(bottom: 8 + _Floor.of(context)),
            itemCount: only?.length ?? tracks.length,
            itemBuilder: (context, k) => row(k),
          );
    final panel = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(padding: const EdgeInsets.fromLTRB(8, 4, 8, 4), child: sourceChoice),
        Expanded(
          child: _LibraryStop(
            child: onPhone
                ? _StillList(
                    active: playback.playing &&
                        !playback.held &&
                        !playback.outputLost &&
                        playback.view == LibraryView.listening &&
                        Tone.of(context).motion &&
                        tracks.isNotEmpty,
                    child: list,
                  )
                : list,
          ),
        ),
      ],
    );
    if (listOnly || tracks.isEmpty) return panel;
    final track = playback.current;
    final tone = Tone.of(context);
    return Row(
      children: [
        Expanded(
          child: Padding(
            padding: EdgeInsets.fromLTRB(24, 16, 24, 24 + _Floor.of(context)),
            child: Center(
              child: AspectRatio(
                aspectRatio: 1,
                // Как в мини-виде и панели: смена трека — проявление поверх прежней обложки
                child: PlayingCover(track: track, covers: covers, size: 900),
              ),
            ),
          ),
        ),
        MouseRegion(
          cursor: SystemMouseCursors.resizeLeftRight,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onHorizontalDragUpdate: (d) => playback.listWidth -= d.delta.dx,
            onHorizontalDragEnd: (_) => playback.save(),
            child: SizedBox(
              width: 9,
              child: Center(child: Container(width: 1, color: tone.line)),
            ),
          ),
        ),
        SizedBox(width: playback.listWidth, child: panel),
      ],
    );
  }
}

/// На Android волна заставляет растеризовать даже неподвижный список.
/// Сохраняем только его изображение. Сам список по-прежнему принимает жесты.
class _StillList extends SingleChildRenderObjectWidget {
  const _StillList({required this.active, required super.child});

  final bool active;

  @override
  _ListBoundary createRenderObject(BuildContext context) =>
      _ListBoundary(active ? MediaQuery.devicePixelRatioOf(context) : 0);

  @override
  void updateRenderObject(BuildContext context, _ListBoundary renderObject) {
    final ratio = active ? MediaQuery.devicePixelRatioOf(context) : 0.0;
    if (renderObject.ratio == ratio) return;
    renderObject.ratio = ratio;
    renderObject.markNeedsCompositingBitsUpdate();
    renderObject.markNeedsPaint();
  }
}

class _ListBoundary extends RenderProxyBox {
  _ListBoundary(this.ratio);
  double ratio;

  // При выключении Flutter сам отпускает слой вместе с текстурой.
  @override
  bool get isRepaintBoundary => ratio > 0;

  @override
  OffsetLayer updateCompositedLayer({required covariant _ListLayer? oldLayer}) =>
      (oldLayer ?? _ListLayer())
        ..ratio = ratio
        ..bounds = size;
}

class _ListLayer extends OffsetLayer {
  late Size bounds;
  late double ratio;
  Duration? _since;

  // Любая перерисовка внутри списка, включая догрузку обложки, заменяет
  // сохранённую картинку обычным деревом слоёв в том же кадре.
  @override
  void addToScene(ui.SceneBuilder builder) {
    _since = WidgetsBinding.instance.currentSystemFrameTimeStamp;
    super.addToScene(builder);
  }

  @override
  void updateSubtreeNeedsAddToScene() {
    super.updateSubtreeNeedsAddToScene();
    final start = _since;
    if (start == null || WidgetsBinding.instance.currentSystemFrameTimeStamp - start < const Duration(milliseconds: 600)) {
      return;
    }
    _since = null;
    final source = engineLayer;
    final pixels = bounds * ratio;
    // До 12 МиБ на RGBA. На больших экранах оставляем обычную отрисовку.
    if (source == null || pixels.isEmpty || pixels.width.ceil() * pixels.height.ceil() > (3 << 20) ||
        !supportsRasterization()) {
      return;
    }

    final transform = Matrix4.diagonal3Values(ratio, ratio, 1)..translateByDouble(-offset.dx, -offset.dy, 0, 1);
    final scene = (ui.SceneBuilder()
          ..pushTransform(transform.storage)
          ..addRetained(source)
          ..pop())
        .build();
    final ui.Image image;
    try {
      image = scene.toImageSync(pixels.width.ceil(), pixels.height.ceil());
    } on ui.PictureRasterizationException catch (error) {
      FlutterError.reportError(FlutterErrorDetails(exception: error));
      return;
    } finally {
      scene.dispose();
    }
    final recorder = ui.PictureRecorder();
    Canvas(recorder)
      ..scale(1 / ratio)
      ..drawImage(image, Offset.zero, Paint());
    final picture = recorder.endRecording();
    image.dispose();
    final builder = ui.SceneBuilder();
    engineLayer = builder.pushOffset(offset.dx, offset.dy);
    builder.addPicture(Offset.zero, picture);
    builder.pop();
    builder.build().dispose();
    picture.dispose();
  }
}

class _Row extends StatelessWidget {
  const _Row({
    required this.height,
    required this.track,
    required this.current,
    required this.covers,
    required this.lists,
    required this.onTap,
    required this.number,
    required this.digits,
    this.hold = true,
  });

  final bool hold;

  final int number;
  final int digits;

  final double height;
  final Track track;
  final bool current;
  final Covers covers;
  final Lists lists;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final seconds = track.info.seconds;
    final title = TextStyle(
      fontSize: 13,
      height: 18 / 13,
      color: tone.fg,
      fontWeight: current ? FontWeight.w600 : FontWeight.w400,
    );
    final artist = TextStyle(fontSize: 12, height: 16 / 12, color: tone.mute);
    // Две строки, пока влезают по высоте с учётом шрифта системы; иначе текст сжимался в одну при крупной обложке.
    final scaler = MediaQuery.textScalerOf(context);
    final twoLines = height >= scaler.scale(18) + scaler.scale(16) + 6;
    final side = (height - 16).clamp(20.0, 48.0);
    // Одна остановка TalkBack на строку: фокус, долгое нажатие и нажатие давали два узла, внешний без подписи
    return MergeSemantics(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: HoldMenu(
          onHold: hold ? (at) => showTrackMenu(context, at, track, lists, covers: covers) : null,
          child: GestureDetector(
            onSecondaryTapUp: (d) => showTrackMenu(context, d.globalPosition, track, lists, covers: covers),
            child: KeyTarget(
              onActivate: onTap,
              onMenu: (at) => showTrackMenu(context, at, track, lists, covers: covers),
              label: track.title,
              child: Stack(
                children: [
                  // Подложка ниже строки на пару точек: на стыке соседние не сливаются
                  Positioned.fill(
                    top: 3,
                    bottom: 3,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 220),
                      decoration: BoxDecoration(
                        color: current ? tone.press : tone.press.withValues(alpha: 0),
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Material(
                      type: MaterialType.transparency,
                    borderRadius: BorderRadius.circular(8),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      // Фокус держит KeyTarget: два фокуса на одной строке — лишний шаг Tab
                      canRequestFocus: false,
                      onTap: onTap,
                      child: Stack(
                        children: [
                          Positioned(
                            left: 0,
                            top: height / 4,
                            bottom: height / 4,
                            child: AnimatedScale(
                              duration: const Duration(milliseconds: 260),
                              curve: Curves.easeOutBack,
                              scale: current ? 1 : 0,
                              child: const RunLine(width: 2, height: double.infinity, vertical: true),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Row(
                              children: [
                                SizedBox(
                                  // Шрифт системы крупнее — и столбик шире (обход: «16» вместо «164»)
                                  width: scaler.scale(8) * digits + 4,
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    alignment: Alignment.centerRight,
                                    child: Text(
                                      '$number',
                                      textAlign: TextAlign.right,
                                      maxLines: 1,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: tone.faint,
                                        fontFeatures: const [FontFeature.tabularFigures()],
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                SizedBox.square(
                                  dimension: side,
                                  child: CoverImage(path: track.path, title: track.title, covers: covers, size: side),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: !twoLines
                                      ? Text.rich(
                                          TextSpan(
                                            children: [
                                              TextSpan(text: track.title, style: title),
                                              if (track.info.artist case final who?)
                                                TextSpan(text: ' — $who', style: artist),
                                            ],
                                          ),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        )
                                      : Column(
                                          mainAxisAlignment: MainAxisAlignment.center,
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Text(track.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: title),
                                            Text(
                                              track.info.artist ?? '',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: artist,
                                            ),
                                          ],
                                        ),
                                ),
                                ListenableBuilder(
                                  listenable: lists,
                                  builder: (context, _) => lists.isFavorite(track.path)
                                      ? Padding(
                                          padding: const EdgeInsets.only(left: 8),
                                          child: GlyphIcon(Glyph.heartFull, size: 14, color: tone.mute),
                                        )
                                      : const SizedBox.shrink(),
                                ),
                                if (seconds != null)
                                  // Не уже 44: «1:02:05» у трека от часа — в строку, не переносом
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(minWidth: 44),
                                    child: Text(
                                      clock(seconds),
                                      textAlign: TextAlign.right,
                                      maxLines: 1,
                                      softWrap: false,
                                      style: artist.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Tile extends StatefulWidget {
  const _Tile({
    required this.track,
    required this.current,
    required this.playing,
    required this.covers,
    required this.lists,
    required this.onTap,
    this.menuOnLongPress = true,
  });

  final Track track;
  final bool current;
  final bool playing;
  final Covers covers;
  final Lists lists;
  final VoidCallback onTap;
  final bool menuOnLongPress;

  @override
  State<_Tile> createState() => _TileState();
}

class _TileState extends State<_Tile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final _Tile(:track, :current, :covers, :lists, :onTap) = widget;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: HoldMenu(
        onHold: widget.menuOnLongPress ? (at) => showTrackMenu(context, at, track, lists, covers: covers) : null,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          onSecondaryTapUp: (d) => showTrackMenu(context, d.globalPosition, track, lists, covers: covers),
          child: KeyTarget(
            onActivate: onTap,
            onMenu: (at) => showTrackMenu(context, at, track, lists, covers: covers),
            label: track.title,
            radius: 10,
            ringGap: 4,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AspectRatio(
                  aspectRatio: 1,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      CoverImage(path: track.path, title: track.title, covers: covers, size: 180),
                      IgnorePointer(
                        child: AnimatedSwitcher(
                          duration: const Duration(milliseconds: 240),
                          child: current ? _PlayingMark(tone: tone, moving: widget.playing) : null,
                        ),
                      ),
                      AnimatedOpacity(
                        duration: const Duration(milliseconds: 150),
                        opacity: _hover ? 1 : 0,
                        child: DecoratedBox(decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.06))),
                      ),
                      ListenableBuilder(
                        listenable: lists,
                        builder: (context, _) {
                          final shown = _hover || lists.isFavorite(track.path);
                          return IgnorePointer(
                            ignoring: !shown,
                            child: AnimatedSwitcher(
                              duration: const Duration(milliseconds: 150),
                              child: !shown ? null : Align(
                                alignment: Alignment.topRight,
                                child: Padding(
                                  padding: const EdgeInsets.all(4),
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: tone.bg.withValues(alpha: 0.7),
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: Heart(path: track.path, lists: lists),
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  track.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    height: 18 / 13,
                    color: tone.fg,
                    fontWeight: current ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
                Text(
                  track.info.artist ?? '',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, height: 16 / 12, color: tone.mute),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Знак играющего на плитке: рамка переливом по краю обложки и значок «звучит».
class _PlayingMark extends StatelessWidget {
  const _PlayingMark({required this.tone, required this.moving});

  final Tone tone;
  final bool moving;

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      CustomPaint(painter: _RunFrame(tone.run)),
      Align(
        alignment: Alignment.bottomLeft,
        child: Container(
          margin: const EdgeInsets.all(8),
          padding: const EdgeInsets.all(5),
          decoration: BoxDecoration(
            gradient: LinearGradient(colors: tone.run),
            borderRadius: BorderRadius.circular(8),
          ),
          child: moving && tone.motion && TickerMode.valuesOf(context).enabled
              ? RepaintBoundary(
                  child: CustomPaint(size: const Size.square(16), painter: _PlayingBars(onRun(tone.run))),
                )
              : GlyphIcon(Glyph.bars, size: 16, color: onRun(tone.run)),
        ),
      ),
    ],
  );
}

class _PlayingBars extends CustomPainter {
  _PlayingBars(this.color) : super(repaint: Pulse.bar);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final level = Beat.read();
    final phase = Pulse.bar.seconds * 4;
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.3
      ..strokeCap = StrokeCap.round;
    final middle = size.height / 2;
    for (var i = 0; i < 5; i++) {
      final x = size.width * (4 + 4 * i) / 24;
      final half = (1.4 + (2 - (i - 2).abs()) * 1.3) *
          (0.8 + level * (0.5 + 0.35 * math.sin(phase - i)));
      canvas.drawLine(Offset(x, middle - half), Offset(x, middle + half), paint);
    }
  }

  @override
  bool shouldRepaint(_PlayingBars old) => old.color != color;
}

class _RunFrame extends CustomPainter {
  _RunFrame(this.run);

  final List<Color> run;

  @override
  void paint(Canvas canvas, Size size) {
    const w = 3.0;
    final r = RRect.fromRectAndRadius((Offset.zero & size).deflate(w / 2), const Radius.circular(8 - w / 2));
    canvas.drawRRect(
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = w
        ..shader = LinearGradient(
          colors: run,
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ).createShader(Offset.zero & size),
    );
  }

  @override
  bool shouldRepaint(_RunFrame old) => old.run != run;
}
