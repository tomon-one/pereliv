import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/install.dart';
import 'package:pereliv/update.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('pereliv-install-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('скачать: сверено — готово; отпечаток, размер, лишние байты — отказ без огрызка', () async {
    final body = Uint8List.fromList(List.generate(5000, (i) => i % 251));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var send = body;
    var honest = false;
    server.listen((r) {
      if (honest) r.response.contentLength = send.length;
      r.response.add(send);
      r.response.close();
    });
    News news({int? size, String? hash}) => News(
      version: 'b-Капля.0.1.2',
      url: 'http://127.0.0.1:${server.port}/f',
      size: size ?? body.length,
      sha256: hash ?? sha256.convert(body).toString(),
    );
    Future<File?> fetch(News n) => fetchBuild(n, dir, named: 'x', trusted: (_) => true);

    final got = await fetch(news());
    expect(got!.readAsBytesSync(), body);
    expect(await fetch(news(hash: '00' * 32)), isNull);
    expect(await fetch(news(size: 4000)), isNull);
    send = Uint8List.fromList([...body, 1, 2, 3]);
    expect(await fetch(news()), isNull);
    expect(dir.listSync().map((e) => e.uri.pathSegments.last), ['x']);
    // Сборка другого размера с честной длиной — «скачалось не то», а не «проверьте связь»
    honest = true;
    var wrong = false;
    expect(await fetchBuild(news(), dir, named: 'x', trusted: (_) => true, onWrong: () => wrong = true), isNull);
    expect(wrong, isTrue);
    honest = false;
    // Чужой адрес — даже не спрашивается
    expect(await fetchBuild(news(), dir, named: 'y'), isNull);
    await server.close(force: true);
  });

  test('AppImage: распознаётся по заголовку; встаёт на место, прежняя — в .старое и убирается при запуске', () {
    final image = File('${dir.path}/Pereliv.AppImage')
      ..writeAsBytesSync([0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, 0, 0x41, 0x49, 2]);
    final fresh = File('${dir.path}/new')..writeAsBytesSync([0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, 0, 0x41, 0x49, 2, 9]);
    expect(looksLikeAppImage(image), isTrue);
    expect(looksLikeAppImage(File('${dir.path}/nothing')), isFalse);
    expect(looksLikeAppImage(File('${dir.path}/zip')..writeAsStringSync('PK\x03\x04 zip')), isFalse);
    expect(swapAppImage(fresh, image), Swapped.done);
    expect(image.lengthSync(), 12);
    // Прежняя — та же, что была (второй ссылкой, без промежутка без образа)
    expect(File('${image.path}$oldMark').lengthSync(), 11);
    sweepAfterUpdate(image);
    expect(File('${image.path}$oldMark').existsSync(), isFalse);
    // Новой нет — прежняя возвращается на место
    expect(swapAppImage(File('${dir.path}/пропала'), image), Swapped.back);
    expect(image.existsSync(), isTrue);
  });

  test('перезапуск: без путей распаковки этой AppImage и её жетона', () {
    final env = restartEnvironment({
      'APPIMAGE': '/a/P.AppImage',
      'APPDIR': '/tmp/.mount_P123',
      'XDG_ACTIVATION_TOKEN': 't',
      'LD_LIBRARY_PATH': '/tmp/.mount_P123/lib:/usr/local/lib',
      'HOME': '/home/u',
    });
    expect(env, {'LD_LIBRARY_PATH': '/usr/local/lib', 'HOME': '/home/u'});
  });

  test('проба записи за собой убирает', () {
    expect(whyCannotWriteIn(dir), isNull);
    expect(dir.listSync(), isEmpty);
    expect(whyCannotWriteIn(Directory('${dir.path}/нет')), isNotNull);
  });

  test('перезапуск: новая не поднялась — прежняя на место и запущена с пометкой; поднялась — прежнюю не трогает', () {
    final image = File('${dir.path}/P.AppImage');
    final old = File('${image.path}$oldMark');
    final mark = File('${dir.path}/запущена');
    void put(File f, String body) {
      f.writeAsStringSync('#!/bin/sh\n$body\n');
      Process.runSync('chmod', ['755', f.path]);
    }

    put(image, 'exit 126');
    put(old, 'echo "прежняя \$PERELIV_UPDATE_BACK" > "${mark.path}"');
    Process.runSync('/bin/sh', ['-c', restartScript(10, wait: 1), 'x', '999999', image.path]);
    expect(mark.readAsStringSync().trim(), 'прежняя 1');
    expect(old.existsSync(), isFalse);

    mark.deleteSync();
    put(image, 'echo новая > "${mark.path}"; sleep 2');
    put(old, 'echo прежняя > "${mark.path}"');
    Process.runSync('/bin/sh', ['-c', restartScript(10, wait: 1), 'x', '999999', image.path]);
    expect(mark.readAsStringSync().trim(), 'новая');
    expect(old.existsSync(), isTrue);
  });

  test('AppImage свой, только когда плеер внутри его APPDIR: унаследованный от чужого — не свой', () {
    final env = {'APPIMAGE': '/a/Other.AppImage', 'APPDIR': '/tmp/.mount_Oth1'};
    expect(appImageOf(env, '/tmp/.mount_Oth1/usr/bin/pereliv'), '/a/Other.AppImage');
    expect(appImageOf(env, '/home/u/.local/opt/pereliv/pereliv'), isNull);
    expect(appImageOf({'APPIMAGE': '/a/P.AppImage'}, '/x/pereliv'), isNull);
    expect(appImageOf(const {}, '/x/pereliv'), isNull);
  });

  test('установка целиком: AppImage встаёт; не AppImage, чужой отпечаток — «не то»; папка только для чтения — не «нет места»', () async {
    final good = Uint8List.fromList([0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, 0, 0x41, 0x49, 2, ...List.filled(500, 7)]);
    final zip = Uint8List.fromList([0x50, 0x4b, 3, 4, ...List.filled(500, 7)]);
    var send = good;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) => r.response
      ..add(send)
      ..close());
    News news(Uint8List body, {String? hash}) => News(
      version: 'b-Капля.0.1.2',
      url: 'http://127.0.0.1:${server.port}/f',
      size: body.length,
      sha256: hash ?? sha256.convert(body).toString(),
    );
    final image = File('${dir.path}/P.AppImage')..writeAsBytesSync([0x7f, 0x45, 0x4c, 0x46, 1]);
    Future<Installed> put(News n) => installAppImage(n, image, trusted: (_) => true);
    putHereThisRun = false;

    send = zip;
    expect(await put(news(zip)), Installed.wrong);
    expect(image.lengthSync(), 5);
    send = good;
    expect(await put(news(good, hash: '00' * 32)), Installed.wrong);
    expect(await put(news(good)), Installed.ready);
    expect(image.readAsBytesSync(), good);
    expect(image.statSync().mode & 0x40, isNonZero);
    putHereThisRun = false;

    final shut = Directory('${dir.path}/закрыто')..createSync();
    final inside = File('${shut.path}/P.AppImage')..writeAsBytesSync([1]);
    Process.runSync('chmod', ['555', shut.path]);
    addTearDown(() => Process.runSync('chmod', ['755', shut.path]));
    expect(await installAppImage(news(good), inside, trusted: (_) => true), Installed.readOnly);
    await server.close(force: true);
  });
}
