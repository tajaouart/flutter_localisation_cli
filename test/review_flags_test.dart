// The service leaves some answers for a person (a text made only of
// placeholders it kept in the source's order, an answer equal to its source)
// with needs_review and a review_reason. The CLI read neither, so a customer
// saw nothing of them.
import 'dart:convert';

import 'package:flutter_localisation_cli/src/call_budget.dart';
import 'package:flutter_localisation_cli/src/management_client.dart';
import 'package:flutter_localisation_cli/src/operations.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const String kReason =
    'Returned unchanged. French usually puts the type before the finish.';

Map<String, dynamic> _row(final int id, final String key, final String value,
        {final bool review = false,
        final bool outdated = false,
        final String reason = ''}) =>
    <String, dynamic>{
      'id': id,
      'key': key,
      'value': value,
      'needs_review': review,
      'is_outdated': outdated,
      'review_reason': reason,
    };

String _project() => jsonEncode(<String, dynamic>{
      'id': 7,
      'name': 'P',
      'flavors': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 3,
          'name': 'default',
          'languages': <Map<String, dynamic>>[
            <String, dynamic>{
              'code': 'en',
              'is_base_language': true,
              'translations': <Map<String, dynamic>>[
                _row(1, 'label', '{finish} {type}'),
                _row(2, 'greeting', 'Hello'),
              ],
            },
            <String, dynamic>{
              'code': 'fr',
              'is_base_language': false,
              'translations': <Map<String, dynamic>>[
                _row(3, 'label', '{finish} {type}',
                    review: true, reason: kReason),
                _row(4, 'greeting', 'Bonjour'),
              ],
            },
            <String, dynamic>{
              'code': 'de',
              'is_base_language': false,
              'translations': <Map<String, dynamic>>[
                _row(5, 'label', '{type} {finish}'),
                // Outdated: its own state, not a row left for review.
                _row(6, 'greeting', 'Hallo', review: true, outdated: true),
              ],
            },
          ],
        },
      ],
    });

({Operations ops, List<String> paths}) _ops() {
  final List<String> paths = <String>[];
  final MockClient mock = MockClient((final http.Request req) async {
    paths.add('${req.method} ${req.url.path}');
    if (req.url.path == '/api/ai_batch_translate/') {
      return http.Response(
          jsonEncode(<String, dynamic>{
            'status': 'success',
            'results': <String, dynamic>{
              'success_count': 1,
              'failed_count': 0,
              'failed': <dynamic>[],
            },
          }),
          200);
    }
    if (req.url.path == '/api/project/7/import-arb/') {
      return http.Response(
          jsonEncode(<String, dynamic>{
            'translation': <String, dynamic>{
              'status': 'success',
              'translated': 2,
              'failed': 0,
            },
          }),
          200);
    }
    if (req.url.path.startsWith('/api/update_translation/')) {
      return http.Response(
          jsonEncode(<String, dynamic>{
            'status': 'success',
            'translation': <String, dynamic>{
              'value': '{n, plural, one{{n} hello} other{{n} hellos}}',
            },
            'variants': <String, List<String>>{
              'updated': <String>['en-US', 'en-AU'],
              'kept': <String>['en-GB'],
            },
            'warnings': <String>[
              'No few form: pl uses it for some counts, which will show the '
                  'other form.',
            ],
          }),
          200);
    }
    return http.Response(_project(), 200);
  });
  return (
    ops: Operations(
        ManagementClient(
            baseUrl: 'http://t', token: 'flk_live_x', httpClient: mock),
        7,
        flavor: 'default',
        budget: CallBudget.disabled()),
    paths: paths,
  );
}

