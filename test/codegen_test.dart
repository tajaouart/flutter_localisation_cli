import 'dart:convert';
import 'dart:io';

import 'package:flutter_localisation_cli/src/codegen.dart';
import 'package:flutter_localisation_cli/src/config.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('generatorTarget', () {
    test('an absolute arb_dir inside the app is passed relative to it', () {
      expect(
        generatorTarget('/Volumes/x/app/arbs/Default', '/Volumes/x/app'),
        (flavorsFolder: 'arbs', flavor: 'Default'),
      );
    });

    test('a relative arb_dir is read against the app root', () {
      expect(generatorTarget('arbs/staging', '/work/app'),
          (flavorsFolder: 'arbs', flavor: 'staging'));
      expect(generatorTarget('./l10n/arbs/Default/', '/work/app'),
          (flavorsFolder: 'l10n/arbs', flavor: 'Default'));
    });

    test('a flavor folder at the root and one outside the app', () {
      expect(generatorTarget('/work/app/Default', '/work/app'),
          (flavorsFolder: '.', flavor: 'Default'));
      expect(generatorTarget('/shared/arbs/Default', '/work/app'),
          (flavorsFolder: '/shared/arbs', flavor: 'Default'));
    });
  });

  group('arb_dir naming the clone of the ARB repository', () {
    late Directory root;
    setUp(() => root = Directory.systemTemp.createTempSync('fl_arb_folder'));
    tearDown(() => root.deleteSync(recursive: true));

    String config(final Map<String, Object> fields) {
      final File file = File(p.join(root.path, 'flutterlocalisation.json'))
        ..writeAsStringSync(jsonEncode(fields));
      return ProjectConfig.load(path: file.path).arbDir!;
    }

    void arbIn(final String folder) =>
        File(p.join(root.path, folder, 'app_en.arb'))
          ..createSync(recursive: true)
          ..writeAsStringSync('{}');

    test('means the folder of the flavor inside it', () {
      arbIn('arbs/Default');
      arbIn('arbs/staging');
      expect(config(<String, Object>{'arb_dir': 'arbs'}),
          p.join(root.path, 'arbs', 'Default'));
      expect(config(<String, Object>{'arb_dir': 'arbs', 'flavor': 'staging'}),
          p.join(root.path, 'arbs', 'staging'));
      expect(
          generatorTarget(
              config(<String, Object>{'arb_dir': 'arbs'}), root.path),
          (flavorsFolder: 'arbs', flavor: 'Default'));
    });

    test('a folder that holds the ARB files, or nothing yet, stays', () {
      arbIn('lib/l10n');
      arbIn('lib/l10n/Default');
      expect(config(<String, Object>{'arb_dir': 'lib/l10n'}),
          p.join(root.path, 'lib', 'l10n'));
      expect(config(<String, Object>{'arb_dir': 'arbs'}),
          p.join(root.path, 'arbs'));
      Directory(p.join(root.path, 'arbs', 'Default'))
          .createSync(recursive: true);
      expect(config(<String, Object>{'arb_dir': 'arbs'}),
          p.join(root.path, 'arbs'));
    });
  });

  test('tail keeps the last non-empty lines', () {
    final String text =
        List<String>.generate(30, (final int i) => 'line $i').join('\n\n');
    expect(tail(text, lines: 2), 'line 28\nline 29');
    expect(tail('one\n\n'), 'one');
  });

  test('an app with l10n.yaml and no flutter_localisation uses gen-l10n', () {
    final Directory root = Directory.systemTemp.createTempSync('fl_codegen');
    addTearDown(() => root.deleteSync(recursive: true));
    final File pubspec = File('${root.path}/pubspec.yaml')
      ..writeAsStringSync('name: app\ndependencies:\n  intl: any\n');
    expect(usesPlainGenL10n(root), isFalse);

    File('${root.path}/l10n.yaml').writeAsStringSync('arb-dir: lib/l10n\n');
    expect(usesPlainGenL10n(root), isTrue);

    pubspec.writeAsStringSync(
        'name: app\ndependencies:\n  flutter_localisation: ^2.7.2\n');
    expect(usesPlainGenL10n(root), isFalse);
  });
}
