#!/usr/bin/env dart

/// `fl_mcp` — Model Context Protocol server for FlutterLocalisation.
///
/// Exposes translation-key management to Claude, GitHub Copilot or any MCP client over stdio, reusing the
/// same `Operations` core as the `fl` CLI. The token is a *workspace* credential, so the
/// server discovers projects itself — users pick a project **by name** (via `list_projects`
/// or a `project` argument); they never hand-type a numeric id.
///
/// Mutating tools follow a **preview → apply** split: dry-run unless called with
/// `"apply": true`, so the human confirms the diff before anything is written.
///
/// Configuration via environment (set in the MCP client config):
///   FL_API_TOKEN   scoped flk_live_ token. Optional if you've run `fl login`
///                  (the token in ~/.config/flutterlocalisation/credentials.json
///                  is used as a fallback, same resolution as the `fl` CLI).
///   FL_BASE_URL    (optional)  defaults to `base_url` in flutterlocalisation.json,
///                  else https://api.flutterlocalisation.com
///   FL_PROJECT     (optional)  default project name or id; else the one
///                  flutterlocalisation.json names in the folder it starts in
///   FL_FLAVOR      (optional)  default flavor
///
/// Run: `dart run flutter_localisation:fl_mcp`
library;

import 'package:flutter_localisation_cli/src/answer_size.dart';
import 'package:flutter_localisation_cli/src/run_by.dart';
import 'package:flutter_localisation_cli/src/self_update.dart';
import 'package:flutter_localisation_cli/src/local_edits.dart';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_localisation_cli/src/angular.dart';
import 'package:flutter_localisation_cli/src/ngx.dart';
import 'package:path/path.dart' as path;
import 'package:flutter_localisation_cli/src/arb_sync.dart';
import 'package:flutter_localisation_cli/src/config.dart';
import 'package:flutter_localisation_cli/src/exceptions.dart';
import 'package:flutter_localisation_cli/src/glossary.dart';
import 'package:flutter_localisation_cli/src/l10n_doctor.dart';
import 'package:flutter_localisation_cli/src/locales.dart';
import 'package:flutter_localisation_cli/src/management_client.dart';
import 'package:flutter_localisation_cli/src/platform.dart';
import 'package:flutter_localisation_cli/src/native_sync.dart';
import 'package:flutter_localisation_cli/src/xcstrings.dart';
import 'package:flutter_localisation_cli/src/operations.dart';
import 'package:flutter_localisation_cli/src/project_resolver.dart';
import 'package:flutter_localisation_cli/src/repo_locales.dart';
import 'package:flutter_localisation_cli/src/repo_platforms.dart';
import 'package:flutter_localisation_cli/src/version.dart';

const String _protocolVersion = '2024-11-05';
const String _serverName = 'flutter-localisation';
const String _serverVersion = kCliVersion;

/// Top-level guidance handed to the AI client in the `initialize` reply (the MCP
/// `instructions` field). Frames the whole tool set so a model understands the
/// SaaS is the source of truth before it touches a single string.
const String _serverInstructions =
    'FlutterLocalisation is the SOURCE OF TRUTH for this project\'s UI strings. '
    'The ARB files and generated localization Dart in the consuming repo are '
    'produced by this backend + `fl` codegen and are write-protected there — '
    'never tell the user to hand-edit them, and never edit them yourself. '
    'To add or change a string, use these tools (add_string / edit_string / '
    'import_arb) or the dashboard, then call pull_arbs to bring the ARBs down '
    'into the repo (or have the user run `fl sync`, which also regenerates the '
    'Dart). Never run git yourself in the ARB directory: it is generated output '
    'the backend owns, and pull_arbs already handles a dirty or diverged clone, '
    'a missing remote and a repo it cannot reach. '
    'WORK IN BULK. Adding or translating N strings must cost O(1) requests, not '
    'O(N): collect them into an .arb file and call import_arb ONCE with '
    'translate=true — it creates every key across every locale and '
    'batch-translates server-side. To populate a NEW locale, call add_language '
    'with auto_translate=true — that back-fills every existing key in one '
    'server-side pass; never walk the keys yourself. '
    'add_string is for a SINGLE one-off key. A loop over add_string, edit_string '
    'or translate_key is always the wrong shape, and it is enforced in two '
    'places: this server refuses add_string after a handful of applied calls, '
    'and the backend rate-limits single-key creation to 10/min and answers with '
    'a 429 naming the bulk endpoint. Neither is a signal to sleep and retry — '
    'backing off just runs the same wrong algorithm slower. Switch to the bulk '
    'call. '
    'If a bulk call reports that nothing was translated, FIX THE BULK CALL — its '
    'message says how (usually: import against the base language so every locale '
    'is seeded) — rather than falling back to per-key writes. A silent "nothing '
    'to translate" used to be the trap that pushed callers into ~700-request '
    'loops; it is now a hard error for exactly that reason. '
    'Mutating tools are preview-by-default: pass '
    '"apply": true only after the user confirms the diff. If git sync is '
    'disconnected (see the warning in list_projects), the change is saved '
    'server-side but ARBs will not update until the user reconnects GitHub in '
    'the dashboard — surface that rather than editing files directly.';

/// How many single-key `add_string` writes one session may make before the
/// server stops it and points at `import_arb`.
///
/// Prose in a tool description does not survive a model that has decided to
/// loop, so the limit is enforced rather than documented. Five is above any
/// genuine one-off edit session and far below the hundreds that a bulk import
/// should have been.
const int _kAddStringLoopLimit = 5;

int _appliedAddStrings = 0;

late final ManagementClient _client;
ProjectConfig? _config;
late final ProjectResolver _resolver;

Future<void> main(final List<String> args) async {
  final int? newer = await runNewerIfAny(args);
  if (newer != null) exit(newer);
  _bootstrap();

  final Stream<String> lines =
      stdin.transform(utf8.decoder).transform(const LineSplitter());

  await for (final String line in lines) {
    final String trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(trimmed) as Map<String, dynamic>;
    } catch (_) {
      continue;
    }
    await _handle(msg);
  }
}

/// The token in use, named with where it came from when it is refused.
Credentials? _credentials;

void _bootstrap() {
  final Map<String, String> env = Platform.environment;
  ProjectConfig? cfg;
  try {
    cfg = ProjectConfig.load();
    _config = cfg;
  } on Object {
    cfg = null;
  }
  final String? envUrl = env['FL_BASE_URL'];
  final String baseUrl = envUrl != null && envUrl.isNotEmpty
      ? envUrl
      : cfg?.baseUrl ?? kDefaultBaseUrl;
  final String token;
  try {
    // Resolve the token the same way the `fl` CLI does: $FL_API_TOKEN first,
    // then ~/.config/flutterlocalisation/credentials.json (written by
    // `fl login`). Previously fl_mcp only read $FL_API_TOKEN, forcing users to
    // duplicate the token into their MCP config even after `fl login`.
    final String? tokenFile = cfg?.tokenFile;
    _credentials = Credentials.resolve(baseUrl: baseUrl, tokenFile: tokenFile);
    token = _credentials!.token;
  } on AuthConfigException catch (e) {
    stderr.writeln('fl_mcp: ${e.message}');
    exit(64);
  }
  _client = ManagementClient(
    baseUrl: baseUrl,
    token: token,
    clientName: 'fl_mcp',
  );
  narrowToRepo(_client, cfg ?? ProjectConfig(baseUrl: baseUrl),
      (final String line) {
    stderr.writeln('fl_mcp: $line');
    _repoNotices.add(line);
  });
  _resolver = ProjectResolver(
    _client,
    // FL_PROJECT (name or id), the legacy FL_PROJECT_ID, else the project the
    // repository's flutterlocalisation.json names, as `fl` does.
    defaultProject:
        env['FL_PROJECT'] ?? env['FL_PROJECT_ID'] ?? cfg?.projectSelector,
    defaultFlavor: env['FL_FLAVOR'],
    // A hint: a call that names another project is not held to this flavor.
    flavorHint: cfg?.flavor ?? cfg?.arbDirFlavor,
  );
  final String? named = cfg?.project ?? cfg?.projectSelector;
  stderr.writeln('fl_mcp: ready @ $baseUrl '
      '(${named == null ? 'workspace-scoped; pick projects by name' : 'project "$named" unless a call names another'}).');
}

