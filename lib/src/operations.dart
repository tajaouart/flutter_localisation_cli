/// High-level operations composed from [ManagementClient].
///
/// These are the units the CLI and the MCP server both call, so behaviour (and the
/// add→translate→resolve sequencing) stays identical across surfaces. Each returns a
/// plain map so it can be printed by the CLI or returned as JSON by MCP. Every op supports
/// `dryRun` to compute the plan without mutating.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_localisation_cli/src/angular.dart';
import 'package:flutter_localisation_cli/src/arb_sync.dart';
import 'package:flutter_localisation_cli/src/call_budget.dart';
import 'package:flutter_localisation_cli/src/exceptions.dart';
import 'package:flutter_localisation_cli/src/file_diff.dart';
import 'package:flutter_localisation_cli/src/icu.dart';
import 'package:flutter_localisation_cli/src/job_progress.dart';
import 'package:flutter_localisation_cli/src/local_edits.dart';
import 'package:flutter_localisation_cli/src/locales.dart';
import 'package:flutter_localisation_cli/src/management_client.dart';
import 'package:flutter_localisation_cli/src/ngx.dart';
import 'package:flutter_localisation_cli/src/platform.dart';
import 'package:flutter_localisation_cli/src/xcstrings.dart';
import 'package:path/path.dart' as path;

/// Parse `--placeholder name:type[:format]` specs into the backend's placeholder
/// map: `{name: {type, format?}}`. Returns null when [raw] is empty so callers
/// don't send an empty map that would clobber backend auto-detected placeholders.
Map<String, dynamic>? parsePlaceholderSpecs(final List<String> raw) {
  if (raw.isEmpty) return null;
  final Map<String, dynamic> out = <String, dynamic>{};
  for (final String p in raw) {
    final List<String> parts = p.split(':');
    final String name = parts.first;
    final String type =
        parts.length > 1 && parts[1].isNotEmpty ? parts[1] : 'String';
    final Map<String, String> meta = <String, String>{'type': type};
    if (parts.length > 2 && parts[2].isNotEmpty) meta['format'] = parts[2];
    out[name] = meta;
  }
  return out;
}

/// `--platforms ios,angular`: the platforms a key ships to. `all` or nothing
/// is every platform.
List<String> parsePlatformList(final Iterable<String> raw) {
  final List<String> out = <String>[
    for (final String part in raw)
      for (final String p in part.split(','))
        if (p.trim().isNotEmpty && p.trim() != 'all') p.trim(),
  ];
  for (final String p in out) {
    if (AppPlatform.fromWire(p) == null) {
      throw ArgumentError('"$p" is not a platform. Platforms: '
          '${platformWires(AppPlatform.values).join(', ')}.');
    }
  }
  return out;
}

/// `--max-length ios=40`: the longest text of each target, in characters.
/// 0 removes a target's limit.
Map<String, int> parseMaxLengths(final Iterable<String> raw) {
  final Map<String, int> out = <String, int>{};
  for (final String part in raw) {
    for (final String spec in part.split(',')) {
      if (spec.trim().isEmpty) continue;
      final int eq = spec.indexOf('=');
      final int? n =
          eq < 0 ? null : int.tryParse(spec.substring(eq + 1).trim());
      if (n == null || n < 0) {
        throw ArgumentError(
            'A max length is target=characters, e.g. ios=40; got "$spec".');
      }
      final String target = spec.substring(0, eq).trim();
      requireTextTarget(target);
      out[target] = n;
    }
  }
  return out;
}

void requireTextTarget(final String target) {
  if (!isTextTarget(target)) {
    throw ArgumentError(
        '"$target" is not a target. Targets: ${kTextTargets.join(', ')}.');
  }
}

class OpResult {
  OpResult(this.ok, this.message, [this.data = const <String, dynamic>{}]);

  final bool ok;
  final String message;
  final Map<String, dynamic> data;

  Map<String, dynamic> toJson() =>
      <String, dynamic>{'ok': ok, 'message': message, ...data};
}

/// What a translate run actually did, split three ways.
///
/// `failed` and `unchanged` were one bucket until it became clear they are not
/// the same event and do not have the same remedy:
///
/// - **failed** is a backend error for that row — a validation rejection, a
///   timeout, a dead service. Something is wrong and someone must act.
/// - **unchanged** is a value that came back byte-identical to its source.
///   Usually that is *the correct answer*: "OK", "Premium", "PRO", "Normal",
///   "Start", "Reset", "Detail" and every other loanword is spelled the same
///   in the target language, and French really does write "Nature" and German
///   "Name".
///
/// Merging them meant a healthy run reported dozens of "failures", which cost
/// more than tidiness. It trained readers to skip the number; it made
/// [retranslate] re-send the same correct-but-identical rows on every run for
/// ever; and it hid the handful of genuine backend errors sitting in the same
/// count. Keeping them apart is what lets `failed` mean something again.
///
/// The remedy for an unchanged row is to mark it checked — see
/// [Operations.retranslate]'s `acceptUnchanged` — which both [status] and
/// [retranslate] already honour.
typedef VerifyOutcome = ({
  int translated,
  List<({int id, String reason})> failed,
  List<({int id, String key, String locale})> unchanged,
});

class Operations {
  Operations(this.client, this.projectId,
      {this.flavor, final CallBudget? budget})
      : budget = budget ?? CallBudget();

  final ManagementClient client;
  final int projectId;
  final String? flavor;

  /// Refuses a caller that is looping a bulk-capable command one item at a
  /// time. Lives here rather than in the CLI so the MCP server cannot be used
  /// as a way around it.
  final CallBudget budget;

  /// Where a long run reports how far it is. Adding 35 locales took eleven
  /// minutes with nothing on screen until the very end.
  void Function(String line)? onProgress;

  /// Between two polls of a queued translation job.
  Duration jobPollInterval = const Duration(seconds: 3);

  /// How long a job may show no progress before it is taken for lost: a
  /// worker that died leaves its last state behind for good.
  Duration jobStallTimeout = const Duration(minutes: 10);

  /// Where a queued translation job is remembered until it ends, so a run
  /// stopped halfway is followed again by the next one instead of importing
  /// and queueing the same rows a second time. Null: the user's cache.
  Directory? jobStateDir;

  /// How a job's progress is shown. Null: lines through [onProgress].
  JobProgress? jobProgress;

  /// Rows per AI batch request — one full parallel round on the server.
  ///
  /// Sized against what the endpoint actually does rather than guessed.
  /// `AIBatchTranslateAPIView` no longer splits by a fixed count: `_pack_batches`
  /// packs greedily up to `MAX_BATCH_OUTPUT_CHARS` of *estimated response*, hard
  /// capped at `MAX_BATCH_ITEMS` (400), and runs `MAX_WORKERS` (4) of the
  /// resulting calls at once. So one saturated round is **4 × 400 = 1,600 rows**.
  ///
  /// This was 400, written when the server did split at a fixed `BATCH_SIZE` of
  /// 100 — back then 400 rows really was 4 calls. Once the server started
  /// packing by size, 400 rows became ONE call and three of the four workers sat
  /// idle on every request: the exact waste the old value existed to avoid,
  /// inverted by a change on the other side.
  ///
  /// Both directions still cost something:
  ///
  /// - **Too small** leaves workers idle and multiplies request count against a
  ///   15 requests/minute quota.
  /// - **Everything at once** is what `import --translate` did, and 25,110 rows
  ///   in one call is a 504. The keys were created and none of the values were,
  ///   from a command that looked like it had failed outright.
  ///
  /// Measured on gemini-2.5-flash, real UI strings, English→Ukrainian — rows in
  /// a single Gemini call against throughput:
  ///
  ///     100 rows   26.1s    3.8 rows/sec
  ///     400 rows   39.0s   10.3 rows/sec   ← peak
  ///     800 rows  114.9s    7.0 rows/sec
  ///   1,600 rows  248.8s    6.4 rows/sec
  ///   3,200 rows      —     finishReason MAX_TOKENS, unparseable body
  ///
  /// Output decoding is sequential, so a bigger single call buys nothing past
  /// ~400 items; parallelism across calls is what pays. Hence 400 per call on
  /// the server and four calls per request here.
  ///
  /// Note the ceiling this does NOT lift: Gemini's 15 requests/minute still caps
  /// throughput however the work is shaped. Chunking decides how much of that
  /// budget each request buys, not whether the budget exists.
  static const int _defaultChunkSize = 1600;

  /// Runs the batch translate for [ids], then RE-FETCHES the project and verifies
  /// each target actually changed. Defends against a backend that reports
  /// "translated" while writing the base text straight back (a silent false
  /// success): any locale whose value still equals its key's non-empty base value
  /// is reported as unchanged rather than translated — so the CLI never
  /// over-reports.
  Future<VerifyOutcome> _translateAndVerify(
    final List<int> ids, {
    final int chunkSize = _defaultChunkSize,
    final String? target,
    final List<String>? keys,
  }) async {
    final Map<int, String> backendErrors = <int, String>{};
    final List<String> unattributed = <String>[];
    // One re-fetch at the end rather than one per chunk: _verify reads the
    // whole project, and that cost should not multiply with the row count.
    for (var i = 0; i < ids.length; i += chunkSize) {
      final int end = i + chunkSize > ids.length ? ids.length : i + chunkSize;
      unattributed.addAll(await _batchAdaptive(
          ids.sublist(i, end), backendErrors,
          target: target));
    }
    final VerifyOutcome out = target == null
        ? await _verify(ids, backendErrors, keys: keys)
        : await _verifyTarget(ids, target, backendErrors);
    return _withUnattributed(out, unattributed);
  }

  /// Smallest batch worth sending. Below this the request overhead — and the
  /// count against the quota — dominates the work done.
  static const int _minChunk = 100;

  /// Run one chunk, halving and retrying if the gateway times out.
  ///
  /// The alternative was a `--chunk-size` flag, and that flag was a trap: it
  /// looked like a tuning knob and behaved like a quota multiplier. Lowering it
  /// eightfold to clear one timeout turned a 33-locale repair into ~260
  /// requests. The machine can see the timeout and halve on its own; a human
  /// reading a help string cannot see the request count they just signed up
  /// for. So the knob is gone and this does the work.
  Future<List<String>> _batchAdaptive(
    final List<int> ids,
    final Map<int, String> into, {
    final String? target,
  }) async {
    try {
      return await _batchInto(ids, into, target: target);
    } on ApiException catch (e) {
      final bool timedOut = e.statusCode == 504 ||
          e.statusCode == 502 ||
          e.statusCode == 408 ||
          e.message.toLowerCase().contains('time-out') ||
          e.message.toLowerCase().contains('timeout');
      if (!timedOut || ids.length <= _minChunk) rethrow;
      final int half = ids.length ~/ 2;
      return <String>[
        ...await _batchAdaptive(ids.sublist(0, half), into, target: target),
        ...await _batchAdaptive(ids.sublist(half), into, target: target),
      ];
    }
  }

  /// Runs one batch and records its per-row errors into [into].
  ///
  /// Returns the reasons that could not be attributed to a row. The endpoint
  /// answers 400 when every row in the chunk failed, which the client raises —
  /// but "every row failed" is the *normal* outcome for a chunk that is all
  /// loanwords, and aborting there means a project whose remaining gap is
  /// entirely loanwords can never finish a run. So a body carrying per-row
  /// detail is unpacked and the run continues; only a rejection with no row
  /// detail at all is re-thrown, because that is a genuine outage.
  Future<List<String>> _batchInto(
    final List<int> ids,
    final Map<int, String> into, {
    final String? target,
  }) async {
    List<({int? id, String error})> rows;
    try {
      final BatchTranslateResult r =
          await client.aiBatchTranslate(ids, target: target);
      rows = <({int? id, String error})>[
        for (final ({int id, String error}) f in r.failed)
          (id: f.id, error: f.error),
      ];
    } on ApiException catch (e) {
      rows = batchRowErrorsFrom(e.body);
      if (rows.isEmpty) rethrow;
    }

    final List<String> unattributed = <String>[];
    for (final ({int? id, String error}) row in rows) {
      if (row.id != null) {
        into[row.id!] = row.error;
      } else if (!_isIdenticalToSource(row.error)) {
        // A row we cannot pin to an id still must not vanish: an identical-to-
        // source reason is recoverable from the re-fetch, but anything else
        // would be lost silently.
        unattributed.add(row.error);
      }
    }
    return unattributed;
  }

  /// Fold reasons that could not be attributed to a row into the outcome.
  static VerifyOutcome _withUnattributed(
    final VerifyOutcome out,
    final List<String> unattributed,
  ) {
    if (unattributed.isEmpty) return out;
    return (
      translated: out.translated,
      failed: <({int id, String reason})>[
        ...out.failed,
        for (final String reason in unattributed) (id: -1, reason: reason),
      ],
      unchanged: out.unchanged,
    );
  }

  /// Re-fetches the project and checks that each of [ids] now has a current
  /// [target] text.
  Future<VerifyOutcome> _verifyTarget(
    final List<int> ids,
    final String target,
    final Map<int, String> backendErrors,
  ) async {
    final ProjectData after = await client.getProject(projectId);
    final Map<int, TranslationEntry> byId = <int, TranslationEntry>{
      for (final LanguageData l in after.flavor(flavor).languages)
        for (final TranslationEntry t in l.translations) t.id: t,
    };
    var translated = 0;
    final List<({int id, String reason})> failed =
        <({int id, String reason})>[];
    for (final int id in ids) {
      final TextOverride? o = byId[id]?.overrideFor(target);
      if (backendErrors[id] case final String reason) {
        failed.add((id: id, reason: reason));
      } else if (o == null || o.isOutdated || o.value.trim().isEmpty) {
        failed.add((id: id, reason: 'no $target text came back'));
      } else {
        translated++;
      }
    }
    return (
      translated: translated,
      failed: failed,
      unchanged: const <({int id, String key, String locale})>[],
    );
  }

  /// Re-fetches the project and checks that each of [ids] actually changed.
  ///
  /// Split out of [_translateAndVerify] so a chunked bulk run can issue many
  /// batch calls and pay for the (whole-project) re-fetch once at the end
  /// instead of once per chunk.
  Future<VerifyOutcome> _verify(
    final List<int> ids,
    final Map<int, String> backendErrors, {
    final List<String>? keys,
  }) async {
    final ProjectData after = await client.getProject(projectId, keys: keys);
    final FlavorData fl = after.flavor(flavor);
    final String? baseCode = after.baseLanguage(flavor)?.code;
    final Map<String, String> baseByKey = <String, String>{
      for (final LanguageData l in fl.languages)
        if (l.code == baseCode)
          for (final TranslationEntry t in l.translations) t.key: t.value,
    };
    final Map<int, ({TranslationEntry entry, String locale})> byId =
        <int, ({TranslationEntry entry, String locale})>{
      for (final LanguageData l in fl.languages)
        for (final TranslationEntry t in l.translations)
          t.id: (entry: t, locale: l.code),
    };

    var translated = 0;
    final List<({int id, String reason})> failed =
        <({int id, String reason})>[];
    final List<({int id, String key, String locale})> unchanged =
        <({int id, String key, String locale})>[];
    for (final int id in ids) {
      final ({TranslationEntry entry, String locale})? row = byId[id];
      final TranslationEntry? t = row?.entry;
      final String? base = t == null ? null : baseByKey[t.key];
      final bool isUnchanged = t != null &&
          base != null &&
          base.trim().isNotEmpty &&
          t.value.trim() == base.trim();

      final String? backendError = backendErrors[id];
      if (backendError != null) {
        // When the backend gave a reason, the reason decides — NOT the
        // re-fetch. Every row selected for retranslation was already identical
        // to its source, and a row that fails validation keeps the value it
        // had, so `isUnchanged` is true for genuine failures too. Consulting it
        // here would file every real error under `unchanged`, where
        // --accept-unchanged would then mark a broken row as deliberate.
        //
        // The one error class that belongs in `unchanged` is the backend's own
        // "AI returned text identical to the source": same event this method
        // detects by re-fetching, same cause, same remedy. Left in `failed` it
        // puts every loanword in the error list — the exact problem
        // `unchanged` exists to solve, arriving from the other side.
        if (_isIdenticalToSource(backendError)) {
          unchanged.add((
            id: id,
            key: t?.key ?? '?',
            locale: row?.locale ?? '?',
          ));
        } else {
          failed.add((
            id: id,
            reason: backendError.isEmpty ? 'translation failed' : backendError,
          ));
        }
        continue;
      }

      if (isUnchanged) {
        unchanged.add((id: id, key: t.key, locale: row!.locale));
      } else {
        translated++;
      }
    }
    return (translated: translated, failed: failed, unchanged: unchanged);
  }

  /// What a run wrote, row by row, with the source beside it: a count alone
  /// cannot be reviewed.
  Future<List<Map<String, String>>> _written(
      final List<int> ids, final VerifyOutcome result) async {
    final ProjectData after = await client.getProject(projectId);
    final FlavorData fl = after.flavor(flavor);
    final Map<String, String> baseByKey = <String, String>{
      for (final LanguageData l in fl.languages)
        if (l.isBase)
          for (final TranslationEntry t in l.translations) t.key: t.value,
    };
    final Set<int> wanted = ids.toSet()
      ..removeAll(
          result.failed.map((final ({int id, String reason}) e) => e.id))
      ..removeAll(result.unchanged
          .map((final ({int id, String key, String locale}) e) => e.id));
    return <Map<String, String>>[
      for (final LanguageData l in fl.languages)
        for (final TranslationEntry t in l.translations)
          if (wanted.contains(t.id))
            <String, String>{
              'locale': l.code,
              'key': t.key,
              'source': baseByKey[t.key] ?? '',
              'value': t.value,
            },
    ];
  }

  /// en-GB of an en string is meant to read the same; listing it as
  /// "identical to the source" told the caller something was wrong.
  static VerifyOutcome _variantsRead(
      final VerifyOutcome raw, final String? baseCode,
      {final List<String>? asked}) {
    bool isVariant(final ({int id, String key, String locale}) u) =>
        baseCode != null &&
        isVariantOf(u.locale, baseCode) &&
        !(asked?.contains(u.locale) ?? false);
    return (
      translated: raw.translated + raw.unchanged.where(isVariant).length,
      failed: raw.failed,
      unchanged: <({int id, String key, String locale})>[
        for (final ({int id, String key, String locale}) u in raw.unchanged)
          if (!isVariant(u)) u,
      ],
    );
  }

  /// Whether a per-row backend error is the "came back the same" class.
  ///
  /// Matched on text because that is all the batch endpoint gives — there is
  /// no error code. Kept deliberately narrow: anything unrecognised stays a
  /// real failure, so a new backend error is never silently downgraded.
  static bool _isIdenticalToSource(final String reason) {
    final String r = reason.toLowerCase();
    return r.contains('identical to the source') ||
        r.contains('identical to source');
  }

  /// The trailing detail on a run message, e.g. `" (2 failed, 14 unchanged)"`.
  static String _outcomeSuffix(final VerifyOutcome r) {
    final List<String> parts = <String>[
      if (r.failed.isNotEmpty) '${r.failed.length} failed',
      if (r.unchanged.isNotEmpty) '${r.unchanged.length} unchanged',
    ];
    return parts.isEmpty ? '' : ' (${parts.join(", ")})';
  }

  static List<Map<String, Object>> _failedJson(
          final List<({int id, String reason})> failed) =>
      failed
          .map((final ({int id, String reason}) f) =>
              <String, Object>{'id': f.id, 'error': f.reason})
          .toList();

  static List<Map<String, Object>> _unchangedJson(
          final List<({int id, String key, String locale})> unchanged) =>
      unchanged
          .map((final ({int id, String key, String locale}) e) =>
              <String, Object>{'id': e.id, 'key': e.key, 'locale': e.locale})
          .toList();

  static final RegExp _angularPlaceholder =
      RegExp(r'\{\$([A-Za-z_][A-Za-z0-9_]*)\}');

