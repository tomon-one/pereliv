part of '../screen.dart';

/// Панель внизу: что играет, кнопки, место в треке, громкость.
class PlayerBar extends StatelessWidget {
  const PlayerBar({super.key, required this.playback, required this.covers, required this.lists, this.onShowPlaying});

  final Playback playback;
  final Covers covers;
  final Lists lists;

  final VoidCallback? onShowPlaying;

  /// Уже этого — без громкости (на телефоне она у системы).
  static const _noVolumeBelow = 640.0;

  /// Часы «оба» шире на столько: шкала уступает им место.
  static const _bothClocks = 80.0;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final width = MediaQuery.sizeOf(context).width;
    // Под палец — два ряда, как у Cloudless на телефоне: трек сверху, кнопки снизу
    final rows = width < narrowBelow;
    // Большое окно — панель выше: на нём 64 точки теряются
    final tall = _tallBar(MediaQuery.sizeOf(context));
    final side = tall ? 56.0 : 40.0;
    // Подложка стекла скруглена: без прямоугольника нажатие в углу уйдёт в плитку под ней.
    final bar = ColoredBox(
      color: Colors.transparent,
      child: ListenableBuilder(
        listenable: playback,
        builder: (context, _) {
          final track = playback.current;
          final (:shuffle, :previous, :play, :next, :repeat) = transport(playback, disc: rows ? 52 : (tall ? 48 : 40));
          final cover = SizedBox.square(
            dimension: side,
            child: track == null
                ? null
                : MergeSemantics(
                    child: Tooltip(
                      message: onPhone
                          ? 'Открыть «Сейчас играет»'
                          : playback.view == LibraryView.listening
                          ? 'Показать текущий трек'
                          : 'Открыть «Прослушивание»',
                      child: Press(
                        sink: null,
                        radius: 6,
                        // Телефон — «Сейчас играет», ПК — «Прослушивание»; уже там — к играющему в списке.
                        onTap: () => onPhone
                            ? showNowPlaying(context, playback, covers, lists)
                            : playback.view == LibraryView.listening
                            ? onShowPlaying?.call()
                            : playback.view = LibraryView.listening,
                        builder: (context, _, _) => PlayingCover(track: track, covers: covers, size: side, radius: 6),
                      ),
                    ),
                  ),
          );
          final who = Expanded(
            child: Press(
              sink: null,
              radius: 6,
              onTap: track == null ? null : onShowPlaying,
              builder: (context, hover, _) => DecoratedBox(
                decoration: BoxDecoration(
                  color: hover ? Tone.of(context).hover : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: TrackChange(track: track, child: TrackTitles(track)),
              ),
            ),
          );
          // Без трека сердцу нечего отмечать — место держится, ряд не прыгает
          final heart = track == null ? const SizedBox(width: 36) : Heart(path: track.path, lists: lists);
          // Громкость — по нажатию: второй ползунок под полосой времени путал
          final volume = ValueListenableBuilder<double>(
            valueListenable: playback.volume,
            builder: (context, value, _) => Knob(
              glyph: glyphs.volume,
              state: value,
              tip: 'Громкость',
              onTap: () => _volume(context, playback),
            ),
          );
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Линия по верхнему краю: ПК — край в край (концы срезает скругление), телефон — с отступом: шарик торчал за рамку.
              SizedBox(
                width: double.infinity,
                height: rows || onPhone ? 24 : 12,
                child: _Seek(playback: playback, always: rows || onPhone),
              ),
              if (rows) ...[
                SizedBox(
                  height: 56,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      children: [
                        cover,
                        const SizedBox(width: 12),
                        who,
                        const SizedBox(width: 12),
                        // Часы «оба» при крупном шрифте: ужаться, а не вылезти за край
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 136),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: _Time(playback: playback),
                          ),
                        ),
                        heart,
                        volume,
                      ],
                    ),
                  ),
                ),
                SizedBox(
                  height: 64,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [shuffle, previous, play, next, repeat],
                    ),
                  ),
                ),
              ] else
                SizedBox(
                  height: tall ? 84 : 64,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 16, 4),
                    child: Row(
                      children: [
                        previous,
                        const SizedBox(width: 4),
                        play,
                        const SizedBox(width: 4),
                        next,
                        shuffle,
                        repeat,
                        const SizedBox(width: 12),
                        cover,
                        const SizedBox(width: 12),
                        who,
                        const SizedBox(width: 8),
                        heart,
                        if (width >= _noVolumeBelow + (playback.clock == Clock.both ? _bothClocks : 0)) ...[
                          Tooltip(
                            message: 'Без звука',
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: playback.toggleMute,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 8),
                                child: GlyphIcon(Glyph.volume, size: 20, color: tone.mute),
                              ),
                            ),
                          ),
                          Listener(
                            onPointerSignal: (event) {
                              if (event is PointerScrollEvent) {
                                playback.slider = playback.slider + (event.scrollDelta.dy < 0 ? 0.05 : -0.05);
                              }
                            },
                            child: SizedBox(
                              width: 96,
                              child: ValueListenableBuilder<double>(
                                valueListenable: playback.volume,
                                builder: (context, value, _) => LineSlider(
                                  value: value,
                                  onChanged: (v) => playback.slider = v,
                                  label: (v) => 'Громкость ${(v * 100).round()} %',
                                ),
                              ),
                            ),
                          ),
                        ] else
                          volume,
                        const SizedBox(width: 12),
                        _Time(playback: playback),
                      ],
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
    // Матовое стекло поверх списка; праздник сажает на неё украшение.
    return Glass(perch: 0, child: bar);
  }
}

