/// Installs a guard for Claude Code and GitHub Copilot into a consuming project
/// so AI agents cannot hand-edit the FlutterLocalisation-managed files.
///
/// The ARB repo and the generated Dart are owned by the backend + codegen: they
/// only ever change through `fl` / `flutter_localisation` + git pull. If an AI
/// agent edits them directly the next sync silently overwrites its work (or, for
/// the gitignored ARB repo, the edit is lost entirely). This writes matching
/// `permissions.deny` rules into the project's `.claude/settings.json` — the
/// native, portable Claude Code mechanism — so `Edit`/`Write` on those paths is
/// refused for everyone on the repo. Copilot has no deny rules, so it gets a
/// `preToolUse` hook under `.github/hooks/` that refuses the same paths.
///
/// Pure Dart, no network — safe to run anywhere.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

class GuardResult {
  GuardResult({
    required this.settingsPath,
    required this.created,
    required this.protected,
    required this.added,
  });

  /// Absolute path to the `.claude/settings.json` that was written.
  final String settingsPath;

  /// True when the settings file was created fresh; false when merged into an
  /// existing one.
  final bool created;

  /// The glob patterns now protected (without the `Edit(...)` wrapper).
  final List<String> protected;

  /// The deny rules newly added this run (already-present rules are not repeated).
  final List<String> added;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'settings': settingsPath,
        'created': created,
        'protected': protected,
        'added': added,
      };
}

/// Derive the glob patterns that must be protected from the project layout:
///  * the ARB directory (from `flutterlocalisation.json` `arb_dir` and/or
///    `l10n.yaml` `arb-dir`) — the backend-pushed ARB repo,
///  * the generated localization Dart (`l10n.yaml` `output-dir`),
///  * `lib/generated_translation_methods.dart` — the `flutter_localisation`
///    generated accessors.
///
/// Always returns at least the generated-methods file so the guard is never empty.
List<String> deriveGuardGlobs(
  final Directory projectRoot, {
  final String? arbDirFromConfig,
}) {
  final Set<String> dirs = <String>{};
  if (arbDirFromConfig != null && arbDirFromConfig.trim().isNotEmpty) {
    // The config hands the folder over as an absolute path. The rules are
    // committed and read from the project root, so they need it relative, and
    // a folder outside the project is not this repo's to protect.
    final String dir = p.isAbsolute(arbDirFromConfig)
        ? p.relative(arbDirFromConfig, from: projectRoot.absolute.path)
        : arbDirFromConfig;
    if (!p.split(dir).contains('..')) {
      dirs.add(_normalizeDir(p.split(dir).join('/')));
    }
  }

  final File l10n = File('${projectRoot.path}/l10n.yaml');
  if (l10n.existsSync()) {
    for (final String line in l10n.readAsLinesSync()) {
      final String? arb = _yamlValue(line, 'arb-dir');
      if (arb != null) dirs.add(_normalizeDir(arb));
      final String? out = _yamlValue(line, 'output-dir');
      if (out != null) dirs.add(_normalizeDir(out));
    }
  }

  final List<String> globs = <String>[
    for (final String d in dirs) '$d/**',
    'lib/generated_translation_methods.dart',
  ];
  // Stable, de-duplicated order.
  return globs.toSet().toList()..sort();
}

