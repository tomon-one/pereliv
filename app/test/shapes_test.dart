import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/shapes.dart';

const _head = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2">';

Shape _parse(String body) => Shape.parse('$_head$body</svg>', 'проба.svg');

void _near(Rect a, Rect b) {
  for (final (x, y) in [(a.left, b.left), (a.top, b.top), (a.right, b.right), (a.bottom, b.bottom)]) {
    expect(x, closeTo(y, 0.05));
  }
}

void main() {
  test('у каждого значка есть файл, и он читается; лишних файлов нет', () {
    final files = Directory('assets/glyphs').listSync().map((f) => f.path).toSet();
    expect(files, {for (final g in Glyph.values) g.file});
    for (final g in Glyph.values) {
      expect(Shapes.of(g).parts, isNotEmpty);
    }
  });

  test('контуры: дуги, относительные команды, слитные числа и флаги, круг и скруглённый прямоугольник', () {
    // Полукруг дугой, флаги слитно: «01»
    _near(_parse('<path d="M4 12 A8 8 0 01 20 12"/>').parts.single.path.getBounds(), const Rect.fromLTRB(4, 4, 20, 12));
    // Относительные, без букв после M — линии, числа слитно «-2-2»
    _near(_parse('<path d="m2 2 4 0 0 4h-2v-2l-2-2z"/>').parts.single.path.getBounds(), const Rect.fromLTRB(2, 2, 6, 6));
    _near(_parse('<circle cx="12" cy="12" r="5"/>').parts.single.path.getBounds(), const Rect.fromLTRB(7, 7, 17, 17));
    final rect = _parse('<rect x="4" y="6" width="16" height="10" rx="3"/>').parts.single;
    _near(rect.path.getBounds(), const Rect.fromLTRB(4, 6, 20, 16));
    expect(rect.path.contains(const Offset(4.3, 6.3)), isFalse, reason: 'угол скруглён');
    // Заливка и толщина: из корня, атрибутов и style
    final [a, b] = _parse('<path d="M1 1 L2 2"/><path style="fill:currentColor;stroke:none" d="M1 1 L2 2 L1 2 Z"/>').parts;
    expect((a.fill, a.stroke), (false, 2.0));
    expect((b.fill, b.stroke), (true, 0.0));
  });

  test('перетекание: одинаково устроенные части — посередине; разные — ошибка', () {
    final [from, to, other] = _parse(
      '<path d="M0 0 L10 0 L10 10 Z"/><path d="M10 10 L20 10 L20 20 Z"/><path d="M0 0 L5 5"/>',
    ).parts;
    _near(Part.lerp(from, to, 0.5).getBounds(), const Rect.fromLTRB(5, 5, 15, 15));
    expect(() => Part.lerp(from, other, 0.5), throwsStateError);
  });

  test('чужое — явная ошибка с именем файла, не пустой значок', () {
    Matcher bad(String why) => throwsA(isA<FormatException>().having((e) => e.message, 'message', allOf(contains('проба.svg'), contains(why))));
    expect(() => _parse('<g transform="translate(1 1)"><path d="M1 1 L2 2"/></g>'), bad('transform'));
    expect(() => Shape.parse('<svg viewBox="0 0 48 48"><path d="M1 1 L2 2"/></svg>', 'проба.svg'), bad('24×24'));
    expect(() => _parse('<ellipse cx="1" cy="1" rx="1" ry="1"/>'), bad('ellipse'));
    expect(() => _parse('<path d="L1 1"/>'), bad('M'));
    expect(() => _parse('<path d="M1 1 A1 1 0 2 0 3 3"/>'), bad('флаг'));
    expect(() => _parse(''), bad('пустой'));
  });
}
