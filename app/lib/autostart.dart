import 'dart:convert';
import 'dart:io';

import 'install.dart' show appImagePath;
import 'memory.dart' show writeAtomic;

/// Автозапуск на ПК: включено = есть файл XDG в `~/.config/autostart` (убрали руками — тумблер это видит).

File autostartFile({Map<String, String>? environment}) {
  final env = environment ?? Platform.environment;
  final config = env['XDG_CONFIG_HOME'] ?? '';
  return File('${config.isEmpty ? '${env['HOME'] ?? ''}/.config' : config}/autostart/pereliv.desktop');
}

String get _program => appImagePath ?? Platform.resolvedExecutable;

/// Строка Exec: путь в кавычках, спецсимволы экранируются дважды (правило Exec, затем правило строки).
String _exec(String path) {
  final quoted = path.replaceAllMapped(RegExp(r'["`$\\]'), (m) => '\\${m[0]}').replaceAll('%', '%%');
  return '"${quoted.replaceAll('\\', '\\\\')}"';
}

String? _execPath(String content) {
  final line = content.split('\n').firstWhere((l) => l.startsWith('Exec='), orElse: () => '');
  if (!line.startsWith('Exec="') || !line.endsWith('"')) return null;
  final inner = line.substring(6, line.length - 1);
  return inner
      .replaceAll('\\\\', '\\')
      .replaceAllMapped(RegExp(r'\\(.)'), (m) => m[1]!)
      .replaceAll('%%', '%');
}

bool _switchedOff(String content) =>
    content.split('\n').any((l) => l.trim() == 'Hidden=true' || l.trim() == 'X-GNOME-Autostart-enabled=false');

String _entry(String program) =>
    '[Desktop Entry]\n'
    'Type=Application\n'
    'Name=Перелив\n'
    'Comment=Музыкальный плеер\n'
    'Exec=${_exec(program)}\n'
    'Icon=pereliv\n'
    'Terminal=false\n'
    'X-GNOME-Autostart-enabled=true\n';

bool startsWithSystem({File? file}) {
  final f = file ?? autostartFile();
  try {
    return f.existsSync() && !_switchedOff(f.readAsStringSync());
  } on FileSystemException {
    return false;
  }
}

String? setStartWithSystem(bool on, {File? file, String? program}) {
  final f = file ?? autostartFile();
  try {
    if (on) {
      f.parent.createSync(recursive: true);
      writeAtomic(f, utf8.encode(_entry(program ?? _program)));
    } else if (f.existsSync()) {
      f.deleteSync();
    }
    return null;
  } on FileSystemException catch (e) {
    return 'Автозапуск не ${on ? 'включился' : 'выключился'}: ${e.osError?.message ?? e.message}';
  }
}

/// Путь к плееру пропал (AppImage обновилась) — переписать, иначе вход не запустит ничего; цел, пусть чужой, — не трогать.
void refreshAutostart({File? file, String? program}) {
  final f = file ?? autostartFile();
  if (!f.existsSync()) return;
  final want = _entry(program ?? _program);
  try {
    final have = f.readAsStringSync();
    if (have == want || _switchedOff(have)) return;
    final was = _execPath(have);
    if (was != null && File(was).existsSync()) return;
    writeAtomic(f, utf8.encode(want));
  } on FileSystemException {
    // Не переписался — тумблер в настройках покажет, что включено; путь старый
  }
}