/// Merge `Edit` deny rules for [globs] into `<projectRoot>/.claude/settings.json`,
/// creating the file (and `.claude/`) if needed. Existing settings and any existing
/// deny rules are preserved; only missing rules are appended.
GuardResult installGuard(
  final Directory projectRoot, {
  required final List<String> globs,
}) {
  final Directory claudeDir = Directory('${projectRoot.path}/.claude');
  final File settings = File('${claudeDir.path}/settings.json');

  final bool created = !settings.existsSync();
  Map<String, dynamic> root = <String, dynamic>{};
  if (!created) {
    try {
      final Object? parsed = jsonDecode(settings.readAsStringSync());
      if (parsed is Map<String, dynamic>) root = parsed;
    } catch (_) {
      // Corrupt/non-object settings: don't clobber — surface via empty merge base
      // would be dangerous, so rethrow-style guard: start from what we can parse.
      root = <String, dynamic>{};
    }
  }

  final Map<String, dynamic> permissions =
      (root['permissions'] as Map<String, dynamic>?) ?? <String, dynamic>{};
  final List<String> deny = <String>[
    ...((permissions['deny'] as List<dynamic>?) ?? const <dynamic>[])
        .map((final dynamic e) => e.toString()),
  ];

  // An `Edit` rule covers every file-editing tool. Claude Code warns on each
  // start about a `Write(path)` rule, so the ones older versions wrote go too,
  // with the ARB folder they spelled as this machine's absolute path (read from
  // the project root, so it matched nothing).
  final List<String> wanted = <String>[
    for (final String g in globs) 'Edit($g)'
  ];
  final String stale = '(${projectRoot.absolute.path}';
  deny.removeWhere((final String rule) =>
      globs.any((final String g) => rule == 'Write($g)') ||
      rule.startsWith('Edit$stale') ||
      rule.startsWith('Write$stale'));

  final List<String> added = <String>[];
  for (final String rule in wanted) {
    if (!deny.contains(rule)) {
      deny.add(rule);
      added.add(rule);
    }
  }

  permissions['deny'] = deny;
  root['permissions'] = permissions;

  claudeDir.createSync(recursive: true);
  settings.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(root)}\n',
  );

  return GuardResult(
    settingsPath: settings.path,
    created: created,
    protected: globs,
    added: added,
  );
}

// --------------------------------------------------------------------------- //
// Agent-facing docs
//
// The deny rules above stop an AI from writing the managed files, but a bare
// refusal teaches nothing — an agent that hits it tends to route *around* the
// guard (write the string elsewhere) instead of using the SaaS. These docs turn
// the block into an instruction: they state that FlutterLocalisation is the
// source of truth and show the correct `fl` workflow. Written to the files
// coding agents read by convention: `AGENTS.md` (cross-tool), `CLAUDE.md`
// (Claude Code) and `.github/copilot-instructions.md` (GitHub Copilot in every
// editor, on github.com and in code review).
// --------------------------------------------------------------------------- //

/// Markers delimiting the `fl guard`-managed region inside AGENTS.md / CLAUDE.md.
/// Re-running the guard rewrites only what's between them, so a project's own
/// notes in those files survive.
const String kGuardDocStart = '<!-- fl:guard:start -->';
const String kGuardDocEnd = '<!-- fl:guard:end -->';

/// The guidance files, relative to the project root.
const List<String> kAgentDocFiles = <String>[
  'AGENTS.md',
  'CLAUDE.md',
  '.github/copilot-instructions.md',
];

/// Result of writing/merging the agent guidance docs.
class AgentDocsResult {
  AgentDocsResult({required this.files, required this.created});

  /// Absolute paths of the doc files written, one per [kAgentDocFiles] entry.
  final List<String> files;

  /// Subset of [files] that were created fresh (vs. merged into an existing file).
  final List<String> created;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'docs': files,
        'docsCreated': created,
      };
}