  /// Add a key with its base value, optionally AI-translating the other locales.
  Future<OpResult> add(
    final String key,
    final String baseValue, {
    final bool translate = false,
    final Map<String, dynamic>? placeholders,
    final bool? isPlaceholdersEnabled,
    final String? description,
    final List<String>? platforms,
    final Map<String, int>? maxLength,
    final bool dryRun = false,
  }) async {
    final Map<String, int>? limits = maxLength == null
        ? null
        : (<String, int>{...maxLength}
          ..removeWhere((_, final int n) => n == 0));
    String value = baseValue;
    if (platforms != null || limits != null || value.contains(r'{$')) {
      final ProjectData project = await client.getProject(projectId);
      if (platforms != null || limits != null) {
        project.requirePlatformText("a key's platforms or max length");
        final String? refused = _foreignPlatforms(project, platforms);
        if (refused != null) return OpResult(false, refused);
      }
      // Same reason as in edit: {$NAME} is Angular's way to write {NAME}.
      if (project.shipsAngular) {
        value = value.replaceAllMapped(
            _angularPlaceholder, (final Match m) => '{${m[1]}}');
      }
    }
    if (dryRun) {
      return OpResult(
          true,
          'DRY RUN: would add "$key" = "$value"'
          '${_keySettingsPhrase(platforms, limits)}'
          '${translate ? ' and AI-translate all other locales' : ''}.');
    }
    await client.addKey(
      projectId,
      key,
      value,
      placeholders: placeholders,
      isPlaceholdersEnabled: isPlaceholdersEnabled,
      description: description,
      platforms: platforms,
      maxLength: limits,
    );

    if (!translate) {
      return OpResult(true, 'Added "$key".', <String, dynamic>{'key': key});
    }

    final ProjectData project = await client.getProject(projectId);
    final String? baseCode = project.baseLanguage(flavor)?.code;
    final List<int> targets = project
        .entriesForKey(key, flavorName: flavor)
        .where((final ({bool empty, int id, String locale}) e) =>
            e.locale != baseCode)
        .map((final ({bool empty, int id, String locale}) e) => e.id)
        .toList();

    if (targets.isEmpty) {
      return OpResult(
        true,
        'Added "$key" (no other locales to translate).',
        <String, dynamic>{'key': key},
      );
    }
    final VerifyOutcome result;
    try {
      result = await _translateAndVerify(targets);
    } on ApiException catch (e) {
      if (!e.isScopeRefusal) rethrow;
      // The key exists by now. A bare "lacks the scope" read as "nothing
      // happened", and the second try then failed on "already exists".
      return OpResult(
        false,
        'Added "$key", but it was not translated: the other locales hold the '
        'base text.\n${e.message}\n'
        'Then run `fl translate $key --all`, or set each one with '
        '`fl edit $key --locale <code> --value "..."`.',
        <String, dynamic>{'key': key, 'translated': 0, 'added': true},
      );
    }
    return _withReview(
        OpResult(
          result.failed.isEmpty,
          'Added "$key" and translated ${result.translated}/${targets.length} locales'
          '${_outcomeSuffix(result)}.',
          <String, dynamic>{
            'key': key,
            'translated': result.translated,
            'failed': _failedJson(result.failed),
            'unchanged': _unchangedJson(result.unchanged),
          },
        ),
        keys: <String>{project.canonicalKey(key, flavorName: flavor)});
  }

  /// The sentence refusing [platforms] the project does not ship, or null.
  static String? _foreignPlatforms(
    final ProjectData project,
    final List<String>? platforms,
  ) {
    final List<String> foreign = <String>[
      for (final String p in platforms ?? const <String>[])
        if (!project.platforms.contains(AppPlatform.fromWire(p)!)) p,
    ];
    if (foreign.isEmpty) return null;
    return '"${project.name}" does not ship to ${foreign.join(', ')} '
        '(it ships to ${platformWires(project.platforms).join(', ')}). '
        'Nothing was changed.';
  }

  static String _keySettingsPhrase(
    final List<String>? platforms,
    final Map<String, int>? maxLength,
  ) =>
      <String>[
        if (platforms != null)
          platforms.isEmpty
              ? ' for every platform'
              : ' for ${platforms.join(', ')} only',
        if (maxLength != null && maxLength.isNotEmpty)
          ' with a max length of ${_limitsPhrase(maxLength)}',
      ].join();

