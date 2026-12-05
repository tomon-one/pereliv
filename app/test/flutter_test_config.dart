import 'dart:async';

import 'package:pereliv/shapes.dart';

/// Перед каждой проверкой — рисунки значков с диска (в приложении их грузит main).
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  Shapes.loadFiles();
  await testMain();
}