/// Render the managed guidance block. [projectLabel] is a human name/id for the
/// SaaS project; [globs] are the write-protected paths, listed for reference.
String renderAgentDocBlock({
  required final String projectLabel,
  required final List<String> globs,
}) {
  final String protectedList =
      globs.map((final String g) => '  - `$g`').join('\n');
  return '''
$kGuardDocStart
## Localization is managed by FlutterLocalisation — do not hand-edit strings

**Source of truth: the FlutterLocalisation SaaS (project "$projectLabel"), NOT this repo.**
Dashboard: https://app.flutterlocalisation.com · CLI: `fl`

The ARB files and the generated localization Dart are produced by the backend and
`fl` codegen. They are write-protected for Claude Code (`.claude/settings.json`
deny rules) and for GitHub Copilot (`$kCopilotHookFile`), because the next sync
silently overwrites any manual change, or drops it entirely for the git-ignored
ARB repo. Protected paths:
$protectedList

**Never hand-edit, create, or regenerate those files, and never route around the
write-guard** (e.g. by writing the string into some other file). If an edit is
refused, that is the guard working as intended.

To add or change a user-facing string:
1. Author it in the SaaS — the dashboard, or the `fl` CLI:
   - `fl add <key> --value "Hello" --translate`
   - `fl edit <key> --value "Hi" --locale en`
   - after rewording base strings, `fl retranslate --changed` brings the other
     languages up to the new text. Regional variants of the base language
     (en-US, en-GB) take a new base text by themselves: never write them one
     by one.
2. Pull the regenerated ARBs into the repo: `fl pull`.
3. Reference the key through the generated accessor in code.

**Work in bulk. Never loop a `fl` command.** Every one of these commands already
takes the whole job; running it once per item is what exhausts the daily API
budget, and it is refused after a few calls:

| Instead of looping…                    | Run once                                        |
| -------------------------------------- | ----------------------------------------------- |
| `fl add` per key                        | `fl import <file>.arb --translate`               |
| `fl languages add <code>` per locale    | `fl languages add <c1> <c2> <c3> --auto-translate` |
| `fl retranslate --locale <one>` per locale | `fl retranslate` (no `--locale` = every locale) |
| `fl translate <key>` per key            | `fl retranslate`                                 |
| `fl translate <key> --all` per reworded key | `fl retranslate --changed`                   |
| `fl translate <key> --all` per key to redo | `fl retranslate <key> <key> <key>`            |
| `fl style set <locale> --instructions` per locale | `fl style set --all --instructions "..."` |

A 429 or a refusal is never a signal to sleep and retry: backing off runs the
same wrong algorithm slower. Switch to the bulk call. If a request times out, do
not shrink the batch — the client halves and retries on its own.

If `fl pull` or `fl sync` refuses because an ARB holds keys or texts the service
does not have, that is work somebody has not sent yet: run `fl pull --adopt`.
Never pass `--discard-local` unless the maintainer says to drop it. If `fl import`
is refused because the file reads as another language, the `--language` is wrong;
pass `--confirm-language` only when the maintainer confirms the language.

If the SaaS project is not connected to this git repo, `fl pull` (or the dashboard
Export) is how the ARBs land here — ask the maintainer to connect the repo in the
dashboard so it syncs automatically. Do not fabricate the ARB by hand instead.

<!-- Managed by `fl guard`; content between these markers is regenerated. -->
$kGuardDocEnd''';
}

/// Write/merge the managed guidance block into every [kAgentDocFiles] file at
/// [projectRoot]. Idempotent: an existing managed block is replaced in place,
/// surrounding project content is preserved, a file without the block gets it
/// appended, and a missing file is created with just the block.
AgentDocsResult installAgentDocs(
  final Directory projectRoot, {
  required final String projectLabel,
  required final List<String> globs,
}) {
  final String block =
      renderAgentDocBlock(projectLabel: projectLabel, globs: globs);
  final List<String> written = <String>[];
  final List<String> created = <String>[];
  for (final String name in kAgentDocFiles) {
    final File f = File('${projectRoot.path}/$name');
    final bool existed = f.existsSync();
    f.parent.createSync(recursive: true);
    final String next =
        _mergeManagedBlock(existed ? f.readAsStringSync() : null, block);
    f.writeAsStringSync(next);
    written.add(f.path);
    if (!existed) created.add(f.path);
  }
  return AgentDocsResult(files: written, created: created);
}

/// Splice [block] into [existing]: replace a prior `kGuardDocStart..kGuardDocEnd`
/// region if present, else append the block to non-empty content, else return
/// just the block for a fresh file.
String _mergeManagedBlock(final String? existing, final String block) {
  if (existing == null || existing.trim().isEmpty) {
    return '$block\n';
  }
  final int start = existing.indexOf(kGuardDocStart);
  final int end = existing.indexOf(kGuardDocEnd);
  if (start >= 0 && end > start) {
    final String before = existing.substring(0, start);
    final String after = existing.substring(end + kGuardDocEnd.length);
    return '$before$block$after';
  }
  return '${existing.trimRight()}\n\n$block\n';
}

// --------------------------------------------------------------------------- //
// GitHub Copilot hook
//
// Copilot (the CLI and the cloud agent) runs the `preToolUse` hooks found in
// `.github/hooks/*.json` before every tool call and refuses the call when a hook
// answers "deny". The hook cannot rely on `fl` being installed: the cloud agent
// runs in a bare Linux sandbox and a hook that errors blocks the call. So the
// check is two small scripts with the protected paths written into them, sh for
// macOS and Linux, PowerShell for Windows, and both let the edit through on any
// error of their own.
// --------------------------------------------------------------------------- //

const String kCopilotHookFile = '.github/hooks/fl-guard.json';
const String kCopilotHookSh = '.github/hooks/fl-guard.sh';
const String kCopilotHookPs1 = '.github/hooks/fl-guard.ps1';

/// Copilot's file-writing tools. `apply_patch` is what the GPT models edit with.
const List<String> kCopilotWriteTools = <String>[
  'edit',
  'create',
  'str_replace_editor',
  'apply_patch',
];

