import 'dart:convert';

import 'package:flutter_localisation_cli/src/call_budget.dart';
import 'package:flutter_localisation_cli/src/exceptions.dart';
import 'package:flutter_localisation_cli/src/management_client.dart';
import 'package:flutter_localisation_cli/src/operations.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const Map<String, Map<String, String>> _texts = <String, Map<String, String>>{
  'en': <String, String>{'title': 'Title', 'done_body %@': 'Done %@'},
  'fr': <String, String>{'title': 'Titre', 'done_body %@': 'Fini %@'},
};

/// The service: the whole project, or with `?key=` only those rows. [old]
/// is a service that does not know the parameter.
({ManagementClient client, List<String> calls}) _service(
    {final bool old = false, final bool reuse = false}) {
  final List<String> calls = <String>[];
  final MockClient mock = MockClient((final http.Request req) async {
    calls.add('${req.method} ${req.url.path}'
        '${req.url.hasQuery ? '?${req.url.query}' : ''}');
    if (req.method != 'GET') {
      return http.Response(jsonEncode(<String, dynamic>{'status': 'ok'}), 200);
    }
    final List<String> wanted =
        old ? const <String>[] : req.url.queryParametersAll['key'] ?? const [];
    var id = 0;
    return http.Response(
        jsonEncode(<String, dynamic>{
          'id': 7,
          'name': 'P',
          'flavors': <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 3,
              'name': 'default',
              'languages': <Map<String, dynamic>>[
                for (final MapEntry<String, Map<String, String>> l
                    in _texts.entries)
                  <String, dynamic>{
                    'code': l.key,
                    'is_base_language': l.key == 'en',
                    'translations': <Map<String, dynamic>>[
                      for (final MapEntry<String, String> t in l.value.entries)
                        if (++id > 0 &&
                            (wanted.isEmpty || wanted.contains(t.key)))
                          <String, dynamic>{
                            'id': id,
                            'key': t.key,
                            'value': t.value
                          },
                    ],
                  },
              ],
            },
          ],
        }),
        200,
        headers: <String, String>{'content-type': 'application/json'});
  });
  return (
    client: ManagementClient(
        baseUrl: 'http://t',
        token: 'x',
        httpClient: mock,
        reuseProjectReads: reuse),
    calls: calls,
  );
}

Operations _ops(final ManagementClient c) =>
    Operations(c, 7, flavor: 'default', budget: CallBudget.disabled());

void main() {
  test('a command on one key reads only that key', () async {
    final ({List<String> calls, ManagementClient client}) s = _service();
    final OpResult r = await _ops(s.client).show('title');
    expect(r.message, contains('Titre'));
    expect(s.calls, <String>['GET /api/projects/7/?key=title']);
  });

  test('the key goes out encoded', () async {
    final ({List<String> calls, ManagementClient client}) s = _service();
    final OpResult r = await _ops(s.client).show('done_body %@');
    expect(r.message, contains('Fini %@'));
    expect(s.calls, <String>['GET /api/projects/7/?key=done_body+%25%40']);
  });

  test('a stem or an unknown name gets the whole project', () async {
    final ({List<String> calls, ManagementClient client}) s = _service();
    final OpResult r = await _ops(s.client).show('done_body');
    expect(r.message, contains('Fini %@'));
    expect(s.calls, <String>[
      'GET /api/projects/7/?key=done_body',
      'GET /api/projects/7/',
    ]);

    await expectLater(
        _ops(s.client).show('titl'),
        throwsA(isA<ResolveException>().having(
            (final ResolveException e) => e.message,
            'message',
            contains('Did you mean "title"?'))));
  });

  test('a service that ignores the parameter answers as before', () async {
    final ({List<String> calls, ManagementClient client}) s =
        _service(old: true);
    final OpResult r = await _ops(s.client).show('title');
    expect(r.message, contains('Titre'));
    expect(s.calls, hasLength(1));
  });

  test('edit and translate read the key before and after', () async {
    ({List<String> calls, ManagementClient client}) s = _service();
    OpResult r = await _ops(s.client).edit('title', 'fr', value: 'Le titre');
    expect(r.ok, isTrue, reason: r.message);
    expect(s.calls, <String>[
      'GET /api/projects/7/?key=title',
      'POST /api/update_translation/3/',
    ]);

    s = _service();
    r = await _ops(s.client).translate('title', all: true);
    expect(s.calls, <String>[
      'GET /api/projects/7/?key=title',
      'POST /api/ai_batch_translate/',
      'GET /api/projects/7/?key=title',
    ]);
  });

  test('a read of one key is never reused as the whole project', () async {
    final ({List<String> calls, ManagementClient client}) s =
        _service(reuse: true);
    final ProjectData some =
        await s.client.getProject(7, keys: <String>['title']);
    final ProjectData again =
        await s.client.getProject(7, keys: <String>['title']);
    final ProjectData whole = await s.client.getProject(7);
    expect(some.keysOf(flavorName: 'default'), <String>{'title'});
    expect(again.keysOf(flavorName: 'default'), <String>{'title'});
    expect(whole.keysOf(flavorName: 'default'), hasLength(2));
    expect(s.calls, <String>[
      'GET /api/projects/7/?key=title',
      'GET /api/projects/7/',
    ]);
    final ProjectData other =
        await s.client.getProject(7, keys: <String>['done_body %@']);
    expect(other.keysOf(flavorName: 'default'), <String>{'done_body %@'});
  });
}
