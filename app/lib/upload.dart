import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;

import 'catalog.dart';

enum CoverHost {
  litterbox('Litterbox'),

  imgur('Imgur'),
  catbox('Catbox'),
  zeroX0('0x0.st');

  const CoverHost(this.label);

  final String label;

  Duration? get lifetime => this == litterbox ? const Duration(hours: 72) : null;

  String get imageHost => switch (this) {
    litterbox => 'litter.catbox.moe',
    catbox => 'files.catbox.moe',
    imgur => 'i.imgur.com',
    zeroX0 => '0x0.st',
  };

  Uri get endpoint => switch (this) {
    litterbox => Uri.https('litterbox.catbox.moe', '/resources/internals/api.php'),
    imgur => Uri.https('api.imgur.com', '/3/image'),
    catbox => Uri.https('catbox.moe', '/user/api.php'),
    zeroX0 => Uri.https('0x0.st', '/'),
  };
}

/// Проверяет, что по выданному адресу сервис отдаёт тот же JPEG.
Future<bool> verifyCover(String url, Uint8List jpeg, CoverHost host) async {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.scheme != 'https' || uri.host != host.imageHost || uri.port != 443 ||
      uri.userInfo.isNotEmpty) return false;
  return listEquals(jpeg, await fetchBytes(uri, maxBytes: jpeg.length, followRedirects: false));
}

/// Положить JPEG в хранилище [host]; ссылка или null. [endpoint] подменяется в проверках.
Future<String?> uploadCover(Uint8List jpeg, CoverHost host, {String? imgurKey, Uri? endpoint}) async {
  if (!Net.on) return null;
  if (host == CoverHost.imgur && (imgurKey == null || imgurKey.trim().isEmpty)) return null;
  final fields = switch (host) {
    CoverHost.litterbox => {'reqtype': 'fileupload', 'time': '72h'},
    CoverHost.catbox => {'reqtype': 'fileupload'},
    CoverHost.imgur => {'type': 'file'},
    CoverHost.zeroX0 => <String, String>{},
  };
  final fileField = switch (host) {
    CoverHost.litterbox || CoverHost.catbox => 'fileToUpload',
    CoverHost.imgur => 'image',
    CoverHost.zeroX0 => 'file',
  };
  final boundary = 'pereliv${Random().nextInt(1 << 32).toRadixString(16)}${DateTime.now().microsecondsSinceEpoch}';
  final body = BytesBuilder(copy: false);
  void line(String s) => body.add(utf8.encode('$s\r\n'));
  fields.forEach((name, value) {
    line('--$boundary');
    line('Content-Disposition: form-data; name="$name"');
    line('');
    line(value);
  });
  line('--$boundary');
  line('Content-Disposition: form-data; name="$fileField"; filename="cover.jpg"');
  line('Content-Type: image/jpeg');
  line('');
  body.add(jpeg);
  line('');
  line('--$boundary--');

  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..userAgent = 'Pereliv (music player)';
  try {
    final request = await client.postUrl(endpoint ?? host.endpoint).timeout(const Duration(seconds: 15));
    request.headers.contentType = ContentType('multipart', 'form-data', parameters: {'boundary': boundary});
    if (host == CoverHost.imgur) request.headers.set('Authorization', 'Client-ID ${imgurKey!.trim()}');
    request.add(body.takeBytes());
    final response = await request.close().timeout(const Duration(seconds: 30));
    if (response.statusCode != 200) return null;
    // Хранилище прислало заголовок и замолчало — тело тоже ждёт не дольше срока. Ответ — ссылка:
    // больше предела читать незачем, огромное тело заняло бы память на свой размер
    final got = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 30))) {
      got.add(chunk);
      if (got.length > _answerMost) return null;
    }
    final text = utf8.decode(got.takeBytes(), allowMalformed: true).trim();
    final link = host == CoverHost.imgur ? (((jsonDecode(text) as Map)['data'] as Map?)?['link'] as String?) : text;
    // Только ссылка, и только https (в проверках — местный http)
    // Пробел, перевод строки, управляющие знаки — уже не одна ссылка; адрес без сервера — тоже
    if (link == null || link.isEmpty || RegExp(r'[\s\x00-\x1f\x7f]').hasMatch(link)) return null;
    final uri = Uri.tryParse(link);
    if (uri == null || uri.host.isEmpty || !(uri.scheme == 'https' || (endpoint != null && uri.scheme == 'http'))) {
      return null;
    }
    return link;
  } on Object {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// Ответ хранилища — ссылка или короткий JSON с ней.
const _answerMost = 64 << 10;

String maskKey(String key) {
  final k = key.trim();
  if (k.isEmpty) return '';
  return '••••${k.substring(max(0, k.length - 4))}';
}
