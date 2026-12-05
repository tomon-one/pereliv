import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/kit.dart';

void main() {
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