  static String _keySettingsSentence(
    final String key,
    final List<String>? platforms,
    final Map<String, int>? limits,
  ) =>
      '"$key" ${<String>[
        if (platforms != null)
          platforms.isEmpty
              ? 'ships to every platform'
              : 'ships to ${platforms.join(', ')} only',
        if (limits != null)
          limits.isEmpty
              ? 'has no max length'
              : 'has a max length of ${_limitsPhrase(limits)}',
      ].join(' and ')}.';

  static String _limitsPhrase(final Map<String, int> maxLength) =>
      maxLength.entries
          .map((final MapEntry<String, int> e) => '${e.value} on ${e.key}')
          .join(', ');

  /// Bulk-create keys by importing a whole ARB file in ONE request (instead of
  /// N per-key adds). Resolves the flavor id + the language the file represents
  /// (defaults to the base language). With [translate], batch-translates every
  /// empty non-base locale afterwards. This is the right primitive for large
  /// migrations — put all the strings in a file and import it once.
  ///
  /// Without [languageCode], an ARB that names another language of the flavor
  /// (`@@locale`, else its file name) is imported as that language: read as
  /// the base, `app_en.arb` on a German project would land as German text.
  ///
  /// A dry run also says, key by key, what the import would add, change and
  /// leave, and what the service holds that the file no longer has. With
  /// [prune] (the source file only) those keys are deleted after the import.
  Future<OpResult> importArb(
    final String arbContent, {
    final String? languageCode,
    final bool overwrite = false,
    final bool translate = false,
    final bool dryRun = false,
    final bool prune = false,
    final int chunkSize = _defaultChunkSize,
    final String? fileName,
    final bool noteUntranslated = true,
    final bool confirmLanguage = false,
  }) async {
    FileDiff? diff;
    // Compared on every import, so a plain one says which keys the source
    // file dropped: without it they stay on the service unnoticed.
    try {
      diff = await compareFile(arbContent,
          fileName: fileName, languageCode: languageCode);
    } on ManagementException catch (e) {
      if (prune) {
        return OpResult(false,
            'Nothing was imported: --prune needs to compare the file first. ${e.message}');
      }
    }
    if (prune && diff != null && !diff.isBase) {
      return OpResult(
        false,
        'Nothing was imported: --prune deletes keys the SOURCE file no longer '
        'has, and ${fileName ?? 'this file'} is "${diff.language}". Import it '
        'without --prune.',
        <String, dynamic>{
          'error': 'prune_needs_source',
          'language': diff.language
        },
      );
    }
    final OpResult r = await _importResolved(arbContent,
        languageCode: languageCode,
        overwrite: overwrite,
        translate: translate,
        dryRun: dryRun,
        chunkSize: chunkSize,
        fileName: fileName,
        noteUntranslated: noteUntranslated,
        confirmLanguage: confirmLanguage,
        prune: prune && !dryRun);
    if (diff == null) return r;
    final FileDiff d = diff;
    if (dryRun) {
      final ({List<String> delete, List<String> unship}) gone =
          prune ? await _prunePlan(d) : (delete: d.gone, unship: <String>[]);
      final int replaced = overwrite ? 0 : d.standIns.length;
      final int changed = d.changed.length - replaced;
      final String lines = <String>[
        '  ${d.added.length} new key(s) would be added.',
        if (replaced > 0)
          '  $replaced still hold the source text and would get the file\'s text.',
        if (changed > 0)
          overwrite
              ? '  $changed would be overwritten with the file\'s text.'
              : '  $changed differ and would keep the service\'s text (--overwrite replaces it).',
        '  ${d.same} already the same.',
        if (gone.delete.isNotEmpty)
          '  ${gone.delete.length} on the service are not in the file'
              '${prune ? ' and would be deleted, but for any added in the last 24 hours' : d.isBase ? ' (--prune deletes them)' : ''}: '
              '${prune ? gone.delete.join(', ') : '${gone.delete.take(10).join(', ')}${gone.delete.length > 10 ? ' …' : ''}'}',
        if (gone.unship.isNotEmpty)
          '  ${gone.unship.length} not in the file also ship to other '
              'platforms and would no longer ship to ${_filePlatform(d)}: '
              '${gone.unship.take(10).join(', ')}${gone.unship.length > 10 ? ' …' : ''}',
        '  `fl diff ${fileName ?? '<file>'}` shows each key.',
      ].join('\n');
      return OpResult(r.ok, '${r.message}\n$lines',
          <String, dynamic>{...r.data, 'diff': d.toJson()});
    }
    if (!r.ok) return r;
    if (!prune) {
      if (!d.isBase || d.gone.isEmpty) return r;
      return OpResult(
        true,
        '${r.message}\n${d.gone.length} key(s) on the service are not in '
        'the file: '
        '${d.gone.take(10).join(', ')}${d.gone.length > 10 ? ' …' : ''}. '
        '--prune deletes them (but for any added in the last 24 hours).',
        <String, dynamic>{...r.data, 'gone': d.gone},
      );
    }
    final Object? serverPruned = r.data['pruned'];
    if (serverPruned is List<String>) {
      final List<String> unshipped =
          (r.data['unshipped'] as List<String>?) ?? const <String>[];
      final List<String> keptRecent =
          (r.data['kept_recent'] as List<String>?) ?? const <String>[];
      final String platform = _filePlatform(d);
      return OpResult(
        true,
        <String>[
          r.message,
          if (serverPruned.isNotEmpty)
            'Deleted ${serverPruned.length} key(s) the file no longer has: '
                '${serverPruned.join(', ')}',
          if (unshipped.isNotEmpty)
            '${unshipped.length} key(s) the file no longer has also ship to '
                'other platforms and no longer ship to $platform: '
                '${unshipped.join(', ')}',
          if (keptRecent.isNotEmpty)
            'Kept ${keptRecent.length} key(s) the file does not have, added '
                'in the last 24 hours (another checkout may not have '
                'committed them yet): ${keptRecent.join(', ')}. A later '
                '--prune deletes them; `fl delete <key>` does it now.',
        ].join('\n'),
        r.data,
      );
    }
    // A service from before 1.25 ignores `prune`: delete them from here.
    if (d.gone.isEmpty) return r;
    for (final String key in d.gone) {
      await client.deleteKey(projectId, key);
    }
    return OpResult(
      true,
      '${r.message}\nDeleted ${d.gone.length} key(s) the file no longer has: '
      '${d.gone.join(', ')}',
      <String, dynamic>{...r.data, 'pruned': d.gone},
    );
  }

  static String _filePlatform(final FileDiff d) =>
      d.format == 'arb' ? 'flutter' : d.format;

  /// What the service's prune does with the keys [d] says the file dropped:
  /// a key other platforms ship too only loses this one, and with keys per
  /// platform a key every platform shares stays.
  Future<({List<String> delete, List<String> unship})> _prunePlan(
      final FileDiff d) async {
    final ProjectData project = await client.getProject(projectId);
    if (!project.knowsPlatformText) {
      return (delete: d.gone, unship: <String>[]);
    }
    final String platform = _filePlatform(d);
    final Map<String, List<String>> keyPlatforms = <String, List<String>>{
      for (final LanguageData l in project.flavor(flavor).languages)
        for (final TranslationEntry t in l.translations) t.key: t.platforms,
    };
    final bool shared = project.keysPerPlatform && project.platforms.length > 1;
    final List<String> delete = <String>[], unship = <String>[];
    for (final String key in d.gone) {
      final List<String> on = keyPlatforms[key] ?? const <String>[];
      if (on.isNotEmpty && !(on.length == 1 && on.first == platform)) {
        unship.add(key);
      } else if (on.isNotEmpty || !shared) {
        delete.add(key);
      }
    }
    return (delete: delete, unship: unship);
  }

  Future<OpResult> _importResolved(
    final String arbContent, {
    final String? languageCode,
    final bool overwrite = false,
    final bool translate = false,
    final bool dryRun = false,
    final int chunkSize = _defaultChunkSize,
    final String? fileName,
    final bool noteUntranslated = true,
    final bool prune = false,
    final bool confirmLanguage = false,
  }) async {
    Future<OpResult> run(final String? code) => _importArb(
          arbContent,
          languageCode: code,
          overwrite: overwrite,
          translate: translate,
          dryRun: dryRun,
          chunkSize: chunkSize,
          fileName: fileName,
          noteUntranslated: noteUntranslated,
          prune: prune,
          confirmLanguage: confirmLanguage,
        );
    if (languageCode != null) return run(languageCode);

    Object? parsed;
    try {
      parsed = jsonDecode(arbContent);
    } catch (_) {
      return run(null);
    }
    if (isCatalogJson(parsed) ||
        (fileName != null && fileName.endsWith('.xcstrings'))) {
      return run(null);
    }
    // Angular's extraction is the source whatever its `@@locale` says
    // (`en-US` on an `en` project), and a translated Angular file names its
    // locale: the service sorts both out.
    if (isAngularArbJson(parsed) || await _angularProjectFile(fileName)) {
      return run(null);
    }
    // An ngx-translate file does not name its language inside; its file
    // name does (`de.json`, `frx_fr.json`), else it is the base text.
    final bool ngxFile =
        isNgxDoc(parsed) && (fileName == null || fileName.endsWith('.json'));
    final List<String> ngxCodes = ngxFile && fileName != null
        ? ngxLocaleCandidates(fileName)
        : <String>[];
    final ({String code, String source})? inferred =
        ngxFile ? await _ngxLocale(ngxCodes) : inferArbLocale(parsed, fileName);
    if (inferred == null) {
      if (!ngxFile) return run(null);
      final String? baseCode =
          (await client.getProject(projectId)).baseLanguage(flavor)?.code;
      return run(baseCode);
    }

    final ProjectData project = await client.getProject(projectId);
    final FlavorData fl = project.flavor(flavor);
    final String? baseCode = project.baseLanguage(flavor)?.code;
    if (baseCode == null || canonicalizeOrKeep(baseCode) == inferred.code) {
      return run(null);
    }
    final List<String> others = <String>[
      for (final LanguageData l in fl.languages)
        if (l.code != baseCode) l.code,
    ];
    // app_no.arb on a project holding nb is that language.
    final String? match = projectSpelling(inferred.code, others);
    if (match == null) {
      // A three-letter word at the end of a file name is more often a word
      // (`keys_new.arb`, `strings_add.arb`) than a language.
      if (inferred.source != '@@locale' &&
          languageOf(inferred.code).length > 2) {
        return run(null);
      }
      return OpResult(
        false,
        '${fileName ?? 'The file'} holds "${inferred.code}" (from '
        '${inferred.source}), and flavor "${fl.name}" has no such language '
        '(base "$baseCode"${others.isEmpty ? '' : ', also ${others.join(', ')}'}). '
        'Nothing was imported. Add it with `fl languages add ${inferred.code}`, '
        'or pass --language $baseCode to import the file as the base text on '
        'purpose.',
        <String, dynamic>{
          'error': 'unknown_language',
          'language': inferred.code,
          'language_source': inferred.source,
          'base_language': baseCode,
        },
      );
    }
    final OpResult r = await run(match);
    return OpResult(
      r.ok,
      '${r.message}\n${dryRun ? 'Would import' : 'Imported'} as "$match" '
      '(from ${inferred.source}). Pass --language to choose another.',
      <String, dynamic>{
        ...r.data,
        'language': match,
        'language_source': inferred.source,
      },
    );
  }

  /// The first of [codes] the flavor has, else the first one, as a file-name
  /// locale; null when the name holds none.
  Future<({String code, String source})?> _ngxLocale(
      final List<String> codes) async {
    if (codes.isEmpty) return null;
    final FlavorData fl = (await client.getProject(projectId)).flavor(flavor);
    final Set<String> have = <String>{
      for (final LanguageData l in fl.languages) canonicalizeOrKeep(l.code),
    };
    final String code =
        codes.firstWhere(have.contains, orElse: () => codes.first);
    return (code: code, source: 'the file name');
  }

  /// An Angular-only project takes every ARB as Angular's.
  Future<bool> _angularProjectFile(final String? fileName) async {
    if (fileName == null ||
        !(fileName == kAngularSource ||
            RegExp(r'^messages\.[A-Za-z0-9_-]+\.arb$').hasMatch(fileName))) {
      return false;
    }
    final ProjectData project = await client.getProject(projectId);
    return project.shipsAngular && !project.shipsFlutter;
  }

  Future<OpResult> _importArb(
    final String arbContent, {
    required final bool noteUntranslated,
    final String? languageCode,
    final bool overwrite = false,
    final bool translate = false,
    final bool dryRun = false,
    final int chunkSize = _defaultChunkSize,
    final String? fileName,
    final bool prune = false,
    final bool confirmLanguage = false,
  }) async {
    int keyCount;
    bool catalog;
    bool angularFile = false;
    bool ngxFile = false;
    final Object? parsed;
    try {
      parsed = jsonDecode(arbContent);
      if (parsed is! Map<String, dynamic>) {
        return OpResult(
            false, 'Invalid ARB: top-level value must be a JSON object.');
      }
      catalog = isCatalogJson(parsed) ||
          (fileName != null && fileName.endsWith('.xcstrings'));
      angularFile = isAngularArbJson(parsed);
      ngxFile = !catalog && !angularFile && isNgxDoc(parsed);
      keyCount = catalog
          ? catalogKeys(parsed).length
          : ngxFile
              ? flattenNgx(parsed).length
              : parsed.keys
                  .where((final String k) => !k.startsWith('@'))
                  .length;
    } catch (_) {
      return OpResult(false, 'Invalid ARB: not valid JSON.');
    }

    final ProjectData project = await client.getProject(projectId);
    final FlavorData fl = project.flavor(flavor);
    angularFile = angularFile ||
        (project.shipsAngular &&
            !project.shipsFlutter &&
            !catalog &&
            languageCode == null);
    // A String Catalog names its own source language and carries every
    // locale, and an Angular file says which locale it is, so there is no
    // language to pick for either.
    final String? lang = catalog || angularFile
        ? null
        : languageCode ?? project.baseLanguage(flavor)?.code ?? 'en';
    final String kind = switch ((catalog, angularFile)) {
      (true, _) => 'String Catalog',
      (false, true) => 'Angular file',
      (false, false) => ngxFile ? 'ngx-translate file' : 'ARB',
    };

    if (dryRun) {
      return OpResult(
        true,
        'DRY RUN: would import $keyCount key(s) from the $kind into flavor '
        '"${fl.name}" '
        '(${lang == null ? 'every locale in the file' : 'language "$lang"'}'
        '${overwrite ? ', overwriting existing' : ''})'
        '${translate ? ', then batch-translate the other locales' : ''}.',
        <String, dynamic>{
          'keys': keyCount,
          'flavor': fl.name,
          if (lang != null) 'language': lang,
          'format': catalog
              ? 'xcstrings'
              : angularFile
                  ? 'angular'
                  : ngxFile
                      ? 'ngx'
                      : 'arb',
        },
      );
    }

    // When a specific NON-BASE locale is targeted (`--language fr`), write ONLY
    // that locale: applying a translated file to all languages would clobber
    // every other language with French text.
    //
    // A base-language import seeds every locale, so a fresh key exists in all of
    // them and is ready to translate. Naming the base language explicitly
    // (`--language en` on an en-base project) MUST behave exactly like omitting
    // it. It did not: `languageCode == null` was false, only `en` got rows, and
    // `--translate` then found nothing to translate and reported success. The
    // caller's only working fallback was add-then-translate per key — thousands
    // of round trips instead of one import. Compare against the base code, not
    // against null.
    final String? baseCodeBefore = project.baseLanguage(flavor)?.code;
    final bool targetsBaseLanguage =
        languageCode == null || languageCode == baseCodeBefore;
    final File? jobFile = translate
        ? _jobFile('$lang|${fileName ?? ''}|$overwrite|$prune', arbContent)
        : null;
    final Map<String, dynamic>? resumed =
        jobFile == null ? null : await _resumeJob(jobFile);
    if (resumed != null) {
      return _withReview(
          await _withLanguages(
              _serverTranslation(resumed, '${resumed['phrase']}', '',
                  <String, dynamic>{}, keyCount),
              arbContent),
          keys: _importedKeys(arbContent));
    }
    final Map<String, dynamic> importResponse = await client.importArb(
        projectId,
        fl.id,
        lang,
        angularFile ? angularUploadBody(parsed) : arbContent,
        overwriteExisting: overwrite,
        applyToAllLanguages: targetsBaseLanguage,
        // Ask the server to fill the locales in the SAME request. Older
        // backends ignore the field and answer without a `translation` block,
        // which is what the fallback below keys off — so this stays correct
        // against a deployment that predates it.
        autoTranslate: translate,
        translateAsync: translate,
        prune: prune,
        languageConfirmed: confirmLanguage,
        platform: project.localPlatforms.length == 1
            ? project.localPlatforms.single
            : null,
        fileName: fileName);

    final ({String phrase, String hint, Map<String, dynamic> data}) outcome =
        _importOutcome(importResponse, keyCount);

    if (!translate) {
      // A key that took the file's text as its own was there already.
      final int written = ((outcome.data['written'] as int?) ?? 0) -
          ((outcome.data['own_text_keys'] as List<String>?)?.length ?? 0);
      final int others = fl.languages.length - 1;
      // Only an import that creates keys leaves base text in other locales;
      // --overwrite rewrites the base row and leaves translations alone.
      final String untranslated = noteUntranslated &&
              written > 0 &&
              others > 0 &&
              targetsBaseLanguage &&
              !overwrite
          ? '${outcome.hint.contains('\n') ? '\n' : ' '}'
              'The $written new key(s) hold the base text in the $others other '
              'locale(s) until translated: run this import again with --translate.'
          : '';
      return OpResult(
          true,
          '${outcome.phrase} into "${fl.name}".${outcome.hint}$untranslated',
          <String, dynamic>{
            'imported': keyCount,
            ...outcome.data,
            'flavor': fl.name,
            ...outcome.data,
          });
    }

    // The server did the filling: one round trip, and no re-fetch to work out
    // which rows were new. It declines only when the job is too big to finish
    // inside a request, in which case the chunked client-side path below is
    // exactly the right fallback.
    Object? serverSide = importResponse['translation'];
    if (serverSide is Map<String, dynamic> &&
        serverSide['status'] == 'queued') {
      if (jobFile != null) _saveJob(jobFile, serverSide, outcome.phrase);
      serverSide = await _awaitTranslationJob(serverSide, saved: jobFile);
    }
    if (serverSide is Map<String, dynamic> &&
        serverSide['status'] != 'too_large') {
      return _withReview(
          await _withLanguages(
              _serverTranslation(serverSide, outcome.phrase, outcome.hint,
                  outcome.data, keyCount),
              arbContent),
          keys: _importedKeys(arbContent));
    }

    // Collect non-base locale-strings that still need translation: either empty,
    // or still equal to the base value (untranslated). The import seeds every
    // locale with the base text (apply_to_all_languages), so a fresh key's other
    // locales are non-empty but identical to the base — those must be translated
    // too, not just the literally-empty ones. Restrict to the keys we imported.
    final ProjectData after = await client.getProject(projectId);
    final String? baseCode = after.baseLanguage(flavor)?.code;
    final Set<String> importedKeys = _importedKeys(arbContent);
    final Map<String, String> baseValues = <String, String>{};
    for (final LanguageData l in after.flavor(flavor).languages) {
      if (l.code != baseCode) continue;
      for (final TranslationEntry t in l.translations) {
        baseValues[t.key] = t.value;
      }
    }
    final List<int> targets = <int>[];
    for (final LanguageData l in after.flavor(flavor).languages) {
      if (l.code == baseCode) continue;
      for (final TranslationEntry t in l.translations) {
        if (!importedKeys.contains(t.key)) continue;
        final String? base = baseValues[t.key];
        final bool untranslated = t.isEmpty ||
            (base != null &&
                base.trim().isNotEmpty &&
                !t.isAiTranslated &&
                t.value.trim() == base.trim());
        if (untranslated) targets.add(t.id);
      }
    }
    if (targets.isEmpty) {
      // "Nothing to translate" has two very different causes and reporting both
      // as success is what cost a caller thousands of redundant requests:
      //
      //  a) every locale already holds a real translation — genuinely nothing
      //     to do, success;
      //  b) the non-base locales have NO ROW for these keys at all, so there was
      //     nothing to hand the batch translator. Success here is a lie: the
      //     user asked for translation and got none.
      //
      // Case (b) must fail loudly and say how to fix it, because the symptom a
      // caller sees ("✓ imported; nothing to translate" then 0% in `status`) is
      // otherwise indistinguishable from (a).
      final List<String> unseeded = <String>[];
      for (final LanguageData l in after.flavor(flavor).languages) {
        if (l.code == baseCode) continue;
        final Set<String> present = <String>{
          for (final TranslationEntry t in l.translations) t.key,
        };
        if (importedKeys.any((final String k) => !present.contains(k))) {
          unseeded.add(l.code);
        }
      }
      if (unseeded.isNotEmpty) {
        return OpResult(
          false,
          '${outcome.phrase}, but ${unseeded.join(", ")} have no rows for '
          'them, so --translate had nothing to work on. Re-run the import against '
          'the base language (omit --language) so every locale is seeded, then '
          'translate. Do NOT fall back to per-key add/translate.',
          <String, dynamic>{
            'imported': keyCount,
            ...outcome.data,
            'translated': 0,
            'unseeded_locales': unseeded,
          },
        );
      }
      return OpResult(
        true,
        '${outcome.phrase}; every locale already translated.${outcome.hint}',
        <String, dynamic>{
          'imported': keyCount,
          'translated': 0,
          ...outcome.data,
        },
      );
    }
    // The import has already been written at this point, so a failure in the
    // translate phase must not be reported as a failure of the whole command.
    // Letting the exception escape produced a bare "Error: Gateway Time-out"
    // from a run whose keys were all safely created — the caller's next move is
    // one command (`fl retranslate`), and nothing on screen said so or even
    // hinted the keys were in. A large `--translate` is exactly the request
    // most likely to time out, so this is the common case, not the edge.
    final VerifyOutcome result;
    try {
      result = await _translateAndVerify(targets, chunkSize: chunkSize);
    } on ManagementException catch (e) {
      return OpResult(
        false,
        '${outcome.phrase}, but translating them failed: ${e.message}. '
        'The keys ARE created and hold the base text — run `fl retranslate` to '
        'fill them (it works in chunks, so it survives what one big request '
        'does not).',
        <String, dynamic>{
          'imported': keyCount,
          ...outcome.data,
          'translated': 0,
          'translate_error': e.message,
          'pending': targets.length,
        },
      );
    }

    return _withReview(
        OpResult(
          result.failed.isEmpty,
          '${outcome.phrase} and translated '
          '${result.translated}/${targets.length} locale-strings'
          '${_outcomeSuffix(result)}.${outcome.hint}',
          <String, dynamic>{
            'imported': keyCount,
            'translated': result.translated,
            'failed': _failedJson(result.failed),
            'unchanged': _unchangedJson(result.unchanged),
          },
        ),
        keys: importedKeys);
  }

  /// Import what exists only on disk before a sync overwrites it: the
  /// [template] (base language), then the ARB of every other language found
  /// beside it, so translations a human already wrote are kept instead of
  /// being replaced by machine output.
  ///
  /// The server is asked to translate only when a language has no file, or a
  /// file that lacks some of the template's keys. A token without the
  /// Translate scope still gets its strings imported; the message then names
  /// the locales left holding the base text.
  Future<OpResult> adoptArbs(final File template) async {
    final ProjectData project = await client.getProject(projectId);
    final FlavorData fl = project.flavor(flavor);
    final String? baseCode = project.baseLanguage(flavor)?.code;
    if (baseCode == null) {
      return OpResult(false, 'No base language on flavor "${fl.name}".');
    }
    final String templateName = template.uri.pathSegments.last;
    final String content = template.readAsStringSync();
    final Set<String> templateKeys = _arbKeys(content);
    final Map<String, File> local = <String, File>{};
    // Languages with something left to translate: no file at all, or a file
    // that lacks some of the template's keys (a key added to the base only).
    final List<String> missing = <String>[];
    for (final LanguageData l in fl.languages) {
      if (l.code == baseCode) continue;
      final File file = File.fromUri(
          template.uri.resolve(siblingArbName(templateName, baseCode, l.code)));
      if (!file.existsSync()) {
        missing.add(l.code);
        continue;
      }
      local[l.code] = file;
      if (!_arbKeys(file.readAsStringSync()).containsAll(templateKeys)) {
        missing.add(l.code);
      }
    }

    final List<String> lines = <String>[];
    bool scopeRefused = false;

    // With files to adopt, translating has to wait for them: the server fills
    // every row that still reads like the base, theirs included.
    final ({OpResult result, bool scopeRefused}) base =
        await _importOrSkipTranslate(
      content,
      languageCode: baseCode,
      translate: local.isEmpty && missing.isNotEmpty,
    );
    if (!base.result.ok) return base.result;
    scopeRefused = base.scopeRefused;
    lines.add('$templateName ($baseCode, base): ${base.result.message}');

    for (final MapEntry<String, File> entry in local.entries) {
      final String name = entry.value.uri.pathSegments.last;
      final OpResult r = await importArb(
        entry.value.readAsStringSync(),
        languageCode: entry.key,
      );
      if (!r.ok) {
        return OpResult(false, '${lines.join('\n')}\n$name: ${r.message}');
      }
      lines.add('$name (${entry.key}): ${r.message}');
    }

    if (local.isNotEmpty && missing.isNotEmpty) {
      // The same file again: every key is already there, so all this does is
      // have the server fill the rows no local file covered.
      try {
        final OpResult filled = await importArb(
          content,
          languageCode: baseCode,
          translate: true,
        );
        if (!filled.ok) {
          return OpResult(false, '${lines.join('\n')}\n${filled.message}');
        }
        final Object? count = filled.data['translated'];
        lines.add(count is int
            ? 'Translated $count locale-string(s) the local files do not '
                'cover.'
            : filled.message);
      } on ApiException catch (e) {
        if (!e.isTranslateScopeRefusal) rethrow;
        scopeRefused = true;
      }
    }

    if (scopeRefused) lines.add(_translateScopeNote(missing.join(', ')));
    return OpResult(true, lines.join('\n'), <String, dynamic>{
      'files': <String>[
        templateName,
        for (final File f in local.values) f.uri.pathSegments.last,
      ],
      if (scopeRefused) 'untranslated_locales': missing,
    });
  }

  /// The message keys of an ARB, or nothing when it is not one.
  static Set<String> _arbKeys(final String content) {
    try {
      final Object? parsed = jsonDecode(content);
      if (parsed is! Map<String, dynamic>) return <String>{};
      return parsed.keys.where((final String k) => !k.startsWith('@')).toSet();
    } on FormatException {
      return <String>{};
    }
  }

  /// [adoptArbs] for a String Catalog, which carries every locale itself.
  Future<OpResult> adoptCatalog(
    final String content, {
    required final String fileName,
  }) async {
    final ({OpResult result, bool scopeRefused}) imported =
        await _importOrSkipTranslate(content,
            fileName: fileName, translate: true);
    if (!imported.result.ok || !imported.scopeRefused) return imported.result;
    return OpResult(
      true,
      '${imported.result.message}\n'
      '${_translateScopeNote('the locales the catalog does not translate')}',
      <String, dynamic>{...imported.result.data, 'translate_scope': false},
    );
  }

  /// An import that wants translation, falling back to a plain import when
  /// the token is not allowed to translate.
  Future<({OpResult result, bool scopeRefused})> _importOrSkipTranslate(
    final String content, {
    required final bool translate,
    final String? languageCode,
    final String? fileName,
  }) async {
    try {
      return (
        result: await importArb(
          content,
          languageCode: languageCode,
          translate: translate,
          fileName: fileName,
          noteUntranslated: false,
        ),
        scopeRefused: false,
      );
    } on ApiException catch (e) {
      if (!translate || !e.isTranslateScopeRefusal) rethrow;
      return (
        result: await importArb(
          content,
          languageCode: languageCode,
          fileName: fileName,
          noteUntranslated: false,
        ),
        scopeRefused: true,
      );
    }
  }

  static String _translateScopeNote(final String locales) =>
      'Not translated: this token does not have the Translate scope, so the '
      'base text is still in $locales. Create a token with the Translate '
      'scope (API keys page in the dashboard), then run `fl retranslate`.';

  /// The rows of [f] the service left for a person, with why: `{key, locale,
  /// reason}`, in [keys] and [locales] when given.
  static List<Map<String, String>> reviewRows(
    final FlavorData f, {
    final Iterable<LanguageData>? languages,
    final Set<String>? keys,
    final List<String>? locales,
    final Set<String> skipKeys = const <String>{},
  }) {
    final Map<String, String> baseByKey = _baseTexts(f);
    return <Map<String, String>>[
      for (final LanguageData l in languages ?? f.languages)
        if (!l.isBase &&
            (locales == null ||
                locales.contains(l.code) ||
                projectSpelling(l.code, locales) != null))
          for (final TranslationEntry t in l.translations)
            if (t.flaggedForReview &&
                !skipKeys.contains(t.key) &&
                (keys == null || keys.contains(t.key)))
              <String, String>{
                'key': t.key,
                'locale': l.code,
                'reason': _reviewReason(t, baseByKey[t.key]),
              },
    ];
  }

  /// Services before the reason was kept left it empty for an answer equal to
  /// its source.
  static String _reviewReason(final TranslationEntry t, final String? base) =>
      t.reviewReason.isEmpty && base != null && t.value.trim() == base.trim()
          ? 'same as the source text: translate it, or mark it checked if it '
              'is right'
          : t.reviewReason;

  /// [r] ending with the rows the service left for review among [keys] in
  /// [locales] (all when null).
  Future<OpResult> _withReview(final OpResult r,
      {final Set<String>? keys, final List<String>? locales}) async {
    final ProjectData project;
    try {
      project = await client.getProject(projectId);
    } on ManagementException {
      return r;
    }
    final List<Map<String, String>> rows =
        reviewRows(project.flavor(flavor), keys: keys, locales: locales);
    if (rows.isEmpty) return r;
    const int shown = 20;
    return OpResult(
      r.ok,
      '${r.message}\nNeeds review (${rows.length}), left by the translator '
      'for a person:\n${<String>[
        for (final Map<String, String> m in rows.take(shown))
          '  ${m['key']} [${m['locale']}]: '
              '${m['reason']!.isEmpty ? 'no reason given' : m['reason']}',
        if (rows.length > shown)
          '  ... and ${rows.length - shown} more (`fl status --json` lists them)',
      ].join('\n')}\nCheck each with `fl show <key>`, then `fl edit` it or '
      'mark it checked.',
      <String, dynamic>{...r.data, 'needs_review': rows},
    );
  }

  /// The message keys of an imported file: an ARB's, a catalog's, an
  /// ngx-translate file's flattened ones.
  static Set<String> _importedKeys(final String content) {
    try {
      final Object? p = jsonDecode(content);
      if (isCatalogJson(p)) return catalogKeys(p).toSet();
      if (isNgxDoc(p)) {
        return flattenNgx(p! as Map<String, dynamic>).keys.toSet();
      }
      if (p is Map<String, dynamic>) {
        return p.keys.where((final String k) => !k.startsWith('@')).toSet();
      }
    } on Object {
      // Not a file of keys: nothing to count.
    }
    return <String>{};
  }

  /// [r] with how each language of the flavor stands on the keys of
  /// [content]: `fr 645/645, de 640/645`. A translated row is one that no
  /// longer reads like the base, or was checked by a person.
  Future<OpResult> _withLanguages(
      final OpResult r, final String content) async {
    if (!r.ok) return r;
    final Set<String> keys = _importedKeys(content);
    final ProjectData project;
    try {
      project = await client.getProject(projectId);
    } on ManagementException {
      return r;
    }
    final FlavorData f = project.flavor(flavor);
    final String? baseCode = project.baseLanguage(flavor)?.code;
    if (baseCode == null) return r;
    final Map<String, String> base = <String, String>{
      for (final LanguageData l in f.languages)
        if (l.code == baseCode)
          for (final TranslationEntry t in l.translations) t.key: t.value,
    };
    final Map<String, Map<String, int>> by = <String, Map<String, int>>{};
    for (final LanguageData l in f.languages) {
      if (l.code == baseCode) continue;
      int total = 0;
      int done = 0;
      for (final TranslationEntry t in l.translations) {
        if (!keys.contains(t.key)) continue;
        total++;
        final String source = (base[t.key] ?? '').trim();
        if (!t.isEmpty &&
            (t.value.trim() != source ||
                t.isChecked ||
                isVariantOf(l.code, baseCode) ||
                !hasTranslatableText(source))) {
          done++;
        }
      }
      if (total > 0) {
        by[l.code] = <String, int>{'translated': done, 'keys': total};
      }
    }
    if (by.isEmpty) return r;
    return OpResult(
      r.ok,
      '${r.message}\nBy language: ${<String>[
        for (final MapEntry<String, Map<String, int>> e in by.entries)
          e.value['translated'] == e.value['keys']
              ? '${e.key} ${e.value['keys']}/${e.value['keys']}'
              : '${e.key} ${e.value['translated']}/${e.value['keys']} (${e.value['keys']! - e.value['translated']!} left)',
      ].join(', ')}.',
      <String, dynamic>{...r.data, 'languages': by},
    );
  }

  /// The result of an import whose rows the service translated.
  OpResult _serverTranslation(
      final Map<String, dynamic> serverSide,
      final String phrase,
      final String hint,
      final Map<String, dynamic> data,
      final int keyCount) {
    final int filled = (serverSide['translated'] as int?) ?? 0;
    final int failedRows = (serverSide['failed'] as int?) ?? 0;
    final int identical = (serverSide['identical'] as int?) ?? 0;
    final int realFailures = failedRows - identical;
    final bool ok = serverSide['status'] != 'error';
    final List<String> notes = <String>[
      if (identical > 0)
        '$identical came back identical to the source and were left for '
            'review (names and loanwords read the same; lock or add them to '
            'the glossary so they are not sent again)',
      if (realFailures > 0) '$realFailures failed',
    ];
    return OpResult(
      ok,
      ok
          ? '$phrase and translated $filled locale-string(s)'
              '${notes.isEmpty ? '' : '; ${notes.join('; ')}'}.$hint'
          : (serverSide['message'] as String?) ??
              '$phrase; translating them failed.',
      <String, dynamic>{
        'imported': keyCount,
        ...data,
        'translated': filled,
        'failed_count': failedRows,
        'identical_count': identical,
        'server_side': true,
        if (serverSide['resumed'] == true) 'resumed': true,
      },
    );
  }

  /// The file that remembers the job of this import: one per project,
  /// flavor, options and file content.
  File? _jobFile(final String options, final String content) {
    final Directory? dir = jobStateDir ?? _defaultJobStateDir();
    if (dir == null) return null;
    int hash = 0x811c9dc5;
    for (final int b in utf8
        .encode('${client.baseUrl}|$projectId|$flavor|$options|$content')) {
      hash = ((hash ^ b) * 0x01000193) & 0xffffffff;
    }
    return File(path.join(dir.path,
        'p$projectId-${hash.toRadixString(16).padLeft(8, '0')}.json'));
  }

  static Directory? _defaultJobStateDir() {
    final Map<String, String> env = Platform.environment;
    final String? base = env['XDG_CACHE_HOME'] ??
        env['LOCALAPPDATA'] ??
        (env['HOME'] == null ? null : path.join(env['HOME']!, '.cache'));
    return base == null
        ? null
        : Directory(path.join(base, 'flutterlocalisation', 'jobs'));
  }

  void _saveJob(
      final File file, final Map<String, dynamic> queued, final String phrase) {
    try {
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(jsonEncode(<String, dynamic>{
        'status_url': queued['status_url'],
        'pending': queued['pending'],
        'phrase': phrase,
        'started': DateTime.now().toUtc().toIso8601String(),
      }));
    } on FileSystemException {
      // Only resuming is lost.
    }
  }

  /// [file] now remembers the job at [statusUrl], which took over.
  static void _moveJob(final File file, final String statusUrl) {
    try {
      final Map<String, dynamic> doc =
          jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      doc['status_url'] = statusUrl;
      file.writeAsStringSync(jsonEncode(doc));
    } on Object {
      // Only resuming is lost.
    }
  }

  static void _forgetJob(final File? file) {
    try {
      if (file != null && file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // A stale file is asked about once and dropped.
    }
  }

  /// The job an earlier run of this same import queued, followed to its end
  /// when the service is still on it or has finished it. Null when there is
  /// none to follow, and the import runs as usual: the service only queues
  /// the rows still waiting.
  Future<Map<String, dynamic>?> _resumeJob(final File file) async {
    if (!file.existsSync()) return null;
    final Map<String, dynamic> saved;
    try {
      saved = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    } on Object {
      _forgetJob(file);
      return null;
    }
    final DateTime? started = DateTime.tryParse('${saved['started']}');
    if (saved['status_url'] is! String ||
        started == null ||
        DateTime.now().toUtc().difference(started) > const Duration(days: 6)) {
      _forgetJob(file);
      return null;
    }
    final Map<String, dynamic> job;
    try {
      job = await client.translationJob(saved['status_url'] as String);
    } on ApiException catch (e) {
      if (!e.isNotFound) rethrow;
      _forgetJob(file);
      return null;
    }
    final String state = '${job['state']}';
    final Duration ago = DateTime.now().toUtc().difference(started);
    // The service cannot tell a job still queued from one it has forgotten.
    final bool forgotten = state == 'queued' && ago > jobStallTimeout;
    final bool followable =
        const <String>{'running', 'done', 'queued'}.contains(state) ||
            job['resumable'] == true ||
            job['resumed_by'] is Map;
    if (forgotten || !followable) {
      _forgetJob(file);
      return null;
    }
    onProgress?.call('Following the translation job an earlier run of this '
        'import started ${describeDuration(ago)} ago, instead of importing '
        'again.');
    final Map<String, dynamic> result = await _awaitTranslationJob(
        <String, dynamic>{...saved, 'job': job},
        saved: file);
    return <String, dynamic>{
      ...result,
      'phrase': saved['phrase'] ?? 'Imported the keys earlier',
      'resumed': true,
    };
  }

  /// Poll a translation the import queued until it ends, reporting progress,
  /// and answer in the shape of the synchronous `translation` block. [saved]
  /// is the file remembering the job, dropped once it ends.
  Future<Map<String, dynamic>> _awaitTranslationJob(
      final Map<String, dynamic> queued,
      {final File? saved}) async {
    String url = queued['status_url'] as String;
    final int pending = (queued['pending'] as num?)?.toInt() ?? 0;
    onProgress?.call('Translating $pending locale-string(s) on the server...'
        '${saved != null && queued['job'] == null ? ' Stopping this command leaves the job running; the same command again picks it up.' : ''}');
    final JobProgress shown = jobProgress ??
        JobProgress(tty: false, write: (final String l) => onProgress?.call(l));
    String last = '';
    DateTime movedAt = DateTime.now();
    Map<String, dynamic>? first = queued['job'] as Map<String, dynamic>?;
    // Rows done by jobs this one took over from.
    int carried = 0;
    int resumes = 0;
    void follow(final String next) {
      url = next;
      last = '';
      movedAt = DateTime.now();
      if (saved != null) _moveJob(saved, next);
    }

    while (true) {
      final Map<String, dynamic> job =
          first ?? await client.translationJob(url);
      first = null;
      final String state = '${job['state']}';
      final Object? progress = job['progress'];
      final int doneHere = progress is Map && progress['done'] is num
          ? (progress['done'] as num).toInt()
          : 0;

      final Object? movedTo = job['resumed_by'];
      if (movedTo is Map && movedTo['status_url'] is String) {
        carried += doneHere;
        follow(movedTo['status_url'] as String);
        continue;
      }
      if (job['resumable'] == true &&
          job['resume_url'] is String &&
          resumes < 3) {
        resumes++;
        final Map<String, dynamic> again =
            await client.resumeTranslationJob(job['resume_url'] as String);
        if (again['status_url'] is String) {
          shown.finish();
          onProgress?.call('The job $state at $doneHere/'
              '${progress is Map ? progress['total'] : '?'}; resumed with the '
              '${again['pending'] ?? 'remaining'} row(s) it left.');
          carried += doneHere;
          follow(again['status_url'] as String);
          continue;
        }
        if (again['status'] == 'done') {
          shown.finish();
          _forgetJob(saved);
          return <String, dynamic>{
            'status': 'success',
            'translated': carried + doneHere,
            'failed': 0,
            'identical': 0,
            'pending': pending,
          };
        }
      }

      if (state == 'done' ||
          state == 'failed' ||
          state == 'cancelled' ||
          state == 'stalled') {
        shown.finish();
        _forgetJob(saved);
      }
      if (state == 'done') {
        final Map<String, dynamic> r =
            (job['results'] as Map<String, dynamic>?) ??
                const <String, dynamic>{};
        final int failed = (r['failed_count'] as num?)?.toInt() ?? 0;
        return <String, dynamic>{
          'status': failed == 0 ? 'success' : 'partial',
          'translated': carried + ((r['success_count'] as num?)?.toInt() ?? 0),
          'failed': failed,
          'identical': (r['identical_count'] as num?)?.toInt() ?? 0,
          'pending': pending,
        };
      }
      if (state == 'failed' || state == 'cancelled' || state == 'stalled') {
        return <String, dynamic>{
          'status': 'error',
          'pending': pending,
          'message': 'Imported the keys, but the translation job $state'
              '${job['error'] != null ? ': ${job['error']}' : ''}. The keys are '
              'created; run the import again with --translate to fill them.',
        };
      }
      final String seen = progress is Map
          ? '$state ${progress['done']}/${progress['total']}'
          : state;
      // A service that tracks the job itself says when it stalls.
      final bool tracked =
          progress is Map && progress.containsKey('updated_at');
      if (seen != last) {
        movedAt = DateTime.now();
        if (progress is Map<String, dynamic> &&
            progress['done'] is num &&
            progress['total'] is num) {
          final Object? eta = progress['eta_seconds'];
          shown.update((progress['done'] as num).toInt(),
              (progress['total'] as num).toInt(),
              locales: parseLocaleProgress(progress['locales']),
              left: eta is num ? Duration(seconds: eta.toInt()) : null);
        } else {
          onProgress?.call('Translation job $state...');
        }
      } else if (!tracked &&
          DateTime.now().difference(movedAt) >= jobStallTimeout) {
        shown.finish();
        _forgetJob(saved);
        return <String, dynamic>{
          'status': 'error',
          'pending': pending,
          'message': 'The translation job has not moved in '
              '${describeDuration(jobStallTimeout)} ($seen), so it was left. '
              'What it translated is kept: run the import again with '
              '--translate to queue the rest.',
        };
      }
      last = seen;
      await Future<void>.delayed(jobPollInterval);
    }
  }

  /// What an import actually changed, from the server's `import` block.
  ///
  /// The key count alone said "Imported 191 key(s)" for a run that skipped all
  /// 191 because they already held values. Backends that predate the block get
  /// the old wording.
  static ({String phrase, String hint, Map<String, dynamic> data})
      _importOutcome(final Map<String, dynamic> response, final int keyCount) {
    final Object? summary = response['import'];
    final Object? keys =
        summary is Map<String, dynamic> ? summary['keys'] : null;
    if (keys is! Map<String, dynamic>) {
      return (
        phrase: 'Imported $keyCount key(s)',
        hint: '',
        data: const <String, dynamic>{},
      );
    }
    final int written = (keys['written'] as num?)?.toInt() ?? 0;
    final int skipped = (keys['skipped'] as num?)?.toInt() ?? 0;
    final int unchanged = (keys['unchanged'] as num?)?.toInt() ?? 0;
    final List<String> skippedKeys = <String>[
      for (final Object? k
          in ((summary as Map<String, dynamic>)['skipped_keys'] as List?) ??
              const <Object?>[])
        '$k',
    ];
    // A String Catalog import also says which locales it wrote and which
    // keys it had to leave out (a `select`, a key Dart cannot name).
    final List<String> locales = <String>[
      for (final Object? l
          in (summary['locales'] as List?) ?? const <Object?>[])
        '$l',
    ];
    final List<String> problems = <String>[
      for (final Object? p
          in (summary['problems'] as List?) ?? const <Object?>[])
        '$p',
    ];
    final List<String> ownTextKeys = <String>[
      for (final Object? k
          in (summary['own_text_keys'] as List?) ?? const <Object?>[])
        '$k',
    ];
    final String ownTextTarget = '${summary['own_text_target'] ?? ''}';
    final Object? pruned = summary['pruned'];
    final Map<String, dynamic> data = <String, dynamic>{
      if (ownTextKeys.isNotEmpty) 'own_text_keys': ownTextKeys,
      if (ownTextKeys.isNotEmpty) 'own_text_target': ownTextTarget,
      'written': written,
      'skipped': skipped,
      'unchanged': unchanged,
      if (skippedKeys.isNotEmpty) 'skipped_keys': skippedKeys,
      if (locales.isNotEmpty) 'locales': locales,
      if (problems.isNotEmpty) 'problems': problems,
      if (pruned is List)
        'pruned': <String>[for (final Object? k in pruned) '$k'],
      if (pruned is List)
        'unshipped': <String>[
          for (final Object? k
              in (summary['unshipped'] as List?) ?? const <Object?>[])
            '$k',
        ],
      if (pruned is List)
        'kept_recent': <String>[
          for (final Object? k
              in (summary['kept_recent'] as List?) ?? const <Object?>[])
            '$k',
        ],
    };
    final List<String> parts = <String>[
      '$written written',
      if (skipped > 0) '$skipped skipped',
      if (unchanged > 0) '$unchanged already identical',
      if (locales.isNotEmpty) 'locales: ${locales.join(', ')}',
    ];
    // The file may hold more than the service took (see `problems`).
    final int taken = written + skipped + unchanged;
    final String count =
        taken > 0 && taken < keyCount ? '$taken of $keyCount' : '$keyCount';
    final String phrase = written == 0 && skipped > 0
        ? 'Nothing written: $skipped of $keyCount key(s) skipped'
        : 'Imported $count key(s) (${parts.join(', ')})';
    String hint = '';
    if (skipped > 0) {
      final String sample = skippedKeys.take(5).join(', ');
      hint = ' $skipped key(s) already hold a different value and were kept'
          '${sample.isEmpty ? '' : ' ($sample${skipped > 5 ? ', ...' : ''})'}. '
          'Pass --overwrite to replace them.';
    }
    if (ownTextKeys.isNotEmpty) {
      hint += '\n${ownTextKeys.length} key(s) another platform of the project '
          'already uses with another text: ${ownTextKeys.join(', ')}. The '
          'file\'s text is kept as their $ownTextTarget text and the other '
          'platform keeps its own (`fl show <key>`). Languages the file does '
          'not translate still hold the other platform\'s text: '
          '`fl retranslate --target $ownTextTarget` translates them. If the '
          'two are different strings, rename the key in the app instead.';
    }
    if (problems.isNotEmpty) {
      hint += ' ${problems.length} key(s) could not be imported:\n'
          '${problems.take(10).map((final String p) => '    $p').join('\n')}'
          '${problems.length > 10 ? '\n    ...' : ''}';
    }
    // The service read the file as another language than the one it was
    // imported as. It refuses that for the source language; for a
    // translation it goes through, and this is the only place it is said.
    for (final Object? w
        in (response['warnings'] as List?) ?? const <Object?>[]) {
      if (w is Map && w['code'] == 'language_mismatch') {
        hint += '\nWarning: the file reads as "${w['detected']}" and was '
            'imported as "${w['chosen']}". If "${w['chosen']}" is not yet '
            'translated in it, that is expected; if the wrong file or '
            'language was named, import the right one with --overwrite.';
        data['language_mismatch'] = <String, String>{
          'detected': '${w['detected']}',
          'chosen': '${w['chosen']}',
        };
      }
      // A source text that was never written in the source language: the
      // same text sits in a translation and reads as that language.
      if (w is Map && w['code'] == 'source_in_other_language') {
        final List<String> keys =
            ((w['keys'] as List?) ?? const <Object?>[]).cast<String>();
        final int count = (w['count'] as int?) ?? keys.length;
        final String more = count > 10 ? ', and ${count - 10} more' : '';
        hint += '\nWarning: $count "${w['source']}" text(s) are the same in '
            '"${w['language']}" and read as "${w['language']}", so the '
            '"${w['source']}" app shows them untranslated: '
            '${keys.take(10).join(', ')}$more. Write them in '
            '"${w['source']}" (fl edit <key> --locale ${w['source']} '
            '--value "...").';
        ((data['source_in_other_language'] ??= <Map<String, Object>>[]) as List)
            .add(<String, Object>{
          'language': '${w['language']}',
          'source': '${w['source']}',
          'count': count,
          'keys': keys,
        });
      }
    }
    return (phrase: phrase, hint: hint, data: data);
  }

  /// Whether [value] carries catalog argument [name] in Xcode's form: its
  /// spec plain (`%@`) or numbered (`%2$@` for `arg2`).
  static bool _keepsSpec(
      final String value, final String name, final Object? meta) {
    final RegExpMatch? arg = RegExp(r'^arg(\d+)$').firstMatch(name);
    final Object? spec = meta is Map ? meta['spec'] : null;
    if (arg == null || spec is! String || !spec.startsWith('%')) return false;
    final String text = value.replaceAll('%%', '');
    return text.contains(spec) ||
        text.contains('%${arg.group(1)}\$${spec.substring(1)}');
  }

  static bool _hasChoice(final String text) {
    try {
      return IcuShape(parseIcu(text))
          .uses
          .values
          .any((final Set<String> u) => u.any(kIcuChoiceKinds.contains));
    } on IcuSyntaxError {
      return false;
    }
  }

  static bool _isIcu(final String text) {
    try {
      parseIcu(text);
      return true;
    } on IcuSyntaxError {
      return false;
    }
  }

  /// Why [value] cannot stand for [base]'s text, read as ICU messages: null
  /// when it can, or when the base text is not ICU. A [translation] must not
  /// bring arguments of its own; a new base text may.
  static String? _icuMismatch(final TranslationEntry base, final String value,
      final String full, final String code,
      {required final bool translation}) {
    // A key kept as plural forms is compared only when its text is the whole
    // ICU message; a form on its own would read as a plain sentence.
    if (base.isPluralEnabled && !_hasChoice(base.value)) return null;
    final List<String>? problems;
    try {
      problems = icuProblems(
        base.value,
        value,
        known: base.placeholders.keys.toSet(),
        kept: (final String name) =>
            _keepsSpec(value, name, base.placeholders[name]),
        label: (final String name) {
          final Object? meta = base.placeholders[name];
          return meta is Map && meta['spec'] is String
              ? '{$name} (${meta['spec']} in Xcode)'
              : '{$name}';
        },
        checkAdded: translation,
      );
    } on IcuSyntaxError catch (e) {
      return 'Value for "$full" [$code] is not a valid ICU message: $e.'
          '${RegExp(r"'[{}]").hasMatch(value) ? ' An apostrophe right before a brace quotes it: write \'\' for an apostrophe there.' : ''}';
    }
    if (problems == null || problems.isEmpty) return null;
    return 'Value for "$full" [$code] ${problems.join('; ')} '
        '(base: "${base.value}").';
  }

  /// Edit one locale's value (or plural/placeholder fields) of an existing key.
  ///
  /// A null [locale] is the flavor's base language.
  Future<OpResult> edit(
    final String key,
    final String? locale, {
    String? value,
    final bool? isPluralEnabled,
    final String? zeroCase,
    final String? singularCase,
    final String? twoCase,
    final String? fewCase,
    final String? manyCase,
    final String? pluralCase,
    final String? pluralParam,
    final bool? isPlaceholdersEnabled,
    final Map<String, dynamic>? placeholders,
    final String? description,
    final bool clearDescription = false,
    final bool? isChecked,
    final String? target,
    final bool clear = false,
    final List<String>? platforms,
    final Map<String, int>? maxLength,
    final bool dryRun = false,
  }) async {
    final bool otherFields = isPluralEnabled != null ||
        zeroCase != null ||
        singularCase != null ||
        twoCase != null ||
        fewCase != null ||
        manyCase != null ||
        pluralCase != null ||
        pluralParam != null ||
        isPlaceholdersEnabled != null ||
        placeholders != null ||
        (description != null && description.isNotEmpty) ||
        clearDescription ||
        isChecked != null;
    final bool keySettings = platforms != null || maxLength != null;
    if (clear && target == null) {
      return OpResult(false,
          'Clearing removes the text of one target: name it (--target ios).');
    }
    if (target != null) {
      requireTextTarget(target);
      if (clear == (value != null)) {
        return OpResult(
            false,
            clear
                ? 'Pass a $target text or clear it, not both.'
                : 'Pass the $target text (--value "...") or clear it '
                    '(--clear).');
      }
      if (otherFields) {
        return OpResult(
            false,
            'A $target text is one string, plurals inside it as ICU: pass it '
            'whole as the value. Plural cases, placeholders, descriptions and '
            'the checked flag belong to the full text; edit them without '
            'a target.');
      }
    }

    final ProjectData project =
        await client.getProject(projectId, keys: <String>[key]);
    if (target != null) project.requirePlatformText('a platform text');
    if (keySettings) {
      project.requirePlatformText("a key's platforms or max length");
      final String? refused = _foreignPlatforms(project, platforms);
      if (refused != null) return OpResult(false, refused);
    }
    final String? code = locale ?? project.baseLanguage(flavor)?.code;
    if (code == null) {
      return OpResult(false,
          'No base language on "${project.name}"; pass --locale <code>.');
    }
    final int id = project.resolveId(key, code, flavorName: flavor);
    final String full = project.canonicalKey(key, flavorName: flavor);
    final TranslationEntry? base = project.baseEntry(full, flavorName: flavor);
    final TranslationEntry row = project
        .flavor(flavor)
        .languages
        .expand((final LanguageData l) => l.translations)
        .firstWhere((final TranslationEntry t) => t.id == id);
    if (value != null && base != null) {
      // Angular's files write a placeholder {$NAME}; a value copied out of
      // one names the same placeholder. On an Angular project it is one even
      // when the key does not list it yet: kept as typed, the service stores
      // a literal brace and then refuses to export the whole language.
      final bool angularText = project.shipsAngular && target == null;
      value = value.replaceAllMapped(
          _angularPlaceholder,
          (final Match m) => angularText || base.placeholders.containsKey(m[1])
              ? '{${m[1]}}'
              : m[0]!);
    }
    if (target != null || (keySettings && value == null && !otherFields)) {
      return _editPlatformText(
        project,
        row,
        base,
        full,
        code,
        target: target,
        value: value,
        platforms: platforms,
        maxLength: maxLength,
        dryRun: dryRun,
      );
    }
    // Translations written for the base text this edit replaces. An unwritten
    // seed (still the old base text) is not one: the service gives it the new
    // text.
    int writtenForOldText(final String? newText) => newText == null ||
            base == null ||
            base.id != id ||
            base.value.trim().isEmpty ||
            base.value.trim() == newText.trim()
        ? 0
        : project
            .flavor(flavor)
            .languages
            .where((final LanguageData l) => !l.isBase)
            .expand((final LanguageData l) => l.translations)
            .where((final TranslationEntry t) =>
                t.key == base.key &&
                t.value.trim().isNotEmpty &&
                t.value != base.value)
            .length;
    if (value != null && base != null) {
      final String? broken =
          _icuMismatch(base, value, full, code, translation: base.id != id);
      if (broken != null) return OpResult(false, broken);
    }
    if (value != null &&
        base != null &&
        !base.isPluralEnabled &&
        !_isIcu(base.value)) {
      // A String Catalog key's arguments are `{argN}` on the service and `%@`
      // in Xcode. Either form keeps the argument; the service converts the
      // Xcode one, so it is sent as typed.
      final List<String> dropped = <String>[
        for (final MapEntry<String, dynamic> p in base.placeholders.entries)
          if (!value.contains('{${p.key}}') &&
              !_keepsSpec(value, p.key, p.value))
            p.value is Map && (p.value as Map)['spec'] is String
                ? '{${p.key}} (${(p.value as Map)['spec']} in Xcode)'
                : '{${p.key}}',
      ];
      if (dropped.isNotEmpty) {
        return OpResult(
          false,
          'Value for "$full" [$code] must keep ${dropped.join(', ')}: '
          'the key\'s placeholders are written as '
          '${base.placeholders.keys.map((final String n) => '{$n}').join(', ')} '
          'in every locale (base: "${base.value}").',
        );
      }
    }
    if (dryRun) {
      return OpResult(
          true,
          'DRY RUN: would update "$full" [$code] (id $id).'
          '${keySettings ? ' ${_keySettingsSentence(full, platforms, maxLength)}' : ''}');
    }
    final Map<String, dynamic> updated = await client.updateTranslation(
      id,
      value: value,
      isPluralEnabled: isPluralEnabled,
      zeroCase: zeroCase,
      singularCase: singularCase,
      twoCase: twoCase,
      fewCase: fewCase,
      manyCase: manyCase,
      pluralCase: pluralCase,
      pluralParam: pluralParam,
      isPlaceholdersEnabled: isPlaceholdersEnabled,
      placeholders: placeholders,
      description: description,
      clearDescription: clearDescription,
      isChecked: isChecked,
    );
    final OpResult? settings = !keySettings
        ? null
        : await _editPlatformText(project, row, base, full, code,
            target: null,
            value: null,
            platforms: platforms,
            maxLength: maxLength,
            dryRun: false);
    final List<String> warnings = <String>[
      for (final Object? w
          in (updated['warnings'] as List?) ?? const <Object?>[])
        '$w',
    ];
    // New plural forms have no text until the service has put them together.
    final Object? saved = updated['translation'];
    final int outdated = writtenForOldText(
        value ?? (saved is Map ? saved['value'] as String? : null));
    // en-US and en-GB after an edit of en, as the service left them.
    final Object? variants = updated['variants'];
    List<String> variantCodes(final String name) => <String>[
          if (variants is Map)
            for (final Object? c
                in (variants[name] as List?) ?? const <Object?>[])
              '$c',
        ];
    final List<String> followed = variantCodes('updated');
    final List<String> kept = variantCodes('kept');
    return OpResult(
      settings?.ok ?? true,
      'Updated "$full" [$code].'
      '${followed.isEmpty ? '' : ' ${followed.join(', ')} '
          '${followed.length == 1 ? 'has' : 'have'} the new text too.'}'
      '${kept.isEmpty ? '' : ' ${kept.join(', ')} '
          '${kept.length == 1 ? 'keeps a text of its own, which is' : 'keep a text of their own, which are'} '
          'now marked for review.'}'
      '${warnings.map((final String w) => '\n  ⚠ $w').join()}'
      '${outdated == 0 ? '' : ' $outdated translation(s) were written for the '
          'old text and are now marked for review: `fl retranslate --changed` '
          'redoes them.'}'
      '${settings == null ? '' : ' ${settings.message}'}',
      <String, dynamic>{
        'key': full,
        'locale': code,
        if (outdated > 0) 'outdated': outdated,
        if (followed.isNotEmpty) 'variants_updated': followed,
        if (kept.isNotEmpty) 'variants_kept': kept,
        if (warnings.isNotEmpty) 'warnings': warnings,
        if (settings != null) ...settings.data,
      },
    );
  }

  /// A target's text of [row], and the key's platforms and max lengths.
  ///
  /// The key's settings go through the key create endpoint, which keeps an
  /// existing key and its rows and changes only what is sent.
  Future<OpResult> _editPlatformText(
    final ProjectData project,
    final TranslationEntry row,
    final TranslationEntry? base,
    final String full,
    final String code, {
    required final String? target,
    required final String? value,
    required final List<String>? platforms,
    required final Map<String, int>? maxLength,
    required final bool dryRun,
  }) async {
    if (value != null && target != null && base != null) {
      final List<String> dropped = <String>[
        for (final String name in base.placeholders.keys)
          if (base.value.contains('{$name') && !value.contains('{$name'))
            '{$name}',
      ];
      if (dropped.isNotEmpty) {
        return OpResult(
            false,
            'The $target text of "$full" [$code] must keep '
            '${dropped.join(', ')}, as the full text does: "${base.value}".');
      }
    }
    final Map<String, int>? limits = maxLength == null
        ? null
        : (<String, int>{...row.maxLength, ...maxLength}
          ..removeWhere((_, final int n) => n == 0));
    final bool removing = target != null && value == null;
    final TextOverride? existing =
        target == null ? null : row.overrideFor(target);
    if (removing && existing == null && limits == null && platforms == null) {
      return OpResult(true, '"$full" [$code] has no $target text to remove.',
          <String, dynamic>{'key': full, 'locale': code, 'target': target});
    }
    final int? limit =
        target == null ? null : (limits ?? row.maxLength)[target];
    final int length = value?.runes.length ?? 0;
    final bool over = !removing && limit != null && limit > 0 && length > limit;
    final List<String> done = <String>[
      if (target != null)
        removing
            ? 'Removed the $target text of "$full" [$code]: $target gets the '
                'full text.'
            : 'Wrote the $target text of "$full" [$code].',
      if (platforms != null || limits != null)
        _keySettingsSentence(full, platforms, limits),
      if (over)
        'It is $length characters, over the $target limit of $limit: '
            '`fl shorten --target $target $full` writes one that fits.',
    ];
    if (dryRun) {
      return OpResult(true, 'DRY RUN: ${done.join(' ')}');
    }
    if (target != null && (!removing || existing != null)) {
      await client.updateTranslation(row.id,
          target: target, value: value ?? '');
    }
    if (platforms != null || limits != null) {
      if (base == null || base.value.trim().isEmpty) {
        return OpResult(false,
            '"$full" has no base text, which the service needs to update the key.');
      }
      await client.addKey(projectId, full, base.value,
          platforms: platforms, maxLength: limits);
    }
    return OpResult(true, done.join(' '), <String, dynamic>{
      'key': full,
      'locale': code,
      if (target != null) 'target': target,
      if (removing) 'cleared': true,
      if (platforms != null) 'platforms': platforms,
      if (limits != null) 'max_length': limits,
      if (over) 'over_limit': <String, int>{'length': length, 'limit': limit},
    });
  }

  /// Delete a key. Without [locale] the whole key is removed (all locales + the key
  /// itself). With [locale], only that one locale's translation is deleted.
  Future<OpResult> delete(
    final String key, {
    final String? locale,
    final bool dryRun = false,
  }) async {
    // Whole-key delete: one call, removes the TranslationKey too (no orphaned empty key).
    if (locale == null) {
      if (dryRun) {
        return OpResult(
            true, 'DRY RUN: would delete the whole key "$key" (all locales).');
      }
      await client.deleteKey(projectId, key);
      return OpResult(
        true,
        'Deleted key "$key" (all locales).',
        <String, dynamic>{'key': key},
      );
    }

    // Single-locale delete: remove just that locale's translation.
    final ProjectData project = await client.getProject(projectId);
    final List<({String locale, int id, bool empty})> targets = project
        .entriesForKey(key, flavorName: flavor)
        .where((final ({bool empty, int id, String locale}) e) =>
            e.locale == locale)
        .toList();

    if (targets.isEmpty) {
      return OpResult(false, 'Nothing to delete for "$key" [$locale].');
    }
    if (dryRun) {
      return OpResult(true, 'DRY RUN: would delete "$key" [$locale].');
    }
    await client.deleteTranslation(targets.first.id);
    return OpResult(
      true,
      'Deleted "$key" [$locale].',
      <String, dynamic>{'key': key, 'locale': locale},
    );
  }

  /// Every locale's text of one key, with its target texts, platforms and
  /// max lengths. Reads only.
  Future<OpResult> show(final String key) async {
    final ProjectData project =
        await client.getProject(projectId, keys: <String>[key]);
    final String full = project.canonicalKey(key, flavorName: flavor);
    final FlavorData f = project.flavor(flavor);
    final List<Map<String, dynamic>> rows = <Map<String, dynamic>>[];
    TranslationEntry? any;
    final List<LanguageData> languages = <LanguageData>[
      ...f.languages.where((final LanguageData l) => l.isBase),
      ...f.languages.where((final LanguageData l) => !l.isBase),
    ];
    final List<String> missing = <String>[];
    for (final LanguageData l in languages) {
      TranslationEntry? t;
      for (final TranslationEntry e in l.translations) {
        if (e.key == full) t = e;
      }
      if (t == null) {
        missing.add(l.code);
        continue;
      }
      any ??= t;
      rows.add(<String, dynamic>{
        'locale': l.code,
        'base': l.isBase,
        'value': t.value,
        'checked': t.isChecked,
        'outdated': t.isOutdated,
        'ai': t.isAiTranslated,
        'needs_review': t.flaggedForReview,
        if (t.reviewReason.isNotEmpty) 'review_reason': t.reviewReason,
        'overrides': <Map<String, dynamic>>[
          for (final TextOverride o in t.overrides)
            <String, dynamic>{
              'target': o.target,
              'value': o.value,
              'needs_review': o.needsReview,
              'is_outdated': o.isOutdated,
            },
        ],
      });
    }
    final StringBuffer out = StringBuffer(full);
    if (any != null && any.description.isNotEmpty) {
      out.write('\n  ${any.description}');
    }
    if (any != null && any.platforms.isNotEmpty) {
      out.write('\n  platforms: ${any.platforms.join(', ')}');
    }
    if (any != null && any.maxLength.isNotEmpty) {
      out.write(
          '\n  max length: ${any.maxLength.entries.map((final MapEntry<String, int> e) => '${e.key}=${e.value}').join(', ')}');
    }
    for (final Map<String, dynamic> r in rows) {
      final List<String> flags = <String>[
        if (r['base'] == true) 'base',
        if (r['outdated'] == true) 'outdated',
        if (r['base'] != true && r['checked'] != true) 'unchecked',
      ];
      out.write('\n  ${r['locale']}: ${r['value']}'
          '${flags.isEmpty ? '' : '  (${flags.join(', ')})'}');
      if (r['needs_review'] == true) {
        out.write('\n    needs review: '
            '${r['review_reason'] ?? 'no reason given (fl edit or fl lock it)'}');
      }
      for (final Map<String, dynamic> o
          in r['overrides'] as List<Map<String, dynamic>>) {
        final List<String> of = <String>[
          if (o['needs_review'] == true) 'to check',
          if (o['is_outdated'] == true) 'outdated',
        ];
        out.write('\n    ${o['target']}: ${o['value']}'
            '${of.isEmpty ? '' : '  (${of.join(', ')})'}');
      }
    }
    if (missing.isNotEmpty) {
      out.write('\n  no row in: ${missing.join(', ')}');
    }
    return OpResult(true, out.toString(), <String, dynamic>{
      'key': full,
      if (any != null) 'description': any.description,
      if (any != null) 'platforms': any.platforms,
      if (any != null) 'max_length': any.maxLength,
      'locales': rows,
      if (missing.isNotEmpty) 'missing': missing,
    });
  }

  /// AI-translate a key's locales. Defaults to the missing ones; pass [all] for every
  /// non-base locale, or [locales] for a specific set.
  Future<OpResult> translate(
    final String key, {
    final List<String>? locales,
    final bool all = false,
    final String? target,
    final bool dryRun = false,
  }) async {
    if (target != null) requireTextTarget(target);
    final ProjectData project =
        await client.getProject(projectId, keys: <String>[key]);
    if (target != null) {
      project.requirePlatformText('--target');
      return _translateTarget(project, key, target,
          locales: locales, all: all, dryRun: dryRun);
    }
    final String? baseCode = project.baseLanguage(flavor)?.code;
    final List<({String locale, int id, bool empty})> entries =
        project.entriesForKey(key, flavorName: flavor);

    Iterable<({String locale, int id, bool empty})> selected = entries.where(
        (final ({bool empty, int id, String locale}) e) =>
            e.locale != baseCode);
    if (locales != null && locales.isNotEmpty) {
      selected = selected.where(
          (final ({bool empty, int id, String locale}) e) =>
              locales.contains(e.locale));
    } else if (!all) {
      selected = selected.where(
          (final ({bool empty, int id, String locale}) e) =>
              e.empty); // only-missing default
    }
    final List<int> ids = selected
        .map((final ({bool empty, int id, String locale}) e) => e.id)
        .toList();
    if (ids.isEmpty) {
      // A locale with no row for this key is invisible to `entriesForKey`, so it
      // silently drops out of the selection and the command claims there is
      // nothing to translate — even under `--all`, where the caller explicitly
      // asked for every locale. Name the gap instead of swallowing it.
      final Set<String> covered = <String>{
        for (final ({bool empty, int id, String locale}) e in entries) e.locale,
      };
      final List<String> missing = <String>[
        for (final LanguageData l in project.flavor(flavor).languages)
          if (l.code != baseCode && !covered.contains(l.code)) l.code,
      ];
      if (missing.isNotEmpty) {
        return OpResult(
          false,
          'Cannot translate "$key": ${missing.join(", ")} have no row for it. '
          'Re-import the key against the base language so every locale is seeded.',
          <String, dynamic>{'key': key, 'unseeded_locales': missing},
        );
      }
      return OpResult(true, 'Nothing to translate for "$key".');
    }
    if (dryRun) {
      return OpResult(
          true, 'DRY RUN: would translate ${ids.length} locale(s) for "$key".');
    }
    final VerifyOutcome raw = await _translateAndVerify(ids,
        keys: <String>[project.matchKey(key, flavorName: flavor) ?? key]);
    final VerifyOutcome result = _variantsRead(raw, baseCode);
    return OpResult(
      result.failed.isEmpty,
      'Translated ${result.translated}/${ids.length} locale(s) for "$key"'
      '${_outcomeSuffix(result)}.',
      <String, dynamic>{
        'translated': result.translated,
        'failed': _failedJson(result.failed),
        'unchanged': _unchangedJson(result.unchanged),
      },
    );
  }

  /// A locale's [target] text to write from the base language's: missing,
  /// or written for an older one.
  static bool _targetNeedsWork(final TranslationEntry t, final String target) {
    final TextOverride? o = t.overrideFor(target);
    return o == null || o.isOutdated || o.value.trim().isEmpty;
  }

  Future<OpResult> _translateTarget(
    final ProjectData project,
    final String key,
    final String target, {
    required final List<String>? locales,
    required final bool all,
    required final bool dryRun,
  }) async {
    final String full = project.canonicalKey(key, flavorName: flavor);
    final TranslationEntry? base = project.baseEntry(full, flavorName: flavor);
    if (base?.overrideFor(target) == null) {
      return OpResult(
        false,
        '"$full" has no $target text in the base language to translate from. '
        'Write one with `fl edit $full --target $target --value "..."` or '
        '`fl shorten --target $target $full`.',
        <String, dynamic>{'key': full, 'target': target},
      );
    }
    final bool named = locales != null && locales.isNotEmpty;
    final List<int> ids = <int>[
      for (final LanguageData l in named
          ? project.flavor(flavor).languages
          : project.shipped(project.flavor(flavor)))
        if (!l.isBase && (!named || locales.contains(l.code)))
          for (final TranslationEntry t in l.translations)
            if (t.key == full &&
                t.id != base!.id &&
                (all || named || _targetNeedsWork(t, target)))
              t.id,
    ];
    if (ids.isEmpty) {
      return OpResult(
          true,
          'Nothing to translate for the $target text of "$full".',
          <String, dynamic>{'key': full, 'target': target, 'translated': 0});
    }
    if (dryRun) {
      return OpResult(true,
          'DRY RUN: would translate the $target text of "$full" in ${ids.length} locale(s).');
    }
    final VerifyOutcome result = await _translateAndVerify(ids, target: target);
    return OpResult(
      result.failed.isEmpty,
      'Translated the $target text of "$full" in ${result.translated}/'
      '${ids.length} locale(s)${_outcomeSuffix(result)}.',
      <String, dynamic>{
        'key': full,
        'target': target,
        'translated': result.translated,
        'failed': _failedJson(result.failed),
        'unchanged': _unchangedJson(result.unchanged),
      },
    );
  }

  /// AI-translate, across whole locales, every value that still needs work.
  ///
  /// [translate] is per-key, so filling a locale through it costs one request
  /// per key. This walks the key list once and hands the batch endpoint every
  /// id that needs work, in chunks of [chunkSize].
  ///
  /// A value needs work when it is empty, or when it is byte-identical to the
  /// base value and not yet [TranslationEntry.isChecked]. The second case is
  /// the one no other command can reach: a locale whose rows hold the base
  /// text is *filled* but not *translated*, so completion reporting counts it
  /// as done while the app ships in the source language. [translate] cannot
  /// repair it — those rows are not missing — and `--all` is still one key per
  /// call.
  ///
  /// Two exclusions keep repeat runs from re-translating the same rows for
  /// ever:
  ///
  /// - A row equal to its source but marked checked is treated as deliberate.
  ///   Some strings are correctly identical in a given language — loanwords,
  ///   product names, notation, values that are only placeholders — and
  ///   marking one checked is how a reviewer records that decision. No
  ///   heuristic here tries to guess which strings those are; that judgement
  ///   belongs to whoever reviews the locale.
  /// - A key whose base value is itself empty has nothing to translate from.
  ///
  /// [acceptUnchanged] closes the loop those exclusions imply. A row that is
  /// *correctly* identical to its source — a loanword, a product name, "OK" —
  /// is selected by this command on every run, comes back identical every
  /// time, and is reported every time, for ever. Nothing in the pipeline ever
  /// marks such a row checked, so nothing can ever remove it from the queue.
  /// With [acceptUnchanged], every row that survives a real translation
  /// attempt still identical to its source is marked checked: the translator
  /// has now been asked and has given the same answer twice, which is as close
  /// to a confirmation as an automated pass can get. Reviewers can still flip
  /// any of them back with `fl edit --no-checked`.
  ///
  /// COST: there is no bulk endpoint for the checked flag, so this is one
  /// request per row — and each write appears to trigger an ARB commit and push
  /// on the backend, so it runs at seconds per row, not milliseconds. 175 rows
  /// took roughly an hour against the live service. It is a one-off per
  /// project (that is the whole point — the rows never come back), but it is
  /// not something to run casually, and a bulk `is_checked` endpoint would
  /// remove the cost entirely.
  /// Re-translate every value whose key's base text [matches], in every
  /// locale but the base, whatever state it is in.
  ///
  /// What `fl glossary apply` runs: a glossary term or a language style only
  /// reaches the strings sent to the translator after it was set, so strings
  /// translated before keep the old wording until they are sent again.
  Future<OpResult> retranslateWhere(
    final bool Function(String base) matches, {
    final List<String>? locales,
    final bool dryRun = false,
  }) async {
    final ProjectData project = await client.getProject(projectId);
    final FlavorData f = project.flavor(flavor);
    final String? baseCode = project.baseLanguage(flavor)?.code;
    if (baseCode == null) {
      return OpResult(false, 'No base language on flavor "${f.name}".');
    }
    final Set<String> keys = <String>{
      for (final LanguageData l in f.languages)
        if (l.code == baseCode)
          for (final TranslationEntry t in l.translations)
            if (t.value.trim().isNotEmpty && matches(t.value)) t.key,
    };
    final List<int> ids = <int>[
      for (final LanguageData l in locales == null || locales.isEmpty
          ? project.shipped(f)
          : f.languages)
        if (l.code != baseCode &&
            (locales == null || locales.isEmpty || locales.contains(l.code)))
          for (final TranslationEntry t in l.translations)
            if (keys.contains(t.key)) t.id,
    ];
    if (ids.isEmpty) {
      return OpResult(true, 'No translated string uses these terms.',
          <String, dynamic>{'strings': 0, 'values': 0});
    }
    if (dryRun) {
      return OpResult(
        true,
        'DRY RUN: would re-translate ${ids.length} value(s) of '
        '${keys.length} string(s).',
        <String, dynamic>{'strings': keys.length, 'values': ids.length},
      );
    }
    final VerifyOutcome out = await _translateAndVerify(ids);
    return OpResult(
      out.failed.isEmpty,
      'Re-translated ${out.translated} value(s) of ${keys.length} string(s)'
      '${out.unchanged.isEmpty ? '' : ', ${out.unchanged.length} unchanged'}'
      '${out.failed.isEmpty ? '' : ', ${out.failed.length} failed'}.',
      <String, dynamic>{
        'strings': keys.length,
        'values': ids.length,
        'translated': out.translated,
        'unchanged': out.unchanged.length,
        'failed': <Map<String, dynamic>>[
          for (final ({int id, String reason}) f in out.failed)
            <String, dynamic>{'id': f.id, 'reason': f.reason},
        ],
      },
    );
  }

  Future<OpResult> retranslate({
    final List<String>? locales,
    final bool dryRun = false,
    final int chunkSize = _defaultChunkSize,
    final bool acceptUnchanged = false,
    final bool includeVariants = false,
    final bool changed = false,
    final String? target,
    final List<String> keys = const <String>[],
  }) async {
    final OpResult r = await _retranslate(
        keys: keys,
        locales: locales,
        dryRun: dryRun,
        chunkSize: chunkSize,
        acceptUnchanged: acceptUnchanged,
        includeVariants: includeVariants,
        changed: changed,
        target: target);
    if (dryRun) return r;
    final List<dynamic>? named = r.data['keys'] as List<dynamic>?;
    return _withReview(r,
        keys: named?.cast<String>().toSet(), locales: locales);
  }

  Future<OpResult> _retranslate({
    required final List<String> keys,
    final List<String>? locales,
    final bool dryRun = false,
    final int chunkSize = _defaultChunkSize,
    final bool acceptUnchanged = false,
    final bool includeVariants = false,
    final bool changed = false,
    final String? target,
  }) async {
    // Narrowing a whole-project repair to one locale, over and over, is the
    // most expensive way to do the cheapest thing: omitting --locale covers
    // every locale in the same pass, for the same rows.
    budget.guard(
      command: 'retranslate',
      narrow: keys.isEmpty
          ? locales != null && locales.length == 1
          : keys.length == 1,
      bulkForm: keys.isEmpty
          ? 'fl retranslate'
              '${acceptUnchanged ? ' --accept-unchanged' : ''}'
              '   # no --locale: every locale, one pass'
          : 'fl retranslate <key> <key> <key>',
    );
    if (target != null) requireTextTarget(target);
    final ProjectData project = await client.getProject(projectId);
    // Named keys are redone whatever state they are in.
    final Set<String> named = <String>{
      for (final String k in keys) project.canonicalKey(k, flavorName: flavor),
    };
    if (target != null) project.requirePlatformText('--target');
    final FlavorData f = project.flavor(flavor);
    final String? baseCode = project.baseLanguage(flavor)?.code;
    if (baseCode == null) {
      return OpResult(false, 'No base language on flavor "${f.name}".');
    }
    final Set<String> elsewhere = project.keysElsewhere(f);
    final Map<String, String> baseByKey = <String, String>{
      for (final LanguageData l in f.languages)
        if (l.code == baseCode)
          for (final TranslationEntry t in l.translations)
            if ((target == null || t.overrideFor(target) != null) &&
                (named.isEmpty
                    ? !elsewhere.contains(t.key)
                    : named.contains(t.key)))
              t.key: t.value,
    };

    if (locales != null && locales.isNotEmpty) {
      final Set<String> known = <String>{
        for (final LanguageData l in f.languages) l.code,
      };
      final List<String> unknown =
          locales.where((final String c) => !known.contains(c)).toList();
      if (unknown.isNotEmpty) {
        return OpResult(
          false,
          'Not a locale on "${f.name}": ${unknown.join(", ")}.',
          <String, dynamic>{'unknown_locales': unknown},
        );
      }
    }

    final List<int> ids = <int>[];
    final Map<String, int> perLocale = <String, int>{};
    // What a dry run names: the count alone hid that "Video" and "OK", as
    // the catalog had them, were about to be sent with the new keys.
    final List<Map<String, String>> planned = <Map<String, String>>[];
    // Values that still translate a base text since rewritten. They are sent
    // only when asked for: a corrected typo in the base does not make thirty
    // reviewed translations wrong.
    var outdated = 0;
    // Named rows a person had marked checked.
    var checked = 0;
    // A locale named explicitly is worked on wherever it ships; without one,
    // only the languages this repository ships.
    for (final LanguageData l in locales != null && locales.isNotEmpty
        ? f.languages
        : project.shipped(f)) {
      if (l.code == baseCode) continue;
      if (locales != null && locales.isNotEmpty && !locales.contains(l.code)) {
        continue;
      }
      // A locale named explicitly is one the caller wants worked on, variant
      // or not.
      final bool identicalIsFine = !includeVariants &&
          !(locales?.contains(l.code) ?? false) &&
          isVariantOf(l.code, baseCode);
      var n = 0;
      for (final TranslationEntry t in l.translations) {
        final String? base = baseByKey[t.key];
        if (base == null || base.trim().isEmpty) continue;
        if (target != null) {
          if (named.isNotEmpty || _targetNeedsWork(t, target)) {
            ids.add(t.id);
            n++;
          }
          continue;
        }
        if (named.isNotEmpty) {
          // A variant of the source language follows the source by itself.
          if (identicalIsFine) continue;
          if (t.isChecked) checked++;
          ids.add(t.id);
          n++;
          planned.add(<String, String>{
            'locale': l.code,
            'key': t.key,
            'value': t.value,
            'why': 'named',
          });
          continue;
        }
        final bool needsWork = t.value.trim().isEmpty ||
            (t.value.trim() == base.trim() &&
                !t.isChecked &&
                !t.isAiTranslated &&
                !identicalIsFine &&
                hasTranslatableText(base));
        if (!needsWork && t.isOutdated) outdated++;
        if (needsWork || (changed && t.isOutdated)) {
          ids.add(t.id);
          n++;
          planned.add(<String, String>{
            'locale': l.code,
            'key': t.key,
            'value': t.value,
            'why': t.value.trim().isEmpty
                ? 'empty'
                : needsWork
                    ? 'same as the source'
                    : 'source changed',
          });
        }
      }
      if (n > 0) perLocale[l.code] = n;
    }
    final String outdatedHint = changed || outdated == 0
        ? ''
        : ' $outdated value(s) still translate a base text that has changed '
            'since: `fl retranslate --changed` redoes them.';
    final Map<String, dynamic> outdatedData = <String, dynamic>{
      if (!changed && outdated > 0) 'outdated': outdated,
      if (named.isNotEmpty) 'keys': named.toList(),
      if (checked > 0) 'checked_redone': checked,
    };
    final String checkedNote =
        checked == 0 ? '' : ' Marked checked before: $checked.';

    if (ids.isEmpty) {
      return OpResult(
        true,
        named.isNotEmpty
            ? 'Nothing to translate: no other language of this repository has '
                'these keys.'
            : target != null
                ? 'Nothing to translate: every $target text of the base language '
                    'is in every locale.'
                : changed || outdated == 0
                    ? 'Nothing to translate: every locale differs from the base.'
                    : 'Nothing is missing.$outdatedHint',
        outdatedData,
      );
    }
    final List<String> noTone = target == null && ids.length >= _manyValues
        ? await _withoutTone(perLocale.keys)
        : const <String>[];
    if (noTone.isNotEmpty) outdatedData['no_tone'] = noTone;
    final String toneHint = _toneHint(noTone);
    if (dryRun) {
      return OpResult(
        true,
        'DRY RUN: would translate ${ids.length} value(s) across '
        '${perLocale.length} locale(s).$checkedNote$outdatedHint$toneHint',
        <String, dynamic>{
          'pending': ids.length,
          'per_locale': perLocale,
          if (target == null) 'planned': planned,
          ...outdatedData,
        },
      );
    }

    final Map<int, String> backendErrors = <int, String>{};
    final List<String> unattributed = <String>[];
    for (var i = 0; i < ids.length; i += chunkSize) {
      final List<int> chunk = ids.sublist(
          i, i + chunkSize > ids.length ? ids.length : i + chunkSize);
      unattributed
          .addAll(await _batchAdaptive(chunk, backendErrors, target: target));
    }

    final VerifyOutcome result = _variantsRead(
        _withUnattributed(
            target == null
                ? await _verify(ids, backendErrors)
                : await _verifyTarget(ids, target, backendErrors),
            unattributed),
        // Variants the caller asked to work on are theirs to accept.
        includeVariants ? null : baseCode,
        asked: locales);

    final List<Map<String, String>> written = target == null
        ? await _written(ids, result)
        : const <Map<String, String>>[];

    var accepted = 0;
    final List<({int id, String reason})> acceptFailed =
        <({int id, String reason})>[];
    if (acceptUnchanged) {
      // ONE request for the whole set. This was a per-row loop, and the row
      // count is the size of the unchanged bucket — ~1,400 on a 36-locale
      // project, each triggering a full server-side ARB regeneration. The
      // pipeline's own worst offender; see `bulkCheckTranslations`.
      try {
        accepted = await client.bulkCheckTranslations(
          <int>[
            for (final ({int id, String key, String locale}) e
                in result.unchanged)
              e.id
          ],
        );
      } on ManagementException catch (err) {
        // The whole batch failed, so no row can be attributed — but the reason
        // must survive. Swallowing it reproduces exactly the defect this
        // reporting exists to fix: a bare count that says something is wrong
        // without saying what.
        acceptFailed.add((id: -1, reason: err.message));
      }
    }

    return OpResult(
      result.failed.isEmpty,
      'Translated ${result.translated}/${ids.length} '
      '${target == null ? 'value(s)' : '$target text(s)'} across '
      '${perLocale.length} locale(s)${_outcomeSuffix(result)}'
      '${accepted > 0 ? ', $accepted accepted as checked' : ''}'
      '${acceptFailed.isNotEmpty ? ', ${acceptFailed.length} could not be accepted' : ''}.'
      '$checkedNote$outdatedHint$toneHint',
      <String, dynamic>{
        if (target != null) 'target': target,
        'translated': result.translated,
        'attempted': ids.length,
        'per_locale': perLocale,
        ...outdatedData,
        if (target == null) 'written': written,
        'failed': _failedJson(result.failed),
        'unchanged': _unchangedJson(result.unchanged),
        if (acceptUnchanged) 'accepted': accepted,
        if (acceptFailed.isNotEmpty) 'accept_failed': _failedJson(acceptFailed),
      },
    );
  }

  /// From this many values on, a run is worth settling the tone for first.
  static const int _manyValues = 20;

  /// Which of [codes] address the reader formally or informally with neither
  /// asked for. Without it the translator chose, and wrote Sie in an app that
  /// says du.
  Future<List<String>> _withoutTone(final Iterable<String> codes) async {
    final List<String> asked = codes.where(choosesAddress).toList();
    if (asked.isEmpty) return const <String>[];
    try {
      final Map<String, dynamic> styles =
          await client.listLanguageStyles(projectId);
      if ('${styles['project_instructions'] ?? ''}'.isNotEmpty) {
        return const <String>[];
      }
      final Set<String> open = <String>{
        for (final Object? row
            in (styles['languages'] as List?) ?? const <Object?>[])
          if (row is Map<String, dynamic> &&
              '${row['formality'] ?? ''}'.isEmpty &&
              '${row['instructions'] ?? ''}'.isEmpty)
            '${row['code']}',
      };
      return asked.where(open.contains).toList();
    } on Object {
      // A hint, never a reason to fail the run.
      return const <String>[];
    }
  }

  static String _toneHint(final List<String> codes) => codes.isEmpty
      ? ''
      : '\nNo tone is set for ${codes.join(', ')}, so the translator picks '
          'formal or informal: `fl style set ${codes.first} --informal` (or '
          '--formal) settles it.';

  /// List the locales on the selected flavor.
  Future<OpResult> listLanguages() async {
    final ProjectData project = await client.getProject(projectId);
    final FlavorData f = project.flavor(flavor);
    final Set<String> here = <String>{
      for (final LanguageData l in project.shipped(f)) l.code,
    };
    final String? baseCode = project.baseLanguage(flavor)?.code;
    final Map<String, String> baseByKey = _baseTexts(f);
    return OpResult(
      true,
      'Languages on "${project.name}" / flavor "${f.name}".',
      <String, dynamic>{
        'flavor': f.name,
        'warnings': f.languageWarnings,
        'locales': <Map<String, dynamic>>[
          for (final LanguageData l in f.languages)
            <String, dynamic>{
              'locale': l.code,
              'base': l.isBase,
              'here': here.contains(l.code),
              'keys': l.translations.length,
              ..._counts(l, baseByKey, baseCode),
            },
        ],
      },
    );
  }

  /// Add a locale to the flavor, optionally AI-filling every existing key.
  ///
  /// This is the bulk primitive for a new language: one request, and the backend
  /// back-fills all existing keys. Callers must never iterate keys themselves.
  /// Add one or more locales in a single invocation.
  ///
  /// Plural because the singular form was an invitation to `for code in …; do
  /// fl languages add $code; done`, which is how a daily budget disappears. The
  /// backend endpoint is still per-locale — that is not something the client can
  /// change — but one command that walks the list is not the same thing as a
  /// caller that walks it: this one paces itself, orders the list correctly,
  /// stops the moment it is throttled, and reports the whole run at the end.
  ///
  /// Codes are reordered base-language-first. `--auto-translate` on `zh-Hant`
  /// fails outright when `zh` is absent (gen-l10n needs the base ARB beside any
  /// variant), so a caller passing `zh-Hant zh` in that order used to eat a
  /// hard error and have to rediscover the rule. Sorting is free and the
  /// intent is unambiguous.
  Future<OpResult> addLanguages(
    final List<String> rawLanguageCodes, {
    final bool autoTranslate = false,
    final bool dryRun = false,
  }) async {
    if (rawLanguageCodes.isEmpty) {
      return OpResult(false, 'No locale codes given.');
    }
    for (final String raw in rawLanguageCodes) {
      final String? note = aliasNote(raw);
      if (note != null) onProgress?.call(note);
    }
    final List<String> codes =
        rawLanguageCodes.map(languageToAdd).toSet().toList();
    budget.guard(
      command: 'languages add',
      narrow: rawLanguageCodes.length == 1,
      bulkForm: 'fl languages add <code> <code> <code> '
              '${autoTranslate ? '--auto-translate' : ''}'
          .trimRight(),
    );

    // Base languages first: a script/region variant cannot be filled before the
    // language it varies exists.
    final List<String> ordered = <String>[...codes]..sort(
        (final String a, final String b) {
          final bool aBase = !canonicalizeOrKeep(a).contains('-');
          final bool bBase = !canonicalizeOrKeep(b).contains('-');
          if (aBase == bBase) return 0;
          return aBase ? -1 : 1;
        },
      );

    if (!dryRun && ordered.length > 1) {
      final OpResult? bulk =
          await _addLanguagesInOneRequest(ordered, autoTranslate);
      if (bulk != null) return bulk;
    }

    final List<Map<String, dynamic>> results = <Map<String, dynamic>>[];
    final List<String> failures = <String>[];
    if (!dryRun && ordered.length > 1) {
      onProgress?.call('Adding ${ordered.length} locale(s)'
          '${autoTranslate ? ', each translated as it is added' : ''}...');
    }
    for (final String code in ordered) {
      try {
        final OpResult r = await _addOneLanguage(code,
            autoTranslate: autoTranslate, dryRun: dryRun);
        if (!dryRun) {
          onProgress?.call('  [${results.length + 1}/${ordered.length}] '
              '${r.ok ? '✓' : '✗'} ${r.message}');
        }
        results.add(<String, dynamic>{
          'locale': canonicalizeOrKeep(code),
          'ok': r.ok,
          'message': r.message,
          ...r.data,
        });
        if (!r.ok) failures.add('${canonicalizeOrKeep(code)}: ${r.message}');
      } on ManagementException catch (e) {
        // Being throttled mid-run is not a per-locale failure — every
        // subsequent call would fail the same way, and grinding through the
        // rest of the list to collect 30 identical 429s is precisely the
        // behaviour this method exists to prevent. Stop and report.
        failures.add('${canonicalizeOrKeep(code)}: ${e.message}');
        // A key without the scope is refused for every locale alike.
        final bool throttled = e.message.toLowerCase().contains('rate limit') ||
            (e is ApiException && e.isScopeRefusal);
        // The refusal used to reach the list of failures only, which a
        // terminal never prints: the run ended on "Added 0/1" with no reason.
        onProgress?.call('  [${results.length + 1}/${ordered.length}] '
            '✗ ${canonicalizeOrKeep(code)}: ${e.message}');
        results.add(<String, dynamic>{
          'locale': canonicalizeOrKeep(code),
          'ok': false,
          'message': e.message,
        });
        if (throttled && results.length < ordered.length) {
          failures.add('Stopped early: the remaining '
              '${ordered.length - results.length} locale(s) were not attempted.');
          break;
        }
      }
    }

    final int ok =
        results.where((final Map<String, dynamic> r) => r['ok'] == true).length;
    return OpResult(
      failures.isEmpty,
      '${dryRun ? 'DRY RUN: would add' : 'Added'} $ok/${ordered.length} locale(s).',
      <String, dynamic>{
        'results': results,
        if (failures.isNotEmpty) 'failures': failures
      },
    );
  }

  /// Every locale in one request, its translation followed as a job. Null when
  /// the server predates the bulk endpoint, so the caller walks the list.
  Future<OpResult?> _addLanguagesInOneRequest(
      final List<String> ordered, final bool autoTranslate) async {
    final ProjectData project = await client.getProject(projectId);
    final FlavorData f = project.flavor(flavor);
    final List<Map<String, dynamic>> held = <Map<String, dynamic>>[];
    final List<String> send = <String>[];
    for (final String code in ordered) {
      final String? there =
          projectSpelling(code, f.languages.map((final l) => l.code));
      if (there != null && there != code) {
        held.add(<String, dynamic>{
          'locale': code,
          'ok': false,
          'message': _heldAs(code, there, f.name),
        });
      } else {
        send.add(code);
      }
    }
    if (held.isNotEmpty) {
      for (final Map<String, dynamic> r in held) {
        onProgress?.call('  ✗ ${r['message']}');
      }
      if (send.isEmpty) {
        return OpResult(
            false, 'Added 0/${ordered.length} locale(s).', <String, dynamic>{
          'results': held,
          'failures': <String>[
            for (final r in held) '${r['locale']}: ${r['message']}',
          ],
        });
      }
    }
    final Map<String, dynamic> response;
    try {
      response = await client.addLanguages(projectId, f.id, send,
          autoTranslate: autoTranslate);
    } on ApiException catch (e) {
      if (e.statusCode == 404 || e.statusCode == 405) return null;
      rethrow;
    }
    final List<Map<String, dynamic>> results = <Map<String, dynamic>>[
      ...held,
      for (final Object? r
          in (response['results'] as List?) ?? const <Object?>[])
        if (r is Map<String, dynamic>)
          <String, dynamic>{
            'locale': r['code'],
            'ok': r['status'] != 'error',
            'message': switch (r['status']) {
              'added' => 'Added "${r['code']}" to "${f.name}"'
                  '${r['requested'] is String ? ' (asked as "${r['requested']}")' : ''}.',
              'exists' => r['message'] is String
                  ? '"${r['code']}": ${r['message']}'
                  : 'Locale "${r['code']}" is already on flavor "${f.name}".',
              _ => '${r['message'] ?? 'refused'}',
            },
          },
    ];
    for (final Map<String, dynamic> r in results.skip(held.length)) {
      onProgress?.call('  ${r['ok'] == true ? '✓' : '✗'} ${r['message']}');
    }
    final List<String> failures = <String>[
      for (final Map<String, dynamic> r in results)
        if (r['ok'] != true) '${r['locale']}: ${r['message']}',
    ];
    final int added = (response['added'] as num?)?.toInt() ?? 0;
    String tail = '';
    final Map<String, dynamic> data = <String, dynamic>{'results': results};
    final Object? queued = response['translation'];
    if (queued is Map<String, dynamic> && queued['status'] == 'queued') {
      final Map<String, dynamic> t = await _awaitTranslationJob(queued);
      if (t['status'] == 'error') {
        failures.add('${t['message']}');
      } else {
        final int identical = (t['identical'] as int?) ?? 0;
        final int failed = ((t['failed'] as int?) ?? 0) - identical;
        tail = ' Translated ${t['translated']} locale-string(s)'
            '${identical > 0 ? ', $identical identical to the source left for review' : ''}'
            '${failed > 0 ? ', $failed failed' : ''}.';
        data['translation'] = t;
      }
    }
    if (failures.isNotEmpty) data['failures'] = failures;
    return OpResult(failures.isEmpty,
        'Added $added/${ordered.length} locale(s).$tail', data);
  }

  static String _heldAs(
          final String code, final String there, final String flavorName) =>
      '"$code" is already on flavor "$flavorName" as "$there", the same '
      'language under another code. Its files keep the name "$there"; '
      '`fl languages` says how to move to "$code".';

  /// Backwards-compatible single-locale form. Prefer [addLanguages].
  Future<OpResult> addLanguage(
    final String rawLanguageCode, {
    final bool autoTranslate = false,
    final bool dryRun = false,
  }) =>
      addLanguages(<String>[rawLanguageCode],
              autoTranslate: autoTranslate, dryRun: dryRun)
          .then((final OpResult r) => _unwrapSingle(r));

  /// Unwrap a one-element [addLanguages] run back to the shape callers expect.
  static OpResult _unwrapSingle(final OpResult r) {
    final List<dynamic> results =
        (r.data['results'] as List<dynamic>?) ?? const <dynamic>[];
    if (results.length != 1) return r;
    final Map<String, dynamic> only = results.first as Map<String, dynamic>;
    return OpResult(
      only['ok'] == true,
      only['message'] as String? ?? r.message,
      <String, dynamic>{
        for (final MapEntry<String, dynamic> e in only.entries)
          if (e.key != 'ok' && e.key != 'message') e.key: e.value,
      },
    );
  }

  Future<OpResult> _addOneLanguage(
    final String rawLanguageCode, {
    final bool autoTranslate = false,
    final bool dryRun = false,
  }) async {
    // The backend canonicalises on save, so `pt_br` and `pt-BR` are one row
    // there and would be two different strings in the comparison below.
    final String languageCode = canonicalizeOrKeep(rawLanguageCode);
    final ProjectData project = await client.getProject(projectId);
    final FlavorData f = project.flavor(flavor);

    final String? existing = projectSpelling(
        languageCode, f.languages.map((final LanguageData l) => l.code));
    if (existing != null) {
      return OpResult(
        false,
        existing == languageCode
            ? 'Locale "$languageCode" is already on flavor "${f.name}".'
            : _heldAs(languageCode, existing, f.name),
        <String, dynamic>{'locale': languageCode},
      );
    }

    final int keyCount =
        f.languages.isEmpty ? 0 : f.languages.first.translations.length;
    if (dryRun) {
      return OpResult(
        true,
        'DRY RUN: would add "$languageCode" to "${f.name}"'
        '${autoTranslate ? ', AI-filling $keyCount existing key(s)' : ''}.',
        <String, dynamic>{'locale': languageCode, 'keys': keyCount},
      );
    }

    try {
      await client.addLanguage(projectId, f.id, languageCode,
          autoTranslate: autoTranslate);
    } on ApiException catch (e) {
      // `--auto-translate` fills every existing key in one server-side pass, so
      // the request can outlive the socket on a project with thousands of rows.
      // The retry then reaches a locale the first attempt already created, and
      // reporting that as a failure would be exactly backwards: the work
      // succeeded. Fall through to the verify below, which reads the truth.
      final String detail = '${e.message} ${e.body ?? ''}'.toLowerCase();
      final bool alreadyExists =
          e.statusCode == 400 && detail.contains('already exists');
      if (!alreadyExists) rethrow;
    }

    // Verify rather than trust. Reporting a success the backend did not deliver
    // is exactly what sends callers back to per-key loops, so re-read the
    // project and say what actually landed.
    final ProjectData after = await client.getProject(projectId);
    final LanguageData? added = after
        .flavor(flavor)
        .languages
        .where((final LanguageData l) => l.code == languageCode)
        .firstOrNull;
    if (added == null) {
      return OpResult(
        false,
        'Backend accepted the request but "$languageCode" is not on the project. '
        'It may not be in the supported language list.',
        <String, dynamic>{'locale': languageCode},
      );
    }
    final int filled = added.translations
        .where((final TranslationEntry t) => !t.isEmpty)
        .length;
    if (autoTranslate && keyCount > 0 && filled == 0) {
      return OpResult(
        false,
        'Added "$languageCode", but auto-translate filled 0 of $keyCount key(s). '
        'Re-run `fl translate` for the affected keys, or check the AI translation '
        'quota — do NOT fall back to per-key adds.',
        <String, dynamic>{
          'locale': languageCode,
          'keys': keyCount,
          'filled': 0
        },
      );
    }
    return OpResult(
      true,
      'Added "$languageCode" to "${f.name}"'
      '${autoTranslate ? ' and filled $filled/${added.translations.length} key(s)' : ''}.',
      <String, dynamic>{
        'locale': languageCode,
        'keys': added.translations.length,
        'filled': filled,
      },
    );
  }

  /// Remove a locale and every translation it holds.
  Future<OpResult> removeLanguage(
    final String rawLanguageCode, {
    final bool dryRun = false,
  }) async {
    final String languageCode = canonicalizeOrKeep(rawLanguageCode);
    final ProjectData project = await client.getProject(projectId);
    final FlavorData f = project.flavor(flavor);
    final LanguageData? target = f.languages
        .where((final LanguageData l) => l.code == languageCode)
        .firstOrNull;
    if (target == null) {
      return OpResult(
          false, 'Locale "$languageCode" is not on flavor "${f.name}".');
    }
    if (target.isBase) {
      return OpResult(false,
          'Refusing to remove "$languageCode": it is the base language.');
    }
    if (dryRun) {
      return OpResult(
        true,
        'DRY RUN: would remove "$languageCode" and its '
        '${target.translations.length} translation(s).',
      );
    }
    await client.deleteLanguage(target.id);
    return OpResult(true, 'Removed "$languageCode" from "${f.name}".',
        <String, dynamic>{'locale': languageCode});
  }

  /// Completion status per locale for the selected flavor.
  Future<OpResult> status() async {
    final ProjectData project = await client.getProject(projectId);
    final FlavorData f = project.flavor(flavor);
    // `filled` counts non-empty rows, which treats a row still holding the
    // base text as done — so a locale can report 100% while the app ships in
    // the source language.
    //
    // `filled` and `percent` keep their original meaning: they are part of the
    // published response and existing callers parse them. The distinction is
    // added alongside as `translated` / `untranslated` / `translated_percent`
    // rather than folded into the old fields.
    final String? baseCode = project.baseLanguage(flavor)?.code;
    final Map<String, String> baseByKey = _baseTexts(f);
    final Set<String> elsewhere = project.keysElsewhere(f);
    LanguageData ofThisRepository(final LanguageData raw) => elsewhere.isEmpty
        ? raw
        : LanguageData(
            id: raw.id,
            code: raw.code,
            isBase: raw.isBase,
            translations: <TranslationEntry>[
              for (final TranslationEntry t in raw.translations)
                if (!elsewhere.contains(t.key)) t,
            ],
          );
    final Map<String, TranslationEntry> baseRows = <String, TranslationEntry>{
      for (final LanguageData l in f.languages)
        if (l.isBase)
          for (final TranslationEntry t in l.translations) t.key: t,
    };
    final List<LanguageData> shipped = project.shipped(f);
    final Set<String> here = <String>{
      for (final LanguageData l in shipped) l.code,
    };
    // Languages of the project this repository leaves out. Unnamed, five of
    // them read as finished while 3,300 texts of each were still English.
    final List<Map<String, dynamic>> notHere = <Map<String, dynamic>>[
      for (final LanguageData l in f.languages)
        if (!here.contains(l.code))
          <String, dynamic>{
            'locale': l.code,
            'total': ofThisRepository(l).translations.length,
            ..._counts(ofThisRepository(l), baseByKey, baseCode),
          },
    ];
    final List<Map<String, dynamic>> rows = <Map<String, dynamic>>[];
    for (final LanguageData raw in shipped) {
      final LanguageData l = ofThisRepository(raw);
      final int total = l.translations.length;
      final Map<String, int> counts = _counts(l, baseByKey, baseCode);
      final int filled = counts['filled']!;
      final int translated = counts['translated']!;
      final int toCheck = l.translations
          .expand((final TranslationEntry t) => t.overrides)
          .where((final TextOverride o) => o.needsReview || o.isOutdated)
          .length;
      final Map<String, int> overLimit = <String, int>{};
      for (final TranslationEntry t in l.translations) {
        for (final String target in t.overLimit) {
          overLimit[target] = (overLimit[target] ?? 0) + 1;
        }
      }
      final Map<String, int> missing =
          l.isBase || (baseCode != null && isVariantOf(l.code, baseCode))
              ? const <String, int>{}
              : _missingTexts(project, baseRows, l);
      final int toReview = l.isBase
          ? 0
          : l.translations
              .where((final TranslationEntry t) => t.flaggedForReview)
              .length;
      rows.add(<String, dynamic>{
        'locale': l.code,
        'base': l.isBase,
        if (toReview > 0) 'needs_review': toReview,
        ...counts,
        'total': total,
        // Rounded down: 5,549 of 5,550 is not 100%.
        'percent': total == 0 ? 100 : filled * 100 ~/ total,
        'translated_percent': total == 0 ? 100 : translated * 100 ~/ total,
        if (baseCode != null && isVariantOf(l.code, baseCode))
          'variant_of': baseCode,
        if (missing.isNotEmpty) 'platform_text_missing': missing,
        if (toCheck > 0) 'platform_text_to_check': toCheck,
        if (overLimit.isNotEmpty) 'over_limit': overLimit,
      });
    }
    final List<Map<String, String>> reviewList =
        reviewRows(f, languages: project.shipped(f), skipKeys: elsewhere);
    final bool narrowed = project.localPlatforms.isNotEmpty &&
        project.localPlatforms.length != project.platforms.length;
    return OpResult(
      true,
      'Status for "${project.name}" / flavor "${f.name}" '
      '(platforms: ${platformLabels(project.platforms, separator: ', ')}'
      '${narrowed ? '; this repository: ${platformLabels(project.localPlatforms, separator: ', ')}' : ''}).',
      <String, dynamic>{
        'flavor': f.name,
        'warnings': f.languageWarnings,
        'needs_review_count': reviewList.length,
        'needs_review': reviewList,
        'platforms': platformWires(project.platforms),
        if (narrowed) 'repo_platforms': platformWires(project.localPlatforms),
        'locales': rows,
        if (notHere.isNotEmpty) 'not_shipped_here': notHere,
      },
    );
  }

  static Map<String, String> _baseTexts(final FlavorData f) => <String, String>{
        for (final LanguageData l in f.languages)
          if (l.isBase)
            for (final TranslationEntry t in l.translations) t.key: t.value,
      };

  /// How far [l] is: `filled` counts every row with a text, `translated`
  /// leaves out the ones still holding the source text.
  ///
  /// Rows a reviewer has marked checked are counted as translated even when
  /// they equal the source: that is how a deliberate match is recorded.
  /// So are rows the translator wrote: it keeps "Fitness" in French on
  /// purpose, and counting those sent them back to it on every run.
  /// A variant of the base language (`en-GB` for `en`) that reads the same
  /// is finished, and so is a value with no words in it (`{count}`):
  /// flagging either sends the caller to `fl retranslate` for nothing.
  static Map<String, int> _counts(final LanguageData l,
      final Map<String, String> baseByKey, final String? baseCode) {
    final int filled =
        l.translations.where((final TranslationEntry t) => !t.isEmpty).length;
    final bool identicalIsFine =
        l.isBase || (baseCode != null && isVariantOf(l.code, baseCode));
    final int sameAsBase = identicalIsFine
        ? 0
        : l.translations.where((final TranslationEntry t) {
            final String? base = baseByKey[t.key];
            return base != null &&
                base.trim().isNotEmpty &&
                t.value.trim() == base.trim() &&
                !t.isChecked &&
                !t.isAiTranslated &&
                hasTranslatableText(base);
          }).length;
    return <String, int>{
      'filled': filled,
      'untranslated': sameAsBase,
      'outdated': l.translations
          .where((final TranslationEntry t) => t.isOutdated && !t.isEmpty)
          .length,
      'translated': l.isBase ? l.translations.length : filled - sameAsBase,
    };
  }

  /// Per platform of this repository, the keys whose source has its own text
  /// there and [l] has none: its file gets the other platform's translation,
  /// or the source text.
  static Map<String, int> _missingTexts(final ProjectData project,
      final Map<String, TranslationEntry> baseRows, final LanguageData l) {
    final Map<String, int> missing = <String, int>{};
    for (final AppPlatform platform in project.localPlatforms) {
      final int n = l.translations
          .where((final TranslationEntry t) =>
              baseRows[t.key]?.overrideFor(platform.wire) != null &&
              t.overrideFor(platform.wire) == null)
          .length;
      if (n > 0) missing[platform.wire] = n;
    }
    return missing;
  }
}

