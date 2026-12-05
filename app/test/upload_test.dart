import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pereliv/upload.dart';

/// Поддельное хранилище на этой машине: запоминает запрос, отвечает [reply].
Future<(HttpServer, List<(HttpHeaders, String)>)> _fake(String Function(HttpRequest) reply, {int status = 200}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final seen = <(HttpHeaders, String)>[];
  server.listen((request) async {
    final body = latin1.decode(await request.fold<List<int>>([], (a, b) => a..addAll(b)));
    seen.add((request.headers, body));
    request.response
      ..statusCode = status
      ..write(reply(request));
    await request.response.close();
  });
  return (server, seen);
}

void main() {
  final jpeg = Uint8List.fromList([0xFF, 0xD8, 1, 2, 3, 0xFF, 0xD9]);

  test('Litterbox: поля и файл в форме, ответ — ссылка', () async {
    final (server, seen) = await _fake((_) => 'https://litter.catbox.moe/abc.jpg\n');
    addTearDown(server.close);
    final url = await uploadCover(jpeg, CoverHost.litterbox, endpoint: Uri.http('127.0.0.1:${server.port}', '/'));
    expect(url, 'https://litter.catbox.moe/abc.jpg');
    final body = seen.single.$2;
    expect(body, contains('name="reqtype"\r\n\r\nfileupload'));
    expect(body, contains('name="time"\r\n\r\n72h'));
    expect(body, contains('name="fileToUpload"; filename="cover.jpg"'));
    expect(body, contains(latin1.decode(jpeg)));
  });

  test('Imgur: ключ в заголовке, ссылка из JSON; без ключа — даже не пробует', () async {
    final (server, seen) = await _fake(
      (_) => jsonEncode({
        'data': {'link': 'https://i.imgur.com/x.jpg'},
      }),
    );
    addTearDown(server.close);
    final endpoint = Uri.http('127.0.0.1:${server.port}', '/');
    expect(await uploadCover(jpeg, CoverHost.imgur, endpoint: endpoint), isNull);
    expect(seen, isEmpty);
    expect(
      await uploadCover(jpeg, CoverHost.imgur, imgurKey: ' abc123 ', endpoint: endpoint),
      'https://i.imgur.com/x.jpg',
    );
    expect(seen.single.$1.value('authorization'), 'Client-ID abc123');
  });

  test('отказ, мусор вместо ссылки, нет сети — null', () async {
    final (bad, _) = await _fake((_) => 'нельзя', status: 500);
    final (junk, _) = await _fake((_) => '<html>ошибка</html>');
    addTearDown(bad.close);
    addTearDown(junk.close);
    expect(await uploadCover(jpeg, CoverHost.catbox, endpoint: Uri.http('127.0.0.1:${bad.port}', '/')), isNull);
    expect(await uploadCover(jpeg, CoverHost.zeroX0, endpoint: Uri.http('127.0.0.1:${junk.port}', '/')), isNull);
    expect(await uploadCover(jpeg, CoverHost.catbox, endpoint: Uri.http('127.0.0.1:1', '/')), isNull);
    // Две строки вместо ссылки и огромное тело — тоже null
    final (two, _) = await _fake((_) => 'https://a.example/x.jpg\nhttps://b.example/y.jpg');
    final (huge, _) = await _fake((_) => 'https://a.example/${'x' * 200000}.jpg');
    addTearDown(two.close);
    addTearDown(huge.close);
    expect(await uploadCover(jpeg, CoverHost.catbox, endpoint: Uri.http('127.0.0.1:${two.port}', '/')), isNull);
    expect(await uploadCover(jpeg, CoverHost.catbox, endpoint: Uri.http('127.0.0.1:${huge.port}', '/')), isNull);
  });

  test('ключ виден только хвостом', () {
    expect(maskKey('0123456789abcdef'), '••••cdef');
    expect(maskKey('ab'), '••••ab');
    expect(maskKey('  '), '');
  });
}
