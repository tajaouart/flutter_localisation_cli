/// Local configuration + credential loading for the management CLI/MCP.
///
/// Two layers:
///  * **Project config** — `flutterlocalisation.json` in the project root (or a path passed
///    via `--config`). Holds `base_url`, `project_id`, `flavor`, and the optional
///    `arb_dir` and `xcstrings_dir`.
///  * **Credentials** — the `flk_live_…` API token. Resolved from (in order):
///      1. `--token` flag / explicit argument,
///      2. `FL_API_TOKEN` environment variable,
///      3. the file `token_file` in `flutterlocalisation.json` names (a repo
///         tied to one workspace, on a machine whose login is another one),
///      4. `~/.config/flutterlocalisation/credentials.json` (written by `fl login`, chmod 600).
///
/// Pure Dart — safe under `dart run`.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'package:flutter_localisation_cli/src/exceptions.dart';
import 'package:flutter_localisation_cli/src/angular.dart';
import 'package:flutter_localisation_cli/src/locales.dart';
import 'package:flutter_localisation_cli/src/ngx.dart';
import 'package:flutter_localisation_cli/src/platform.dart';
import 'package:flutter_localisation_cli/src/xcstrings.dart';

const String kDefaultBaseUrl = 'https://api.flutterlocalisation.com';
const String kProjectConfigName = 'flutterlocalisation.json';
const String kTokenEnvVar = 'FL_API_TOKEN';

class ProjectConfig {
  ProjectConfig({
    required this.baseUrl,
    this.projectId,
    this.project,
    this.flavor,
    this.arbDir,
    this.xcstringsDir,
    this.angularDir,
    this.iosPermissionKeys,
    this.xcstringsCatalogs,
    this.root,
    this.tokenFile,
    this.platforms,
    this.locales,
  });

  /// `platforms`: the platforms of the project this repository holds
  /// (`["ios"]` in the iPhone app's repository of a project that also ships
  /// a website). Commands that read or write files touch only these. Absent,
  /// they are inferred from the repository when the project has several.
  final List<AppPlatform>? platforms;

  /// `locales`: the languages of the project this repository ships, beside
  /// the base. Null takes every language, or what the files show when the
  /// project has several platforms.
  final List<String>? locales;

  /// `token_file`: a file holding this project's token, `~` allowed. The
  /// token itself never goes in the config, which is committed.
  final String? tokenFile;

  final String baseUrl;

  /// Optional numeric project id. If absent, the project is resolved by name
  /// (`project`) or — when the workspace has a single project — automatically.
  final int? projectId;

  /// Optional project name (alternative to [projectId]).
  final String? project;
  final String? flavor;
  final String? arbDir;

  /// Where `fl pull` writes the iOS String Catalogs. Optional: a Flutter app
  /// with native iOS strings keeps them beside the ARBs, an iOS-only app
  /// points this at its Xcode resources folder.
  final String? xcstringsDir;

  /// `angular_dir`: where `fl pull` writes Angular's `messages.<locale>.arb`
  /// files and where `ng extract-i18n` writes `messages.arb`.
  final String? angularDir;

  /// The Angular folder in effect: `angular_dir`, else Angular's own default.
  String get angularLocaleDir =>
      angularDir ?? p.join(root ?? '.', kAngularDefaultDir);

  /// The ngx-translate folder in effect: `angular_dir`, else the usual
  /// `src/assets/i18n`.
  String get ngxLocaleDir => angularDir ?? p.join(root ?? '.', kNgxDefaultDir);

  /// `xcstrings_catalogs`: the folders of an iOS app with several targets
  /// (the app, a widget, an extension), each holding the
  /// `Localizable.xcstrings` of its own code, and the named tables
  /// (`App/Posts.xcstrings`) by their file. The service keeps one flat set
  /// of keys; `fl pull` writes into each catalog the keys it declares. The
  /// first folder also takes `InfoPlist.xcstrings` and
  /// `AppShortcuts.xcstrings`.
  final List<CatalogTarget>? xcstringsCatalogs;

  /// `ios_permission_keys`: Info.plist key to the translation key holding its
  /// sentence (`NSCameraUsageDescription` to `iosCameraUsage`). With it,
  /// `fl native` reads the iOS permission alerts from the ARBs and `fl sync`
  /// ends with `fl native`.
  final Map<String, String>? iosPermissionKeys;

  /// The catalog folder in effect: the first folder of `xcstrings_catalogs`,
  /// else `xcstrings_dir`, else `arb_dir`, else here.
  String get catalogDir =>
      (xcstringsCatalogs == null
          ? null
          : (xcstringsCatalogs!.firstWhere(
              (final CatalogTarget t) => t.table == null,
              orElse: () => xcstringsCatalogs!.first)).dir) ??
      xcstringsDir ??
      arbDir ??
      '.';