/// `fl shorten`: platform texts that fit their max length.
extension Shorten on Operations {
  /// Ask the service for a [target] text that fits, for each of [keys], or
  /// every key over the limit when none is named. Without [target], the one
  /// target the keys have a max length for.
  Future<OpResult> shorten({
    final String? target,
    final List<String> keys = const <String>[],
    final List<String>? locales,
    final bool dryRun = false,
  }) async {
    if (target != null) requireTextTarget(target);
    final ProjectData project = await client.getProject(projectId);
    project.requirePlatformText('shorten');
    final FlavorData f = project.flavor(flavor);
    final LanguageData? base = project.baseLanguage(flavor);
    if (base == null) {
      return OpResult(false, 'No base language on flavor "${f.name}".');
    }
    final List<String> named = <String>[
      for (final String k in keys) project.canonicalKey(k, flavorName: flavor),
    ];
    final List<TranslationEntry> rows = <TranslationEntry>[
      for (final TranslationEntry t in base.translations)
        if (named.isEmpty || named.contains(t.key)) t,
    ];
    final String chosen;
    if (target != null) {
      chosen = target;
    } else {
      final Set<String> limited = <String>{
        for (final TranslationEntry t in rows)
          for (final MapEntry<String, int> m in t.maxLength.entries)
            if (m.value > 0) m.key,
      };
      if (limited.length != 1) {
        return OpResult(
          false,
          limited.isEmpty
              ? 'No key${named.isEmpty ? '' : ' named'} has a max length: set '
                  'one with `fl edit <key> --max-length ios=40`, or pass '
                  '--target.'
              : 'Keys have a max length for ${(limited.toList()..sort()).join(', ')}: '
                  'pick one with --target.',
        );
      }
      chosen = limited.single;
    }
    final List<String> selected = named.isNotEmpty
        ? named
        : <String>[
            for (final TranslationEntry t in rows)
              if (t.overLimit.contains(chosen)) t.key,
          ];
    if (selected.isEmpty) {
      return OpResult(true, 'Nothing is over the $chosen limit.',
          <String, dynamic>{'target': chosen, 'keys': <String>[]});
    }
    if (dryRun) {
      return OpResult(
        true,
        'DRY RUN: would shorten ${selected.length} key(s) for $chosen: '
        '${selected.take(20).join(', ')}'
        '${selected.length > 20 ? ' … and ${selected.length - 20} more' : ''}.',
        <String, dynamic>{'target': chosen, 'keys': selected},
      );
    }
    final Map<String, dynamic> answer = await client.shorten(projectId,
        keys: selected, target: chosen, locales: locales);
    final LanguageData? after =
        (await client.getProject(projectId)).baseLanguage(flavor);
    final List<String> still = <String>[
      for (final TranslationEntry t
          in after?.translations ?? const <TranslationEntry>[])
        if (selected.contains(t.key) && t.overLimit.contains(chosen)) t.key,
    ];
    // The service leaves a named key alone when its text already fits.
    final Object? results = answer['results'];
    final int fitted = results is Map<String, dynamic>
        ? ((results['skipped'] as List?) ?? const <Object?>[])
            .where((final Object? s) =>
                s is Map && '${s['reason']}'.endsWith(' text fits'))
            .length
        : 0;
    final int written = results is Map<String, dynamic>
        ? ((results['successful'] as List?) ?? const <Object?>[]).length
        : selected.length - still.length;
    return OpResult(
      still.isEmpty,
      results is Map<String, dynamic>
          ? 'Shortened $written $chosen text(s)'
              '${fitted > 0 ? '; $fitted already fit and were left as they are' : ''}'
              '${still.isEmpty ? '' : '; still over the limit: ${still.join(', ')}'}.'
          : 'Shortened ${selected.length - still.length}/${selected.length} key(s) '
              'for $chosen${still.isEmpty ? '' : '; still over the limit: ${still.join(', ')}'}.',
      <String, dynamic>{
        'target': chosen,
        'keys': selected,
        'still_over_limit': still,
        'service': answer,
      },
    );
  }
}

