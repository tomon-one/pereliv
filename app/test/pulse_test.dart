import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/kit.dart';

void main() {
  testWidgets('две волны делят один звуковой замер на кадр и отпускают таймер на паузе', (tester) async {
    var reads = 0;
    final old = Beat.source;
    Beat.source = () {
      reads++;
      return 0.5;
    };
    addTearDown(() => Beat.source = old);

    Widget sliders(bool playing) => MaterialApp(
      theme: ThemeData(extensions: [Tone.dark.copyWith(motion: true)]),
      home: Column(
        children: [
          for (var i = 0; i < 2; i++)
            LineSlider(value: 0.7, onChanged: (_) {}, wave: playing),
        ],
      ),
    );

    await tester.pumpWidget(sliders(true));
    expect(reads, 1);
    await tester.pump(const Duration(milliseconds: 60));
    expect(reads, 2);

    await tester.pumpWidget(sliders(false));
    await tester.pumpAndSettle();
    expect(Pulse.bar.running, isFalse);
    final before = reads;
    await tester.pump(const Duration(seconds: 1));
    expect(reads, before);
  });

  testWidgets('окно спрятано — тик стоит, показали — идёт снова', (tester) async {
    var ticks = 0;
    void tick() => ticks++;
    Pulse.bar.addListener(tick);
    await tester.pump(const Duration(seconds: 1));
    expect(ticks, greaterThan(10));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    ticks = 0;
    await tester.pump(const Duration(seconds: 1));
    expect(ticks, 0);
    expect(Pulse.bar.running, isFalse, reason: 'таймер не будит спрятанный плеер');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 1));
    expect(ticks, greaterThan(10));
    Pulse.bar.removeListener(tick);
  });
}