Future<void> _handle(final Map<String, dynamic> msg) async {
  final Object? id = msg['id'];
  final String method = (msg['method'] ?? '') as String;

  switch (method) {
    case 'initialize':
      // The agent names itself here ("claude-code", "github-copilot"); a
      // server started by one that does not is named from the environment.
      final Object? info =
          (msg['params'] as Map<String, dynamic>?)?['clientInfo'];
      final String agent =
          runByName(info is Map ? '${info['name'] ?? ''}' : '');
      if (agent.isNotEmpty && runBy().isNotEmpty) _client.startedBy = agent;
      _reply(id, <String, dynamic>{
        'protocolVersion': _protocolVersion,
        'capabilities': <String, dynamic>{'tools': <String, dynamic>{}},
        'serverInfo': <String, dynamic>{
          'name': _serverName,
          'version': _serverVersion,
        },
        'instructions': _serverInstructions,
      });
      return;
    case 'ping':
      _reply(id, <String, dynamic>{});
      return;
    case 'tools/list':
      _reply(id, <String, dynamic>{'tools': toolDefinitions()});
      return;
    case 'tools/call':
      await _callTool(
        id,
        (msg['params'] ?? const <String, dynamic>{}) as Map<String, dynamic>,
      );
      return;
    case 'notifications/initialized':
    case 'notifications/cancelled':
      return;
    default:
      if (id != null) {
        _error(id, -32601, 'Method not found: $method');
      }
  }
}

// --------------------------------------------------------------------------- //
// Tools
// --------------------------------------------------------------------------- //

/// Shared project/flavor selectors added to every project-scoped tool.
/// A string argument, null when absent or empty: tool callers send "" for
/// arguments they do not use.
String? _textArg(final Map<String, dynamic> a, final String name) {
  final Object? v = a[name];
  return v is String && v.isNotEmpty ? v : null;
}

/// `platforms`, null when absent or empty for the same reason; ["all"] is
/// every platform.
List<String>? _platformsArg(final Map<String, dynamic> a) {
  final List<dynamic>? raw = a['platforms'] as List<dynamic>?;
  if (raw == null || raw.isEmpty) return null;
  return parsePlatformList(raw.cast<String>());
}

Map<String, int>? _maxLengthArg(final Map<String, dynamic> a) {
  final Map<String, dynamic>? raw = a['max_length'] as Map<String, dynamic>?;
  if (raw == null || raw.isEmpty) return null;
  return parseMaxLengths(<String>[
    for (final MapEntry<String, dynamic> e in raw.entries)
      '${e.key}=${e.value}',
  ]);
}

Map<String, dynamic> get _projectProps => <String, dynamic>{
      'project': <String, dynamic>{
        'type': 'string',
        'description':
            'Project name or id. Optional if there is only one project or a default is set. '
                'Call list_projects to see the options.',
      },
      'flavor': <String, dynamic>{
        'type': 'string',
        'description':
            'Flavor name. Optional if the project has a single flavor.',
      },
    };