/// Writes the project's translations to ARB files on disk.
///
/// The counterpart to `fl import`, and the terminal equivalent of the
/// dashboard's Export. It exists because the only other way to get ARBs into a
/// repo was `fl clone`/`fl pull` — a git pull from the repo the backend pushes
/// to — and that path is dead whenever the dashboard has no git provider linked,
/// or has one pointing at a repository that does not exist. Both happen, and
/// when they do the project is fully translated and the app still ships in one
/// language, with nothing in the tool able to close the gap.
///
/// Separate from [Operations] because it touches the filesystem and nothing
/// else does; kept in this library so both surfaces can reach it.
extension ArbExport on Operations {
  /// Write one `app_<locale>.arb` per locale into [dir]. Returns the files.
  ///
  /// `@key` metadata is written to every locale, as the backend's writer does.
  /// A translated locale's placeholders are typed as the base types them:
  /// `gen_l10n` aborts when a translated file disagrees with the template.
  Future<OpResult> exportArbs(
    final String dir, {
    final bool dryRun = false,
    final ProjectData? fetched,
  }) async {
    final ProjectData project = fetched ?? await client.getProject(projectId);
    final FlavorData f = project.flavor(flavor);
    if (f.languages.isEmpty) {
      return OpResult(false, 'Flavor "${f.name}" has no locales.');
    }

    final Map<String, Map<String, dynamic>> basePlaceholders =
        <String, Map<String, dynamic>>{
      for (final LanguageData l in f.languages)
        if (l.isBase)
          for (final TranslationEntry t in l.translations)
            if (t.placeholders.isNotEmpty) t.key: t.placeholders,
    };

    final Set<String> notFlutter = <String>{
      for (final LanguageData l in f.languages)
        for (final TranslationEntry t in l.translations)
          if (!t.shipsTo(AppPlatform.flutter)) t.key,
    };
    bool exported(final TranslationEntry t) =>
        t.key.isNotEmpty && !notFlutter.contains(t.key);

    final List<Map<String, dynamic>> written = <Map<String, dynamic>>[];
    final List<({String file, String tag, Map<String, dynamic> body})> files =
        <({String file, String tag, Map<String, dynamic> body})>[];
    for (final LanguageData lang in project.shipped(f)) {
      // Underscores, in BOTH the file name and `@@locale`. gen_l10n compares
      // the two and aborts the whole build if they disagree ("the locale
      // specified in @@locale and the arb filename do not match"), so a
      // hyphenated BCP-47 tag inside `app_en_US.arb` is not a cosmetic
      // difference — it stops the app compiling. This matches what the
      // backend's own ARB writer emits.
      final String tag = fileTagFor(
          lang.code, (final String t) => File('$dir/app_$t.arb').existsSync());
      final Map<String, dynamic> body = <String, dynamic>{};
      for (final TranslationEntry t in lang.translations) {
        if (!exported(t)) continue;
        body[t.key] = t.textFor(AppPlatform.flutter.wire);
        // Placeholders before description: the order the backend's writer
        // emits them in, and this file has to match it byte for byte.
        final Map<String, dynamic> placeholders = lang.isBase
            ? t.placeholders
            : inheritPlaceholders(t.placeholders, basePlaceholders[t.key]);
        final Map<String, dynamic> meta = <String, dynamic>{
          if (placeholders.isNotEmpty) 'placeholders': placeholders,
          if (t.description.isNotEmpty) 'description': t.description,
        };
        if (meta.isNotEmpty) body['@${t.key}'] = meta;
      }
      final String file = 'app_$tag.arb';
      files.add((file: file, tag: tag, body: body));
      written.add(<String, dynamic>{
        'file': file,
        'locale': lang.code,
        'keys': lang.translations.where(exported).length,
        'base': lang.isBase,
      });
    }
    final String stamp = _oneStamp(<String?>[
      for (final ({String file, String tag, Map<String, dynamic> body}) a
          in files)
        _keptStamp(File('$dir/${a.file}'), a.tag, a.body),
    ]);
    if (!dryRun) {
      for (final ({String file, String tag, Map<String, dynamic> body}) a
          in files) {
        final File out = File('$dir/${a.file}');
        out.parent.createSync(recursive: true);
        out.writeAsStringSync(
            '${const JsonEncoder.withIndent('  ').convert(<String, dynamic>{
              '@@locale': a.tag,
              '@@last_modified': stamp,
              ...a.body,
            })}\n');
      }
    }

    // What the files hold now is what the service holds: the next pull tells
    // a text changed here from one that is only older than the service's.
    if (!dryRun) PulledState.record(dir);
    final Map<String, dynamic> base = written.firstWhere(
        (final Map<String, dynamic> w) => w['base'] == true,
        orElse: () => written.first);
    return OpResult(
      true,
      '${dryRun ? 'DRY RUN: would write' : 'Wrote'} ${written.length} ARB '
      'file(s) to $dir (template: ${base['file']}).',
      <String, dynamic>{'files': written, 'template': base['file'], 'dir': dir},
    );
  }

  /// Write the flavor's String Catalogs into [dir], bytes as the backend
  /// serves them.
  ///
  /// `Localizable.xcstrings` always; `InfoPlist.xcstrings` only when the
  /// project has Info.plist keys, because an empty catalog still makes Xcode
  /// look for one. A string the backend cannot express (an ICU `select`)
  /// comes back as a 422 whose details name the keys; that is the whole
  /// message, so it is passed through unchanged.
  ///
  /// With [targets] (an app with several catalogs, folders and named tables)
  /// `Localizable` is cut into each one's file, see [splitCatalog]; the other
  /// tables go to [dir].
  Future<OpResult> exportCatalogs(
    final String dir, {
    final bool dryRun = false,
    final ProjectData? fetched,
    final List<CatalogTarget>? targets,
  }) async {
    final ProjectData project = fetched ?? await client.getProject(projectId);
    final FlavorData f = project.flavor(flavor);
    final List<Map<String, dynamic>> written = <Map<String, dynamic>>[];
    final List<String> unassigned = <String>[];
    if (targets != null) {
      final List<String> missing = <String>[
        for (final CatalogTarget t in targets)
          if (!t.localizable.existsSync()) t.localizable.path,
      ];
      if (missing.isNotEmpty) {
        return OpResult(
          false,
          'No catalog at ${missing.join(', ')}. Each folder of '
          '"xcstrings_catalogs" needs the Localizable.xcstrings Xcode keeps '
          'for that target, and each named table its file: the keys a '
          'catalog declares are the ones it is given.',
          <String, dynamic>{'missing': missing},
        );
      }
    }
    for (final String table in <String>[
      'Localizable',
      'InfoPlist',
      'AppShortcuts'
    ]) {
      final String body;
      try {
        body = await client.downloadCatalog(projectId, f.id, table: table);
      } on ApiException catch (e) {
        // A service from before App Shortcut phrases had a catalog.
        if (table == 'AppShortcuts' && e.statusCode == 400) continue;
        if (e.statusCode != 422) rethrow;
        final List<String> details = <String>[
          for (final Object? d
              in (e.body?['details'] as List?) ?? const <Object?>[])
            '$d',
        ];
        return OpResult(
          false,
          '${e.message}\n${details.map((final String d) => '  $d').join('\n')}',
          <String, dynamic>{'details': details},
        );
      }
      final int keys = catalogKeys(jsonDecode(body)).length;
      if (table != 'Localizable' && keys == 0) continue;
      if (table == 'Localizable' && targets != null) {
        final ({Map<String, String> files, List<String> unassigned}) cut =
            splitCatalog(body, targets);
        unassigned.addAll(cut.unassigned);
        cut.files.forEach((final String path, final String content) {
          written.add(<String, dynamic>{
            'file': _shown(path),
            'keys': catalogKeys(jsonDecode(content)).length,
          });
          if (!dryRun) File(path).writeAsStringSync(content);
        });
        continue;
      }
      final String file = '$table.xcstrings';
      written.add(<String, dynamic>{
        'file': targets == null ? file : _shown(path.join(dir, file)),
        'keys': keys,
      });
      if (dryRun) continue;
      final File out = File(path.join(dir, file));
      out.parent.createSync(recursive: true);
      out.writeAsStringSync(body);
    }
    return OpResult(
      true,
      '${dryRun ? 'DRY RUN: would write' : 'Wrote'} ${written.length} '
      'String Catalog(s)${targets == null ? ' to $dir' : ''} '
      '(${written.map((final Map<String, dynamic> w) => w['file']).join(', ')}).'
      '${unassigned.isEmpty ? '' : '\n${unassigned.length} key(s) on the '
          'service are in none of the catalogs, so in no file (strings the '
          'code no longer uses?): ${unassigned.take(8).join(', ')}'
          '${unassigned.length > 8 ? ', …' : ''}'}',
      <String, dynamic>{
        'files': written,
        'dir': dir,
        if (targets != null) 'unassigned': unassigned,
      },
    );
  }

  /// Angular's translated files, one `messages.<locale>.arb` per language
  /// other than the base, written to [dir]. The source `messages.arb` is the
  /// developer's: `ng extract-i18n` writes it. With [appRoot], the locales
  /// are also listed in that app's `angular.json`.
  Future<OpResult> exportAngular(
    final String dir, {
    final bool dryRun = false,
    final ProjectData? fetched,
    final String? appRoot,
  }) async {
    final ProjectData project = fetched ?? await client.getProject(projectId);
    final FlavorData f = project.flavor(flavor);
    final LanguageData? base = project.baseLanguage(flavor);
    final List<Map<String, dynamic>> written = <Map<String, dynamic>>[];
    final List<String> codes = <String>[
      for (final LanguageData l in project.shipped(f))
        if (l.code != base?.code) l.code,
    ];
    // The files follow the developer's messages.arb, so an export adds lines
    // where they belong instead of re-sorting every file.
    final List<String>? sourceOrder =
        angularSourceOrder(File('$dir/$kAngularSource'));
    for (final String code in codes) {
      final String body;
      try {
        body = await client.downloadAngular(projectId, f.id, code);
      } on ApiException catch (e) {
        if (e.statusCode != 422) rethrow;
        final List<String> details = <String>[
          for (final Object? d
              in (e.body?['details'] as List?) ?? const <Object?>[])
            '$d',
        ];
        return OpResult(
          false,
          '${e.message}\n${details.map((final String d) => '  $d').join('\n')}',
          <String, dynamic>{'details': details},
        );
      }
      final Map<String, dynamic> served =
          inSourceOrder(jsonDecode(body) as Map<String, dynamic>, sourceOrder);
      final int keys =
          served.keys.where((final String k) => !k.startsWith('@')).length;
      final String file = '$dir/${angularTargetName(code)}';
      written.add(<String, dynamic>{'file': _shown(file), 'keys': keys});
      if (dryRun) continue;
      final File out = File(file);
      out.parent.createSync(recursive: true);
      out.writeAsStringSync(
          '${const JsonEncoder.withIndent('  ').convert(served)}\n');
    }
    List<String>? listed;
    if (appRoot != null) {
      final String rel =
          path.relative(dir, from: appRoot).replaceAll(r'\', '/');
      listed = syncAngularLocales(appRoot, rel, codes,
          sourceLocale: base?.code, dryRun: dryRun);
    }
    return OpResult(
      true,
      codes.isEmpty
          ? 'No Angular file to write: the flavor has only its base language. '
              'Add one with `fl languages add fr`.'
          : '${dryRun ? 'DRY RUN: would write' : 'Wrote'} ${written.length} '
              'Angular file(s) to ${_shown(dir)} '
              '(${written.map((final Map<String, dynamic> w) => path.basename(w['file'] as String)).join(', ')}).'
              '${listed == null || listed.isEmpty ? '' : '\n${dryRun ? 'Would list' : 'Listed'} '
                  '${listed.join(', ')} under i18n.locales in angular.json.'}',
      <String, dynamic>{
        'files': written,
        'angular_dir': dir,
        if (listed != null) 'angular_json_added': listed,
      },
    );
  }

  /// Every language of the flavor, the base included, as ngx-translate's
  /// `<dir>/<code>.json`. A file already on disk keeps its shape, its order
  /// and what the service cannot hold (see [composeNgx]); a new one takes the
  /// shape of the base language's file.
  Future<OpResult> exportNgx(
    final String dir, {
    final bool dryRun = false,
    final ProjectData? fetched,
    final bool keepLocalOnly = false,
  }) async {
    final ProjectData project = fetched ?? await client.getProject(projectId);
    final FlavorData f = project.flavor(flavor);
    final List<Map<String, dynamic>> written = <Map<String, dynamic>>[];
    final List<LanguageData> languages = <LanguageData>[
      ...project.shipped(f).where((final LanguageData l) => l.isBase),
      ...project.shipped(f).where((final LanguageData l) => !l.isBase),
    ];
    // Read before the loop rewrites it: the other languages follow the shape
    // the developer gave the base file.
    final Directory shapes = Directory.systemTemp.createTempSync('fl_ngx');
    File? shapeOf;
    for (final LanguageData l in languages.where((final l) => l.isBase)) {
      final File base = File('$dir/${ngxFileName(l.code)}');
      if (base.existsSync()) {
        shapeOf = base.copySync('${shapes.path}/${ngxFileName(l.code)}');
      }
    }
    try {
      for (final LanguageData l in languages) {
        final String file = '$dir/${ngxFileName(l.code)}';
        final String body;
        try {
          body = await client.downloadNgx(projectId, f.id, l.code);
        } on ApiException catch (e) {
          if (e.statusCode != 422) rethrow;
          final List<String> details = <String>[
            for (final Object? d
                in (e.body?['details'] as List?) ?? const <Object?>[])
              '$d',
          ];
          return OpResult(
            false,
            '${e.message}\n${details.map((final String d) => '  $d').join('\n')}',
            <String, dynamic>{'details': details},
          );
        }
        final File out = File(file);
        final String text = composeNgx(body, out,
            shapeOf: shapeOf,
            keepLocalOnly: keepLocalOnly,
            messageformat: project.ngxMessageformat);
        final Map<String, dynamic> doc =
            jsonDecode(text) as Map<String, dynamic>;
        written.add(<String, dynamic>{
          'file': _shown(file),
          'keys': flattenNgx(doc).length,
          if (doc.values.any((final Object? v) => v is Map)) 'layout': 'nested',
        });
        if (dryRun) continue;
        out.parent.createSync(recursive: true);
        out.writeAsStringSync(text);
      }
    } finally {
      shapes.deleteSync(recursive: true);
    }
    // One flavor is one folder of files. A scope folder beside them is not
    // read or written here; saying so beats leaving it untranslated in silence.
    final Set<String> configured = _configuredNgxDirs();
    final List<String> scopes = <String>[
      for (final String scope in ngxScopeFolders(dir))
        if (!configured.contains(path.normalize(path.absolute(dir, scope))))
          scope,
    ];
    final String scopeNote = scopes.isEmpty
        ? ''
        : '\n${_shown(dir)} also holds translation files in '
            '${scopes.map((final String s) => '$s/').join(', ')}: this pull '
            'reads and writes ${_shown(dir)}/<locale>.json of flavor '
            '"${f.name}" only. Give each folder its own flavor and config: '
            '`fl --config fl.${scopes.first}.json init --flavor ${scopes.first} '
            '--angular-dir ${_shown(dir)}/${scopes.first}`.';
    return OpResult(
      true,
      '${dryRun ? 'DRY RUN: would write' : 'Wrote'} ${written.length} '
      'ngx-translate file(s) to ${_shown(dir)} '
      '(${written.map((final Map<String, dynamic> w) => path.basename(w['file'] as String)).join(', ')}).'
      '$scopeNote',
      <String, dynamic>{
        'files': written,
        'ngx_dir': dir,
        if (scopes.isNotEmpty) 'other_folders': scopes,
      },
    );
  }

  /// The `angular_dir` of every config file in the current folder, absolute:
  /// a scope folder that has its own config is already looked after.
  static Set<String> _configuredNgxDirs() {
    final Set<String> dirs = <String>{};
    for (final File file in Directory.current.listSync().whereType<File>()) {
      if (!file.path.endsWith('.json')) continue;
      try {
        final Object? doc = jsonDecode(file.readAsStringSync());
        if (doc is Map<String, dynamic> && doc['angular_dir'] is String) {
          dirs.add(path.normalize(path.absolute(doc['angular_dir'] as String)));
        }
      } on FormatException {
        continue;
      } on FileSystemException {
        continue;
      }
    }
    return dirs;
  }

  /// [path] as the user would type it from where they stand.
  static String _shown(final String file) =>
      path.isWithin(Directory.current.path, file) ? path.relative(file) : file;

  /// The `@@last_modified` every file of the folder gets: the one they all
  /// carry when none of them changes ([kept] holds each file's, null for a
  /// file that changes), so re-running an export is a no-op in git.
  /// Otherwise now, for all of them, in the shape Python's
  /// `datetime.isoformat()` produces on the backend, because the two writers
  /// have to agree down to the byte.
  ///
  /// All of them, because the app's generated code embeds the time of
  /// whichever ARB the folder lists first, and an installed app drops its
  /// cached live updates when that time is newer than the cache. A file left
  /// on an older time while another changed could be the one listed first:
  /// the update would keep showing live text older than what it shipped with.
  String _oneStamp(final List<String?> kept) {
    if (kept.isNotEmpty && !kept.contains(null) && kept.toSet().length == 1) {
      return kept.first!;
    }
    return '${DateTime.now().toUtc().toIso8601String().replaceFirst('Z', '')}'
        '+00:00';
  }

  /// The `@@last_modified` of [existing] when it already holds [body], else
  /// null.
  String? _keptStamp(
    final File existing,
    final String tag,
    final Map<String, dynamic> body,
  ) {
    if (!existing.existsSync()) return null;
    try {
      final Object? decoded = jsonDecode(existing.readAsStringSync());
      if (decoded is! Map<String, dynamic>) return null;
      final Object? stamp = decoded['@@last_modified'];
      if (stamp is! String || stamp.isEmpty) return null;
      final Map<String, dynamic> onDisk = <String, dynamic>{...decoded}
        ..remove('@@locale')
        ..remove('@@last_modified');
      const JsonEncoder enc = JsonEncoder.withIndent('  ');
      if (decoded['@@locale'] == tag &&
          enc.convert(onDisk) == enc.convert(body)) {
        return stamp;
      }
    } catch (_) {
      // An unparseable file is one we are about to replace anyway.
    }
    return null;
  }
}

