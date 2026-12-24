/// A large file reaches the service packed.
///
/// The gateway takes 1 MB per request. Studio Posting's
/// Localizable.xcstrings was 1,068,271 bytes and `fl import` answered
/// "Request Entity Too Large"; the catalog was cut by hand to get in.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_localisation_cli/src/exceptions.dart';
import 'package:flutter_localisation_cli/src/management_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

/// The name and bytes of the one file in a multipart [request].
({String name, List<int> bytes}) _file(final http.Request request) {
  final String boundary =
      RegExp('boundary=(.+)').firstMatch(request.headers['content-type']!)![1]!;
  final List<int> body = request.bodyBytes;
  final String text = latin1.decode(body);
  final int header = text.indexOf('name="arb_file"');
  final String name =
      RegExp('filename="([^"]+)"').firstMatch(text.substring(header))![1]!;
  final int start = text.indexOf('\r\n\r\n', header) + 4;
  final int end = text.indexOf('\r\n--$boundary', start);
  return (name: name, bytes: body.sublist(start, end));
}

void main() {
  Future<({String name, List<int> bytes})> sent(final String content) async {
    late ({String name, List<int> bytes}) file;
    final MockClient mock = MockClient((final http.Request request) async {
      file = _file(request);
      return http.Response('{}', 200);
    });
    await ManagementClient(
            baseUrl: 'http://t', token: 'flk_live_x', httpClient: mock)
        .importArb(7, 3, null, content);
    return file;
  }

  test('a file over the threshold is gzipped under <name>.gz', () async {
    final String catalog = jsonEncode(<String, dynamic>{
      'sourceLanguage': 'en',
      'strings': <String, dynamic>{
        for (int i = 0; i < 20000; i++) 'Key number $i é': 'Value number $i',
      },
    });
    expect(utf8.encode(catalog).length, greaterThan(kPackUploadOver));

    final ({String name, List<int> bytes}) file = await sent(catalog);

    expect(file.name, 'Localizable.xcstrings.gz');
    expect(file.bytes.length, lessThan(kPackUploadOver));
    expect(utf8.decode(gzip.decode(file.bytes)), catalog);
  });

  test('a small file is sent as it is', () async {
    const String catalog = '{"sourceLanguage": "en", "strings": {}}';

    final ({String name, List<int> bytes}) file = await sent(catalog);

    expect(file.name, 'Localizable.xcstrings');
    expect(utf8.decode(file.bytes), catalog);
  });

  test('a refusal for size says what it is', () async {
    final MockClient mock = MockClient((final http.Request request) async =>
        http.Response('<html>413 Request Entity Too Large</html>', 413));
    expect(
      ManagementClient(
              baseUrl: 'http://t', token: 'flk_live_x', httpClient: mock)
          .importArb(7, 3, null, '{}'),
      throwsA(isA<ApiException>().having((final ApiException e) => e.message,
          'message', contains('too large for one request'))),
    );
  });
}