List<Map<String, dynamic>> toolDefinitions() => <Map<String, dynamic>>[
      <String, dynamic>{
        'name': 'sync_native_locales',
        'description':
            "Declare the app's locales to iOS and Android, and translate the "
                'iOS permission alerts. Writes CFBundleLocalizations into '
                'Info.plist, res/xml/locales_config.xml on Android, and one '
                '<code>.lproj/InfoPlist.strings per locale registered with the '
                'Xcode target. Use it after adding or removing a locale — none '
                'of these files come from the ARBs, and nothing at runtime '
                'notices when they are stale: the store page just quietly '
                'claims one language, and the camera prompt stays English. '
                'Offline, no token. Call with apply=false first to see what is '
                'stale. The permission sentences come from '
                '<ios-target>/InfoPlist.copy.json, which the model should '
                'write and translate itself — they are not ARB keys and never '
                'reach Dart.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'project_root': <String, dynamic>{
              'type': 'string',
              'description':
                  'Path to the Flutter project root. Defaults to the working '
                      'directory the server was started in.',
            },
            'apply': <String, dynamic>{
              'type': 'boolean',
              'description':
                  'false (default) reports what is stale; true writes it.',
            },
          },
        },
      },
      <String, dynamic>{
        'name': 'check_l10n_setup',
        'description': "Check the app's gen-l10n setup against current Flutter: "
            'synthetic-package: true in l10n.yaml (a hard error since '
            'Flutter 3.47), a missing `generate: true` in pubspec.yaml, and '
            'imports of package:flutter_gen/gen_l10n, which no longer '
            'exists, and, once the app depends on material_ui, the gen-l10n '
            'localizationsDelegates list that leaves Material widgets '
            'without strings, and a project still on the discontinued '
            'intl_utils. Use it when the build says AppLocalizations or '
            'package:flutter_gen is not found, or after a Flutter upgrade. '
            'In an Angular app (angular.json) it checks the i18n setup instead: '
            '@angular/localize, extract-i18n writing ARB, messages.arb present '
            'with an @@id on every message and no plural inside a sentence, and '
            'every messages.<locale>.arb listed under i18n.locales. '
            'Offline, no token. Call with apply=false first.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'project_root': <String, dynamic>{
              'type': 'string',
              'description':
                  'Path to the Flutter project root. Defaults to the working '
                      'directory the server was started in.',
            },
            'apply': <String, dynamic>{
              'type': 'boolean',
              'description':
                  'false (default) reports; true rewrites the files.',
            },
          },
        },
      },
      <String, dynamic>{
        'name': 'list_projects',
        'description':
            'List the projects (with their flavors and locales) this token can access. '
                'Call this first so the user can pick a project by name.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{},
        },
      },
      <String, dynamic>{
        'name': 'project_repo',
        'description':
            'Get the ARB git repo URL the backend pushes generated ARBs to (set in the '
                'dashboard → Project → Git). Use this to find the repo to clone into '
                'arb_dir before running codegen. Read-only.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{..._projectProps},
        },
      },
      <String, dynamic>{
        'name': 'list_status',
        'description':
            'Show translation completion per locale for a project/flavor. Read-only.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{..._projectProps},
        },
      },
      <String, dynamic>{
        'name': 'add_string',
        'description': 'Add ONE new translation key with its base-language value. Set translate=true to '
            'AI-fill all other locales. Preview by default; pass apply=true to write. '
            'DO NOT CALL THIS IN A LOOP: it costs one request per key plus one per '
            'locale, and the server refuses after '
            '$_kAddStringLoopLimit applied calls in a session. Adding two or more keys '
            'is always import_arb instead — one request for every key and locale.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'key': <String, dynamic>{
              'type': 'string',
              'description': 'The translation key.'
            },
            'value': <String, dynamic>{
              'type': 'string',
              'description': 'Base-language value.'
            },
            'translate': <String, dynamic>{
              'type': 'boolean',
              'description': 'AI-translate all other locales after adding.',
              'default': false,
            },
            'description': <String, dynamic>{
              'type': 'string',
              'description': 'Key description (ARB @key.description).',
            },
            'placeholders': <String, dynamic>{
              'type': 'object',
              'description':
                  'Placeholder metadata: map of name → {type: "String|int|num|double|DateTime", '
                      'format?: "<ICU format, e.g. decimalPattern>"}. Omit to let the backend '
                      'auto-detect {name} tokens.',
              'additionalProperties': <String, dynamic>{
                'type': 'object',
                'properties': <String, dynamic>{
                  'type': <String, dynamic>{'type': 'string'},
                  'format': <String, dynamic>{'type': 'string'},
                },
              },
            },
            'platforms': <String, dynamic>{
              'type': 'array',
              'items': <String, dynamic>{
                'type': 'string',
                'enum': <String>[...platformWires(AppPlatform.values), 'all'],
              },
              'description':
                  'Platforms the key ships to, e.g. ["ios", "angular"]. ["all"] '
                      'ships it to every platform of the project (the default). '
                      'Omit to leave it as it is.',
            },
            'max_length': <String, dynamic>{
              'type': 'object',
              'description':
                  'Longest text per target in characters, e.g. {"ios": 40}; 0 '
                      'removes a limit. Omit to leave them as they are.',
              'additionalProperties': <String, dynamic>{'type': 'integer'},
            },
            'apply': <String, dynamic>{
              'type': 'boolean',
              'description':
                  'false = preview only (default); true = actually write.',
              'default': false,
            },
            'force': <String, dynamic>{
              'type': 'boolean',
              'description':
                  'Bypass the anti-loop limit for a genuine one-off key. Never set this '
                      'to work through a list of keys — use import_arb.',
              'default': false,
            },
            ..._projectProps,
          },
          'required': <String>['key', 'value'],
        },
      },
      <String, dynamic>{
        'name': 'edit_string',
        'description': "Edit one locale's value of an existing key. With target, "
            'writes that target\'s text instead of the full text (a short '
            'version for iOS, a device): targets without one get the full '
            'text; an empty value with a target removes it. platforms and '
            'max_length change the key. Preview by default; apply=true writes.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'key': <String, dynamic>{'type': 'string'},
            'locale': <String, dynamic>{
              'type': 'string',
              'description': 'e.g. fr; the base language when omitted, as '
                  'for a change of platforms or max_length only.'
            },
            'value': <String, dynamic>{'type': 'string'},
            'description': <String, dynamic>{
              'type': 'string',
              'description': 'Key description (ARB @key.description).',
            },
            'placeholders': <String, dynamic>{
              'type': 'object',
              'description':
                  'Placeholder metadata: map of name → {type: "String|int|num|double|DateTime", '
                      'format?: "<ICU format, e.g. decimalPattern>"}.',
              'additionalProperties': <String, dynamic>{
                'type': 'object',
                'properties': <String, dynamic>{
                  'type': <String, dynamic>{'type': 'string'},
                  'format': <String, dynamic>{'type': 'string'},
                },
              },
            },
            'target': <String, dynamic>{
              'type': 'string',
              'enum': kTextTargets,
              'description':
                  'The target whose text value is, e.g. ios or ios/applewatch.',
            },
            'platforms': <String, dynamic>{
              'type': 'array',
              'items': <String, dynamic>{
                'type': 'string',
                'enum': <String>[...platformWires(AppPlatform.values), 'all'],
              },
              'description':
                  'Platforms the key ships to, e.g. ["ios", "angular"]. ["all"] '
                      'ships it to every platform of the project (the default). '
                      'Omit to leave it as it is.',
            },
            'max_length': <String, dynamic>{
              'type': 'object',
              'description':
                  'Longest text per target in characters, e.g. {"ios": 40}; 0 '
                      'removes a limit. Omit to leave them as they are.',
              'additionalProperties': <String, dynamic>{'type': 'integer'},
            },
            'apply': <String, dynamic>{'type': 'boolean', 'default': false},
            ..._projectProps,
          },
          'required': <String>['key'],
        },
      },
      <String, dynamic>{
        'name': 'show_string',
        'description':
            'Read one key: its text in every locale, its target texts (ios, '
                'flutter, ...) with their review flags, its platforms and max '
                'lengths. Changes nothing.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'key': <String, dynamic>{'type': 'string'},
            ..._projectProps,
          },
          'required': <String>['key'],
        },
      },
      <String, dynamic>{
        'name': 'delete_string',
        'description':
            'Delete a key entirely (all locales) or, with locale, just one locale. '
                'Preview by default; apply=true writes.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'key': <String, dynamic>{'type': 'string'},
            'locale': <String, dynamic>{
              'type': 'string',
              'description': 'Optional; omit to delete all locales of the key.',
            },
            'apply': <String, dynamic>{'type': 'boolean', 'default': false},
            ..._projectProps,
          },
          'required': <String>['key'],
        },
      },
      <String, dynamic>{
        'name': 'translate_key',
        'description':
            "AI-translate a key's locales. Default: only missing locales. all=true does every "
                'non-base locale; or pass a specific locales list. Preview by default; apply=true writes.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'key': <String, dynamic>{'type': 'string'},
            'all': <String, dynamic>{'type': 'boolean', 'default': false},
            'locales': <String, dynamic>{
              'type': 'array',
              'items': <String, dynamic>{'type': 'string'},
            },
            'target': <String, dynamic>{
              'type': 'string',
              'enum': kTextTargets,
              'description':
                  'Translate this target\'s text from the base language\'s '
                      'instead of the full text: by default where it is missing or '
                      'outdated.',
            },
            'apply': <String, dynamic>{'type': 'boolean', 'default': false},
            ..._projectProps,
          },
          'required': <String>['key'],
        },
      },
      <String, dynamic>{
        'name': 'add_language',
        'description': 'Add one or MORE locales to the flavor. With auto_translate=true the backend '
            'AI-fills EVERY existing key for those locales, and keeps translating keys '
            'added later. This is the ONLY correct way to populate a new language — '
            'never iterate keys with translate_key or add_string to do it. '
            'PASS EVERY LOCALE YOU WANT IN `codes` — one call, not one call per '
            'locale; a loop over this tool is refused. Base languages are ordered '
            'first automatically, so you can pass "zh-Hant" and "zh" together. '
            'Preview by default; apply=true writes.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'codes': <String, dynamic>{
              'type': 'array',
              'items': <String, dynamic>{'type': 'string'},
              'description':
                  'Locale codes to add, e.g. ["id","th","hi"]. Pass ALL of them '
                      'at once.',
            },
            'code': <String, dynamic>{
              'type': 'string',
              'description':
                  'Deprecated single-locale form; prefer `codes`. Only for a '
                      'genuine one-off.',
            },
            'auto_translate': <String, dynamic>{
              'type': 'boolean',
              'description':
                  'AI-fill every existing key for the new locale, server-side, in this '
                      'same request. Almost always what you want.',
              'default': false,
            },
            'apply': <String, dynamic>{'type': 'boolean', 'default': false},
            ..._projectProps,
          },
        },
      },
      <String, dynamic>{
        'name': 'retranslate',
        'description': 'Bulk-fix locales that are filled but NOT translated. Finds every value that '
            'is empty, or still byte-identical to the source and not yet marked '
            'checked, and AI-translates it across whole locales in batched requests. '
            'list_status and list_languages count them as "untranslated": the rows '
            'are filled, with the source text, so the app ships in the source '
            'language. translate_key cannot fix it: those rows are not "missing", and it '
            'is one key per call. Values that are correctly identical to the source '
            '(loanwords, product names, notation) should be marked checked, which '
            'excludes them from future runs. changed=true also redoes every value '
            'whose base text was edited after it was translated (the result of an '
            'edit, and of this tool without it, counts them as "outdated"). '
            'keys redoes chosen strings, whatever state they are in. '
            'Preview by default; apply=true writes.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'keys': <String, dynamic>{
              'type': 'array',
              'items': <String, dynamic>{'type': 'string'},
              'description':
                  'Translate only these keys again, reviewed or not, in one '
                      'request. Use this instead of translate_key per key.',
            },
            'locales': <String, dynamic>{
              'type': 'array',
              'items': <String, dynamic>{'type': 'string'},
              'description':
                  'Locale code(s) to repair. OMIT THIS to repair every locale in '
                      'one pass — that is almost always correct and costs the same '
                      'rows. Calling this tool once per locale is refused.',
            },
            'accept_unchanged': <String, dynamic>{
              'type': 'boolean',
              'default': false,
              'description':
                  'Mark every value that came back identical to the source as '
                      'checked, excluding it from future runs. Without this, a '
                      'correctly-identical row (a loanword, a product name) is '
                      're-translated and re-reported on every run for ever. '
                      'Review the "unchanged" list from a previous run first.',
            },
            'include_variants': <String, dynamic>{
              'type': 'boolean',
              'default': false,
              'description':
                  'Also send values identical to the source in variants of the '
                      'base language (en-GB, en-US for an en base). Skipped by '
                      'default, since matching the source is usually correct '
                      'there.',
            },
            'changed': <String, dynamic>{
              'type': 'boolean',
              'default': false,
              'description':
                  'Also redo every value whose base text changed after it was '
                      'translated. The old translation is overwritten, '
                      'reviewed or not.',
            },
            'target': <String, dynamic>{
              'type': 'string',
              'enum': kTextTargets,
              'description':
                  'Translate this target\'s texts instead: every one the base '
                      'language has and a locale is missing, or that is outdated.',
            },
            'apply': <String, dynamic>{'type': 'boolean', 'default': false},
            ..._projectProps,
          },
        },
      },
      <String, dynamic>{
        'name': 'shorten',
        'description': 'Write, from the full text, a text for one target that fits '
            'its max length (a short version for iOS, say), for the keys named '
            'or every key over the limit, in the base language and the locales '
            'named. Preview by default; apply=true writes.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'target': <String, dynamic>{
              'type': 'string',
              'enum': kTextTargets,
              'description':
                  'The target to shorten for. Optional when the keys have a '
                      'max length for one target only.',
            },
            'keys': <String, dynamic>{
              'type': 'array',
              'items': <String, dynamic>{'type': 'string'},
              'description':
                  'Keys to shorten; omit for every key over the limit.',
            },
            'locales': <String, dynamic>{
              'type': 'array',
              'items': <String, dynamic>{'type': 'string'},
              'description': 'Other locales to shorten in besides the base.',
            },
            'apply': <String, dynamic>{'type': 'boolean', 'default': false},
            ..._projectProps,
          },
        },
      },
      <String, dynamic>{
        'name': 'glossary',
        'description': 'The project glossary: terms the translator must handle the same way in '
            'every string. A term is either kept exactly as written in every locale '
            '(keep=true: brand and product names, which are otherwise translated '
            'like ordinary words) or pinned to one translation per locale '
            '(translations={"de": "Schnipsel"}). action=list shows the glossary; '
            'add creates or updates one term; remove deletes one; suggest lists '
            'likely terms (project name, recurring names, acronyms); apply '
            're-translates the strings containing glossary terms so translations '
            'made before a term existed follow it. Writes need apply=true.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'action': <String, dynamic>{
              'type': 'string',
              'enum': <String>['list', 'add', 'remove', 'suggest', 'apply'],
            },
            'term': <String, dynamic>{'type': 'string'},
            'keep': <String, dynamic>{'type': 'boolean', 'default': false},
            'translations': <String, dynamic>{
              'type': 'object',
              'additionalProperties': <String, dynamic>{'type': 'string'},
              'description': 'Locale code -> pinned translation.',
            },
            'note': <String, dynamic>{'type': 'string'},
            'terms': <String, dynamic>{
              'type': 'array',
              'items': <String, dynamic>{'type': 'string'},
              'description': 'apply: only strings containing these terms.',
            },
            'apply': <String, dynamic>{'type': 'boolean', 'default': false},
            ..._projectProps,
          },
          'required': <String>['action'],
        },
      },
      <String, dynamic>{
        'name': 'language_style',
        'description': 'How translations address the reader per locale: formal (Sie, vous, usted, '
            'Lei...) or informal (du, tu, tú...), plus free instructions. Regional '
            'variants (de-AT, de-CH) follow their language unless set themselves. '
            'action=list shows every locale and where its style comes from; set '
            'changes one; clear removes one. For one rule in every language, '
            'present and future ("Never use a dash"), pass all=true with '
            'instructions and no locale; clear with all=true removes it. Existing '
            'translations keep their wording until re-translated (glossary '
            'action=apply with all).',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'action': <String, dynamic>{
              'type': 'string',
              'enum': <String>['list', 'set', 'clear'],
            },
            'locale': <String, dynamic>{'type': 'string'},
            'formality': <String, dynamic>{
              'type': 'string',
              'enum': <String>['', 'formal', 'informal'],
            },
            'instructions': <String, dynamic>{'type': 'string'},
            'all': <String, dynamic>{
              'type': 'boolean',
              'default': false,
              'description':
                  'The instructions apply to every language of the project.',
            },
            'apply': <String, dynamic>{'type': 'boolean', 'default': false},
            ..._projectProps,
          },
          'required': <String>['action'],
        },
      },
      <String, dynamic>{
        'name': 'lock_keys',
        'description':
            'Mark keys as never translated (lock=true): every locale shows the base '
                'text as written and the key is never sent to the translator. For URLs, '
                'code samples, names that are a whole string. lock=false makes them '
                'translatable again. Writes need apply=true.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'keys': <String, dynamic>{
              'type': 'array',
              'items': <String, dynamic>{'type': 'string'},
            },
            'lock': <String, dynamic>{'type': 'boolean', 'default': true},
            'apply': <String, dynamic>{'type': 'boolean', 'default': false},
            ..._projectProps,
          },
          'required': <String>['keys'],
        },
      },
      <String, dynamic>{
        'name': 'list_languages',
        'description':
            'List the locales on the flavor with how many keys each has filled. Use this '
                'before adding a language, and to confirm a back-fill actually landed.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{..._projectProps},
        },
      },
      <String, dynamic>{
        'name': 'import_arb',
        'description': 'Bulk-create keys by importing a whole ARB file, an Xcode String Catalog '
            '(.xcstrings) or an Angular ARB (messages.arb from `ng extract-i18n --format=arb`, '
            'or a messages.<locale>.arb) or an ngx-translate <locale>.json (one language, its '
            'name or `language` picks it) in ONE request, the right tool for adding MANY strings at '
            'once. Put all the strings in an ARB JSON (a flat {"key":"value"} map, '
            '@-metadata allowed) and import it, instead of many add_string calls. '
            'Provide `path` (a file on disk) or `content` (raw JSON). A String '
            'Catalog carries every locale and names its source language, and an '
            'Angular file names its locale, so `language` is ignored for both. '
            'Angular messages need an @@id, and a plural or select must be the whole '
            'message; the result lists any that were left out. translate=true batch-translates the other '
            'locales after import (one batch call, not per key). Preview by default: '
            'the preview lists the keys the import would add, the ones whose text differs '
            'and the ones only the service has; apply=true writes. prune=true (source file '
            'only) also deletes the keys only the service has.',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'path': <String, dynamic>{
              'type': 'string',
              'description':
                  'Path to an ARB, .xcstrings or ngx-translate .json file to import.',
            },
            'content': <String, dynamic>{
              'type': 'string',
              'description':
                  'Raw ARB or String Catalog JSON, as an alternative to path.',
            },
            'language': <String, dynamic>{
              'type': 'string',
              'description':
                  'Locale the file represents (default: the one the file names in '
                      '@@locale or its file name, else the base language).',
            },
            'overwrite': <String, dynamic>{
              'type': 'boolean',
              'description': 'Overwrite values of keys that already exist.',
              'default': false,
            },
            'confirm_language': <String, dynamic>{
              'type': 'boolean',
              'description':
                  'The service refuses a file sent as the source language '
                      'when it reads as another language. Set this only after '
                      'the user confirms the file really is in `language`.',
              'default': false,
            },
            'translate': <String, dynamic>{
              'type': 'boolean',
              'description': 'Create the keys AND translate them into every other '
                  'locale in the same request. The backend does the filling, so '
                  'there is no separate discovery-and-translate round trip.',
              'default': false,
            },
            'prune': <String, dynamic>{
              'type': 'boolean',
              'description':
                  'Source file only: after the import, delete the keys '
                      'the service has and the file no longer does.',
              'default': false,
            },
            'apply': <String, dynamic>{
              'type': 'boolean',
              'description':
                  'false = preview only (default); true = actually write.',
              'default': false,
            },
            ..._projectProps,
          },
        },
      },
      <String, dynamic>{
        'name': 'pull_arbs',
        'description': 'Bring the repo\'s ARB files (and the String Catalogs of a project that '
            'ships iOS, and the messages.<locale>.arb files of one that ships Angular, '
            'written from the API into angular_dir with the locales listed in angular.json) '
            'in line with the service, the step after any write. Uses the git mirror when there is a usable one and the API when '
            'there is not, so a dirty clone, a stale local commit, a wrong git '
            'credential or an unlinked repo can never block it. Never run git '
            'commands in the ARB directory yourself. It refuses only when the '
            'files hold keys or texts the service does not have (they would be '
            'overwritten away) — import those first, or pass adopt=true to import '
            'them as part of the pull. After it lands, the Dart still has to be '
            'regenerated in the app repo (`dart run flutter_localisation <arb_root> '
            '<flavor>`, or `fl sync` which does all three steps).',
        'inputSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'dir': <String, dynamic>{
              'type': 'string',
              'description':
                  'ARB directory (default: arb_dir from flutterlocalisation.json; '
                      'xcstrings_dir for the catalogs of an iOS project).',
            },
            'adopt': <String, dynamic>{
              'type': 'boolean',
              'description':
                  'Import keys and texts that exist only on disk instead of refusing.',
              'default': false,
            },
            'discard_local': <String, dynamic>{
              'type': 'boolean',
              'description':
                  'Take the service copy even though local-only keys would be lost.',
              'default': false,
            },
            'apply': <String, dynamic>{
              'type': 'boolean',
              'description':
                  'false = preview only (default); true = write the files.',
              'default': false,
            },
            ..._projectProps,
          },
        },
      },
    ];

