/// `fl pull` and `fl sync` in front of ARB files holding texts the service
/// never received, and `fl import` in front of the service's language check.
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'fake_backend.dart';

const String _key = 'running %lld';
const String _english = 'Cleaning… {arg1} s left';
const String _german = 'Reinigung… noch {arg1} s';

void main() {
  late FakeBackend backend;
  late Directory tmp;
  late File german;

  Future<({int code, String out, String err})> fl(
    final List<String> args, {
    final bool buildAgent = false,
  }) async {
    final ProcessResult r = await Process.run(
      'dart',
      <String>['run', p.join(packageRoot(), 'bin', 'fl.dart'), ...args],
      workingDirectory: tmp.path,
      environment: <String, String>{
        'FL_API_TOKEN': 'flk_live_test',
        'HOME': tmp.path,
        // The suite itself runs on a build agent.
        'CI': buildAgent ? 'true' : '',
        'TF_BUILD': '',
      },
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    // Windows ends the lines of a child process with \r\n.
    String text(final Object? raw) => (raw as String).replaceAll('\r\n', '\n');
    return (code: r.exitCode, out: text(r.stdout), err: text(r.stderr));
  }

  String germanText() =>
      (jsonDecode(german.readAsStringSync()) as Map<String, dynamic>)[_key]
          as String;

  void writeGerman(final String text) => german.writeAsStringSync(
      jsonEncode(<String, String>{'@@locale': 'de', _key: text}));

  setUpAll(() async => backend = await FakeBackend.start());
  tearDownAll(() => backend.close());

  setUp(() {
    backend.platforms = <String>['flutter'];
    backend.flavors = <String>['Default'];
    backend.repoUrl = null;
    backend.languages = <String>['en', 'de'];
    backend.targets = <String, Map<String, dynamic>>{
      'de': <String, dynamic>{'value': ''},
    };
    backend.importWarnings = <Map<String, Object>>[];
    backend.faults.clear();
    backend.imports.clear();
    tmp = Directory(Directory.systemTemp
        .createTempSync('fl_cli_local_edits_test')
        .resolveSymbolicLinksSync());
    File(p.join(tmp.path, 'pubspec.yaml')).writeAsStringSync('name: app\n');
    File(p.join(tmp.path, 'flutterlocalisation.json'))
        .writeAsStringSync(jsonEncode(<String, Object>{
      'base_url': backend.url,
      'project': 'Gush',
      'project_id': 7,
      'arb_dir': 'lib/l10n',
    }));
    final Directory l10n = Directory(p.join(tmp.path, 'lib', 'l10n'))
      ..createSync(recursive: true);
    File(p.join(l10n.path, 'app_en.arb')).writeAsStringSync(
        jsonEncode(<String, String>{'@@locale': 'en', _key: _english}));
    german = File(p.join(l10n.path, 'app_de.arb'));
    writeGerman(_german);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  group('a translation written into the file and never imported', () {
    test('stops a pull, is named, and stays in the file', () async {
      final r = await fl(<String>['pull']);
      expect(r.code, 1);
      expect(
          r.err,
          contains('app_de.arb has 1 text(s) the service does not have:\n'
              '  $_key: "$_german" (the service has no translation yet)'));
      expect(r.err, contains('fl pull --adopt'));
      expect(r.err, contains('fl pull --discard-local'));
      expect(germanText(), _german);
      expect(backend.imports, isEmpty);
    });

    test('is the same when the service holds the source text for it', () async {
      backend.targets['de'] = <String, dynamic>{'value': _english};
      final r = await fl(<String>['sync', '--no-codegen']);
      expect(r.code, 1);
      expect(r.err, contains('the service has no translation yet'));
      expect(germanText(), _german);
    });

    test('--adopt imports that text alone, as its language, then pulls',
        () async {
      final r = await fl(<String>['pull', '--adopt']);
      expect(r.code, 0, reason: r.err);
      expect(r.out, contains('Importing 1 text(s) the service does not have'));
      expect(r.out, contains('app_de.arb (de):'));
      final ReceivedImport sent = backend.imports.single;
      expect(sent.language, 'de');
      expect(sent.overwrite, isTrue);
      expect(sent.fileName, 'app_de.arb');
      expect(sent.file, <String, dynamic>{'@@locale': 'de', _key: _german});
    });

    test('fl sync --adopt does the same in one command', () async {
      final r = await fl(<String>['sync', '--adopt', '--no-codegen']);
      expect(r.code, 0, reason: r.err);
      expect(backend.imports.single.language, 'de');
    });

    test('--dry-run says what --adopt would import', () async {
      final r = await fl(<String>['--dry-run', 'pull', '--adopt']);
      expect(r.code, 0, reason: r.err);
      expect(
          r.out,
          contains('DRY RUN: would import 1 text(s) the service does not '
              'have before syncing.'));
      expect(backend.imports, isEmpty);
      expect(germanText(), _german);
    });

    test('stops an export the same way', () async {
      final r = await fl(<String>['export']);
      expect(r.code, 1);
      expect(r.err, contains('the service has no translation yet'));
      expect(r.err, contains('Exporting would overwrite them.'));
      expect(germanText(), _german);
      final forced = await fl(<String>['export', '--discard-local']);
      expect(forced.code, 0, reason: forced.err);
      expect(germanText(), '');
    });

    test('--discard-local takes the service copy', () async {
      final r = await fl(<String>['pull', '--discard-local']);
      expect(r.code, 0, reason: r.err);
      expect(germanText(), '');
      expect(backend.imports, isEmpty);
    });

    test('a build agent is warned and takes the service copy', () async {
      final r = await fl(<String>['pull'], buildAgent: true);
      expect(r.code, 0, reason: r.err);
      expect(r.err, contains('app_de.arb has 1 text(s)'));
      expect(r.err,
          contains('Warning: this build takes the service copy of them.'));
      expect(germanText(), '');
    });
  });

  group('after a sync', () {
    setUp(() async {
      backend.targets['de'] = <String, dynamic>{'value': 'Alt'};
      writeGerman('Alt');
      final r = await fl(<String>['pull']);
      expect(r.code, 0, reason: r.err);
    });

    test('a text reworded in the file stops the next one', () async {
      writeGerman('Neu');
      final r = await fl(<String>['pull']);
      expect(r.code, 1);
      expect(
          r.err,
          contains('  $_key: "Neu" (changed here since the last sync; the '
              'service has "Alt")'));
      expect(germanText(), 'Neu');
      final adopted = await fl(<String>['pull', '--adopt']);
      expect(adopted.code, 0, reason: adopted.err);
      expect(backend.imports.single.file[_key], 'Neu');
    });

    test('a text reworded on the service is taken', () async {
      backend.targets['de'] = <String, dynamic>{'value': 'Vom Dienst'};
      final r = await fl(<String>['pull']);
      expect(r.code, 0, reason: r.err);
      expect(germanText(), 'Vom Dienst');
      expect(backend.imports, isEmpty);
    });
  });

  group('fl import and the language the service reads', () {
    test('a refusal is printed as the service words it', () async {
      backend.faults.add(const Fault(409,
          body: '{"code": "language_mismatch", "error": "This file reads as '
              'German, not English. English is the project\'s source '
              'language, so nothing was imported."}'));
      final r = await fl(<String>['import', german.path, '--language', 'en']);
      expect(r.code, 1);
      expect(r.err, contains('This file reads as German, not English.'));
      expect(r.err, contains('nothing was imported'));
    });

    test('--confirm-language tells the service the language is right',
        () async {
      await fl(<String>['import', german.path]);
      expect(backend.imports.last.languageConfirmed, isFalse);
      final r = await fl(<String>[
        'import',
        german.path,
        '--language',
        'en',
        '--confirm-language'
      ]);
      expect(r.code, 0, reason: r.err);
      expect(backend.imports.last.languageConfirmed, isTrue);
    });

    test('a translation file the service reads as another language says so',
        () async {
      backend.importWarnings = <Map<String, Object>>[
        <String, Object>{
          'code': 'language_mismatch',
          'detected': 'en',
          'chosen': 'de',
        },
      ];
      final r = await fl(<String>['import', german.path]);
      expect(r.code, 0, reason: r.err);
      expect(
          r.out,
          contains('Warning: the file reads as "en" and was imported as '
              '"de".'));
      final json = await fl(<String>['--json', 'import', german.path]);
      expect(
          (jsonDecode(json.out.substring(json.out.indexOf('{')))
              as Map<String, dynamic>)['language_mismatch'],
          <String, dynamic>{'detected': 'en', 'chosen': 'de'});
    });

    test('source texts written in a translation\'s language are named',
        () async {
      backend.importWarnings = <Map<String, Object>>[
        <String, Object>{
          'code': 'source_in_other_language',
          'language': 'de',
          'source': 'en',
          'count': 12,
          'keys': <String>[for (int n = 1; n <= 12; n++) 'key$n'],
        },
      ];
      final r = await fl(<String>['import', german.path]);
      expect(r.code, 0, reason: r.err);
      expect(
          r.out,
          contains('Warning: 12 "en" text(s) are the same in "de" and read '
              'as "de", so the "en" app shows them untranslated: key1, key2, '
              'key3, key4, key5, key6, key7, key8, key9, key10, and 2 more. '
              'Write them in "en" (fl edit <key> --locale en --value '
              '"...").'));
      final json = await fl(<String>['--json', 'import', german.path]);
      final Map<String, dynamic> data =
          jsonDecode(json.out.substring(json.out.indexOf('{')))
              as Map<String, dynamic>;
      expect((data['source_in_other_language'] as List).single['count'], 12);
    });
  });
}
