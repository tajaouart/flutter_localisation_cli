// fl edit --value refused every translation of a plural with a select inside
// ("must keep {period}"): the check looked for the text {period} and an ICU
// select writes {period, select, ...}.
import 'dart:convert';

import 'package:flutter_localisation_cli/src/call_budget.dart';
import 'package:flutter_localisation_cli/src/icu.dart';
import 'package:flutter_localisation_cli/src/management_client.dart';
import 'package:flutter_localisation_cli/src/operations.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const String kTrialEn =
    '{days, plural, =1{Free for 1 day, then {price} per {period, select, '
    'week{week} month{month} year{year} other{period}}. Cancel in Settings → '
    'Apple ID → Subscriptions.} other{Free for {days} days, then {price} per '
    '{period, select, week{week} month{month} year{year} other{period}}. '
    'Cancel in Settings → Apple ID → Subscriptions.}}';

const String kTrialFr =
    '{days, plural, =1{Gratuit pendant 1 jour, puis {price} par {period, '
    'select, week{semaine} month{mois} year{an} other{période}}. Annulez '
    'dans Réglages → Identifiant Apple → Abonnements.} other{Gratuit pendant '
    '{days} jours, puis {price} par {period, select, week{semaine} '
    'month{mois} year{an} other{période}}. Annulez dans Réglages → '
    'Identifiant Apple → Abonnements.}}';

({Operations ops, List<Map<String, dynamic>> sent}) _project(
    {final bool plural = false}) {
  final List<Map<String, dynamic>> sent = <Map<String, dynamic>>[];
  final MockClient mock = MockClient((final http.Request req) async {
    if (req.url.path == '/api/projects/7/') {
      Map<String, dynamic> row(final int id, final String value,
              {final bool withPlaceholders = false}) =>
          <String, dynamic>{
            'id': id,
            'key': 'trialOffer',
            'value': value,
            if (plural) 'is_plural_enabled': true,
            if (withPlaceholders)
              'placeholders': <String, dynamic>{
                'days': <String, dynamic>{'type': 'int'},
                'price': <String, dynamic>{'type': 'String'},
                'period': <String, dynamic>{'type': 'String'},
              },
          };
      return http.Response.bytes(
          utf8.encode(jsonEncode(<String, dynamic>{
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
                      row(1, kTrialEn, withPlaceholders: true),
                    ],
                  },
                  <String, dynamic>{
                    'code': 'fr',
                    'is_base_language': false,
                    'translations': <Map<String, dynamic>>[
                      row(2, kTrialEn),
                    ],
                  },
                ],
              },
            ],
          })),
          200,
          headers: <String, String>{
            'content-type': 'application/json; charset=utf-8'
          });
    }
    sent.add(jsonDecode(req.body) as Map<String, dynamic>);
    return http.Response(jsonEncode(<String, dynamic>{'id': 2}), 200);
  });
  return (
    ops: Operations(
      ManagementClient(
          baseUrl: 'http://t', token: 'flk_live_x', httpClient: mock),
      7,
      flavor: 'default',
      budget: CallBudget.disabled(),
    ),
    sent: sent,
  );
}

