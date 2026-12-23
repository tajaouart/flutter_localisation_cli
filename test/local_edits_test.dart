/// Which texts of the ARB files a pull would lose, and the record of the
/// last sync that tells them from texts only older than the service's.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_localisation_cli/src/local_edits.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory app;
  late String dir;

  void arb(final String name, final Map<String, Object> strings) =>
      File(p.join(dir, name)).writeAsStringSync(jsonEncode(strings));

  const Map<String, String> files = <String, String>{
    'de': 'app_de.arb',
    'en': 'app_en.arb',
  };

  List<String> found(final Map<String, Map<String, String>> service) =>
      <String>[
        for (final LocalEdit e in unsentEdits(
          dir: dir,
          files: files,
          service: service,
          baseCode: 'de',
          state: PulledState.read(dir),
        ))
          '${e.file} ${e.key} ${e.sinceLastSync ? 'edited' : 'unsent'}',
      ];

  setUp(() {
    app = Directory.systemTemp.createTempSync('fl_edits');
    File(p.join(app.path, 'pubspec.yaml')).writeAsStringSync('name: app\n');
    dir = p.join(app.path, 'lib', 'l10n');
    Directory(dir).createSync(recursive: true);
  });
  tearDown(() => app.deleteSync(recursive: true));

  group('with no sync on record', () {
    test('a translation the service only holds the source text of is unsent',
        () {
      arb('app_de.arb', <String, Object>{'add': 'Dose hinzufügen'});
      arb('app_en.arb', <String, Object>{'add': 'Add can'});
      expect(
        found(<String, Map<String, String>>{
          'de': <String, String>{'add': 'Dose hinzufügen'},
          'en': <String, String>{'add': 'Dose hinzufügen'},
        }),
        <String>['app_en.arb add unsent'],
      );
    });

    test('and so is one the service holds nothing for', () {
      arb('app_de.arb', <String, Object>{'add': 'Dose hinzufügen'});
      arb('app_en.arb', <String, Object>{'add': 'Add can'});
      for (final Map<String, String> english in <Map<String, String>>[
        <String, String>{'add': ''},
        <String, String>{},
      ]) {
        expect(
          found(<String, Map<String, String>>{
            'de': <String, String>{'add': 'Dose hinzufügen'},
            'en': english,
          }),
          <String>['app_en.arb add unsent'],
        );
      }
    });

    test(
        'a regional variant holding its language\'s text, as the ARB '
        'repository writes it, is not', () {
      arb('app_en.arb', <String, Object>{'car': 'Sedan', 'van': 'Van'});
      arb('app_pt.arb', <String, Object>{'car': 'sedã', 'van': 'furgão'});
      arb('app_pt_BR.arb', <String, Object>{'car': 'sedã', 'van': 'perua'});
      final List<LocalEdit> edits = unsentEdits(
        dir: dir,
        files: const <String, String>{
          'en': 'app_en.arb',
          'pt': 'app_pt.arb',
          'pt-BR': 'app_pt_BR.arb',
        },
        service: const <String, Map<String, String>>{
          'en': <String, String>{'car': 'Sedan', 'van': 'Van'},
          'pt': <String, String>{'car': 'sedã', 'van': 'furgão'},
          'pt-BR': <String, String>{'car': 'Sedan', 'van': 'Van'},
        },
        baseCode: 'en',
      );
      expect(<String>[
        for (final LocalEdit e in edits) '${e.file} ${e.key}'
      ], <String>[
        'app_pt_BR.arb van'
      ], reason: 'a text of its own that the service lacks is still unsent');

      // The same once a sync is on record and the repository was pulled by
      // hand after the language's text changed.
      PulledState.record(dir);
      arb('app_pt_BR.arb',
          <String, Object>{'car': 'sedan novo', 'van': 'perua'});
      expect(
          unsentEdits(
            dir: dir,
            files: const <String, String>{
              'en': 'app_en.arb',
              'pt': 'app_pt.arb',
              'pt-BR': 'app_pt_BR.arb',
            },
            service: const <String, Map<String, String>>{
              'en': <String, String>{'car': 'Sedan', 'van': 'Van'},
              'pt': <String, String>{'car': 'sedan novo', 'van': 'furgão'},
              'pt-BR': <String, String>{'car': 'Sedan', 'van': 'Van'},
            },
            baseCode: 'en',
            state: PulledState.read(dir),
          ),
          isEmpty);
    });

    test('a text that differs from a translation of the service is not', () {
      // The committed file may simply be older than the service.
      arb('app_de.arb', <String, Object>{'add': 'Dose hinzufügen'});
      arb('app_en.arb', <String, Object>{'add': 'Add a can'});
      expect(
        found(<String, Map<String, String>>{
          'de': <String, String>{'add': 'Dose hinzufügen'},
          'en': <String, String>{'add': 'Add can'},
        }),
        isEmpty,
      );
    });

    test('a copy of the source in the file is not a translation', () {
      arb('app_de.arb', <String, Object>{'add': 'Dose hinzufügen'});
      arb('app_en.arb', <String, Object>{'add': 'Dose hinzufügen', 'b': ' '});
      expect(
        found(<String, Map<String, String>>{
          'de': <String, String>{'add': 'Dose hinzufügen', 'b': 'B'},
          'en': <String, String>{'add': '', 'b': ''},
        }),
        isEmpty,
      );
      // Nor is the source text as the file words it, not yet imported.
      arb('app_de.arb', <String, Object>{'add': 'Dose zufügen'});
      arb('app_en.arb', <String, Object>{'add': 'Dose zufügen'});
      expect(
        found(<String, Map<String, String>>{
          'de': <String, String>{'add': 'Dose hinzufügen'},
          'en': <String, String>{'add': ''},
        }),
        isEmpty,
      );
    });

    test('a key the service does not have is left to the key check', () {
      arb('app_de.arb', <String, Object>{'fresh': 'Neu'});
      arb('app_en.arb', <String, Object>{'fresh': 'New'});
      expect(
        found(<String, Map<String, String>>{
          'de': <String, String>{},
          'en': <String, String>{},
        }),
        isEmpty,
      );
    });

    test('a reworded source text cannot be told from an older one', () {
      arb('app_de.arb', <String, Object>{'add': 'Dose zufügen'});
      expect(
        found(<String, Map<String, String>>{
          'de': <String, String>{'add': 'Dose hinzufügen'},
        }),
        isEmpty,
      );
    });

    test('metadata, a missing file and a broken one are passed over', () {
      arb('app_de.arb', <String, Object>{
        '@@locale': 'de',
        'add': 'Dose hinzufügen',
        '@add': <String, String>{'description': 'Button'},
      });
      File(p.join(dir, 'app_en.arb')).writeAsStringSync('{ not json');
      expect(
        found(<String, Map<String, String>>{
          'de': <String, String>{'add': 'Dose hinzufügen'},
          'en': <String, String>{'add': ''},
        }),
        isEmpty,
      );
      File(p.join(dir, 'app_en.arb')).writeAsStringSync('[]');
      expect(arbTexts(File(p.join(dir, 'app_en.arb'))), isEmpty);
      expect(arbTexts(File(p.join(dir, 'app_fr.arb'))), isEmpty);
    });
  });

  group('with the last sync on record', () {
    setUp(() {
      arb('app_de.arb', <String, Object>{'add': 'Dose hinzufügen'});
      arb('app_en.arb', <String, Object>{'add': 'Add can'});
      PulledState.record(dir);
    });

    final Map<String, Map<String, String>> asSynced =
        <String, Map<String, String>>{
      'de': <String, String>{'add': 'Dose hinzufügen'},
      'en': <String, String>{'add': 'Add can'},
    };

    test('nothing changed, nothing found', () {
      expect(found(asSynced), isEmpty);
    });

    test('a text changed here is found, source text included', () {
      arb('app_de.arb', <String, Object>{'add': 'Dose zufügen'});
      arb('app_en.arb', <String, Object>{'add': 'Add a can'});
      expect(found(asSynced),
          <String>['app_de.arb add edited', 'app_en.arb add edited']);
    });

    test('a text changed on the service and untouched here is not', () {
      expect(
        found(<String, Map<String, String>>{
          'de': <String, String>{'add': 'Dose zufügen'},
          'en': <String, String>{'add': 'Add a can'},
        }),
        isEmpty,
      );
    });

    test('a text changed here to what the service now holds is not', () {
      arb('app_en.arb', <String, Object>{'add': 'Add a can'});
      expect(
        found(<String, Map<String, String>>{
          'de': <String, String>{'add': 'Dose hinzufügen'},
          'en': <String, String>{'add': 'Add a can'},
        }),
        isEmpty,
      );
    });

    test('a key written since falls back to what the service holds', () {
      arb('app_de.arb',
          <String, Object>{'add': 'Dose hinzufügen', 'edit': 'Bearbeiten'});
      arb('app_en.arb', <String, Object>{'add': 'Add can', 'edit': 'Edit'});
      expect(
        found(<String, Map<String, String>>{
          'de': <String, String>{
            'add': 'Dose hinzufügen',
            'edit': 'Bearbeiten'
          },
          'en': <String, String>{'add': 'Add can', 'edit': ''},
        }),
        <String>['app_en.arb edit unsent'],
      );
    });

    test('the record sits in .dart_tool, one slot per ARB folder', () {
      final File store = File(
          p.join(app.path, '.dart_tool', 'flutterlocalisation', 'pulled.json'));
      final Map<String, dynamic> all =
          jsonDecode(store.readAsStringSync()) as Map<String, dynamic>;
      expect(all.keys, <String>['lib/l10n']);
      expect((all['lib/l10n'] as Map<String, dynamic>).keys,
          unorderedEquals(<String>['app_de.arb', 'app_en.arb']));
      final String other = p.join(app.path, 'arbs', 'Pro');
      Directory(other).createSync(recursive: true);
      File(p.join(other, 'app_de.arb')).writeAsStringSync('{"a": "b"}');
      PulledState.record(other);
      expect(
          PulledState.read(other)!.stamp('app_de.arb', 'a'), valueStamp('b'));
      expect(PulledState.read(dir)!.stamp('app_en.arb', 'add'),
          valueStamp('Add can'));
    });

    test('an unreadable record is no record', () {
      File(p.join(app.path, '.dart_tool', 'flutterlocalisation', 'pulled.json'))
          .writeAsStringSync('not json');
      expect(PulledState.read(dir), isNull);
      PulledState.record(dir);
      expect(PulledState.read(dir), isNotNull);
    });
  });

  test('outside a Dart package nothing is recorded', () {
    final Directory bare = Directory.systemTemp.createTempSync('fl_bare');
    addTearDown(() => bare.deleteSync(recursive: true));
    File(p.join(bare.path, 'app_en.arb')).writeAsStringSync('{"a": "b"}');
    PulledState.record(bare.path);
    expect(PulledState.read(bare.path), isNull);
    expect(bare.listSync().length, 1);
    PulledState.record(p.join(bare.path, 'missing'));
  });

  test('a stamp is the same everywhere and differs with the text', () {
    expect(valueStamp('Add can'), 'c1fbd87e');
    expect(valueStamp('Add can'), isNot(valueStamp('Add can ')));
    expect(valueStamp('Größe'), hasLength(8));
  });

  test('a build agent is one with CI or TF_BUILD set', () {
    expect(onBuildAgent(<String, String>{}), isFalse);
    expect(onBuildAgent(<String, String>{'CI': ''}), isFalse);
    expect(onBuildAgent(<String, String>{'CI': 'false'}), isFalse);
    expect(onBuildAgent(<String, String>{'CI': '0'}), isFalse);
    expect(onBuildAgent(<String, String>{'CI': 'true'}), isTrue);
    expect(onBuildAgent(<String, String>{'TF_BUILD': 'True'}), isTrue);
  });

  test('the list names each text, why, and cuts a long file short', () {
    final List<LocalEdit> edits = <LocalEdit>[
      const LocalEdit(
          file: 'app_en.arb',
          locale: 'en',
          key: 'add',
          local: 'Add can',
          service: 'Dose hinzufügen',
          sinceLastSync: false),
      const LocalEdit(
          file: 'app_en.arb',
          locale: 'en',
          key: 'edit',
          local: 'Edit\nthe very long text of this key which goes on and on '
              'well past sixty characters',
          service: 'Edit',
          sinceLastSync: true),
      const LocalEdit(
          file: 'app_de.arb',
          locale: 'de',
          key: 'neu',
          local: 'Neu',
          service: '',
          sinceLastSync: true),
    ];
    expect(describeEdits(edits, shown: 1), <String>[
      'app_en.arb has 2 text(s) the service does not have:',
      '  add: "Add can" (the service has no translation yet)',
      '  … and 1 more.',
      'app_de.arb has 1 text(s) the service does not have:',
      '  neu: "Neu" (written here since the last sync)',
    ]);
    expect(
        edits[1].describe(),
        'edit: "Edit the very long text of this key which goes on and on '
        '…" (changed here since the last sync; the service has "Edit")');
  });

  test('a slice holds the keys named, their metadata and the locale', () {
    arb('app_de.arb', <String, Object>{
      '@@locale': 'de',
      'add': 'Dose hinzufügen',
      '@add': <String, String>{'description': 'Button'},
      'edit': 'Bearbeiten',
      'other': 'Anderes',
    });
    expect(
        jsonDecode(
            arbSlice(File(p.join(dir, 'app_de.arb')), <String>['add', 'edit'])),
        <String, Object>{
          '@@locale': 'de',
          'add': 'Dose hinzufügen',
          '@add': <String, String>{'description': 'Button'},
          'edit': 'Bearbeiten',
        });
    arb('app_en.arb', <String, Object>{'add': 'Add can'});
    expect(
        jsonDecode(arbSlice(File(p.join(dir, 'app_en.arb')), <String>['add'])),
        <String, Object>{'add': 'Add can'});
  });
}
