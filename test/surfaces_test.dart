/// One feature, every face of it.
///
/// `fl` and `fl_mcp` are two programs over the same operations, and the texts
/// that tell a person or a coding agent what to do live in three more places
/// (README, the skill, the guidance `fl guard` writes). Nothing tied them
/// together: `fl import --confirm-language` shipped without an MCP
/// counterpart, and the MCP pull guard shipped without a test.
///
/// So every option of every command is listed here against the MCP property
/// that does the same, or against the reason an agent does not get it. A new
/// command or option fails this file until it is placed.
library;

import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:flutter_localisation_cli/src/guard.dart';
import 'package:test/test.dart';

import '../bin/fl.dart' as cli;
import '../bin/fl_mcp.dart' as mcp;
import 'fake_backend.dart';

/// A reason starts with this: the option has no MCP counterpart on purpose.
const String no = 'no: ';

/// Missing from the MCP server with no reason found for it. Not a decision:
/// a list of what to build or to decide against.
const String open = 'open: ';

/// Command path -> MCP tool (or a reason), then option -> property of that
/// tool, `tool.property` of another one, or a reason.
const Map<String, (String, Map<String, String>)> faces =
    <String, (String, Map<String, String>)>{
  'login': (
    '${no}a person stores the token; the server reads FL_API_TOKEN',
    {}
  ),
  'init': ('${no}first setup is a person answering questions', {}),
  'projects list': ('list_projects', {}),
  'projects create': ('${open}an agent cannot create a project', {}),
  'add': (
    'add_string',
    {
      'value': 'value',
      'translate': 'translate',
      'description': 'description',
      'placeholder': 'placeholders',
      'platforms': 'platforms',
      'max-length': 'max_length',
    }
  ),
  'import': (
    'import_arb',
    {
      'language': 'language',
      'overwrite': 'overwrite',
      'translate': 'translate',
      'prune': 'prune',
      'confirm-language': 'confirm_language',
    }
  ),
  // The preview of import_arb (apply=false) is the diff.
  'diff': ('import_arb', {'language': 'language'}),
  'show': ('show_string', {}),
  'edit': (
    'edit_string',
    {
      'locale': 'locale',
      'value': 'value',
      'description': 'description',
      'placeholder': 'placeholders',
      'target': 'target',
      'platforms': 'platforms',
      'max-length': 'max_length',
      'clear': '${no}an empty value with a target clears it',
      'checked': '${open}an agent cannot mark a value checked or unchecked',
      'plural': '${no}value takes the plural as an ICU message',
      'singular-case': '${no}value takes the plural as an ICU message',
      'plural-case': '${no}value takes the plural as an ICU message',
      'zero-case': '${no}value takes the plural as an ICU message',
      'two-case': '${no}value takes the plural as an ICU message',
      'few-case': '${no}value takes the plural as an ICU message',
      'many-case': '${no}value takes the plural as an ICU message',
      'plural-param': '${no}value takes the plural as an ICU message',
    }
  ),
  'delete': ('delete_string', {'locale': 'locale', 'yes': 'apply'}),
  'translate': (
    'translate_key',
    {'all': 'all', 'locale': 'locales', 'target': 'target'}
  ),
  'languages list': ('list_languages', {}),
  'languages add': ('add_language', {'auto-translate': 'auto_translate'}),
  'languages remove': ('${open}an agent cannot remove a language', {}),
  'status': ('list_status', {}),
  'retranslate': (
    'retranslate',
    {
      'locale': 'locales',
      'accept-unchanged': 'accept_unchanged',
      'include-variants': 'include_variants',
      'changed': 'changed',
      'target': 'target',
    }
  ),
  'shorten': ('shorten', {'target': 'target', 'locale': 'locales'}),
  'repo': ('project_repo', {}),
  'clone': ('${no}pull_arbs syncs the files without a clone to set up', {}),
  'pull': (
    'pull_arbs',
    {
      'adopt': 'adopt',
      'discard-local': 'discard_local',
      'no-git': '${open}an agent cannot skip the git mirror',
      'from-init': '${no}internal, set by fl init',
    }
  ),
  // An agent imports, then pulls, then runs the code generator itself.
  'sync': (
    'pull_arbs',
    {
      'overwrite': 'import_arb.overwrite',
      'translate': 'import_arb.translate',
      'adopt': 'adopt',
      'codegen': '${no}the agent runs the generator as its own step',
    }
  ),
  'guard': ('${no}a person decides what agents may edit', {}),
  'doctor': ('check_l10n_setup', {'fix': 'apply'}),
  'native': (
    'sync_native_locales',
    {
      'check': '${no}the preview (apply=false) is the check',
      'init-copy': '${open}an agent cannot seed the permission texts',
    }
  ),
  'export': ('pull_arbs', {'discard-local': 'discard_local'}),
  'glossary list': ('glossary', {}),
  'glossary add': (
    'glossary',
    {
      'keep': 'keep',
      'as': 'translations',
      'note': 'note',
      'case-sensitive': '${open}an agent cannot add a case-sensitive term',
    }
  ),
  'glossary remove': ('glossary', {}),
  'glossary import': ('${open}an agent cannot import a glossary file', {}),
  'glossary export': ('${open}an agent cannot export the glossary', {}),
  'glossary suggest': ('glossary', {'apply': 'apply'}),
  'glossary apply': (
    'glossary',
    {
      'term': 'terms',
      'locale': '${open}an agent cannot limit glossary apply to a locale',
      'all': '${open}an agent cannot run glossary apply on every string',
    }
  ),
  'style list': ('language_style', {}),
  'style set': (
    'language_style',
    {
      'formal': 'formality',
      'informal': 'formality',
      'instructions': 'instructions',
      'all': 'all',
    }
  ),
  'style clear': ('language_style', {'all': 'all'}),
  'lock': ('lock_keys', {}),
  'unlock': ('lock_keys', {}),
  'upgrade': ('${no}fl_mcp updates itself when it starts', {}),
};

