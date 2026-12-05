import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/kit.dart';
import 'package:pereliv/windows.dart';

void main() {
  Future<BuildContext> open(WidgetTester tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(extensions: [Tone.dark.copyWith(blur: true)]),
        home: Builder(
          builder: (c) {
            context = c;
            return const SizedBox.expand();
          },
        ),
      ),
    );
    return context;
  }

  testWidgets('меню ПК: на стекле, в экране, стрелки и Enter выбирают, подпись не выбрать', (tester) async {
    final context = await open(tester);
    String? picked = 'ничего';
    glassMenu<String>(
      context,
      at: const Offset(790, 590),
      items: [(null, const Text('подпись')), ('a', const Text('первое')), ('b', const Text('второе'))],
    ).then((v) => picked = v);
    await tester.pumpAndSettle();
    expect(find.ancestor(of: find.text('первое'), matching: find.byType(Glass)), findsOneWidget);
    final box = tester.getRect(find.byType(Glass));
    expect(box.right, lessThanOrEqualTo(800 - 8), reason: 'у правого края — влево от точки');
    expect(box.bottom, lessThanOrEqualTo(600 - 8), reason: 'у нижнего края — вверх');
    await tester.tap(find.text('подпись'));
    await tester.pumpAndSettle();
    expect(find.text('первое'), findsOneWidget, reason: 'подпись меню не закрывает');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(picked, 'b');
  });

  testWidgets('Esc и щелчок мимо закрывают меню без выбора', (tester) async {
    final context = await open(tester);
    String? picked = 'ничего';
    glassMenu<String>(context, at: const Offset(10, 10), items: [('a', const Text('первое'))]).then((v) => picked = v);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(picked, isNull);
    glassMenu<String>(context, at: const Offset(10, 10), items: [('a', const Text('первое'))]).then((v) => picked = v);
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(600, 500));
    await tester.pumpAndSettle();
    expect(find.text('первое'), findsNothing);
  });
}
