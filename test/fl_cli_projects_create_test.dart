/// `fl projects create`: a project made from the terminal with an API token,
/// its languages added, its id printed and, inside an app, written into the
/// config.
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'fake_backend.dart';

void main() {
  late FakeBackend backend;
  late Directory tmp;

  Future<ProcessResult> fl(final List<String> args) => Process.run(
        'dart',
        <String>['run', p.join(packageRoot(), 'bin', 'fl.dart'), ...args],
        workingDirectory: tmp.path,
        environment: <String, String>{
          'FL_API_TOKEN': 'flk_live_test',
          'HOME': tmp.path,
        },
      );

  File config() => File(p.join(tmp.path, 'flutterlocalisation.json'));
  Map<String, dynamic> readConfig() =>
      jsonDecode(config().readAsStringSync()) as Map<String, dynamic>;

  setUpAll(() async => backend = await FakeBackend.start());
  tearDownAll(() => backend.close());

  setUp(() {
    backend.createdProjects.clear();
    backend.createRefused = false;
    backend.createIgnoresLanguages = false;
    backend.languages = <String>['en'];
    tmp = Directory(Directory.systemTemp
        .createTempSync('fl_cli_projects_create')
        .resolveSymbolicLinksSync());
    config().writeAsStringSync(jsonEncode(<String, String>{
      'base_url': backend.url,
      'arb_dir': 'lib/l10n',
    }));
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('creates the project, adds its languages and prints its id', () async {
    final ProcessResult r = await fl(<String>[
      'projects',
      'create',
      'Gush 2',
      '--platform',
      'flutter',
      '--languages',
      'en,fr,no',
    ]);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(backend.createdProjects.single, <String, dynamic>{
      'name': 'Gush 2',
      'base_language': 'en',
      'platforms': <String>['flutter'],
      'languages': <String>['fr', 'nb'],
    });
    expect(backend.languages, <String>['en', 'fr', 'nb']);
    expect(r.stdout as String, contains('id 7'));
    expect('${r.stdout}${r.stderr}', contains('no is added as nb'));
  });

  test('a service that takes no languages at creation gets them added',
      () async {
    backend.createIgnoresLanguages = true;
    final ProcessResult r = await fl(<String>[
      'projects',
      'create',
      'Gush 2',
      '--languages',
      'en,fr,de',
    ]);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(backend.languages, <String>['en', 'fr', 'de']);
  });

  test('writes the id into the config of the app it runs in', () async {
    final ProcessResult r = await fl(<String>[
      'projects',
      'create',
      'Gush 2',
      '--languages',
      'fr',
      '--base-language',
      'en-US',
    ]);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(backend.createdProjects.single['base_language'], 'en-US');
    expect(readConfig(), containsPair('project_id', 7));
    expect(readConfig(), containsPair('project', 'Gush 2'));
    expect(readConfig(), containsPair('arb_dir', 'lib/l10n'));
  });

  test('leaves a config that names another project alone', () async {
    config().writeAsStringSync(jsonEncode(<String, dynamic>{
      'base_url': backend.url,
      'project': 'Other',
      'project_id': 3,
    }));
    final ProcessResult r =
        await fl(<String>['projects', 'create', 'Gush 2', '--json']);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(readConfig(), containsPair('project_id', 3));
    expect(r.stderr as String, contains('--write-config'));
    final Map<String, dynamic> out =
        jsonDecode(r.stdout as String) as Map<String, dynamic>;
    expect(out, containsPair('id', 7));

    final ProcessResult forced =
        await fl(<String>['projects', 'create', 'Gush 3', '--write-config']);
    expect(forced.exitCode, 0, reason: '${forced.stdout}${forced.stderr}');
    expect(readConfig(), containsPair('project', 'Gush 3'));
  });

  test('a service that does not create projects with a token says where to',
      () async {
    backend.createRefused = true;
    final ProcessResult r = await fl(<String>['projects', 'create', 'Gush 2']);
    expect(r.exitCode, 1);
    expect(r.stderr as String, contains('dashboard'));
    expect(readConfig().containsKey('project_id'), isFalse);
  });

  test('fl projects alone still lists them', () async {
    final ProcessResult r = await fl(<String>['projects']);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(r.stdout as String, contains('Gush'));
  });
}