/// [placeholders] with each name [base] also declares typed as [base] types it.
///
/// Mirrors the backend's `placeholders.inherit`: a translated locale's stored
/// types are usually guesses (`String`), and `gen_l10n` refuses a translated
/// ARB whose placeholder type differs from the template's.
Map<String, dynamic> inheritPlaceholders(
  final Map<String, dynamic> placeholders,
  final Map<String, dynamic>? base,
) {
  if (base == null || base.isEmpty) return placeholders;
  return <String, dynamic>{
    for (final MapEntry<String, dynamic> e in placeholders.entries)
      e.key: base[e.key] is Map && (base[e.key] as Map).isNotEmpty
          ? Map<String, dynamic>.from(base[e.key] as Map)
          : e.value,
  };
}

/// Texts the ARB files hold and the service does not, before a pull
/// overwrites them. See `local_edits.dart`.
/// What the files of an app hold that the service never received, and that
/// writing them from the service would therefore lose. `fl pull`, `fl sync`,
/// `fl export` and the MCP `pull_arbs` all ask [LocalEdits.localWork] for it,
/// so a new kind of unsent work is added in one place.
class LocalWork {
  const LocalWork({
    this.templateKeys = const <String>[],
    this.catalogKeys = const <String>[],
    this.ngxKeys = const <String>[],
    this.texts = const <LocalEdit>[],
  });

