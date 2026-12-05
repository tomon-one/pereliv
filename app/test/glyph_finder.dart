import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/glyphs.dart';
import 'package:pereliv/kit.dart';
import 'package:pereliv/shapes.dart';

/// Свой значок на экране: рисунок или кнопка с ним — у кнопки со своим
/// движением рисунок внутри не `GlyphIcon`.
Finder byGlyph(Glyph glyph) => find.byWidgetPredicate(
  (w) => (w is GlyphIcon && w.glyph == glyph) || (w is Knob && w.icon == glyph && motions.containsKey(glyph)),
);