Future<void> _callTool(
    final Object? id, final Map<String, dynamic> params) async {
  final String name = (params['name'] ?? '') as String;
  final Map<String, dynamic> a = (params['arguments'] ??
      const <String, dynamic>{}) as Map<String, dynamic>;
  final bool apply = (a['apply'] ?? false) as bool;

  try {
    if (name == 'check_l10n_setup') {
      final Directory root = Directory(
        (a['project_root'] as String?) ?? Directory.current.path,
      );
      if (!root.existsSync()) {
        _toolResult(id, <String, dynamic>{
          'ok': false,
          'message': 'No such directory: ${root.path}',
        });
        return;
      }
      final List<AppPlatform>? pinned = pinnedPlatformsAt(root.path);
      final L10nDoctorReport r = holdsPlatform(pinned, AppPlatform.flutter)
          ? checkL10nSetup(root, fix: apply)
          : L10nDoctorReport(<L10nIssue>[], applicable: false);
      final int fixed = r.issues.where((final L10nIssue i) => i.fixed).length;
      if (holdsPlatform(pinned, AppPlatform.ngx) &&
          usesNgxTranslate(root.path) &&
          !r.applicable) {
        _toolResult(id, <String, dynamic>{
          'ok': true,
          'ngx': true,
          'message': 'ngx-translate app: its <locale>.json files need no build '
              'setup. `pull_arbs` writes them.',
        });
        return;
      }
      if (holdsPlatform(pinned, AppPlatform.angular) &&
          looksLikeLocalizeApp(root.path) &&
          !r.applicable) {
        String dir = angularExtractDir(root.path) ?? kAngularDefaultDir;
        try {
          final ProjectConfig cfg = ProjectConfig.load(
              path: File('${root.path}/$kProjectConfigName').path);
          if (cfg.angularDir != null) {
            dir = path.relative(cfg.angularDir!, from: root.path);
          }
        } on ConfigException {
          // Before `fl init`: Angular's own folder.
        }
        final List<String> issues = angularSetupIssues(root.path, dir);
        _toolResult(id, <String, dynamic>{
          'ok': issues.isEmpty,
          'angular': <String, dynamic>{'issues': issues, 'dir': dir},
          'message': issues.isEmpty
              ? 'Angular i18n setup is in place.'
              : '${issues.length} Angular i18n issue(s):\n${issues.join('\n')}',
        });
        return;
      }
      _toolResult(id, <String, dynamic>{
        ...r.toJson(),
        'applied': apply,
        'message': !r.applicable
            ? 'No l10n.yaml and no package:flutter_gen import: nothing to check.'
            : r.issues.isEmpty
                ? 'gen-l10n setup is current.'
                : apply
                    ? 'Fixed $fixed of ${r.issues.length} issue(s). '
                        'Run flutter gen-l10n.'
                    : '${r.issues.length} issue(s), call again with apply=true.',
      });
      return;
    }

    // sync_native_locales touches only the local repo — no token, no project.
    if (name == 'sync_native_locales') {
      final Directory root = Directory(
        (a['project_root'] as String?) ?? Directory.current.path,
      );
      if (!root.existsSync()) {
        _toolResult(id, <String, dynamic>{
          'ok': false,
          'message': 'No such directory: ${root.path}',
        });
        return;
      }
      final NativeSyncPlan plan;
      try {
        ProjectConfig? cfg;
        try {
          cfg = ProjectConfig.load(path: '${root.path}/$kProjectConfigName');
        } on Object {
          // No config: the copy file, if any, is read as before.
        }
        plan = planNativeSync(root,
            arbDir: cfg?.arbDir, permissionKeys: cfg?.iosPermissionKeys);
      } on StateError catch (e) {
        _toolResult(id, <String, dynamic>{'ok': false, 'message': e.message});
        return;
      }
      final List<String> stale = plan.stale;
      final List<String> changed = apply ? applyNativeSync(plan) : stale;
      _toolResult(id, <String, dynamic>{
        'ok': true,
        'applied': apply,
        'locales': plan.locales,
        'message': apply
            ? 'Wrote ${changed.length} file(s) for ${plan.locales.length} locale(s).'
            : stale.isEmpty
                ? 'Already current for ${plan.locales.length} locale(s).'
                : '${stale.length} file(s) stale — call again with apply=true.',
        apply ? 'changed' : 'stale': changed
            .map((final String path) => path.startsWith(root.path)
                ? path.substring(root.path.length + 1)
                : path)
            .toList(),
        if (plan.notes.isNotEmpty) 'notes': plan.notes,
      });
      return;
    }

    // list_projects needs no project resolution.
    if (name == 'list_projects') {
      final List<ProjectSummary> projects =
          await _resolver.projects(refresh: true);
      _toolResult(id, <String, dynamic>{
        'ok': true,
        'projects': projects
            .map(
              (final ProjectSummary p) => <String, dynamic>{
                'name': p.name,
                'id': p.id,
                'workspace': p.workspace,
                'platforms': platformWires(p.platforms),
                if (p.gitNeedsReauth)
                  'warning':
                      'Git sync is disconnected — reconnect GitHub in the dashboard; '
                          'ARB files are not updating.',
                'flavors': p.flavors
                    .map(
                      (final FlavorSummary f) => <String, dynamic>{
                        'id': f.id,
                        'name': f.name,
                        'base_language': f.baseLanguage,
                        'locales': f.languages,
                      },
                    )
                    .toList(),
              },
            )
            .toList(),
      });
      return;
    }

    // Every other tool is project-scoped: resolve name/id → Operations.
    final ResolvedTarget target = await _resolver.resolve(
      project: a['project'] as String?,
      flavor: a['flavor'] as String?,
    );
    final Operations ops =
        Operations(_client, target.projectId, flavor: target.flavor);

    // The ARBs on disk, brought level with the service. Lives here rather
    // than behind an instruction to "run `fl pull`" because the agent is the
    // one that just wrote the strings, and the step it skips is the step the
    // user notices.
    if (name == 'pull_arbs') {
      final ProjectData p = await _client.getProject(target.projectId);
      if (p.repoProblem != null) {
        _toolResult(
            id, <String, dynamic>{'ok': false, 'message': p.repoProblem});
        return;
      }
      final LanguageData? base = p.baseLanguage(target.flavor);
      if (base == null) {
        _toolResult(id, <String, dynamic>{
          'ok': false,
          'message': 'Project "${p.name}" has no base language.',
        });
        return;
      }
      final ProjectConfig cfg = ProjectConfig.load();
      final String arbDir = (a['dir'] as String?) ?? cfg.arbDir ?? 'arbs';
      final String catalogDir = (a['dir'] as String?) ?? cfg.catalogDir;
      // An iOS-only project has no ARBs; its clone is the one holding the
      // catalog.
      final String dir = p.shipsFlutter ? arbDir : catalogDir;
      final String template = 'app_${base.code.replaceAll('-', '_')}.arb';
      final Set<String> serviceKeys = <String>{
        for (final TranslationEntry t in base.translations)
          if (t.key.isNotEmpty) t.key,
      };
      final File templateFile = File('$arbDir/$template');
      final File catalogFile = File('$catalogDir/$kLocalizableCatalog');
      final List<CatalogTarget>? targets =
          a['dir'] == null ? cfg.xcstringsCatalogs : null;
      final String ngxDir = (a['dir'] as String?) ?? cfg.ngxLocaleDir;
      final File ngxBase = File('$ngxDir/${ngxFileName(base.code)}');
      final LocalWork work = ops.localWork(p,
          arbDir: arbDir,
          catalogDir: catalogDir,
          ngxDir: ngxDir,
          targets: targets);
      final List<String> orphans = work.templateKeys;
      final List<String> catalogOnly = work.catalogKeys;
      final List<String> ngxOrphans = work.ngxKeys;
      final List<String> catalogOrphans = <String>[
        ...catalogOnly,
        ...ngxOrphans,
      ];
      final bool adopt = (a['adopt'] ?? false) as bool;
      final bool discardLocal = (a['discard_local'] ?? false) as bool;
      final List<CatalogConflict> conflicts = p.shipsIos && targets != null
          ? catalogConflicts(targets)
          : const <CatalogConflict>[];
      if (conflicts.isNotEmpty && !discardLocal) {
        _toolResult(id, <String, dynamic>{
          'ok': false,
          'error': 'catalog_conflicts',
          'conflicts': <Map<String, dynamic>>[
            for (final CatalogConflict c in conflicts) c.toJson(),
          ],
          'message': describeCatalogConflicts(conflicts),
        });
        return;
      }

      // A text only the files hold is lost the same way a key is.
      final List<LocalEdit> edits =
          discardLocal ? const <LocalEdit>[] : work.texts;
      if (edits.isNotEmpty &&
          orphans.isEmpty &&
          catalogOrphans.isEmpty &&
          !adopt) {
        _toolResult(id, <String, dynamic>{
          'ok': false,
          'local_only_texts': <Map<String, String>>[
            for (final LocalEdit e in edits)
              <String, String>{
                'file': e.file,
                'key': e.key,
                'local': e.local,
                'service': e.service,
              },
          ],
          'message': '${describeEdits(edits).join('\n')}\n'
              'Syncing would overwrite the file and lose them. Call again '
              'with adopt=true to import them first; discard_local=true '
              'takes the service copy instead.',
        });
        return;
      }
      if ((orphans.isNotEmpty || catalogOrphans.isNotEmpty) &&
          !adopt &&
          !discardLocal) {
        final String file = orphans.isNotEmpty
            ? template
            : ngxOrphans.isNotEmpty
                ? path.basename(ngxBase.path)
                : kLocalizableCatalog;
        _toolResult(id, <String, dynamic>{
          'ok': false,
          'local_only_keys': <String>[...orphans, ...catalogOrphans],
          'message':
              '$file holds ${orphans.length + catalogOrphans.length} key(s) '
                  'the service does not have; syncing would overwrite the file '
                  'and lose them. Import them first (import_arb), or call again '
                  'with adopt=true. discard_local=true takes the service copy '
                  'instead.',
        });
        return;
      }
      if (!apply) {
        _toolResult(id, <String, dynamic>{
          'ok': true,
          'applied': false,
          'dir': dir,
          if (p.shipsFlutter) 'template': template,
          if (p.shipsIos) 'catalog': kLocalizableCatalog,
          'service_keys': serviceKeys.length,
          if (orphans.isNotEmpty || catalogOrphans.isNotEmpty)
            'would_import': <String>[...orphans, ...catalogOrphans],
          'message': 'Would sync "$dir" to ${p.name}'
              '${orphans.isEmpty && catalogOrphans.isEmpty ? '' : ', importing '
                  '${orphans.length + catalogOrphans.length} '
                  'local-only key(s) first'}. Call again with apply=true.',
        });
        return;
      }

      final List<String> steps = <String>[];
      if (orphans.isNotEmpty && adopt) {
        final OpResult imported = await ops.adoptArbs(templateFile);
        if (!imported.ok) {
          _toolResult(id, <String, dynamic>{
            'ok': false,
            'message': 'Adopting local-only keys failed: ${imported.message}',
          });
          return;
        }
        steps.add(imported.message);
      }
      if (edits.isNotEmpty && adopt) {
        // Importing the files beside the template may have carried some.
        final List<LocalEdit> left = orphans.isEmpty
            ? edits
            : ops.unsentArbEdits(
                arbDir, await _client.getProject(ops.projectId));
        if (left.isNotEmpty) {
          final OpResult imported = await ops.adoptEdits(arbDir, left);
          if (!imported.ok) {
            _toolResult(id, <String, dynamic>{
              'ok': false,
              'message':
                  'Importing the local texts failed: ${imported.message}',
            });
            return;
          }
          steps.add(imported.message);
        }
      }
      if (ngxOrphans.isNotEmpty && adopt) {
        final OpResult imported = await ops.importArb(
          ngxBase.readAsStringSync(),
          languageCode: base.code,
          fileName: path.basename(ngxBase.path),
        );
        if (!imported.ok) {
          _toolResult(id, <String, dynamic>{
            'ok': false,
            'message': 'Adopting local-only keys failed: ${imported.message}',
          });
          return;
        }
        steps.add(imported.message);
      }
      if (catalogOnly.isNotEmpty && adopt) {
        final OpResult imported = await ops.adoptCatalog(
          targets == null
              ? catalogFile.readAsStringSync()
              : jsonEncode(mergeTargetCatalogs(targets,
                  sourceLanguage: p.baseLanguage(target.flavor)?.code ?? 'en',
                  only: catalogOnly.toSet())),
          fileName: kLocalizableCatalog,
        );
        if (!imported.ok) {
          _toolResult(id, <String, dynamic>{
            'ok': false,
            'message': 'Adopting local-only keys failed: ${imported.message}',
          });
          return;
        }
        steps.add(imported.message);
      }

      // Angular's source file is the developer's and is never written, so
      // its new strings only need importing, never block the pull.
      final String angularDir = cfg.angularLocaleDir;
      final File angularSource = File('$angularDir/$kAngularSource');
      if (p.shipsAngular && adopt && angularSource.existsSync()) {
        final OpResult imported = await ops.importArb(
            angularSource.readAsStringSync(),
            fileName: kAngularSource);
        if (!imported.ok) {
          _toolResult(id, <String, dynamic>{
            'ok': false,
            'message':
                'Importing ${angularSource.path} failed: ${imported.message}',
          });
          return;
        }
        steps.add(imported.message);
      }
      OpResult? angularFiles;
      Future<bool> writeAngular() async {
        if (p.shipsNgx) {
          final OpResult ngxFiles = await ops.exportNgx(ngxDir);
          steps.add(ngxFiles.message);
          if (!ngxFiles.ok) return false;
        }
        if (!p.shipsAngular) return true;
        angularFiles = await ops.exportAngular(angularDir,
            appRoot: cfg.root ?? Directory.current.path);
        return angularFiles!.ok;
      }

      // The mirror holds the ARBs and the one catalog the service writes; a
      // cut-up catalog and Angular's files are written from the API.
      final bool mirrorHasFiles =
          p.shipsFlutter || (p.shipsIos && targets == null);
      final GitSyncOutcome outcome = !mirrorHasFiles
          ? const GitSyncOutcome.skipped(GitSkipReason.notARepo)
          : await GitMirror(dir).syncMirrorOf(
              p.repository?.url,
              appRoot: cfg.root ?? Directory.current.path,
            );
      if (outcome.ok) {
        if (p.shipsFlutter) PulledState.record(arbDir);
        final bool angularOk = await writeAngular();
        if (angularFiles != null) steps.add(angularFiles!.message);
        _toolResult(id, <String, dynamic>{
          'ok': angularOk,
          'applied': true,
          'method': ArbSyncMethod.git.name,
          'dir': dir,
          'upstream': outcome.upstream,
          if (outcome.discardedAnything)
            'discarded': <String, dynamic>{
              'working_changes': outcome.discardedWorkingChanges,
              'local_commits': outcome.discardedLocalCommits,
              'recovery_ref': outcome.recoveryRef,
            },
          'steps': steps,
          'message': 'Synced "$dir" to ${outcome.upstream}. Regenerate the '
              'Dart next.',
        });
        return;
      }
      final List<OpResult> written = <OpResult>[
        for (final AppPlatform platform in p.localPlatforms)
          switch (platform) {
            AppPlatform.flutter => await ops.exportArbs(arbDir),
            AppPlatform.ios =>
              await ops.exportCatalogs(catalogDir, targets: targets),
            AppPlatform.angular => await ops.exportAngular(angularDir,
                appRoot: cfg.root ?? Directory.current.path),
            AppPlatform.ngx => await ops.exportNgx(ngxDir),
          },
      ];
      final OpResult exported = OpResult(
        written.every((final OpResult r) => r.ok),
        written.map((final OpResult r) => r.message).join(' '),
      );
      _toolResult(id, <String, dynamic>{
        'ok': exported.ok,
        'applied': true,
        'method': ArbSyncMethod.api.name,
        'dir': dir,
        'git_skipped': outcome.skip?.name,
        if (outcome.detail.isNotEmpty) 'git_detail': outcome.detail,
        'steps': steps,
        'message': mirrorHasFiles
            ? '${exported.message} (git mirror unavailable: '
                '${outcome.detail.isEmpty ? outcome.skip?.name : outcome.detail})'
            : exported.message,
      });
      return;
    }

    // Read-only and not an OpResult — answer directly.
    if (name == 'project_repo') {
      final ProjectData p = await _client.getProject(target.projectId);
      final GitRepository? repo = p.repository;
      _toolResult(id, <String, dynamic>{
        'ok': repo != null,
        'project': p.name,
        if (repo == null)
          'message': 'No git provider linked. Link one in the dashboard '
              '→ Project → Git.'
        else ...<String, dynamic>{
          'provider': repo.provider,
          'url': repo.url,
          'clone_into': 'your l10n.yaml arb-dir (clone once, then git pull)',
          if (repo.needsReauth)
            'warning': 'Git sync is disconnected — reconnect in the dashboard; '
                'ARB files are not updating.',
        },
      });
      return;
    }

    final OpResult r;
    switch (name) {
      case 'list_status':
        r = await ops.status();
      case 'add_string':
        {
          if (apply) {
            _appliedAddStrings++;
          }
          if (apply &&
              _appliedAddStrings > _kAddStringLoopLimit &&
              (a['force'] ?? false) != true) {
            _appliedAddStrings = _kAddStringLoopLimit; // don't run away
            throw StateError(
              'Refusing add_string: $_kAddStringLoopLimit keys have already been '
              'added one at a time in this session. Adding keys in a loop costs '
              'one request per key (plus one per locale to translate) and will '
              'hit the API rate limit. Write the remaining keys to an .arb file '
              'and call import_arb once — it creates every key across every '
              'locale in a single request, and translate=true batch-translates '
              'them server-side. Pass force=true only if you genuinely need '
              'another single key.',
            );
          }
          final Map<String, dynamic>? placeholders =
              (a['placeholders'] as Map<String, dynamic>?)?.isEmpty ?? true
                  ? null
                  : a['placeholders'] as Map<String, dynamic>;
          r = await ops.add(
            a['key'] as String,
            a['value'] as String,
            translate: (a['translate'] ?? false) as bool,
            placeholders: placeholders,
            isPlaceholdersEnabled: placeholders == null ? null : true,
            description: a['description'] as String?,
            platforms: _platformsArg(a),
            maxLength: _maxLengthArg(a),
            dryRun: !apply,
          );
        }
      case 'edit_string':
        {
          final Map<String, dynamic>? placeholders =
              (a['placeholders'] as Map<String, dynamic>?)?.isEmpty ?? true
                  ? null
                  : a['placeholders'] as Map<String, dynamic>;
          final String? target = _textArg(a, 'target');
          final String? value = a['value'] as String?;
          r = await ops.edit(
            a['key'] as String,
            a['locale'] as String?,
            value: target != null && value == '' ? null : value,
            target: target,
            clear: target != null && value == '',
            placeholders: placeholders,
            isPlaceholdersEnabled: placeholders == null ? null : true,
            description: a['description'] as String?,
            platforms: _platformsArg(a),
            maxLength: _maxLengthArg(a),
            dryRun: !apply,
          );
        }
      case 'show_string':
        r = await ops.show(a['key'] as String);
      case 'delete_string':
        r = await ops.delete(
          a['key'] as String,
          locale: a['locale'] as String?,
          dryRun: !apply,
        );
      case 'add_language':
        final List<String> codes = <String>[
          for (final Object? c
              in (a['codes'] as List<dynamic>?) ?? const <dynamic>[])
            c.toString(),
          if (a['code'] != null) a['code'].toString(),
        ];
        if (codes.isEmpty) {
          throw ArgumentError('add_language needs `codes` (an array of locale '
              'codes). Pass every locale you want in one call.');
        }
        final ProjectConfig? cfg = _config;
        final ProjectData before = await _client.getProject(target.projectId);
        final Set<String>? held = cfg == null || before.repoProblem != null
            ? null
            : resolveRepoLocales(cfg, before, before.flavor(target.flavor))
                .held;
        final OpResult added = await ops.addLanguages(
          codes,
          autoTranslate: (a['auto_translate'] ?? false) as bool,
          dryRun: !apply,
        );
        final List<String> pinned = apply && cfg != null
            ? pinAddedLocales(
                cfg, held, added.data['results'] as List<dynamic>?)
            : const <String>[];
        r = pinned.isEmpty
            ? added
            : OpResult(
                added.ok,
                '${added.message} Listed ${pinned.join(', ')} under "locales" '
                'in $kProjectConfigName: this repository ships '
                '${pinned.length == 1 ? 'it' : 'them'}.',
                <String, dynamic>{...added.data, 'locales_pinned': pinned});
      case 'retranslate':
        r = await ops.retranslate(
          locales: (a['locales'] as List<dynamic>?)?.cast<String>(),
          dryRun: !apply,
          acceptUnchanged: (a['accept_unchanged'] ?? false) as bool,
          includeVariants: (a['include_variants'] ?? false) as bool,
          changed: (a['changed'] ?? false) as bool,
          keys: ((a['keys'] as List<dynamic>?) ?? const <dynamic>[])
              .cast<String>(),
          target: _textArg(a, 'target'),
        );
      case 'shorten':
        r = await ops.shorten(
          target: _textArg(a, 'target'),
          keys: ((a['keys'] as List<dynamic>?) ?? const <dynamic>[])
              .cast<String>(),
          locales: (a['locales'] as List<dynamic>?)?.cast<String>(),
          dryRun: !apply,
        );
      case 'list_languages':
        r = await ops.listLanguages();
      case 'glossary':
        {
          final GlossaryOperations g =
              GlossaryOperations(_client, target.projectId);
          final String term = (a['term'] as String?) ?? '';
          switch (a['action']) {
            case 'list':
              r = await g.list();
            case 'add':
              r = await g.add(
                term,
                keep: (a['keep'] ?? false) as bool,
                translations: <String, String>{
                  for (final MapEntry<String, dynamic> e
                      in ((a['translations'] as Map<String, dynamic>?) ??
                              const <String, dynamic>{})
                          .entries)
                    canonicalizeOrKeep(e.key): e.value.toString(),
                },
                note: a['note'] as String?,
                dryRun: !apply,
              );
            case 'remove':
              r = await g.remove(term, dryRun: !apply);
            case 'suggest':
              r = await g.suggest();
            case 'apply':
              r = await g.apply(
                ops,
                only: (a['terms'] as List<dynamic>?)?.cast<String>() ??
                    const <String>[],
                dryRun: !apply,
              );
            default:
              _error(id, -32602, 'Unknown glossary action: ${a['action']}');
              return;
          }
        }
      case 'language_style':
        {
          final GlossaryOperations g =
              GlossaryOperations(_client, target.projectId);
          final String locale = (a['locale'] as String?) ?? '';
          final bool all = (a['all'] ?? false) as bool;
          final String instructions = (a['instructions'] as String?) ?? '';
          if (all &&
              a['action'] != 'list' &&
              (locale.isNotEmpty ||
                  ((a['formality'] as String?) ?? '').isNotEmpty ||
                  (a['action'] == 'set' && instructions.trim().isEmpty))) {
            _error(
                id,
                -32602,
                'all=true takes instructions only: no locale and no formality, '
                'which is set per language.');
            return;
          }
          switch (a['action']) {
            case 'list':
              r = await g.styles();
            case 'set' when all:
              r = await g.setProjectInstructions(instructions, dryRun: !apply);
            case 'clear' when all:
              r = await g.setProjectInstructions('', dryRun: !apply);
            case 'set':
              r = await g.setStyle(
                locale,
                formality: (a['formality'] as String?) ?? '',
                instructions: (a['instructions'] as String?) ?? '',
                dryRun: !apply,
              );
            case 'clear':
              r = await g.clearStyle(locale, dryRun: !apply);
            default:
              _error(
                  id, -32602, 'Unknown language_style action: ${a['action']}');
              return;
          }
        }
      case 'lock_keys':
        r = await GlossaryOperations(_client, target.projectId).lock(
          ((a['keys'] as List<dynamic>?) ?? const <dynamic>[]).cast<String>(),
          on: (a['lock'] ?? true) as bool,
          dryRun: !apply,
        );
      case 'translate_key':
        r = await ops.translate(
          a['key'] as String,
          all: (a['all'] ?? false) as bool,
          locales: (a['locales'] as List<dynamic>?)?.cast<String>(),
          target: _textArg(a, 'target'),
          dryRun: !apply,
        );
      case 'import_arb':
        {
          final String? path = a['path'] as String?;
          String? content = a['content'] as String?;
          if (content == null && path != null) {
            final File f = File(path);
            if (!f.existsSync()) {
              _toolResult(
                  id,
                  <String, dynamic>{
                    'ok': false,
                    'error': 'File not found: $path'
                  },
                  isError: true);
              return;
            }
            content = f.readAsStringSync();
          }
          String? fileName =
              path == null ? null : File(path).uri.pathSegments.last;
          final List<CatalogTarget>? targets =
              ProjectConfig.load().xcstringsCatalogs;
          if (path != null &&
              content != null &&
              targets != null &&
              fileName!.endsWith('.xcstrings') &&
              targets.contains(catalogsNamed(path, targets).single)) {
            Object? parsed;
            try {
              parsed = jsonDecode(content);
            } on FormatException {
              parsed = null;
            }
            final List<CatalogConflict> conflicts =
                catalogConflicts(targets, only: catalogKeys(parsed).toSet());
            if (conflicts.isNotEmpty) {
              _toolResult(
                  id,
                  <String, dynamic>{
                    'ok': false,
                    'error': 'catalog_conflicts',
                    'conflicts': <Map<String, dynamic>>[
                      for (final CatalogConflict c in conflicts) c.toJson(),
                    ],
                    'message': describeCatalogConflicts(conflicts),
                  },
                  isError: true);
              return;
            }
            fileName = kLocalizableCatalog;
          }
          if (content == null || content.trim().isEmpty) {
            _toolResult(
                id,
                <String, dynamic>{
                  'ok': false,
                  'error':
                      'Provide `path` (a file) or `content` (raw ARB JSON).',
                },
                isError: true);
            return;
          }
          r = await ops.importArb(
            content,
            languageCode: a['language'] as String?,
            overwrite: (a['overwrite'] ?? false) as bool,
            confirmLanguage: (a['confirm_language'] ?? false) as bool,
            translate: (a['translate'] ?? false) as bool,
            dryRun: !apply,
            prune: (a['prune'] ?? false) as bool,
            fileName: fileName,
          );
        }
      default:
        _error(id, -32602, 'Unknown tool: $name');
        return;
    }
    final Map<String, dynamic> out = r.toJson();
    out['project'] = target.projectName;
    if (target.flavor != null) out['flavor'] = target.flavor;
    _toolResult(id, out, isError: !r.ok);
  } on ManagementException catch (e) {
    final Credentials? creds = _credentials;
    _toolResult(
      id,
      <String, dynamic>{
        'ok': false,
        'error': e is ApiException && e.isAuth && creds != null
            ? creds.refusedMessage(e.message)
            : e.message,
      },
      isError: true,
    );
  }
}

