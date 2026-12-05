part of '../screen.dart';

/// Мини-вид: окно сжали — только то, чем управляют на ходу.
class _Mini extends StatelessWidget {
  const _Mini({required this.playback, required this.covers});

  final Playback playback;
  final Covers covers;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    // Поверх обложки — всегда тёмное затемнение: тона светлые в любой теме
    final onCover = Tone(
      bg: const Color(0xFF141518),
      raise: const Color(0xFF1C1D21),
      line: Colors.white.withValues(alpha: 0.15),
      hover: Colors.white.withValues(alpha: 0.10),
      press: Colors.white.withValues(alpha: 0.18),
      fg: Colors.white,
      mute: Colors.white.withValues(alpha: 0.72),
      faint: Colors.white.withValues(alpha: 0.45),
      bad: tone.bad,
      run: tone.run,
    );
    return ListenableBuilder(
      listenable: playback,
      builder: (context, _) {
        final track = playback.current;
        final wide = MediaQuery.sizeOf(context).width >= 400;
        final who = TrackTitles(track, size: 15, album: wide, color: Colors.white, underColor: onCover.mute);
        final t = transport(playback);
        final knobs = [t.shuffle, t.previous, t.play, t.next, t.repeat];
        return Stack(
          fit: StackFit.expand,
          children: [
            PlayingCover(track: track, covers: covers, radius: 0),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: [0.3, 1],
                  colors: [Color(0x00000000), Color(0xEB0A0A0C)],
                ),
              ),
            ),
            Positioned(
              left: 14,
              right: 14,
              bottom: 6,
              child: Theme(
                data: Theme.of(context).copyWith(extensions: [onCover]),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (wide)
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          Expanded(child: who),
                          const SizedBox(width: 8),
                          ...knobs,
                        ],
                      )
                    else ...[
                      who,
                      const SizedBox(height: 4),
                      Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: knobs),
                    ],
                    SizedBox(height: 20, child: _Seek(playback: playback)),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