/// Options that answer a refusal. An agent meets the refusal alone, so every
/// text an agent reads has to say when each may be used.
const List<String> refusalAnswers = <String>[
  'adopt',
  'discard-local',
  'confirm-language',
];

bool _reason(final String target) =>
    target.startsWith(no) || target.startsWith(open);

void _collect(
  final String path,
  final Command<int> command,
  final Map<String, Set<String>> into,
) {
  final Map<String, Command<int>> own = <String, Command<int>>{
    for (final MapEntry<String, Command<int>> e in command.subcommands.entries)
      if (e.key == e.value.name) e.key: e.value,
  };
  if (own.isEmpty) {
    into[path] = <String>{
      for (final String option in command.argParser.options.keys)
        if (option != 'help') option,
    };
    return;
  }
  for (final MapEntry<String, Command<int>> e in own.entries) {
    _collect('$path ${e.key}', e.value, into);
  }
}

void main() {
  final Map<String, Set<String>> commands = <String, Set<String>>{};
  for (final MapEntry<String, Command<int>> e
      in cli.buildRunner().commands.entries) {
    if (e.key == 'help' || e.key != e.value.name) continue;
    _collect(e.key, e.value, commands);
  }
  final Map<String, Set<String>> tools = <String, Set<String>>{
    for (final Map<String, dynamic> tool in mcp.toolDefinitions())
      tool['name'] as String: <String>{
        ...((tool['inputSchema'] as Map<String, dynamic>)['properties']
                as Map<String, dynamic>)
            .keys,
      },
  };

  test('every command is placed: an MCP tool, or why not', () {
    expect(
      commands.keys.toSet().difference(faces.keys.toSet()),
      isEmpty,
      reason: 'a new command: give it an MCP tool in bin/fl_mcp.dart and a '
          'line here, or a line here saying why an agent does not get it',
    );
    expect(faces.keys.toSet().difference(commands.keys.toSet()), isEmpty,
        reason: 'these commands no longer exist');
    for (final MapEntry<String, (String, Map<String, String>)> face
        in faces.entries) {
      final String tool = face.value.$1;
      if (!_reason(tool)) {
        expect(tools, contains(tool), reason: 'fl ${face.key}');
      }
    }
  });

  test('every option is placed: an MCP property, or why not', () {
    final List<String> unplaced = <String>[];
    final List<String> wrong = <String>[];
    for (final MapEntry<String, Set<String>> command in commands.entries) {
      final (String, Map<String, String>)? face = faces[command.key];
      if (face == null || _reason(face.$1)) continue;
      for (final String option in command.value) {
        final String? target = face.$2[option];
        if (target == null) {
          unplaced.add('fl ${command.key} --$option');
        } else if (!_reason(target)) {
          final List<String> parts = target.split('.');
          final String tool = parts.length == 2 ? parts.first : face.$1;
          if (!(tools[tool] ?? const <String>{}).contains(parts.last)) {
            wrong.add('fl ${command.key} --$option -> $tool.${parts.last}');
          }
        }
      }
      for (final String option in face.$2.keys) {
        if (!command.value.contains(option)) {
          wrong.add('fl ${command.key} has no --$option');
        }
      }
    }
    expect(unplaced, isEmpty,
        reason: 'a new option: add the same to the MCP tool (with a test in '
            'fl_mcp_test.dart) and place it here, or say here why an agent '
            'does not get it');
    expect(wrong, isEmpty, reason: 'these point at nothing');
  });

  test('every MCP tool is the face of a command', () {
    final Set<String> used = <String>{
      for (final (String, Map<String, String>) face in faces.values)
        if (!_reason(face.$1)) face.$1,
    };
    expect(tools.keys.toSet().difference(used), isEmpty);
  });

  test('what answers a refusal is explained wherever an agent reads', () {
    final Map<String, String> texts = <String, String>{
      'the guidance fl guard writes (lib/src/guard.dart)': renderAgentDocBlock(
          projectLabel: 'app', globs: <String>['lib/l10n/*.arb']),
      'skills/flutter-localisation/SKILL.md':
          File('${packageRoot()}/skills/flutter-localisation/SKILL.md')
              .readAsStringSync(),
      'README.md': File('${packageRoot()}/README.md').readAsStringSync(),
    };
    for (final String option in refusalAnswers) {
      expect(commands.values.any((final Set<String> o) => o.contains(option)),
          isTrue,
          reason: '--$option is not an option any more');
      for (final MapEntry<String, String> text in texts.entries) {
        expect(text.value, contains('--$option'),
            reason: '${text.key} does not say when --$option may be used');
      }
    }
  });
}
