import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/autostart.dart';

void main() {
  test('автозапуск: файл сеанса с путём в кавычках; путь сменился — переписан; выключили — убран', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-autostart-');
    addTearDown(() => dir.deleteSync(recursive: true));
    expect(autostartFile(environment: {'HOME': '/дом'}).path, '/дом/.config/autostart/pereliv.desktop');
    expect(autostartFile(environment: {'XDG_CONFIG_HOME': '/конф'}).path, '/конф/autostart/pereliv.desktop');

    final file = File('${dir.path}/autostart/pereliv.desktop');
    expect(startsWithSystem(file: file), isFalse);
    // Обновление при запуске не включает выключенное
    refreshAutostart(file: file, program: '/опт/Перелив.AppImage');
    expect(file.existsSync(), isFalse);

    expect(setStartWithSystem(true, file: file, program: r'/опт/Перелив $1.AppImage'), isNull);
    expect(startsWithSystem(file: file), isTrue);
    expect(file.readAsStringSync(), contains(r'Exec="/опт/Перелив \\$1.AppImage"'));
    expect(file.readAsStringSync(), startsWith('[Desktop Entry]\nType=Application\n'));

    refreshAutostart(file: file, program: '/опт/Перелив-новый.AppImage');
    expect(file.readAsStringSync(), contains('Exec="/опт/Перелив-новый.AppImage"'));

    expect(setStartWithSystem(false, file: file), isNull);
    expect(file.existsSync(), isFalse);

    // Писать некуда — причина, а не падение
    Process.runSync('chmod', ['555', '${dir.path}/autostart']);
    addTearDown(() => Process.runSync('chmod', ['755', '${dir.path}/autostart']));
    expect(setStartWithSystem(true, file: file, program: '/x'), startsWith('Автозапуск не включился'));
  });

  test('автозапуск: % и косая как в desktop-файле; выключенное системой и чужая живая копия не трогаются', () {
    final dir = Directory.systemTemp.createTempSync('pereliv-autostart-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/autostart/pereliv.desktop');
    expect(setStartWithSystem(true, file: file, program: r'/опт/100% \"q".AppImage'), isNull);
    // Путь /опт/100% \"q".AppImage: % → %%, \ и " с косой по правилу Exec, каждая косая в файле — вдвое
    expect(file.readAsStringSync(), contains(r'Exec="/опт/100%% \\\\\\"q\\".AppImage"'));

    // Отключили средствами системы — не включается обратно и не показан включённым
    final off = File('${dir.path}/off.desktop')..writeAsStringSync('${file.readAsStringSync()}Hidden=true\n');
    expect(startsWithSystem(file: off), isFalse);
    final before = off.readAsStringSync();
    refreshAutostart(file: off, program: '/другой/путь');
    expect(off.readAsStringSync(), before);

    // Прежний путь жив (другая копия, флешка) — не переводится на эту
    final other = File('${dir.path}/другая.AppImage')..writeAsStringSync('x');
    final mine = File('${dir.path}/mine.desktop');
    expect(setStartWithSystem(true, file: mine, program: other.path), isNull);
    refreshAutostart(file: mine, program: '/эта/копия');
    expect(mine.readAsStringSync(), contains(other.path));
    // Прежнего пути уже нет — переписан
    other.deleteSync();
    refreshAutostart(file: mine, program: '/эта/копия');
    expect(mine.readAsStringSync(), contains('Exec="/эта/копия"'));
  });
}