  /// Keys only the Flutter template ARB has.
  final List<String> templateKeys;

  /// Keys only the String Catalog(s) have.
  final List<String> catalogKeys;

  /// Keys only the ngx-translate base file has.
  final List<String> ngxKeys;

  /// Texts of the ARB files the service does not hold.
  final List<LocalEdit> texts;

  List<String> get keys =>
      <String>[...templateKeys, ...catalogKeys, ...ngxKeys];

  bool get isEmpty => keys.isEmpty && texts.isEmpty;
}

extension LocalEdits on Operations {
  /// The unsent work in the files of [project]. [targets] are the catalogs of
  /// an app that has several; without them [catalogDir] holds the one.
  LocalWork localWork(
    final ProjectData project, {
    required final String arbDir,
    required final String catalogDir,
    required final String ngxDir,
    final List<CatalogTarget>? targets,
  }) {
    final LanguageData? base = project.baseLanguage(flavor);
    if (base == null) return const LocalWork();
    final Set<String> serviceKeys = <String>{
      for (final TranslationEntry t in base.translations)
        if (t.key.isNotEmpty) t.key,
    };
    final String template = 'app_${base.code.replaceAll('-', '_')}.arb';
    return LocalWork(
      templateKeys: project.shipsFlutter
          ? localOnlyKeys(File('$arbDir/$template'), serviceKeys)
          : const <String>[],
      catalogKeys: !project.shipsIos
          ? const <String>[]
          : targets != null
              ? localOnlyTargetKeys(targets, serviceKeys)
              : localOnlyCatalogKeys(
                  File('$catalogDir/$kLocalizableCatalog'), serviceKeys),
      ngxKeys: project.shipsNgx
          ? localOnlyNgxKeys(
              File('$ngxDir/${ngxFileName(base.code)}'), serviceKeys,
              messageformat: project.ngxMessageformat)
          : const <String>[],
      texts: project.shipsFlutter
          ? unsentArbEdits(arbDir, project)
          : const <LocalEdit>[],
    );
  }