  /// The folder holding the config file, which is the app's root; null when
  /// no config file was found.
  final String? root;

  /// A selector string (id or name) for [ProjectResolver], or null. The id
  /// first: it survives a rename in the dashboard.
  String? get projectSelector => projectId?.toString() ?? project;

  /// The last segment of `arb_dir`, which `fl init` names after the flavor
  /// (arbs/Default). Only a hint: configs written before `flavor` was stored
  /// carry the flavor nowhere else.
  String? get arbDirFlavor => arbDir == null ? null : p.basename(arbDir!);

  /// Load from an explicit path, or search upward from [startDir] for
  /// `flutterlocalisation.json`. All fields are optional except that the file
  /// must exist (it carries at least `base_url`); project can be resolved later.
  static ProjectConfig load({final String? path, final String? startDir}) {
    final File file = path != null
        ? File(path)
        : _findUpwards(startDir ?? Directory.current.path);
    if (!file.existsSync()) {
      // An explicitly-passed --config that doesn't exist is a user error.
      if (path != null) {
        throw ConfigException('Config file not found: $path');
      }
      // No project config in the tree is fine: workspace-level commands (projects,
      // login) and token-only usage work without one, and project commands resolve
      // the project by name/`--project` or auto-pick the sole project.
      return ProjectConfig(baseUrl: kDefaultBaseUrl);
    }
    late final Map<String, dynamic> json;
    try {
      json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    } catch (e) {
      throw ConfigException('Could not parse ${file.path}: $e');
    }
    // `"project": 129` is the natural thing to write; it used to crash with a
    // cast error. A number there is the project id.
    final Object? rawProject = json['project'];
    final Object? pid =
        json['project_id'] ?? (rawProject is int ? rawProject : null);
    String? text(final String key) {
      final Object? v = json[key];
      if (v == null || v is String) return v as String?;
      throw ConfigException('${file.path}: "$key" must be a string, not $v.');
    }

    // `arb_dir` is written relative to the config file, which is how every
    // other project-local config in the ecosystem reads (l10n.yaml, pubspec).
    // Resolving it against the shell's cwd wrote 74 ARBs into whatever folder
    // the user happened to be in when they ran `fl pull --config …`.
    String? relativeToConfig(final String key) {
      final String? raw = text(key);
      if (raw == null) return null;
      return p.isAbsolute(raw)
          ? raw
          : p.normalize(p.join(file.parent.path, raw));
    }

    final Object? permissionKeys = json['ios_permission_keys'];
    if (permissionKeys != null &&
        (permissionKeys is! Map ||
            permissionKeys.isEmpty ||
            permissionKeys.entries.any((final MapEntry<dynamic, dynamic> e) =>
                e.key is! String ||
                e.value is! String ||
                (e.value as String).isEmpty))) {
      throw ConfigException(
          '${file.path}: "ios_permission_keys" must map Info.plist keys to '
          'translation keys, for example '
          '{"NSCameraUsageDescription": "iosCameraUsage"}.');
    }

    String underConfig(final String raw) =>
        p.isAbsolute(raw) ? raw : p.normalize(p.join(file.parent.path, raw));
    List<CatalogTarget>? catalogs;
    final Object? rawCatalogs = json['xcstrings_catalogs'];
    if (rawCatalogs != null) {
      Never refuse() => throw ConfigException(
          '${file.path}: "xcstrings_catalogs" must list the folders that hold '
          'a Localizable.xcstrings, for example ["App", "Widgets"], and any '
          'named table by its file ("App/Posts.xcstrings"). A folder '
          'with an Info.plist of its own is written '
          '{"dir": "Mac", "infoplist_prefix": "mac."}.');
      if (rawCatalogs is! List || rawCatalogs.isEmpty) refuse();
      for (final Object? entry in rawCatalogs) {
        if (entry is String &&
            <String>{kInfoPlistCatalog, kAppShortcutsCatalog}
                .contains(p.basename(entry))) {
          throw ConfigException(
              '${file.path}: "xcstrings_catalogs" lists $entry. '
              '$kInfoPlistCatalog and $kAppShortcutsCatalog are written beside '
              'the first folder of the list; name that folder instead.');
        }
      }
      catalogs = <CatalogTarget>[
        for (final Object? entry in rawCatalogs)
          if (entry is String && p.basename(entry) == kLocalizableCatalog)
            CatalogTarget(underConfig(p.dirname(entry)))
          else if (entry is String && entry.endsWith('.xcstrings'))
            CatalogTarget.table(underConfig(entry))
          else if (entry is String && entry.isNotEmpty)
            CatalogTarget(underConfig(entry))
          else if (entry is Map &&
              entry['dir'] is String &&
              (entry['dir'] as String).isNotEmpty &&
              (entry['infoplist_prefix'] == null ||
                  (entry['infoplist_prefix'] is String &&
                      (entry['infoplist_prefix'] as String).isNotEmpty)))
            CatalogTarget(underConfig(entry['dir'] as String),
                infoPlistPrefix: entry['infoplist_prefix'] as String?)
          else
            refuse(),
      ];
    }

    List<AppPlatform>? platforms;
    final Object? rawPlatforms = json['platforms'];
    if (rawPlatforms != null) {
      if (rawPlatforms is! List ||
          rawPlatforms.isEmpty ||
          rawPlatforms
              .any((final Object? v) => AppPlatform.fromWire(v) == null)) {
        throw ConfigException(
            '${file.path}: "platforms" must list the platforms this '
            'repository holds, among '
            '${AppPlatform.values.map((final AppPlatform p) => p.wire).join(', ')}, '
            'for example ["ios"].');
      }
      platforms = platformsFromJson(rawPlatforms);
    }

    List<String>? locales;
    final Object? rawLocales = json['locales'];
    if (rawLocales != null) {
      if (rawLocales is! List ||
          rawLocales.any((final Object? v) => v is! String || v.isEmpty)) {
        throw ConfigException(
            '${file.path}: "locales" must list the languages this repository '
            'ships beside the base language, for example ["fr", "de"].');
      }
      locales = <String>[
        for (final Object? v in rawLocales) canonicalizeOrKeep(v as String),
      ];
    }

    return ProjectConfig(
      platforms: platforms,
      locales: locales,
      baseUrl: text('base_url')?.trimRight() ?? kDefaultBaseUrl,
      projectId: pid is int ? pid : null,
      project: rawProject is int ? null : text('project'),
      flavor: text('flavor'),
      arbDir: arbFolder(relativeToConfig('arb_dir'), text('flavor')),
      xcstringsDir: relativeToConfig('xcstrings_dir'),
      angularDir: relativeToConfig('angular_dir'),
      xcstringsCatalogs: catalogs,
      iosPermissionKeys: permissionKeys == null
          ? null
          : Map<String, String>.from(permissionKeys as Map<dynamic, dynamic>),
      root: p.normalize(file.absolute.parent.path),
      tokenFile: text('token_file'),
    );
  }