bool _tallBar(Size window) => !onPhone && window.width >= 1000 && window.height >= 700;

/// Экран ниже [_least]: содержимое прокручивается, кнопки не уходят за край.
class _TallEnough extends StatelessWidget {
  const _TallEnough({required this.child});

  final Widget child;

  static const _least = 460.0;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final least = MediaQuery.textScalerOf(context).scale(_least);
      if (box.maxHeight >= least) return child;
      return SingleChildScrollView(
        child: SizedBox(height: least, child: child),
      );
    },
  );
}

/// «Сейчас играет» на телефоне во весь экран, свайп вниз — обратно.
Future<void> showNowPlaying(BuildContext context, Playback playback, Covers covers, Lists lists) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      // Ручка — своя, на фоне оттенка обложки; углы листа обрезают фон
      clipBehavior: Clip.antiAlias,
      sheetAnimationStyle: sheetMotion,
      builder: (context) => FractionallySizedBox(
        heightFactor: 1,
        child: ListenableBuilder(
          listenable: playback,
          builder: (context, _) {
            final track = playback.current;
            final t = transport(playback, side: (size: 44, icon: 24), skip: (size: 48, icon: 30), disc: 68);
            final next = playback.upNext;
            final tone = Tone.of(context);
            Widget inset(Widget child) => Padding(padding: const EdgeInsets.symmetric(horizontal: 24), child: child);
            return CoverGlow(
              track: track,
              covers: covers,
              playing: playback.playing,
              builder: (context, halo) => _TallEnough(
                // Поля — у каждой строки: полоса времени идёт от края до края экрана
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 24),
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Container(
                          width: 32,
                          height: 4,
                          decoration: BoxDecoration(color: tone.faint, borderRadius: BorderRadius.circular(2)),
                        ),
                      ),
                      if (next != null)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
                          child: Row(
                            children: [
                              Text(
                                'ДАЛЕЕ',
                                style: TextStyle(
                                  fontSize: 11,
                                  letterSpacing: 0.7,
                                  fontWeight: FontWeight.w600,
                                  color: tone.faint,
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: TrackChange(
                                  track: next,
                                  child: Text(
                                    [next.title, ?next.info.artist].join(' — '),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 13, color: tone.mute),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      Expanded(
                        child: Center(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 38, vertical: 14),
                            child: AspectRatio(
                              aspectRatio: 1,
                              child: Stack(
                                fit: StackFit.expand,
                                clipBehavior: Clip.none,
                                children: [
                                  halo,
                                  // Крупная — скруглена сильнее, чем в списках (у CoverImage свои 8)
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(20),
                                    child: PlayingCover(track: track, covers: covers, radius: 20),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      inset(RunWave(playing: playback.playing)),
                      const SizedBox(height: 12),
                      inset(
                        Row(
                          children: [
                            Expanded(
                              child: TrackChange(
                                track: track,
                                child: TrackTitles(track, size: 20, underSize: 14, weight: FontWeight.w700, lines: 2),
                              ),
                            ),
                            if (track != null) Heart(path: track.path, lists: lists, size: 26),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      SizedBox(height: 24, child: _Seek(playback: playback, always: true)),
                      inset(
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [_Time(playback: playback)],
                        ),
                      ),
                      const SizedBox(height: 8),
                      inset(
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [t.shuffle, t.previous, t.play, t.next, t.repeat],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );

/// Громкость на телефоне: карточка над значком, касание мимо закрывает.
void _volume(BuildContext context, Playback playback) {
  final box = context.findRenderObject()! as RenderBox;
  final screen = MediaQuery.sizeOf(context);
  final knob = box.localToGlobal(Offset.zero) & box.size;
  const wide = 56.0;
  const tall = 240.0;
  // «Налив»: кружок вытягивается вверх в капсулу, громкость наливается снизу; низ капсулы на месте значка — значок один, не два.
  final from = screen.height - (knob.center.dy + wide / 2);
  final left = (knob.center.dx - wide / 2).clamp(8.0, screen.width - wide - 8);
  showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Закрыть громкость',
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 480),
    pageBuilder: (context, a, _) {
      // Без перелёта: прыгало бы одно стекло, а содержимое стояло
      final grow = CurvedAnimation(
        parent: a,
        curve: const Interval(0, 0.55, curve: Curves.easeOutCubic),
      );
      final pour = CurvedAnimation(
        parent: a,
        curve: const Interval(0.3, 1, curve: Curves.easeOutBack),
        reverseCurve: const Interval(0.3, 1, curve: Curves.easeIn),
      );
      // Стекло прозрачностью не проявлять — мутнеет призраком; кружок сразу плотный
      final show = CurvedAnimation(parent: a, curve: const Interval(0, 0.05));
      final inside = CurvedAnimation(
        parent: a,
        curve: const Interval(0.25, 0.6, curve: Curves.easeOut),
      );
      final capsule = _VolumeCapsule(playback: playback, pour: pour);
      return AnimatedBuilder(
        animation: a,
        builder: (context, _) {
          final t = grow.value;
          // Мимо капли — закрыть; у самой капли запас, чтобы промах пальцем не закрывал.
          return Stack(
            children: [
              Positioned.fill(child: SwipeAway(onAway: () => Navigator.maybePop(context))),
              Positioned(
                left: left - 20,
                bottom: from - 20,
                child: SizedBox(width: wide + 40, height: wide + (tall - wide) * t + 40, child: const AbsorbPointer()),
              ),
              Positioned(
                left: left,
                bottom: from,
                child: Opacity(
                  opacity: show.value,
                  child: SizedBox(
                    width: wide,
                    height: wide + (tall - wide) * t,
                    child: Glass(
                      radius: wide / 2,
                      child: OverflowBox(
                        alignment: Alignment.bottomCenter,
                        minHeight: tall,
                        maxHeight: tall,
                        child: Opacity(opacity: inside.value, child: capsule),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      );
    },
  );
}

/// Капсула громкости: тянуть или нажать по всей высоте.
class _VolumeCapsule extends StatefulWidget {
  const _VolumeCapsule({required this.playback, required this.pour});

  final Playback playback;

  final Animation<double> pour;

  @override
  State<_VolumeCapsule> createState() => _VolumeCapsuleState();
}

class _VolumeCapsuleState extends State<_VolumeCapsule> {
  Playback get playback => widget.playback;

  bool _dragging = false;

  void _at(double y, double height) => playback.slider = (1 - y / height).clamp(0.0, 1.0);

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([playback.volume, widget.pour]),
      builder: (context, _) {
        final v = playback.slider;
        final p = widget.pour.value;
        return TweenAnimationBuilder<double>(
          tween: Tween(end: v),
          duration: _dragging ? Duration.zero : const Duration(milliseconds: 260),
          curve: Curves.easeOutCubic,
          builder: (context, v, _) => _body(context, tone, playback.slider, v, p),
        );
      },
    );
  }

  Widget _body(BuildContext context, Tone tone, double real, double v, double p) {
    final level = (v * p).clamp(0.0, 1.0);
    final shown = (v * p.clamp(0.0, 1.0) * 100).round();
    return Column(
      children: [
        const SizedBox(height: 14),
        Text(
          '$shown',
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: tone.fg,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        Expanded(
          child: Semantics(
            slider: true,
            label: 'Громкость',
            value: '$shown %',
            increasedValue: '${(shown + 5).clamp(0, 100)} %',
            decreasedValue: '${(shown - 5).clamp(0, 100)} %',
            onIncrease: () => playback.slider = (v + 0.05).clamp(0.0, 1.0),
            onDecrease: () => playback.slider = (v - 0.05).clamp(0.0, 1.0),
            child: LayoutBuilder(
              builder: (context, box) {
                const pad = 14.0;
                final run = box.maxHeight - 2 * pad;
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: (d) => _at(d.localPosition.dy - pad, run),
                  onVerticalDragStart: (d) {
                    setState(() => _dragging = true);
                    _at(d.localPosition.dy - pad, run);
                  },
                  onVerticalDragUpdate: (d) => _at(d.localPosition.dy - pad, run),
                  onVerticalDragEnd: (_) => setState(() => _dragging = false),
                  child: Stack(
                    alignment: Alignment.topCenter,
                    children: [
                      Positioned(
                        top: pad,
                        bottom: pad,
                        child: Container(
                          width: 8,
                          decoration: BoxDecoration(color: tone.hover, borderRadius: BorderRadius.circular(4)),
                          alignment: Alignment.bottomCenter,
                          child: FractionallySizedBox(
                            heightFactor: level,
                            child: Container(
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(4),
                                gradient: LinearGradient(
                                  begin: Alignment.bottomCenter,
                                  end: Alignment.topCenter,
                                  colors: tone.run,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        top: pad + run * (1 - level) - 10,
                        child: Container(
                          width: 20,
                          height: 20,
                          decoration: BoxDecoration(
                            color: tone.fg,
                            shape: BoxShape.circle,
                            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.35), blurRadius: 4)],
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
        Knob(
          glyph: glyphs.volume,
          state: real,
          tip: real == 0 ? 'Вернуть звук' : 'Без звука',
          onTap: playback.toggleMute,
        ),
        const SizedBox(height: 10),
      ],
    );
  }
}

/// Полоса места в треке; пока тянут — показывает, куда, а не где играет.
class _Seek extends StatefulWidget {
  const _Seek({required this.playback, this.always = false});

  final Playback playback;

  final bool always;

  @override
  State<_Seek> createState() => _SeekState();
}

class _SeekState extends State<_Seek> {
  double? _dragging;

  /// Движок шлёт место шагами по полсекунды; шарик идёт по своим часам от опоры, отметки подправляют её на пятую часть расхождения, больше секунды — встаёт сразу.
  final _since = Stopwatch();
  double _anchor = 0;
  bool _motion = true;
  bool _ticking = false;

  Playback get playback => widget.playback;

  double _estimate() => playback.playing ? _anchor + _since.elapsedMicroseconds / 1e6 : playback.position;

  void _reanchor() {
    _anchor = playback.position;
    _since
      ..reset()
      ..start();
  }

  void _moved() {
    final error = playback.position - _estimate();
    if (!playback.playing || error.abs() > 1) {
      _reanchor();
    } else {
      _anchor += error * 0.2;
    }
  }

  void _sync() {
    final run = playback.playing && !playback.held && !playback.outputLost && _motion;
    if (run == _ticking) return;
    _ticking = run;
    _reanchor();
  }

  @override
  void initState() {
    super.initState();
    playback.place.addListener(_moved);
    playback.addListener(_sync);
    _moved();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _motion = Tone.of(context).motion;
    _sync();
  }

  @override
  void dispose() {
    playback.place.removeListener(_moved);
    playback.removeListener(_sync);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<double>(
      valueListenable: playback.place,
      builder: (context, position, _) {
        final length = playback.current?.info.seconds ?? 0;
        final at = (_dragging ?? position).clamp(0.0, length > 0 ? length : 0.0);
        return LineSlider(
          value: at,
          max: length > 0 ? length : 1,
          thin: true,
          always: widget.always,
          height: double.infinity,
          wave: playback.playing && !playback.held && !playback.outputLost,
          wavePosition: length > 0
              ? () => ((_dragging ?? (_ticking ? _estimate() : playback.position)) / length).clamp(0.0, 1.0)
              : null,
          onChanged: length > 0 ? (v) => setState(() => _dragging = v) : null,
          onChangeEnd: (v) {
            setState(() => _dragging = null);
            playback.seek(v);
          },
          label: clock,
        );
      },
    );
  }
}

class _Time extends StatelessWidget {
  const _Time({required this.playback});

  final Playback playback;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    return ValueListenableBuilder<double>(
      valueListenable: playback.place,
      builder: (context, _, _) {
        final length = playback.current?.info.seconds ?? 0;
        final at = playback.position.clamp(0.0, length > 0 ? length : 0.0);
        final shown = switch (playback.clock) {
          Clock.left => '−${clock(length - at)}',
          Clock.passed => clock(at),
          Clock.both => '${clock(at)} / ${clock(length)}',
        };
        return InkWell(
          onTap: playback.nextClock,
          borderRadius: BorderRadius.circular(4),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            // В одну строку: «1:30 / 3:17» в 44 точки не влезало и переносилось
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 44),
              child: Text(
                shown,
                textAlign: TextAlign.right,
                maxLines: 1,
                softWrap: false,
                style: TextStyle(fontSize: 12, color: tone.mute, fontFeatures: const [FontFeature.tabularFigures()]),
              ),
            ),
          ),
        );
      },
    );
  }
}
