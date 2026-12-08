import 'package:flutter_localisation_cli/src/locales.dart';
import 'package:test/test.dart';

void main() {
  group('language aliases', () {
    // The "canonicalize" vectors of the shared locale spec
    // (_spikes/locale-spec/locale_resolution_vectors.json).
    const List<List<String>> vectors = <List<String>>[
      <String>['nb_no', 'nb-NO'],
      <String>['ZH-hant-tw', 'zh-Hant-TW'],
      <String>['es_419', 'es-419'],
      <String>['iw', 'he'],
      <String>['in', 'id'],
      <String>['tl', 'fil'],
      <String>['no', 'nb'],
      <String>['no-NO', 'nb-NO'],
      <String>['pt_br', 'pt-BR'],
      <String>['zh-TW', 'zh-TW'],
      <String>['en', 'en'],
    ];

    test('canonicalLanguage follows the shared vectors', () {
      for (final List<String> v in vectors) {
        expect(canonicalLanguage(v[0]), v[1], reason: v[0]);
      }
      expect(canonicalLanguage('ji'), 'yi');
      expect(canonicalLanguage('nn'), 'nn');
    });

    test('a new language takes the code Flutter, iOS and Android read', () {
      expect(languageToAdd('no'), 'nb');
      expect(languageToAdd('iw'), 'he');
      expect(languageToAdd('zh-TW'), 'zh-Hant');
      expect(languageToAdd('zh_cn'), 'zh-Hans');
      expect(languageToAdd('zh-HK'), 'zh-Hant');
      expect(languageToAdd('zh-Hant-TW'), 'zh-Hant-TW');
      expect(languageToAdd('pt_br'), 'pt-BR');
      expect(aliasNote('no'), contains('nb'));
      expect(aliasNote('fr'), isNull);
    });

    test('a code the project holds in another spelling is that one', () {
      expect(projectSpelling('nb', <String>['en', 'no']), 'no');
      expect(projectSpelling('no', <String>['en', 'nb']), 'nb');
      expect(projectSpelling('he', <String>['en', 'iw']), 'iw');
      expect(projectSpelling('nb', <String>['en', 'no', 'nb']), 'nb');
      expect(projectSpelling('pt_br', <String>['pt-BR']), 'pt-BR');
      expect(projectSpelling('fr', <String>['en']), isNull);
    });

    test('a project holding two spellings of one language is named', () {
      expect(
          mixedAliases(<String>['en', 'no', 'nb', 'he', 'iw', 'fr']),
          <List<String>>[
            <String>['no', 'nb'],
            <String>['he', 'iw'],
          ]);
      expect(mixedAliases(<String>['en', 'nb', 'zh-Hant', 'zh-TW']), isEmpty);
      expect(aliasWarnings(<String>['en', 'no', 'nb']).single,
          allOf(contains('no'), contains('nb'), contains('Flutter')));
      expect(aliasWarnings(<String>['en', 'no']).single,
          allOf(contains('nb'), contains('file')));
      expect(aliasWarnings(<String>['en', 'nb']), isEmpty);
    });
  });

  group('inferArbLocale', () {
    test('@@locale wins over the file name', () {
      expect(
          inferArbLocale(<String, dynamic>{'@@locale': 'pt_BR'}, 'app_en.arb'),
          (code: 'pt-BR', source: '@@locale'));
    });

    test('reads the suffix gen_l10n reads', () {
      expect(inferArbLocale(<String, dynamic>{}, 'app_en.arb')?.code, 'en');
      expect(
          inferArbLocale(<String, dynamic>{}, 'app_pt_BR.arb')?.code, 'pt-BR');
      expect(inferArbLocale(<String, dynamic>{}, 'intl_zh_Hant_TW.arb')?.code,
          'zh-Hant-TW');
      expect(inferArbLocale(<String, dynamic>{}, 'my_app_en.arb')?.code, 'en');
    });

    test('a name with no locale suffix infers nothing', () {
      expect(inferArbLocale(<String, dynamic>{}, 'strings.arb'), isNull);
      expect(inferArbLocale(<String, dynamic>{}, 'new_keys.arb'), isNull);
      expect(inferArbLocale(<String, dynamic>{}, 'app_strings.arb'), isNull);
      expect(
          inferArbLocale(<String, dynamic>{}, 'Localizable.xcstrings'), isNull);
      expect(inferArbLocale(<String, dynamic>{}, null), isNull);
    });
  });

  test('siblingArbName keeps the prefix of the template', () {
    expect(siblingArbName('app_de.arb', 'de', 'pt-BR'), 'app_pt_BR.arb');
    expect(siblingArbName('intl_en_GB.arb', 'en-GB', 'fr'), 'intl_fr.arb');
  });

  group('canonicalize', () {
    test('keeps a bare language as-is', () {
      expect(canonicalize('fr'), 'fr');
      expect(canonicalize('FR'), 'fr');
    });

    test('normalises region case and separator', () {
      expect(canonicalize('pt_br'), 'pt-BR');
      expect(canonicalize('PT-BR'), 'pt-BR');
      expect(canonicalize('pt-br'), 'pt-BR');
    });

    test('title-cases a script subtag', () {
      expect(canonicalize('zh_hant'), 'zh-Hant');
      expect(canonicalize('ZH-HANT'), 'zh-Hant');
    });

    test('leaves a numeric UN M.49 region alone', () {
      expect(canonicalize('es_419'), 'es-419');
    });

    test('handles script and region together', () {
      expect(canonicalize('zh_hant_hk'), 'zh-Hant-HK');
    });

    test('rejects anything that is not a locale', () {
      expect(() => canonicalize('not a locale'),
          throwsA(isA<InvalidLocaleCode>()));
      expect(() => canonicalize(''), throwsA(isA<InvalidLocaleCode>()));
      expect(() => canonicalize('e'), throwsA(isA<InvalidLocaleCode>()));
    });
  });

  group('splitLocaleArgs', () {
    test('splits one space- or comma-joined argument into codes', () {
      expect(splitLocaleArgs(<String>['fr de,es', 'ja']),
          <String>['fr', 'de', 'es', 'ja']);
    });
    test('drops empty pieces', () {
      expect(splitLocaleArgs(<String>['fr, ', ' ']), <String>['fr']);
    });
  });

  group('canonicalizeOrKeep', () {
    test('passes junk through so the API can name the field', () {
      expect(canonicalizeOrKeep('not a locale'), 'not a locale');
    });
  });

  group('arbSuffix', () {
    test('is what gen_l10n reads', () {
      // app_pt-BR.arb is not picked up by gen_l10n at all — this is the whole
      // reason the suffix and the code are spelled differently.
      expect(arbSuffix('pt-BR'), 'pt_BR');
      expect(arbSuffix('pt_br'), 'pt_BR');
      expect(arbSuffix('zh-Hant'), 'zh_Hant');
      expect(arbSuffix('es-419'), 'es_419');
      expect(arbSuffix('fr'), 'fr');
    });
  });
}