  /// The folder holding the ARB files for an `arb_dir` of [dir].
  ///
  /// The service writes each flavor's files in a folder of its name, so a
  /// clone of the ARB repository at `arbs` holds them in `arbs/Default`. A
  /// config naming the clone itself pulled fine, then `fl sync` handed the
  /// generator the wrong folder: it found no ARB file and had already
  /// rewritten l10n.yaml to point there.
  static String? arbFolder(final String? dir, final String? flavor) {
    if (dir == null) return null;
    bool holdsArbs(final String path) {
      final Directory folder = Directory(path);
      return folder.existsSync() &&
          folder.listSync().any((final FileSystemEntity e) =>
              e is File && p.extension(e.path) == '.arb');
    }

    if (holdsArbs(dir)) return dir;
    final String inFlavor = p.join(dir, flavor ?? 'Default');
    return holdsArbs(inFlavor) ? inFlavor : dir;
  }

  static File _findUpwards(final String from) {
    Directory dir = Directory(from);
    while (true) {
      final File candidate = File('${dir.path}/$kProjectConfigName');
      if (candidate.existsSync()) return candidate;
      final Directory parent = dir.parent;
      if (parent.path == dir.path) {
        // Reached filesystem root — return the non-existent local path so the
        // caller emits a helpful "not found" message.
        return File('$from/$kProjectConfigName');
      }
      dir = parent;
    }
  }
}

const String kDashboardUrl = 'https://app.flutterlocalisation.com';

/// Where API tokens are created and revoked.
const String kApiKeysUrl = '$kDashboardUrl/api-keys';

/// Where a token was found.
enum TokenOrigin { flag, env, tokenFile, credentialsFile, prompt }

/// Credential store for the `flk_live_…` token.
class Credentials {
  Credentials(this.token,
      {this.source = 'the --token flag', this.origin = TokenOrigin.flag});

  final String token;

  /// Where the token came from, for the message when the API rejects it.
  final String source;

  final TokenOrigin origin;

  /// The first 12 characters, as the API keys page lists the token.
  String get masked =>
      '${token.length > 12 ? token.substring(0, 12) : token.substring(0, token.length ~/ 2)}…';