  /// The texts in [arbDir] a pull of [project] would overwrite and lose.
  List<LocalEdit> unsentArbEdits(
      final String arbDir, final ProjectData project) {
    final FlavorData f = project.flavor(flavor);
    final String? baseCode = project.baseLanguage(flavor)?.code;
    if (baseCode == null) return const <LocalEdit>[];
    final Set<String> notFlutter = <String>{
      for (final LanguageData l in f.languages)
        for (final TranslationEntry t in l.translations)
          if (!t.shipsTo(AppPlatform.flutter)) t.key,
    };
    final Map<String, String> files = <String, String>{};
    final Map<String, Map<String, String>> service =
        <String, Map<String, String>>{};
    // The files and texts `exportArbs` writes, by the same rules.
    for (final LanguageData lang in project.shipped(f)) {
      final String tag = fileTagFor(lang.code,
          (final String t) => File('$arbDir/app_$t.arb').existsSync());
      files[lang.code] = 'app_$tag.arb';
      service[lang.code] = <String, String>{
        for (final TranslationEntry t in lang.translations)
          if (t.key.isNotEmpty && !notFlutter.contains(t.key))
            t.key: t.textFor(AppPlatform.flutter.wire),
      };
    }
    return unsentEdits(
      dir: arbDir,
      files: files,
      service: service,
      baseCode: baseCode,
      state: PulledState.read(arbDir),
    );
  }

  /// Import [edits] and nothing else: for each file, the keys named, with
  /// their text replacing what the service holds. The source file goes
  /// first, so its translations are read against the new source text.
  Future<OpResult> adoptEdits(
      final String arbDir, final List<LocalEdit> edits) async {
    final String? baseCode =
        (await client.getProject(projectId)).baseLanguage(flavor)?.code;
    final Map<String, List<LocalEdit>> byLocale = <String, List<LocalEdit>>{};
    for (final LocalEdit e in edits) {
      byLocale.putIfAbsent(e.locale, () => <LocalEdit>[]).add(e);
    }
    final List<String> order = <String>[
      if (byLocale.containsKey(baseCode)) baseCode!,
      for (final String code in byLocale.keys)
        if (code != baseCode) code,
    ];
    final List<String> lines = <String>[];
    for (final String code in order) {
      final List<LocalEdit> mine = byLocale[code]!;
      final String file = mine.first.file;
      final OpResult r = await _importResolved(
        arbSlice(File('$arbDir/$file'), mine.map((final LocalEdit e) => e.key)),
        languageCode: code,
        overwrite: true,
        fileName: file,
        noteUntranslated: false,
      );
      if (!r.ok) {
        return OpResult(
            false, <String>[...lines, '$file: ${r.message}'].join('\n'));
      }
      lines.add('$file ($code): ${r.message}');
    }
    return OpResult(true, lines.join('\n'), <String, dynamic>{
      'adopted_texts': <Map<String, String>>[
        for (final LocalEdit e in edits)
          <String, String>{'file': e.file, 'locale': e.locale, 'key': e.key},
      ],
    });
  }
}