// --------------------------------------------------------------------------- //
// JSON-RPC framing
// --------------------------------------------------------------------------- //

/// Whether this session has already been told about a newer version.
bool _updateAnnounced = false;

/// What was settled about this repository (its platforms, its languages)
/// and not yet said in a result: stderr is not something the agent reads.
final List<String> _repoNotices = <String>[];

void _toolResult(
  final Object? id,
  final Map<String, dynamic> data, {
  final bool isError = false,
}) {
  // Once per session, in the result the agent reads: it is the only reader
  // an MCP server has, and it can pass the line on to the developer.
  final UpdateNotice? notice = UpdateNotice.current;
  final bool announce = notice != null &&
      !_updateAnnounced &&
      !Platform.environment.containsKey(kNoUpdateNoticeEnvVar);
  if (announce) _updateAnnounced = true;
  final List<String> repoNotices = _repoNotices.toList();
  _repoNotices.clear();
  _reply(id, <String, dynamic>{
    'content': <Map<String, dynamic>>[
      <String, dynamic>{
        'type': 'text',
        'text': const JsonEncoder.withIndent('  ').convert(<String, dynamic>{
          ...fitAnswer(data),
          if (repoNotices.isNotEmpty)
            'repository_notice': repoNotices.join('\n'),
          if (announce)
            'update_notice': '${notice.describe('fl_mcp')}\n'
                'Tell the user; this tool call was not affected.',
        }),
      },
    ],
    'isError': isError,
  });
}

void _reply(final Object? id, final Map<String, dynamic> result) {
  _write(<String, dynamic>{'jsonrpc': '2.0', 'id': id, 'result': result});
}

void _error(final Object? id, final int code, final String message) {
  _write(<String, dynamic>{
    'jsonrpc': '2.0',
    'id': id,
    'error': <String, dynamic>{'code': code, 'message': message},
  });
}

void _write(final Map<String, dynamic> msg) {
  stdout.writeln(jsonEncode(msg));
}