void main() {
  group('parseIcu', () {
    test('reads nested plural and select, # and their cases', () {
      final IcuShape shape = IcuShape(parseIcu(kTrialEn));
      expect(shape.uses, <String, Set<String>>{
        'days': <String>{'plural', 'argument'},
        'price': <String>{'argument'},
        'period': <String>{'select'},
      });
      expect(shape.selectCases['period'],
          <String>{'week', 'month', 'year', 'other'});
      final IcuChoice plural =
          parseIcu('{n, plural, offset:1 =0{none} one{# item} other{# items}}')
              .single as IcuChoice;
      expect(plural.offset, 1);
      expect(plural.cases['one']!.first, isA<IcuPound>());
    });

    test('apostrophes quote braces only, and two make one', () {
      final List<IcuNode> nodes = parseIcu("l'essai '{name}' it''s {x}");
      expect((nodes.first as IcuText).text, "l'essai {name} it's ");
      expect((nodes.last as IcuArgument).name, 'x');
      expect(
          (parseIcu("{n, plural, other{'#' #}}").single as IcuChoice)
              .cases['other']!
              .map((final IcuNode n) => n.runtimeType)
              .toList(),
          <Type>[IcuText, IcuPound]);
    });

    test('a formatted argument is an argument', () {
      final IcuArgument a =
          parseIcu('{when, date, short}').single as IcuArgument;
      expect(a.name, 'when');
      expect(a.format, 'date, short');
    });

    test('says what is wrong and where', () {
      expect(() => parseIcu('{a'), throwsA(isA<IcuSyntaxError>()));
      expect(() => parseIcu('a}'), throwsA(isA<IcuSyntaxError>()));
      expect(
          () => parseIcu('{n, plural, one{x}}'),
          throwsA(isA<IcuSyntaxError>().having(
              (final IcuSyntaxError e) => e.message,
              'message',
              contains('other'))));
      expect(() => parseIcu('{n, plural, lots{x} other{y}}'),
          throwsA(isA<IcuSyntaxError>()));
    });
  });

  group('fl edit --value on an ICU plural with a select inside', () {
    test('takes the French translation', () async {
      final p = _project();
      final OpResult r = await p.ops.edit('trialOffer', 'fr', value: kTrialFr);
      expect(r.ok, isTrue, reason: r.message);
      expect(p.sent.single['value'], kTrialFr);
    });

    test('takes plural forms of the target language and an apostrophe',
        () async {
      final p = _project();
      final String fr = kTrialFr
          .replaceFirst(
              'other{Gratuit', "one{L'essai dure {days} jour} other{Gratuit")
          .replaceFirst('Annulez', "C'est l'offre. Annulez");
      final OpResult r = await p.ops.edit('trialOffer', 'fr', value: fr);
      expect(r.ok, isTrue, reason: r.message);
    });

    test('still refuses a value that drops an argument', () async {
      final p = _project();
      final OpResult r = await p.ops
          .edit('trialOffer', 'fr', value: kTrialFr.replaceAll('{price}', 'X'));
      expect(r.ok, isFalse);
      expect(r.message, contains('{price}'));
      expect(p.sent, isEmpty);
    });

    test('refuses a select turned into a plain argument', () async {
      final p = _project();
      final OpResult r = await p.ops.edit('trialOffer', 'fr',
          value: kTrialFr.replaceAll(
              RegExp(r'\{period, select, week\{semaine\} month\{mois\} '
                  r'year\{an\} other\{période\}\}'),
              '{period}'));
      expect(r.ok, isFalse);
      expect(r.message, contains('select'));
    });

    test('refuses a select case the base text does not have', () async {
      final p = _project();
      final OpResult r = await p.ops.edit('trialOffer', 'fr',
          value: kTrialFr.replaceAll('year{an}', 'annee{an}'));
      expect(r.ok, isFalse);
      expect(r.message, contains('annee'));
    });

    test('refuses an argument the base text does not have', () async {
      final p = _project();
      final OpResult r = await p.ops.edit('trialOffer', 'fr',
          value: kTrialFr.replaceFirst('{price}', '{prix}'));
      expect(r.ok, isFalse);
      expect(r.message, contains('{prix}'));
    });

    test('refuses unbalanced braces and says where', () async {
      final p = _project();
      final OpResult r = await p.ops.edit('trialOffer', 'fr',
          value: kTrialFr.substring(0, kTrialFr.length - 1));
      expect(r.ok, isFalse);
      expect(r.message, contains('ICU'));
    });

    test('refuses a plural without other', () async {
      final p = _project();
      final OpResult r = await p.ops.edit('trialOffer', 'fr',
          value: kTrialFr.replaceFirst('} other{Gratuit', '} many{Gratuit'));
      expect(r.ok, isFalse);
      expect(r.message, contains('other'));
    });

    test('an argument quoted with apostrophes is text, not the argument',
        () async {
      final p = _project();
      final OpResult r = await p.ops.edit('trialOffer', 'fr',
          value: kTrialFr.replaceAll('{price}', "'{price}'"));
      expect(r.ok, isFalse);
      expect(r.message, contains('{price}'));
    });
  });

  group('a key the service keeps as plural forms', () {
    test('takes the translation and checks it all the same', () async {
      final p = _project(plural: true);
      expect(
          (await p.ops.edit('trialOffer', 'fr', value: kTrialFr)).ok, isTrue);
      final OpResult bad = await p.ops.edit('trialOffer', 'fr',
          value: kTrialFr.replaceAll('year{an}', 'annee{an}'));
      expect(bad.ok, isFalse);
      expect(bad.message, contains('annee'));
      expect(p.sent, hasLength(1));
    });
  });
}