void main() {
  test('fl show says which locale needs review and why', () async {
    final OpResult r = await _ops().ops.show('label');
    expect(r.message, contains('needs review: $kReason'));
    final Map<String, dynamic> fr = (r.data['locales'] as List<dynamic>)
        .cast<Map<String, dynamic>>()
        .firstWhere((final Map<String, dynamic> m) => m['locale'] == 'fr');
    expect(fr['needs_review'], isTrue);
    expect(fr['review_reason'], kReason);
    expect(r.message, isNot(contains('needs review: \n')));
  });

  test('fl status --json counts and lists them, outdated rows aside', () async {
    final OpResult r = await _ops().ops.status();
    expect(r.data['needs_review_count'], 1);
    expect(r.data['needs_review'], <Map<String, String>>[
      <String, String>{'key': 'label', 'locale': 'fr', 'reason': kReason},
    ]);
    final Map<String, dynamic> fr = (r.data['locales'] as List<dynamic>)
        .cast<Map<String, dynamic>>()
        .firstWhere((final Map<String, dynamic> m) => m['locale'] == 'fr');
    expect(fr['needs_review'], 1);
  });

  test('fl add --translate ends with the rows left for review', () async {
    final OpResult r =
        await _ops().ops.add('label', '{finish} {type}', translate: true);
    expect(r.message, contains('label [fr]: $kReason'));
    expect((r.data['needs_review'] as List<dynamic>), hasLength(1));
  });

  test('fl import --translate ends with them', () async {
    final OpResult r = await _ops().ops.importArb(
        jsonEncode(<String, String>{'label': '{finish} {type}'}),
        translate: true);
    expect(r.message, contains('label [fr]: $kReason'));
  });

  test('fl retranslate ends with them', () async {
    final OpResult r = await _ops().ops.retranslate();
    expect(r.message, contains('label [fr]: $kReason'));
  });

  test('an import of other keys does not list them', () async {
    final OpResult r = await _ops().ops.importArb(
        jsonEncode(<String, String>{'greeting': 'Hello'}),
        translate: true);
    expect(r.message, isNot(contains('label [fr]')));
  });

  test('fl edit prints the warnings the service answers with', () async {
    final OpResult r = await _ops().ops.edit('greeting', 'fr', value: 'Salut');
    expect(r.ok, isTrue, reason: r.message);
    expect(r.message, contains('No few form: pl uses it'));
    expect(r.data['warnings'], hasLength(1));
  });

  test('fl edit says where the variants of the source language stand',
      () async {
    final OpResult r = await _ops().ops.edit('greeting', 'fr', value: 'Salut');
    expect(r.message, contains('en-US, en-AU have the new text too.'));
    expect(
        r.message,
        contains('en-GB keeps a text of its own, which is now marked for '
            'review.'));
    expect(r.data['variants_updated'], <String>['en-US', 'en-AU']);
    expect(r.data['variants_kept'], <String>['en-GB']);
  });

  test('fl edit counts the translations of reworded plural forms', () async {
    final OpResult r = await _ops().ops.edit('greeting', null,
        singularCase: '{n} hello', pluralCase: '{n} hellos', pluralParam: 'n');
    expect(r.ok, isTrue, reason: r.message);
    expect(r.data['outdated'], 2);
    expect(r.message, contains('`fl retranslate --changed` redoes them.'));
  });

  test('an answer equal to its source says so when the service does not',
      () async {
    final Map<String, dynamic> project =
        jsonDecode(_project()) as Map<String, dynamic>;
    final dynamic fr =
        (((project['flavors'] as List)[0] as Map)['languages'] as List)[1];
    (((fr as Map)['translations'] as List)[0] as Map)['review_reason'] = '';
    final OpResult r = await Operations(
            ManagementClient(
                baseUrl: 'http://t',
                token: 'x',
                httpClient: MockClient((final http.Request _) async =>
                    http.Response(jsonEncode(project), 200))),
            7,
            flavor: 'default',
            budget: CallBudget.disabled())
        .status();
    expect(((r.data['needs_review'] as List).single as Map)['reason'],
        startsWith('same as the source text'));
  });
}
