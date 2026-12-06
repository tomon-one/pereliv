import 'dart:io' show Platform;

/// Версия — по `docs/versions.md`; цифры и номер сборки есть и в `pubspec.yaml` (их сверяет проверка).
const appStage = 'pr';
const appRelease = 'Искра';
const appNumber = '0.1.0';
const appBuild = 4;

const appVersion = '$appStage-$appRelease.$appNumber';

/// Название по языку системы: русский — «Перелив», иначе «Pereliv» (плеер пока только по-русски).
String appTitleFor(String locale) => locale.toLowerCase().startsWith('ru') ? 'Перелив' : 'Pereliv';

final appTitle = appTitleFor(Platform.localeName);
