/// The MCP server never sends an answer its reader cannot take.
///
/// `retranslate {changed: true}` as a dry run on Translucent (63 languages)
/// answered 342,664 characters; the agent got "result exceeds maximum
/// allowed tokens" and no plan at all.
library;

import 'dart:convert';

import 'package:flutter_localisation_cli/src/answer_size.dart';
import 'package:test/test.dart';

int _size(final Map<String, dynamic> data) =>
    const JsonEncoder.withIndent('  ').convert(data).length;

void main() {
  Map<String, dynamic> plan(final int rows) => <String, dynamic>{
        'ok': true,
        'message': 'DRY RUN: would translate $rows value(s).',
        'pending': rows,
        'per_locale': <String, int>{'fr': rows},
        'planned': <Map<String, dynamic>>[
          for (int i = 0; i < rows; i++)
            <String, dynamic>{
              'key': 'imgTag_$i',
              'locale': 'fr',
              'value': 'piano $i',
              'why': 'same as the source',
            },
        ],
      };

  test('an answer that fits is sent as it is', () {
    final Map<String, dynamic> small = plan(30);
    expect(fitAnswer(small), same(small));
  });

  test('a long list is cut to fit, and the answer says so', () {
    final Map<String, dynamic> big = plan(2600);
    expect(_size(big), greaterThan(kAnswerBudget));

    final Map<String, dynamic> sent = fitAnswer(big);

    expect(_size(sent), lessThanOrEqualTo(kAnswerBudget + 500));
    final List<dynamic> planned = sent['planned'] as List<dynamic>;
    expect(planned.length, inInclusiveRange(20, 2599));
    expect((planned.first as Map<String, dynamic>)['key'], 'imgTag_0');
    expect(sent['pending'], 2600, reason: 'the counts stay whole');
    expect(sent['message'], big['message']);
    expect(
      sent['shortened'],
      contains('planned: the last ${2600 - planned.length} item(s)'),
    );
    expect((big['planned'] as List<dynamic>).length, 2600,
        reason: 'the caller keeps its own data');
  });

  test('the largest list goes first, a short one is left alone', () {
    final Map<String, dynamic> sent = fitAnswer(<String, dynamic>{
      ...plan(2600),
      'locales': <String>[for (int i = 0; i < 63; i++) 'l$i'],
      'import': <String, dynamic>{
        'not_in_file': <String>[for (int i = 0; i < 5000; i++) 'someKey$i'],
      },
    });
    expect((sent['locales'] as List<dynamic>).length, 63);
    expect(sent['shortened'], contains('import.not_in_file'));
    expect(_size(sent), lessThanOrEqualTo(kAnswerBudget + 500));
  });

  test('an answer with nothing to cut is sent whole', () {
    final Map<String, dynamic> text = <String, dynamic>{
      'message': 'x' * (kAnswerBudget + 1),
    };
    expect(fitAnswer(text), same(text));
  });
}