/// What the agent reads when an edit is refused. No quote or backslash: it is
/// pasted as is into JSON inside both scripts.
const String kCopilotDenyReason =
    'FlutterLocalisation owns this file and the next sync overwrites a manual '
    'edit. Change the string with fl add, fl edit or fl import, then run '
    'fl pull. AGENTS.md has the workflow.';

const String _denyJson = '{"permissionDecision":"deny",'
    '"permissionDecisionReason":"$kCopilotDenyReason"}';

class CopilotGuardResult {
  CopilotGuardResult({required this.files, required this.created});

  /// Absolute paths of the three hook files.
  final List<String> files;

  /// Subset of [files] that did not exist before.
  final List<String> created;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'copilot': files,
        'copilotCreated': created,
      };
}

String renderCopilotHookConfig() =>
    '${const JsonEncoder.withIndent('  ').convert(<String, dynamic>{
          'version': 1,
          'hooks': <String, dynamic>{
            'preToolUse': <Map<String, dynamic>>[
              <String, dynamic>{
                'type': 'command',
                'matcher': kCopilotWriteTools.join('|'),
                'bash': 'sh $kCopilotHookSh || true',
                'powershell':
                    'try { \$input | & ./$kCopilotHookPs1 } catch { exit 0 }',
                'cwd': '.',
                'timeoutSec': 10,
              },
            ],
          },
        })}\n';

String _shQuote(final String s) => "'${s.replaceAll("'", r"'\''")}'";

String renderCopilotHookSh(final List<String> globs) {
  final String patterns = globs
      .map((final String g) => g.endsWith('/**')
          ? '${_shQuote(g.substring(0, g.length - 3))}/*'
          : _shQuote(g))
      .join('|');
  final String tools = kCopilotWriteTools
      .map((final String t) => '''*'"toolName":"$t"'*''')
      .join('|');
  return '''
#!/bin/sh
# Written by `fl guard`, rewritten on every run. Copilot runs it before a file
# edit ($kCopilotHookFile) and refuses the edit when this prints a deny.
root=\$(cd "\$(dirname "\$0")/../.." && pwd) || exit 0
real=\$(cd "\$root" && pwd -P) || exit 0
input=\$(cat)
case "\$input" in
  $tools) ;;
  *) exit 0 ;;
esac

check() {
  case "\$1" in
    $patterns)
      printf '%s\\n' '$_denyJson'
      exit 0
      ;;
  esac
}

# The path with its symlinked folders resolved, for a file that may not exist
# yet: /var/x and /private/var/x are one file on macOS.
resolved() {
  dir=\$(dirname "\$1")
  rest=\$(basename "\$1")
  while [ ! -d "\$dir" ] && [ "\$dir" != / ]; do
    rest="\$(basename "\$dir")/\$rest"
    dir=\$(dirname "\$dir")
  done
  dir=\$(cd "\$dir" 2>/dev/null && pwd -P) || return 1
  printf '%s/%s' "\$dir" "\$rest"
}

{
  # edit and create carry the file as "path"; apply_patch names its files on
  # the "*** Update File:" lines of the patch.
  printf '%s' "\$input" | grep -o '"path":"[^"]*"' | sed 's/^"path":"//; s/"\$//'
  printf '%s' "\$input" |
    grep -oE '\\\\n\\*\\*\\* (Add File|Update File|Delete File|Move to): [^\\\\"]*' |
    sed 's/^[^:]*: //'
} | while IFS= read -r file; do
  case "\$file" in
    /*)
      check "\${file#"\$root"/}"
      check "\${file#"\$real"/}"
      if file=\$(resolved "\$file"); then check "\${file#"\$real"/}"; fi
      ;;
    *) check "\${file#./}" ;;
  esac
done
exit 0
''';
}