  /// What to say when the service refuses this token with [reason]: which
  /// token it was and how to replace it where it came from.
  String refusedMessage(final String reason) {
    final String why = reason.trim().isEmpty ? 'refused' : reason.trim();
    final String create = 'Create a token at $kApiKeysUrl';
    return switch (origin) {
      TokenOrigin.credentialsFile =>
        'The API token saved by `fl login` in $source ($masked) was refused: '
            '$why\n$create, then either:\n'
            '  fl login --token flk_live_...   replaces the one in that file\n'
            '  "token_file": "<file>" in $kProjectConfigName   a file holding '
            'this repository\'s own token\n'
            '  export $kTokenEnvVar=flk_live_...   for one shell or a CI job',
      TokenOrigin.env =>
        'The API token in \$$kTokenEnvVar ($masked) was refused: $why\n'
            '\$$kTokenEnvVar comes before "token_file" and `fl login`. '
            '$create and set \$$kTokenEnvVar to it, or unset '
            '\$$kTokenEnvVar to use those.',
      TokenOrigin.tokenFile =>
        'The API token in $source ($masked), named by "token_file" in '
            '$kProjectConfigName, was refused: $why\n$create and write it '
            'into $source, or remove "token_file" to use \$$kTokenEnvVar or '
            'the token `fl login` saved.',
      TokenOrigin.flag =>
        'The API token passed with --token ($masked) was refused: $why\n'
            '$create and pass it instead.',
      TokenOrigin.prompt => 'The pasted API token ($masked) was refused: '
          '$why\n$create and paste that one.',
    };
  }

  /// Resolve a token from explicit arg → env var → credentials file.
  ///
  /// [credentialsFile] overrides the on-disk location (for tests); production
  /// callers omit it and the default `~/.config/...` path is used.
  static Credentials resolve({
    final String? explicit,
    final String? baseUrl,
    final File? credentialsFile,
    final String? tokenFile,
    final Map<String, String>? env,
  }) {
    if (explicit != null && explicit.isNotEmpty) return Credentials(explicit);

    final Map<String, String> environment = env ?? Platform.environment;
    final String? fromEnv = environment[kTokenEnvVar];
    if (fromEnv != null && fromEnv.isNotEmpty) {
      return Credentials(fromEnv,
          source: '\$$kTokenEnvVar', origin: TokenOrigin.env);
    }

    if (tokenFile != null && tokenFile.isNotEmpty) {
      final String home =
          environment['HOME'] ?? environment['USERPROFILE'] ?? '';
      final String path = tokenFile.startsWith('~/')
          ? p.join(home, tokenFile.substring(2))
          : tokenFile;
      final File f = File(path);
      final String token = f.existsSync() ? f.readAsStringSync().trim() : '';
      if (token.isEmpty) {
        throw AuthConfigException(
            '"token_file" in $kProjectConfigName names $path, which '
            '${f.existsSync() ? 'is empty' : 'does not exist'}. Put the '
            'project\'s flk_live_ token in it, or remove "token_file".');
      }
      return Credentials(token, source: path, origin: TokenOrigin.tokenFile);
    }

    final File file = credentialsFile ?? _credentialsFile();
    if (file.existsSync()) {
      try {
        final Map<String, dynamic> data =
            jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
        // Prefer a base-url-specific token, else a default one.
        final Map<String, dynamic> byHost =
            (data['tokens'] as Map<String, dynamic>?) ??
                const <String, dynamic>{};
        final String? scoped =
            baseUrl != null ? byHost[baseUrl] as String? : null;
        final String? token = scoped ?? data['token'] as String?;
        if (token != null && token.isNotEmpty) {
          return Credentials(token,
              source: file.path, origin: TokenOrigin.credentialsFile);
        }
      } catch (_) {
        // fall through to the error below
      }
    }

    throw AuthConfigException(
      'No API token found. Create one at $kApiKeysUrl, then run '
      '`fl login --token flk_live_...`, set \$$kTokenEnvVar, or name a file '
      'holding it as "token_file" in $kProjectConfigName.',
    );
  }

  /// Persist a token to `~/.config/flutterlocalisation/credentials.json` (chmod 600).
  static void save(final String token, {final String? baseUrl}) {
    final File file = _credentialsFile();
    file.parent.createSync(recursive: true);

    Map<String, dynamic> data = <String, dynamic>{};
    if (file.existsSync()) {
      try {
        data = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      } catch (_) {
        data = <String, dynamic>{};
      }
    }
    if (baseUrl != null) {
      final Map<String, dynamic> byHost =
          (data['tokens'] as Map<String, dynamic>?) ?? <String, dynamic>{};
      byHost[baseUrl] = token;
      data['tokens'] = byHost;
    } else {
      data['token'] = token;
    }
    file.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(data));
    _chmod600(file);
  }

  static File _credentialsFile() {
    final String home = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.current.path;
    return File('$home/.config/flutterlocalisation/credentials.json');
  }

  static void _chmod600(final File file) {
    if (Platform.isWindows) return;
    try {
      Process.runSync('chmod', <String>['600', file.path]);
    } catch (_) {
      // best effort
    }
  }
}
