import 'dart:async';
import 'dart:io' show Platform, Process;

import 'package:dbus/dbus.dart';
import 'package:flutter/foundation.dart';
import 'package:file_selector/file_selector.dart' as fs;
import 'package:url_launcher/url_launcher.dart' as ul;

import 'engine.dart' show readCoverFile;
import 'install.dart' show childEnvironment;
import 'journal.dart' show trouble;

/// Открыть снаружи: Linux — `xdg-open` (без GTK-модуля), иначе url_launcher.
/// [token] — жетон активации Wayland: открытое окно встанет поверх плеера.
Future<bool> openOutside(Uri what, {String token = ''}) async {
  if (!Platform.isLinux) return ul.launchUrl(what, mode: ul.LaunchMode.externalApplication);
  try {
    var env = childEnvironment;
    if (token.isNotEmpty) env = {...(env ?? Platform.environment), 'XDG_ACTIVATION_TOKEN': token};
    final run = await Process.run(
      'xdg-open',
      [what.isScheme('file') ? what.toFilePath() : what.toString()],
      environment: env,
      includeParentEnvironment: env == null,
    );
    return run.exitCode == 0;
  } on Object {
    return false;
  }
}

Future<({String path, Uint8List bytes})?> chooseCover() async {
  const pictures = {'Картинки': ['*.jpg', '*.jpeg', '*.png', '*.webp']};
  final path = await chooseFile(title: 'Обложка', kinds: pictures);
  if (path == null) return null;
  return (path: path, bytes: await readCoverFile(path));
}

Future<String?> chooseFile({required String title, Map<String, List<String>>? kinds}) async {
  if (Platform.isLinux) {
    return _ask('OpenFile', title, {if (kinds != null && kinds.isNotEmpty) 'filters': _filters(kinds)});
  }
  final file = await fs.openFile(
    acceptedTypeGroups: [
      for (final MapEntry(key: label, value: patterns) in (kinds ?? const <String, List<String>>{}).entries)
        fs.XTypeGroup(label: label, extensions: [for (final p in patterns) p.replaceFirst('*.', '')]),
    ],
  );
  return file?.path;
}

Future<String?> chooseSave(String name) async => Platform.isLinux
    ? _ask('SaveFile', 'Сохранить', {'current_name': DBusString(name)})
    : (await fs.getSaveLocation(suggestedName: name))?.path;

DBusValue _filters(Map<String, List<String>> kinds) => DBusArray(DBusSignature('(sa(us))'), [
  for (final MapEntry(key: name, value: patterns) in kinds.entries)
    DBusStruct([
      DBusString(name),
      DBusArray(DBusSignature('(us)'), [
        for (final p in patterns) DBusStruct([const DBusUint32(0), DBusString(p)]),
      ]),
    ]),
]);

var _serial = 0;

/// Через портал `org.freedesktop.portal.FileChooser`: работает и без GTK-модулей.
Future<String?> _ask(String method, String title, Map<String, DBusValue> options) async {
  final client = DBusClient.session();
  try {
    // Ответ приходит сигналом Response на пути запроса: подписаться до вызова
    final answers = DBusSignalStream(
      client,
      interface: 'org.freedesktop.portal.Request',
      name: 'Response',
      pathNamespace: DBusObjectPath('/org/freedesktop/portal/desktop/request'),
    );
    final waiting = <DBusSignal>[];
    final got = Completer<DBusSignal>();
    DBusObjectPath? handle;
    final sub = answers.listen((s) {
      if (handle == null) {
        waiting.add(s);
      } else if (s.path == handle && !got.isCompleted) {
        got.complete(s);
      }
    });
    try {
      final reply = await client.callMethod(
        destination: 'org.freedesktop.portal.Desktop',
        path: DBusObjectPath('/org/freedesktop/portal/desktop'),
        interface: 'org.freedesktop.portal.FileChooser',
        name: method,
        values: [
          const DBusString(''),
          DBusString(title),
          DBusDict.stringVariant({'handle_token': DBusString('pereliv${_serial++}'), 'modal': const DBusBoolean(true), ...options}),
        ],
        replySignature: DBusSignature('o'),
      );
      handle = reply.returnValues.first.asObjectPath();
      for (final s in waiting) {
        if (s.path == handle && !got.isCompleted) got.complete(s);
      }
      final answer = await got.future;
      if (answer.values[0].asUint32() != 0) return null;
      final uris = answer.values[1].asStringVariantDict()['uris']?.asStringArray().toList() ?? const [];
      return uris.isEmpty ? null : Uri.parse(uris.first).toFilePath();
    } finally {
      await sub.cancel();
    }
  } on Object {
    // Не отказ человека, а нет портала или шины — иначе окно просто молчит
    trouble('Окно выбора файла не открылось: нужен xdg-desktop-portal', asked: true);
    return null;
  } finally {
    unawaited(client.close());
  }
}

/// Светлое или тёмное оформление стола из портала (org.freedesktop.appearance color-scheme): сборка без GTK
/// отдаёт Flutter всегда «светлое», и тема «Система» в GNOME и KDE с тёмным столом была светлой.
/// null — портал не ответил или предпочтения нет: решает Flutter.
final systemDark = ValueNotifier<bool?>(null);

Future<void> followColorScheme() async {
  if (!Platform.isLinux) return;
  final client = DBusClient.session();
  bool? of(DBusValue value) {
    var v = value;
    while (v is DBusVariant) {
      v = v.value;
    }
    return switch (v) {
      DBusUint32(value: 1) => true,
      DBusUint32(value: 2) => false,
      _ => null,
    };
  }

  try {
    DBusSignalStream(
      client,
      interface: 'org.freedesktop.portal.Settings',
      name: 'SettingChanged',
      path: DBusObjectPath('/org/freedesktop/portal/desktop'),
    ).listen((s) {
      if (s.values.length == 3 &&
          s.values[0] == const DBusString('org.freedesktop.appearance') &&
          s.values[1] == const DBusString('color-scheme')) {
        systemDark.value = of(s.values[2]);
      }
    });
    final reply = await client
        .callMethod(
          destination: 'org.freedesktop.portal.Desktop',
          path: DBusObjectPath('/org/freedesktop/portal/desktop'),
          interface: 'org.freedesktop.portal.Settings',
          name: 'ReadOne',
          values: const [DBusString('org.freedesktop.appearance'), DBusString('color-scheme')],
        )
        .timeout(const Duration(seconds: 2));
    systemDark.value = of(reply.returnValues.first);
  } on Object {
    // Портала нет — решает Flutter
  }
}