String renderCopilotHookPs1(final List<String> globs) {
  String psQuote(final String s) => "'${s.replaceAll("'", "''")}'";
  return '''
# Written by `fl guard`, rewritten on every run. Copilot runs it before a file
# edit ($kCopilotHookFile) and refuses the edit when this prints a deny.
try {
  # The tool call arrives on stdin. Depending on how PowerShell was started it
  # shows up as pipeline input or on the console stream.
  \$raw = @(\$input) -join "`n"
  if (-not \$raw) { \$raw = [Console]::In.ReadToEnd() }
  \$call = \$raw | ConvertFrom-Json
  \$tools = ${kCopilotWriteTools.map(psQuote).join(', ')}
  if (\$tools -notcontains \$call.toolName) { exit 0 }
  \$protected = ${globs.map(psQuote).join(', ')}
  # The long spelling of a path whose file may not exist yet: RUNNER~1 and
  # runneradmin are one folder.
  function Canon([string]\$path) {
    \$rest = ''
    \$dir = \$path
    while (\$dir -and -not (Test-Path -LiteralPath \$dir)) {
      \$rest = '/' + (Split-Path -Leaf \$dir) + \$rest
      \$dir = Split-Path -Parent \$dir
    }
    if (-not \$dir) { return \$path -replace '\\\\', '/' }
    return ((Get-Item -LiteralPath \$dir -Force).FullName -replace '\\\\', '/').TrimEnd('/') + \$rest
  }
  \$root = (Canon (Resolve-Path (Join-Path \$PSScriptRoot '../..')).Path) + '/'

  # edit and create carry the file as "path"; apply_patch names its files on
  # the "*** Update File:" lines of the patch.
  \$files = @()
  \$toolArgs = \$call.toolArgs
  if (\$toolArgs -is [string]) {
    \$headers = '(?m)^\\*\\*\\* (?:Add File|Update File|Delete File|Move to): (.+?)\\s*\$'
    foreach (\$m in [regex]::Matches(\$toolArgs, \$headers)) { \$files += \$m.Groups[1].Value }
  } elseif (\$toolArgs.path) {
    \$files += [string]\$toolArgs.path
  }

  if (\$env:FL_GUARD_DEBUG) { [Console]::Error.WriteLine("fl-guard: root=\$root files=\$(\$files -join ' | ')") }
  foreach (\$given in \$files) {
    foreach (\$file in (\$given -replace '\\\\', '/'), (Canon \$given)) {
      if (\$file.StartsWith(\$root, [StringComparison]::OrdinalIgnoreCase)) { \$file = \$file.Substring(\$root.Length) }
      if (\$file.StartsWith('./')) { \$file = \$file.Substring(2) }
      foreach (\$glob in \$protected) {
        if (\$glob.EndsWith('/**')) {
          \$hit = \$file.StartsWith(\$glob.Substring(0, \$glob.Length - 2), [StringComparison]::OrdinalIgnoreCase)
        } else {
          \$hit = \$file -ieq \$glob
        }
        if (\$hit) {
          Write-Output '$_denyJson'
          exit 0
        }
      }
    }
  }
} catch {
  [Console]::Error.WriteLine("fl-guard: \$_")
}
exit 0
''';
}

/// Write the Copilot hook and its two scripts under `.github/hooks/`. The three
/// files belong to `fl guard` and are replaced on every run, so a changed
/// `arb_dir` is picked up by running the guard again.
CopilotGuardResult installCopilotGuard(
  final Directory projectRoot, {
  required final List<String> globs,
}) {
  final Map<String, String> wanted = <String, String>{
    kCopilotHookFile: renderCopilotHookConfig(),
    kCopilotHookSh: renderCopilotHookSh(globs),
    kCopilotHookPs1: renderCopilotHookPs1(globs),
  };
  final List<String> written = <String>[];
  final List<String> created = <String>[];
  wanted.forEach((final String name, final String body) {
    final File f = File('${projectRoot.path}/$name');
    if (!f.existsSync()) created.add(f.path);
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(body);
    written.add(f.path);
  });
  return CopilotGuardResult(files: written, created: created);
}

String _normalizeDir(final String raw) {
  String s = raw.trim();
  if (s.startsWith('./')) s = s.substring(2);
  while (s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

/// Extract the value of `key:` from a single YAML line, ignoring comments and
/// quotes. Returns null if the line isn't that key. (Minimal, dependency-free —
/// l10n.yaml is a flat key/value file.)
String? _yamlValue(final String line, final String key) {
  final String trimmed = line.trim();
  if (trimmed.startsWith('#') || !trimmed.startsWith('$key:')) return null;
  String v = trimmed.substring(key.length + 1).trim();
  final int hash = v.indexOf('#');
  if (hash >= 0) v = v.substring(0, hash).trim();
  if (v.length >= 2 &&
      ((v.startsWith('"') && v.endsWith('"')) ||
          (v.startsWith("'") && v.endsWith("'")))) {
    v = v.substring(1, v.length - 1);
  }
  return v.isEmpty ? null : v;
}
