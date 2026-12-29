/// Management API client — the shared core for the CLI and the MCP server.
///
/// Mirrors exactly what the dashboard does: add key, edit translation (value / plural /
/// placeholders), delete translation, AI-translate (persisted via batch), and read the
/// project to resolve `(key, locale) → translation_id`.
///
/// Pure Dart (`dart:io` + `http`), no Flutter imports — runs under `dart run`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpClient, Platform, gzip, stderr;

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'package:flutter_localisation_cli/src/run_by.dart';
import 'package:flutter_localisation_cli/src/exceptions.dart';
import 'package:flutter_localisation_cli/src/platform.dart';
import 'package:flutter_localisation_cli/src/locales.dart';
import 'package:flutter_localisation_cli/src/version.dart';

// --------------------------------------------------------------------------- //
// Data models
// --------------------------------------------------------------------------- //

/// A row's text for one target (`ios`, `ios/applewatch`, `flutter`...) where it
/// differs from the full text.
class TextOverride {
  TextOverride({
    required this.target,
    required this.value,
    this.needsReview = false,
    this.isOutdated = false,
    this.isAiTranslated = false,
    this.updatedAt,
  });

  final String target;
  final String value;

  /// The full text it shortens has changed since.
  final bool needsReview;

  /// The base language's text for the same target has changed since.
  final bool isOutdated;
  final bool isAiTranslated;
  final String? updatedAt;

  factory TextOverride.fromJson(final Map<String, dynamic> j) => TextOverride(
        target: (j['target'] ?? '') as String,
        value: (j['value'] ?? '') as String,
        needsReview: (j['needs_review'] ?? false) as bool,
        isOutdated: (j['is_outdated'] ?? false) as bool,
        isAiTranslated: (j['is_ai_translated'] ?? false) as bool,
        updatedAt: j['updated_at'] as String?,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'target': target,
        'value': value,
        'needs_review': needsReview,
        'is_outdated': isOutdated,
      };
}

class TranslationEntry {
  TranslationEntry({
    required this.id,
    required this.key,
    required this.value,
    required this.isChecked,
    required this.isPluralEnabled,
    required this.isAiTranslated,
    this.isOutdated = false,
    this.description = '',
    this.placeholders = const <String, dynamic>{},
    this.overrides = const <TextOverride>[],
    this.platforms = const <String>[],
    this.maxLength = const <String, int>{},
    this.knowsPlatformText = false,
    this.needsReview = false,
    this.reviewReason = '',
  });

  final int id;
  final String key;
  final String value;

  /// The service left this value for a person to look at, an outdated one
  /// included; [reviewReason] says why when the translator did.
  final bool needsReview;
  final String reviewReason;

  /// Left for review for a reason of its own, not only because the base
  /// text changed since.
  bool get flaggedForReview =>
      needsReview && (reviewReason.isNotEmpty || !isOutdated);
  final bool isChecked;
  final bool isPluralEnabled;
  final bool isAiTranslated;

  /// The base text changed after this value was written, and nothing has
  /// rewritten or checked it since. Older services never say so.
  final bool isOutdated;

  /// Key description (`@key.description` in ARB). Round-tripped from the backend.
  final String description;

  /// Placeholder metadata (`@key.placeholders`): `{name: {type, format?}}`.
  final Map<String, dynamic> placeholders;

  /// The texts of this row for some targets; the others get [value].
  final List<TextOverride> overrides;

  /// The platforms the key ships to; empty is every platform of the project.
  final List<String> platforms;

  /// The longest text each target takes, in characters.
  final Map<String, int> maxLength;

  /// The service sent `overrides`: it knows platform text. Older ones do not.
  final bool knowsPlatformText;

  bool get isEmpty => value.trim().isEmpty && !isPluralEnabled;

  bool shipsTo(final AppPlatform platform) =>
      platforms.isEmpty || platforms.contains(platform.wire);

  TextOverride? overrideFor(final String target) {
    for (final TextOverride o in overrides) {
      if (o.target == target) return o;
    }
    return null;
  }

  /// What [target] shows: its override, else the full text.
  String textFor(final String target) => overrideFor(target)?.value ?? value;

  /// The targets whose text is longer than their max length.
  List<String> get overLimit => <String>[
        for (final MapEntry<String, int> m in maxLength.entries)
          if (m.value > 0 && textFor(m.key).runes.length > m.value) m.key,
      ];

  factory TranslationEntry.fromJson(final Map<String, dynamic> j) =>
      TranslationEntry(
        id: j['id'] as int,
        key: (j['key'] ?? '') as String,
        value: (j['value'] ?? '') as String,
        isChecked: (j['is_checked'] ?? false) as bool,
        isPluralEnabled: (j['is_plural_enabled'] ?? false) as bool,
        isAiTranslated: (j['is_ai_translated'] ?? false) as bool,
        isOutdated: (j['is_outdated'] ?? false) as bool,
        description: (j['description'] ?? '') as String,
        placeholders: (j['placeholders'] ?? const <String, dynamic>{})
            as Map<String, dynamic>,
        overrides: <TextOverride>[
          for (final Object? o
              in (j['overrides'] as List<dynamic>?) ?? const <dynamic>[])
            if (o is Map<String, dynamic>) TextOverride.fromJson(o),
        ],
        platforms: <String>[
          for (final Object? p
              in (j['platforms'] as List<dynamic>?) ?? const <dynamic>[])
            if (p is String) p,
        ],
        maxLength: <String, int>{
          for (final MapEntry<String, dynamic> m
              in ((j['max_length'] as Map<String, dynamic>?) ??
                      const <String, dynamic>{})
                  .entries)
            if (m.value is int) m.key: m.value as int,
        },
        knowsPlatformText: j.containsKey('overrides'),
        needsReview: (j['needs_review'] ?? false) as bool,
        reviewReason: (j['review_reason'] ?? '') as String,
      );
}

class LanguageData {
  LanguageData({
    required this.id,
    required this.code,
    required this.isBase,
    required this.translations,
  });

  /// Server id of the flavor-language row — what `/api/delete-language/<id>/`
  /// addresses. Defaults to 0 for payloads that omit it (older fixtures).
  final int id;
  final String code;
  final bool isBase;
  final List<TranslationEntry> translations;

  factory LanguageData.fromJson(final Map<String, dynamic> j) => LanguageData(
        id: (j['id'] ?? 0) as int,
        code: (j['code'] ?? '') as String,
        isBase: (j['is_base_language'] ?? false) as bool,
        translations: ((j['translations'] ?? const <dynamic>[]) as List)
            .map((final e) =>
                TranslationEntry.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
}

class FlavorData {
  FlavorData(
      {required this.id,
      required this.name,
      required this.languages,
      this.serverLanguageWarnings});

  final int id;
  final String name;
  final List<LanguageData> languages;

  /// What the service says about the flavor's language codes (one language
  /// under two codes, an old code); null from a service that predates it.
  final List<String>? serverLanguageWarnings;

  /// The service's warnings about the language codes, else the same rules
  /// applied here.
  List<String> get languageWarnings =>
      serverLanguageWarnings ??
      aliasWarnings(languages.map((final LanguageData l) => l.code));

  factory FlavorData.fromJson(final Map<String, dynamic> j) {
    final Object? warnings = j['language_warnings'];
    return FlavorData(
      id: (j['id'] ?? 0) as int,
      name: (j['name'] ?? '') as String,
      languages: ((j['languages'] ?? const <dynamic>[]) as List)
          .map((final e) => LanguageData.fromJson(e as Map<String, dynamic>))
          .toList(),
      serverLanguageWarnings: warnings is List
          ? <String>[
              for (final Object? w in warnings)
                if (w is Map && w['message'] is String)
                  w['message'] as String
                else if (w is String)
                  w,
            ]
          : null,
    );
  }
}

/// The git repo the backend pushes generated ARBs to, as configured in the
/// dashboard (Project → Git).
///
/// This is the repo you clone into `arb_dir`; the backend is the only writer.
/// Exactly one provider can be linked at a time, so [url] is the linked one.
class GitRepository {
  GitRepository({
    required this.provider,
    required this.url,
    this.needsReauth = false,
  });

  /// `github`, `gitlab`, `bitbucket`, `bitbucket_server` or `azure_devops`.
  final String provider;
  final String url;

  /// True when the backend's git token is dead and must be reconnected in the
  /// dashboard — ARB pushes are failing, so a `pull` won't see new strings.
  final bool needsReauth;

  /// Reads the `is_<provider>_linked` / `<provider>_repository_url` pairs the
  /// project detail endpoint returns, and picks the linked one. Returns null
  /// when no provider is linked (nothing to clone yet).
  static GitRepository? fromProjectJson(final Map<String, dynamic> j) {
    const Map<String, String> providers = <String, String>{
      'github': 'github',
      'gitlab': 'gitlab',
      'bitbucket': 'bitbucket',
      'bitbucket_server': 'bitbucket_server',
      'azure_devops': 'azure_devops',
    };
    for (final MapEntry<String, String> p in providers.entries) {
      final bool linked = (j['is_${p.key}_linked'] ?? false) as bool;
      final String? url = j['${p.key}_repository_url'] as String?;
      if (linked && url != null && url.isNotEmpty) {
        return GitRepository(
          provider: p.value,
          url: url,
          needsReauth: (j['git_needs_reauth'] ?? false) as bool,
        );
      }
    }
    return null;
  }
}

/// The `platforms` list a project JSON carries, defaulting to Flutter.
///
/// Every project that predates the field is a Flutter project, and a backend
/// that predates it omits the field altogether, so absence means Flutter.

class ProjectData {
  ProjectData({
    required this.id,
    required this.name,
    required this.flavors,
    this.repository,
    this.platforms = const <AppPlatform>[AppPlatform.flutter],
    this.xcstringsDir = '',
    this.knowsPlatformText = false,
    this.keysPerPlatform = false,
    this.ngxMessageformat = false,
  });

  final int id;
  final String name;
  final List<FlavorData> flavors;

  /// The linked ARB repo, or null when the dashboard has no git provider set up.
  final GitRepository? repository;

  /// What consumes the strings. Decides which files `pull` and `export` write.
  final List<AppPlatform> platforms;

  /// Folder of the catalogs inside the git mirror; empty means `<flavor>/`.
  final String xcstringsDir;

  /// The service answers with platform texts and key platforms.
  final bool knowsPlatformText;

  /// A key imported from one platform's file ships to that platform only.
  final bool keysPerPlatform;

  /// The ngx-translate files are ICU messages (`Hello {name}`, the
  /// messageformat compiler) rather than `Hello {{ name }}`.
  final bool ngxMessageformat;

  /// Refuses [what] on a service that would ignore it and write the full
  /// text instead.
  void requirePlatformText(final String what) {
    if (knowsPlatformText) return;
    throw ManagementException(
      'The service does not support platform text yet, so $what cannot be '
      'used. Nothing was changed.',
    );
  }

  /// The platforms of [platforms] this repository holds, when the client
  /// was told (see [ManagementClient.repoPlatforms]); null is all of them.
  List<AppPlatform>? repoPlatforms;

  /// Why no platform of this repository could be settled on; set, nothing
  /// may read or write the repository's files.
  String? repoProblem;

  /// The platforms whose files this repository holds.
  List<AppPlatform> get localPlatforms => repoPlatforms ?? platforms;

  /// The language codes of a flavor this repository ships, when the client
  /// was told (see [ManagementClient.repoLocales]); null is all of them.
  Set<String>? Function(FlavorData flavor)? repoLocales;

  /// The languages of [f] this repository ships, the base always among them.
  /// Another repository of the project may ship more: an iPhone app in nine
  /// languages beside a website in two.
  List<LanguageData> shipped(final FlavorData f) {
    final Set<String>? held = repoLocales?.call(f);
    if (held == null) return f.languages;
    return <LanguageData>[
      for (final LanguageData l in f.languages)
        if (l.isBase || held.contains(l.code)) l,
    ];
  }

  /// Whether this repository holds [platform]'s files. A key's own platforms
  /// are checked against [platforms], the whole project.
  bool ships(final AppPlatform platform) => localPlatforms.contains(platform);
  bool get shipsFlutter => ships(AppPlatform.flutter);

  /// Keys of [f] that ship to none of the platforms this repository holds:
  /// they are another repository's to count and translate. Empty when the
  /// repository holds every platform of the project.
  Set<String> keysElsewhere(final FlavorData f) {
    // With no platform settled on, nothing is known to be another
    // repository's: counted out, a project of 5,548 texts read "14/14 (100%)".
    if (localPlatforms.isEmpty || localPlatforms.length >= platforms.length) {
      return const <String>{};
    }
    final Map<String, List<String>> on = <String, List<String>>{};
    for (final LanguageData l in f.languages) {
      for (final TranslationEntry t in l.translations) {
        if (t.platforms.isNotEmpty) on[t.key] ??= t.platforms;
      }
    }
    return <String>{
      for (final MapEntry<String, List<String>> e in on.entries)
        if (!localPlatforms
            .any((final AppPlatform pl) => e.value.contains(pl.wire)))
          e.key,
    };
  }

  bool get shipsIos => ships(AppPlatform.ios);
  bool get shipsAngular => ships(AppPlatform.angular);
  bool get shipsNgx => ships(AppPlatform.ngx);

  factory ProjectData.fromJson(final Map<String, dynamic> j) {
    final List<FlavorData> flavors =
        ((j['flavors'] ?? const <dynamic>[]) as List)
            .map((final e) => FlavorData.fromJson(e as Map<String, dynamic>))
            .toList();
    return ProjectData(
      id: j['id'] as int,
      name: (j['name'] ?? '') as String,
      repository: GitRepository.fromProjectJson(j),
      platforms: platformsFromJson(j['platforms']),
      xcstringsDir: (j['xcstrings_dir'] ?? '') as String,
      flavors: flavors,
      keysPerPlatform: j['keys_per_platform'] == true,
      ngxMessageformat: j['ngx_messageformat'] == true,
      knowsPlatformText: j.containsKey('keys_per_platform') ||
          flavors.any((final FlavorData f) => f.languages.any(
              (final LanguageData l) => l.translations
                  .any((final TranslationEntry t) => t.knowsPlatformText))),
    );
  }

  /// Choose a flavor by [name]; if null and exactly one flavor exists, use it.
  FlavorData flavor(final String? name) {
    if (name != null) {
      return flavors.firstWhere(
        (final FlavorData f) => f.name == name,
        orElse: () => throw ResolveException(
          'Flavor "$name" not found. Available: ${flavors.map((final FlavorData f) => f.name).join(", ")}.',
        ),
      );
    }
    if (flavors.length == 1) return flavors.first;
    throw ResolveException(
      'Multiple flavors exist (${flavors.map((final FlavorData f) => f.name).join(", ")}); '
      'specify one with --flavor.',
    );
  }

  LanguageData? baseLanguage(final String? flavorName) {
    final FlavorData f = flavor(flavorName);
    for (final LanguageData l in f.languages) {
      if (l.isBase) return l;
    }
    return f.languages.isEmpty ? null : f.languages.first;
  }

  /// Every distinct key held by a flavor.
  Set<String> keysOf({final String? flavorName}) => <String>{
        for (final LanguageData l in flavor(flavorName).languages)
          for (final TranslationEntry t in l.translations) t.key,
      };

  /// The key as the project holds it, or null when nothing matches.
  ///
  /// A String Catalog key carries its format specifiers ("done_body %@ %lld")
  /// while the name a user types is the stem alone. Exact match first, then
  /// the one key whose stem is [key]; two keys sharing a stem is an error that
  /// names both, since picking either silently would edit the wrong string.
  String? matchKey(final String key, {final String? flavorName}) {
    final Set<String> all = keysOf(flavorName: flavorName);
    if (all.contains(key)) return key;
    final List<String> byStem =
        all.where((final String k) => keyStem(k) == key).toList()..sort();
    if (byStem.length > 1) {
      throw ResolveException(
        'Key "$key" is ambiguous: ${byStem.map((final String k) => '"$k"').join(', ')}. '
        'Pass the full key.',
      );
    }
    return byStem.isEmpty ? null : byStem.first;
  }

  /// [matchKey], failing with the closest key names when nothing matches.
  String canonicalKey(final String key, {final String? flavorName}) {
    final String? found = matchKey(key, flavorName: flavorName);
    if (found != null) return found;
    final String needle = key.toLowerCase();
    final List<String> near = keysOf(flavorName: flavorName)
        .where((final String k) => k.toLowerCase().contains(needle))
        .toList()
      ..sort();
    final String hint = near.isEmpty
        ? ''
        : ' Did you mean ${near.take(5).map((final String k) => '"$k"').join(', ')}?';
    throw ResolveException('Key "$key" not found.$hint');
  }

  /// Resolve `(key, locale) → translation id` within a flavor.
  int resolveId(final String key, final String locale,
      {final String? flavorName}) {
    final FlavorData f = flavor(flavorName);
    final String full = canonicalKey(key, flavorName: flavorName);
    final String? held = projectSpelling(
        locale, f.languages.map((final LanguageData l) => l.code));
    final LanguageData lang = f.languages.firstWhere(
      (final LanguageData l) => l.code == held,
      orElse: () => throw ResolveException(
        'Locale "$locale" not found in flavor "${f.name}".',
      ),
    );
    final TranslationEntry entry = lang.translations.firstWhere(
      (final TranslationEntry t) => t.key == full,
      orElse: () =>
          throw ResolveException('Key "$full" not found for locale "$locale".'),
    );
    return entry.id;
  }

  /// The base-language row of [key], if the flavor has one.
  TranslationEntry? baseEntry(final String key, {final String? flavorName}) {
    final String? full = matchKey(key, flavorName: flavorName);
    final LanguageData? base = baseLanguage(flavorName);
    if (full == null || base == null) return null;
    for (final TranslationEntry t in base.translations) {
      if (t.key == full) return t;
    }
    return null;
  }

  /// All `(locale, id)` pairs for [key] in a flavor (every locale).
  List<({String locale, int id, bool empty})> entriesForKey(
    final String key, {
    final String? flavorName,
  }) {
    final FlavorData f = flavor(flavorName);
    final String? full = matchKey(key, flavorName: flavorName);
    final List<({String locale, int id, bool empty})> out =
        <({bool empty, int id, String locale})>[];
    for (final LanguageData l in f.languages) {
      for (final TranslationEntry t in l.translations) {
        if (t.key == full) {
          out.add((locale: l.code, id: t.id, empty: t.isEmpty));
        }
      }
    }
    return out;
  }
}

/// The part of a key before its first format specifier: `done_body` for
/// `done_body %@ %lld`, the whole key when there is none.
String keyStem(final String key) {
  final int space = key.indexOf(' ');
  return space < 0 ? key : key.substring(0, space);
}

/// The error of one failed row, led by the key and language the service
/// names for it: an id alone ("id 495911: ...") told nobody which string.
String _rowError(final Map<String, dynamic> row) {
  final String error = (row['error'] ?? '') as String;
  final Object? key = row['key'];
  final Object? locale = row['locale'];
  if (key is! String || locale is! String) return error;
  return '$key [$locale]: $error';
}

/// The per-row failures carried on a batch response body, if it has any.
///
/// The batch endpoint answers 400 — not 207 — when *every* row in the chunk
/// failed, and the interesting detail is still in `results.failed`. A caller
/// that only sees the thrown top-level message ("All translations failed.")
/// cannot tell a dead service from a chunk that happened to be all loanwords.
///
/// `translation_id` is null on some of these rows, so an entry is not always
/// attributable to a specific translation; callers must handle a null id
/// rather than assume one.
List<({int? id, String error})> batchRowErrorsFrom(
  final Map<String, dynamic>? body,
) {
  final Object? results = body?['results'];
  if (results is! Map<String, dynamic>) {
    return const <({int? id, String error})>[];
  }
  final Object? failed = results['failed'];
  if (failed is! List) return const <({int? id, String error})>[];
  return <({int? id, String error})>[
    for (final Object? row in failed)
      if (row is Map<String, dynamic>)
        (id: row['translation_id'] as int?, error: _rowError(row)),
  ];
}

class BatchTranslateResult {
  BatchTranslateResult({
    required this.status,
    required this.successCount,
    required this.failedCount,
    required this.failed,
  });

  final String status; // success | partial | error
  final int successCount;
  final int failedCount;
  final List<({int id, String error})> failed;

  factory BatchTranslateResult.fromJson(final Map<String, dynamic> j) {
    final Map<String, dynamic> r =
        (j['results'] ?? const <String, dynamic>{}) as Map<String, dynamic>;
    return BatchTranslateResult(
      status: (j['status'] ?? 'success') as String,
      successCount: (r['success_count'] ?? 0) as int,
      failedCount: (r['failed_count'] ?? 0) as int,
      failed: ((r['failed'] ?? const <dynamic>[]) as List)
          .map(
            (final e) => (
              id: (e['translation_id'] ?? 0) as int,
              error: _rowError(e as Map<String, dynamic>),
            ),
          )
          .toList(),
    );
  }
}

/// A lightweight project entry from `GET /api/projects/` (no translations).
class ProjectSummary {
  ProjectSummary({
    required this.id,
    required this.name,
    required this.workspace,
    required this.flavors,
    this.gitNeedsReauth = false,
    this.platforms = const <AppPlatform>[AppPlatform.flutter],
  });

  final int id;
  final String name;
  final String workspace;
  final List<FlavorSummary> flavors;

  /// True when the backend's git provider token is dead and needs reconnecting in the
  /// dashboard — ARB pushes are failing, so `pull` won't see new strings.
  final bool gitNeedsReauth;

  /// See [ProjectData.platforms].
  final List<AppPlatform> platforms;

  factory ProjectSummary.fromJson(final Map<String, dynamic> j) =>
      ProjectSummary(
        id: j['id'] as int,
        name: (j['name'] ?? '') as String,
        workspace: (j['workspace'] ?? '') as String,
        gitNeedsReauth: (j['git_needs_reauth'] ?? false) as bool,
        platforms: platformsFromJson(j['platforms']),
        flavors: ((j['flavors'] ?? const <dynamic>[]) as List)
            .map(
              (final e) => FlavorSummary.fromJson(e as Map<String, dynamic>),
            )
            .toList(),
      );
}

class FlavorSummary {
  FlavorSummary({
    required this.name,
    required this.baseLanguage,
    required this.languages,
    this.id,
  });

  /// Null on a backend older than the one that lists flavor ids.
  final int? id;
  final String name;
  final String? baseLanguage;
  final List<String> languages;

  factory FlavorSummary.fromJson(final Map<String, dynamic> j) => FlavorSummary(
        id: j['id'] as int?,
        name: (j['name'] ?? '') as String,
        baseLanguage: j['base_language'] as String?,
        languages: ((j['languages'] ?? const <dynamic>[]) as List)
            .map((final e) => e as String)
            .toList(),
      );
}

// --------------------------------------------------------------------------- //
// Client
// --------------------------------------------------------------------------- //

/// Seconds one request may take before the CLI gives up.
const String kTimeoutEnvVar = 'FL_HTTP_TIMEOUT';

/// Uploads larger than this many bytes are sent gzipped.
const int kPackUploadOver = 512 * 1024;

class ManagementClient {
  ManagementClient({
    required this.baseUrl,
    required this.token,
    final http.Client? httpClient,
    this.maxRetries = 3,
    this.clientName = 'fl',
    final Duration? requestTimeout,
    this.reuseProjectReads = false,
  })  : _http = httpClient ?? _defaultHttpClient(),
        requestTimeout = requestTimeout ?? _timeoutFromEnvironment();

  final String baseUrl;
  final String token;
  final int maxRetries;
  final http.Client _http;

  /// `fl` or `fl_mcp`: who the service is told is calling.
  final String clientName;

  /// Narrows every fetched project to the platforms this repository holds.
  ({List<AppPlatform> platforms, String? problem}) Function(
      List<AppPlatform> projectPlatforms)? repoPlatforms;

  /// Narrows every fetched project to the languages this repository ships.
  Set<String>? Function(ProjectData project, FlavorData flavor)? repoLocales;

  /// Sent on every request so the service knows which version runs where and
  /// can answer with the one to update to.
  Map<String, String> get _identity {
    final String dart = Platform.version.split(' ').first;
    final String by = startedBy ??= runBy();
    return <String, String>{
      'X-FL-Client': '$clientName/$kCliVersion',
      // pub or npm: the service answers with the command that updates this copy.
      'X-FL-Install': installedByNpm() ? 'npm' : 'pub',
      'User-Agent': '$clientName/$kCliVersion (dart $dart; '
          '${Platform.operatingSystem}${by.isEmpty ? '' : '; via $by'})',
    };
  }

  /// What started this client (see `run_by.dart`). The MCP server sets it to
  /// the agent that connected; `fl` reads its environment.
  String? startedBy;

  /// How long one request may take, connection to last byte.
  ///
  /// The service cuts a request at 120s, so past this nothing is coming. With
  /// no limit a stalled connection held a CI job until the pipeline's own
  /// timeout killed it, an hour later and with nothing in the log.
  final Duration requestTimeout;

  static const Duration _defaultRequestTimeout = Duration(seconds: 150);

  static Duration _timeoutFromEnvironment() {
    final int? secs = int.tryParse(Platform.environment[kTimeoutEnvVar] ?? '');
    return secs != null && secs > 0
        ? Duration(seconds: secs)
        : _defaultRequestTimeout;
  }

  /// dart:io ignores `HTTPS_PROXY` and `NO_PROXY` unless told to read them,
  /// and a build agent on a company network reaches nothing without them.
  static http.Client _defaultHttpClient() => IOClient(HttpClient()
    ..findProxy = HttpClient.findProxyFromEnvironment
    ..connectionTimeout = const Duration(seconds: 20));

  /// Send [req] and read the whole answer within [requestTimeout].
  ///
  /// A timeout is not retried: the service had longer than it ever takes, and
  /// a write that timed out may have landed.
  Future<http.Response> _exchange(
    final http.BaseRequest req,
    final String label,
  ) async {
    req.headers.addAll(_identity);
    if (req.method != 'GET') _lastProject = null;
    try {
      final http.Response res = await _http
          .send(req)
          .then(http.Response.fromStream)
          .timeout(requestTimeout);
      UpdateNotice.read(res.headers);
      return res;
    } on TimeoutException {
      throw ManagementException(
        'No answer from $baseUrl after ${requestTimeout.inSeconds}s '
        '($label). The service or the network between is not responding; '
        'nothing was retried. \$$kTimeoutEnvVar sets the limit in seconds.',
      );
    }
  }

  void close() => _http.close();

  Map<String, String> get _headers => <String, String>{
        'Authorization': 'Bearer $token',
        'Content-Type': 'application/json',
        'Accept': 'application/json',
      };

  Uri _uri(final String path) => Uri.parse('$baseUrl$path');

  /// List the projects (with flavors + locales) this token/user can access.
  Future<List<ProjectSummary>> listProjects() async {
    final http.Response res = await _send('GET', '/api/projects/');
    final List<dynamic> raw =
        (_json(res)['projects'] ?? const <dynamic>[]) as List<dynamic>;
    return raw
        .map(
          (final dynamic e) =>
              ProjectSummary.fromJson(e as Map<String, dynamic>),
        )
        .toList();
  }

  /// Create a project with [baseLanguage], [languages] and its Default
  /// flavor: `{project_id, flavor_id, platforms, languages}`. A token creates
  /// it in its own workspace and needs the projects:create scope. A service
  /// that answers without `languages` did not add them.
  Future<Map<String, dynamic>> createProject(
    final String name, {
    required final String baseLanguage,
    required final List<AppPlatform> platforms,
    final List<String> languages = const <String>[],
  }) async =>
      // Not retried: a retry after an answer lost on the way makes a second
      // project.
      _json(await _send('POST', '/api/projects/create/',
          retry: false,
          body: <String, dynamic>{
            'name': name,
            'base_language': baseLanguage,
            'platforms': platformWires(platforms),
            if (languages.isNotEmpty) 'languages': languages,
          }));

  /// One command reads the project several times (resolve, diff, import),
  /// and on a large project each read is tens of kilobytes. With this on, a
  /// read is reused for a few seconds and forgotten on any write. Off for a
  /// long-lived client (the MCP server): its next call must see the service
  /// as it is now.
  final bool reuseProjectReads;
  static const Duration projectReuse = Duration(seconds: 5);
  ({String path, DateTime at, http.Response res})? _lastProject;

  /// The project. With [keys], only the rows of those keys come back, which
  /// is what a command on one key needs of a project of 100,000 rows. A key
  /// some flavor does not hold under that exact name (a stem, a typo) gets
  /// the whole project, so the lookup and its "did you mean" work as before.
  Future<ProjectData> getProject(final int projectId,
      {final List<String>? keys}) async {
    if (keys != null && keys.isNotEmpty) {
      final String query = keys
          .map((final String k) => 'key=${Uri.encodeQueryComponent(k)}')
          .join('&');
      final ProjectData some =
          await _readProject('/api/projects/$projectId/?$query');
      final bool held = some.flavors.every((final FlavorData f) =>
          f.languages.isEmpty ||
          keys.every((final String k) => f.languages.any(
              (final LanguageData l) => l.translations
                  .any((final TranslationEntry t) => t.key == k))));
      if (held) return some;
    }
    return _readProject('/api/projects/$projectId/');
  }

  Future<ProjectData> _readProject(final String path) async {
    final ({String path, DateTime at, http.Response res})? last = _lastProject;
    final http.Response res;
    if (reuseProjectReads &&
        last != null &&
        last.path == path &&
        DateTime.now().difference(last.at) < projectReuse) {
      res = last.res;
    } else {
      res = await _send('GET', path);
      _lastProject = (path: path, at: DateTime.now(), res: res);
    }
    final ProjectData project = ProjectData.fromJson(_json(res));
    final narrow = repoPlatforms;
    if (narrow != null) {
      final ({List<AppPlatform> platforms, String? problem}) r =
          narrow(project.platforms);
      project
        ..repoPlatforms = r.platforms
        ..repoProblem = r.problem;
    }
    final locales = repoLocales;
    if (locales != null) {
      project.repoLocales = (final FlavorData f) => locales(project, f);
    }
    return project;
  }

  /// Add a translation key with its base value. Idempotent server-side.
  ///
  /// Optional [placeholders] (`{name: {type, format?}}`), [isPlaceholdersEnabled]
  /// and [description] carry ARB `@key` metadata through to the backend. When the
  /// caller omits [placeholders] the backend auto-detects `{name}` tokens, so the
  /// fields are only sent when explicitly provided/non-empty (never clobber).
  Future<void> addKey(
    final int projectId,
    final String key,
    final String baseValue, {
    final Map<String, dynamic>? placeholders,
    final bool? isPlaceholdersEnabled,
    final String? description,
    final List<String>? platforms,
    final Map<String, int>? maxLength,
  }) async {
    final Map<String, dynamic> body = <String, dynamic>{
      'key': key,
      'base_value': baseValue,
      if (placeholders != null && placeholders.isNotEmpty)
        'placeholders': placeholders,
      if (isPlaceholdersEnabled != null)
        'is_placeholders_enabled': isPlaceholdersEnabled,
      if (description != null && description.isNotEmpty)
        'description': description,
      if (platforms != null) 'platforms': platforms,
      if (maxLength != null) 'max_length': maxLength,
    };
    await _send(
      'POST',
      '/api/projects/$projectId/translation_keys/',
      body: body,
    );
  }

  /// Update a single translation. Only non-null fields are sent (partial update).
  ///
  /// Note that "partial" applies to what is *sent*, not to what is *validated*:
  /// the backend re-validates the whole row, so a row missing a plural case its
  /// locale requires rejects even an update that touches nothing but
  /// `is_checked`. That is why every CLDR category is settable here — without
  /// `many`, a French or Polish plural row cannot be completed, and therefore
  /// cannot be edited at all.
  /// Set `is_checked` on many rows in ONE request.
  ///
  /// The single-row path calls `generate_and_push_arb_files` per call, so
  /// accepting a run's loanword rows one at a time cost a request *and* a full
  /// ARB regeneration each — ~1,400 of both for one `--accept-unchanged` pass.
  /// Returns how many rows the backend actually updated.
  Future<int> bulkCheckTranslations(
    final List<int> ids, {
    final bool isChecked = true,
  }) async {
    if (ids.isEmpty) return 0;
    final http.Response res = await _send(
      'POST',
      '/api/translations/bulk-check/',
      body: <String, dynamic>{
        'translation_ids': ids,
        'is_checked': isChecked,
      },
    );
    final Map<String, dynamic> j = _json(res);
    return (j['updated'] as int?) ?? 0;
  }

  Future<Map<String, dynamic>> updateTranslation(
    final int translationId, {
    final String? value,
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
  }) async {
    final Map<String, dynamic> body = <String, dynamic>{
      if (target != null) 'target': target,
      if (value != null) 'value': value,
      if (isPluralEnabled != null) 'is_plural_enabled': isPluralEnabled,
      if (zeroCase != null) 'zero_case': zeroCase,
      if (singularCase != null) 'singular_case': singularCase,
      // `singular_case` is CLDR `one` and `plural_case` is CLDR `other`; the
      // three below keep their CLDR names because there is no older alias to
      // stay compatible with. `many_case` is confirmed by the backend's own
      // validation message; `few_case` and `two_case` follow its naming.
      if (twoCase != null) 'two_case': twoCase,
      if (fewCase != null) 'few_case': fewCase,
      if (manyCase != null) 'many_case': manyCase,
      if (pluralCase != null) 'plural_case': pluralCase,
      if (pluralParam != null) 'plural_param': pluralParam,
      if (isPlaceholdersEnabled != null)
        'is_placeholders_enabled': isPlaceholdersEnabled,
      if (placeholders != null) 'placeholders': placeholders,
      // An empty one is dropped: tool callers send "" for arguments they do not
      // use. Clearing is its own flag.
      if (clearDescription)
        'description': ''
      else if (description != null && description.isNotEmpty)
        'description': description,
      if (isChecked != null) 'is_checked': isChecked,
    };
    final http.Response res = await _send(
        'POST', '/api/update_translation/$translationId/',
        body: body);
    return _json(res);
  }

  /// Delete a single translation (one locale of a key).
  Future<void> deleteTranslation(final int translationId) async {
    await _send('DELETE', '/api/translations/$translationId/delete/');
  }

  /// Delete an entire key (all locales) by name — removes the TranslationKey itself,
  /// not just its translations.
  Future<void> deleteKey(final int projectId, final String key) async {
    await _send(
      'POST',
      '/api/projects/$projectId/translation_keys/delete/',
      body: <String, dynamic>{'key': key},
    );
  }

  /// Add a language to a flavor.
  ///
  /// With [autoTranslate] the backend AI-fills every EXISTING key for the new
  /// locale in one server-side pass. Keys added later are not translated by
  /// themselves; the import that adds them has to ask.
  /// That single call is what replaces walking the key list client-side, so it
  /// is the only sane way to populate a new locale.
  Future<Map<String, dynamic>> addLanguage(
    final int projectId,
    final int flavorId,
    final String languageCode, {
    final bool autoTranslate = false,
  }) async {
    final http.Response res = await _send(
      'POST',
      '/api/add-language/',
      body: <String, dynamic>{
        'project': projectId,
        'flavor': flavorId,
        'languageCode': languageCode,
        'autoTranslate': autoTranslate,
      },
    );
    return _json(res);
  }

  /// Add many locales in ONE request: `{added, results: [{code, status:
  /// added|exists|error, message?}], translation?: {status: queued, job_id,
  /// status_url, pending}}`. Servers before 2026-11-01 answer 404.
  Future<Map<String, dynamic>> addLanguages(
    final int projectId,
    final int flavorId,
    final List<String> languageCodes, {
    final bool autoTranslate = false,
  }) async =>
      _json(await _send(
        'POST',
        '/api/add-languages/',
        body: <String, dynamic>{
          'project': projectId,
          'flavor': flavorId,
          'languageCodes': languageCodes,
          'autoTranslate': autoTranslate,
        },
      ));

  /// Remove a language (and its translations) from a flavor.
  Future<void> deleteLanguage(final int languageId) async {
    await _send('DELETE', '/api/delete-language/$languageId/');
  }

  /// AI-translate and persist a set of translations (uses the batch endpoint,
  /// which — unlike the single endpoint — saves).
  ///
  /// With [target], fills that target's texts from the base language's one.
  Future<BatchTranslateResult> aiBatchTranslate(
    final List<int> ids, {
    final String? target,
  }) async {
    final http.Response res = await _send(
      'POST',
      '/api/ai_batch_translate/',
      body: <String, dynamic>{
        'translation_ids': ids,
        if (target != null) 'target': target,
      },
      // 207 (partial) is an expected, non-fatal outcome.
      acceptStatuses: const <int>{200, 207},
    );
    return BatchTranslateResult.fromJson(_json(res));
  }

  /// Write, for [target], a text that fits its max length from the full
  /// text of each of [keys], in the base language and [locales].
  Future<Map<String, dynamic>> shorten(
    final int projectId, {
    required final List<String> keys,
    required final String target,
    final List<String>? locales,
  }) async {
    try {
      return _json(await _send(
        'POST',
        '/api/projects/$projectId/shorten/',
        body: <String, dynamic>{
          'keys': keys,
          'target': target,
          if (locales != null && locales.isNotEmpty) 'locales': locales,
        },
      ));
    } on ApiException catch (e) {
      if (!e.isNotFound) rethrow;
      throw ManagementException(
          'The service has no shorten action yet. Nothing was changed.');
    }
  }

  /// One String Catalog of a flavor, as the backend renders it.
  ///
  /// Returned as the raw body on purpose: the backend writes the file in
  /// Xcode's own formatting so a build does not rewrite it, and re-encoding
  /// here would undo that. [table] is `Localizable` or `InfoPlist`.
  Future<String> downloadCatalog(
    final int projectId,
    final int flavorId, {
    final String table = 'Localizable',
  }) async {
    final http.Response res = await _send(
      'GET',
      '/api/project/$projectId/export/?flavor_id=$flavorId&format=xcstrings'
          '&table=$table',
    );
    return utf8.decode(res.bodyBytes);
  }

  /// One Angular translation file (`messages.<locale>.arb`) of a flavor, as
  /// the backend renders it: `@@locale` and the messages, nothing else.
  Future<String> downloadAngular(
    final int projectId,
    final int flavorId,
    final String languageCode,
  ) async {
    final http.Response res = await _send(
      'GET',
      '/api/project/$projectId/export/?flavor_id=$flavorId&format=angular'
          '&language_code=${Uri.encodeQueryComponent(languageCode)}',
    );
    return utf8.decode(res.bodyBytes);
  }

  /// One language as ngx-translate's `<code>.json`; [nested] asks for keys in
  /// objects instead of dotted.
  Future<String> downloadNgx(
    final int projectId,
    final int flavorId,
    final String languageCode, {
    final bool nested = false,
  }) async {
    final http.Response res = await _send(
      'GET',
      '/api/project/$projectId/export/?flavor_id=$flavorId&format=ngx'
          '&language_code=${Uri.encodeQueryComponent(languageCode)}'
          '${nested ? '&layout=nested' : ''}',
    );
    return utf8.decode(res.bodyBytes);
  }

  /// Bulk-create keys by importing a whole ARB file in ONE request (instead of
  /// N per-key adds). [arbContent] is the raw ARB JSON; [languageCode] is the
  /// locale the file represents (usually the base language). By default the keys
  /// are applied across all languages so translations can be batch-filled after.
  ///
  /// A String Catalog goes through the same endpoint with [languageCode] null:
  /// the file names its own source language and carries every locale.
  Future<Map<String, dynamic>> importArb(
    final int projectId,
    final int flavorId,
    final String? languageCode,
    final String arbContent, {
    final bool overwriteExisting = false,
    final bool applyToAllLanguages = true,
    final bool autoTranslate = false,
    final bool translateAsync = false,
    final bool prune = false,
    final bool languageConfirmed = false,
    final String? fileName,
    final AppPlatform? platform,
  }) async {
    final Uri uri = _uri('/api/project/$projectId/import-arb/');
    const String path = '/api/project/.../import-arb/';

    int attempt = 0;
    while (true) {
      attempt++;
      http.Response res;
      try {
        final http.MultipartRequest req = http.MultipartRequest('POST', uri)
          ..headers['Authorization'] = 'Bearer $token'
          ..fields['flavor_id'] = flavorId.toString()
          ..fields['apply_to_all_languages'] = applyToAllLanguages.toString()
          ..fields['apply_to_all_flavors'] = 'false'
          ..fields['overwrite_existing'] = overwriteExisting.toString()
          // Server-side fill, so importing and translating are ONE round trip
          // and the client never has to rediscover which rows it just made.
          ..fields['auto_translate'] = autoTranslate.toString()
          // Queued on the server instead of filled inside this request, which
          // the gateway cut at 120s while the import had in fact landed.
          ..fields['translate_async'] = translateAsync.toString()
          ..files.add(_upload(
            arbContent,
            fileName ??
                (languageCode == null
                    ? 'Localizable.xcstrings'
                    : 'app_${arbSuffix(languageCode)}.arb'),
          ));
        if (languageCode != null) {
          req.fields['selected_language_code'] = languageCode;
        }
        // The service deletes only the keys this platform ships and takes
        // the platform off a key other platforms ship too; one that predates
        // keys per platform ignores the field and answers without `pruned`.
        if (prune) req.fields['prune'] = 'true';
        // The service refuses a source file that reads as another language
        // until the caller says the language is right.
        if (languageConfirmed) req.fields['language_confirmed'] = 'true';
        // Whose keys a file of plain strings brings: nothing in it says.
        if (platform != null) req.fields['platform'] = platform.wire;
        res = await _exchange(req, 'POST $path');
      } on ManagementException {
        rethrow;
      } catch (e) {
        if (attempt <= maxRetries) {
          await _backoff(attempt);
          continue;
        }
        throw ManagementException('Network error calling POST $path: $e');
      }

      // 200 = imported+pushed; 207 = imported but git push failed (still OK).
      if (res.statusCode == 200 || res.statusCode == 207) return _json(res);
      if ((res.statusCode == 429 || res.statusCode >= 500) &&
          attempt <= maxRetries) {
        await _backoff(attempt, retryAfter: res.headers['retry-after']);
        continue;
      }
      throw _errorFor('POST', path, res);
    }
  }

  /// A queued translation job: `{state: queued|running|done|failed|cancelled,
  /// progress?: {done, total}, results?: {...}, error?}`.
  Future<Map<String, dynamic>> translationJob(final String statusUrl) async =>
      _json(await _send('GET', statusUrl));

  /// Queue what a stopped job left as a new job: `{status: queued, job_id,
  /// status_url, pending}` (202), `{status: done, pending: 0}` when nothing
  /// is left, or, 409, the job that already took it over (`job_id`,
  /// `status_url`) or a job still running (neither).
  Future<Map<String, dynamic>> resumeTranslationJob(
          final String resumeUrl) async =>
      _json(await _send('POST', resumeUrl,
          retry: false, acceptStatuses: const <int>{200, 202, 409}));

  // ------------------------------------------------------------------------- //
  // Glossary, language styles, never-translate keys
  // ------------------------------------------------------------------------- //

  /// The project glossary: `{terms: [{id, term, do_not_translate,
  /// case_sensitive, translations, note, string_count}], count}`.
  Future<Map<String, dynamic>> listGlossary(final int projectId) async =>
      _json(await _send('GET', '/api/projects/$projectId/glossary/'));

  /// Create or update terms in ONE request, matched by term (case-insensitive).
  /// Returns `{created: [...], updated: [...]}`.
  Future<Map<String, dynamic>> upsertGlossary(
    final int projectId,
    final List<Map<String, dynamic>> terms,
  ) async =>
      _json(await _send(
        'POST',
        '/api/projects/$projectId/glossary/',
        body: <String, dynamic>{'terms': terms},
      ));

  Future<Map<String, dynamic>> updateGlossaryTerm(
    final int projectId,
    final int termId,
    final Map<String, dynamic> fields,
  ) async =>
      _json(await _send(
        'PATCH',
        '/api/projects/$projectId/glossary/$termId/',
        body: fields,
      ));

  Future<void> deleteGlossaryTerm(final int projectId, final int termId) async {
    await _send('DELETE', '/api/projects/$projectId/glossary/$termId/');
  }

  /// Terms worth adding (project name, recurring names, acronyms); nothing saved.
  Future<List<Map<String, dynamic>>> glossarySuggestions(
    final int projectId,
  ) async {
    final Map<String, dynamic> j = _json(
      await _send('GET', '/api/projects/$projectId/glossary/suggestions/'),
    );
    return ((j['suggestions'] ?? const <dynamic>[]) as List<dynamic>)
        .cast<Map<String, dynamic>>();
  }

  /// `{styles: [...], languages: [{code, formality, instructions,
  /// inherited_from}], project_instructions, formality_choices}`.
  Future<Map<String, dynamic>> listLanguageStyles(final int projectId) async =>
      _json(await _send('GET', '/api/projects/$projectId/language-styles/'));

  Future<Map<String, dynamic>> setLanguageStyle(
    final int projectId,
    final String code, {
    final String formality = '',
    final String instructions = '',
  }) async =>
      _json(await _send(
        'PUT',
        '/api/projects/$projectId/language-styles/',
        body: <String, dynamic>{
          'code': code,
          'formality': formality,
          'instructions': instructions,
        },
      ));

  /// What the translator is told for every language; empty removes it.
  Future<String> setProjectInstructions(
    final int projectId,
    final String instructions,
  ) async {
    final Map<String, dynamic> j = _json(await _send(
      'PUT',
      '/api/projects/$projectId/language-styles/',
      body: <String, dynamic>{'project_instructions': instructions},
    ));
    return (j['project_instructions'] ?? '') as String;
  }

  Future<void> deleteLanguageStyle(
      final int projectId, final String code) async {
    await _send(
      'DELETE',
      '/api/projects/$projectId/language-styles/${Uri.encodeComponent(code)}/',
    );
  }

  /// Mark keys as never translated (every locale keeps the base text), or
  /// unmark them. Returns `{updated, do_not_translate, values_copied}`.
  Future<Map<String, dynamic>> setDoNotTranslate(
    final int projectId,
    final List<String> keys, {
    final bool doNotTranslate = true,
  }) async =>
      _json(await _send(
        'POST',
        '/api/projects/$projectId/translation_keys/do-not-translate/',
        body: <String, dynamic>{
          'keys': keys,
          'do_not_translate': doNotTranslate,
        },
      ));

  // ------------------------------------------------------------------------- //
  // HTTP plumbing: retries + error mapping
  // ------------------------------------------------------------------------- //

  Future<http.Response> _send(
    final String method,
    final String path, {
    final Object? body,
    final Set<int> acceptStatuses = const <int>{200, 201, 204},
    final bool retry = true,
  }) async {
    final Uri uri = _uri(path);
    final String? encoded = body == null ? null : jsonEncode(body);

    int attempt = 0;
    while (true) {
      attempt++;
      http.Response res;
      try {
        final http.Request req = http.Request(method, uri)
          ..headers.addAll(_headers);
        if (encoded != null) req.body = encoded;
        res = await _exchange(req, '$method $path');
      } on ManagementException {
        rethrow;
      } catch (e) {
        if (retry && attempt <= maxRetries) {
          await _backoff(attempt);
          continue;
        }
        throw ManagementException('Network error calling $method $path: $e');
      }

      if (acceptStatuses.contains(res.statusCode)) return res;

      // Retry transient failures.
      if (retry &&
          (res.statusCode == 429 || res.statusCode >= 500) &&
          attempt <= maxRetries) {
        await _backoff(attempt, retryAfter: res.headers['retry-after']);
        continue;
      }

      throw _errorFor(method, path, res);
    }
  }

  /// [content] as the `arb_file` of an import. A large file goes gzipped
  /// under `<name>.gz`: the service's gateway takes 1 MB per request, and a
  /// String Catalog of a few thousand keys is larger than that as text.
  static http.MultipartFile _upload(final String content, final String name) {
    final List<int> raw = utf8.encode(content);
    if (raw.length <= kPackUploadOver) {
      return http.MultipartFile.fromString('arb_file', content, filename: name);
    }
    return http.MultipartFile.fromBytes('arb_file', gzip.encode(raw),
        filename: '$name.gz');
  }

  ApiException _errorFor(
      final String method, final String path, final http.Response res) {
    if (res.statusCode == 413) {
      return ApiException(
        413,
        'The file is too large for one request to the service, even packed '
        '(about 1 MB on the wire). Import it in parts, or write to '
        'support@flutterlocalisation.com to have the limit raised.',
      );
    }
    Map<String, dynamic>? parsed;
    String message;
    try {
      parsed = jsonDecode(res.body) as Map<String, dynamic>;
      // `error` is in the list because some endpoints use it and dropping it
      // left the caller with "POST /api/... failed" while the server had said
      // exactly what was wrong.
      message = (parsed['message'] ??
              parsed['detail'] ??
              parsed['error'] ??
              res.reasonPhrase ??
              '')
          .toString();
    } catch (_) {
      message = res.reasonPhrase ?? 'Request failed';
    }
    if (message.isEmpty) message = '$method $path failed';
    return ApiException(res.statusCode, message, body: parsed);
  }

  Map<String, dynamic> _json(final http.Response res) {
    if (res.body.isEmpty) return const <String, dynamic>{};
    final Object? decoded;
    try {
      decoded = jsonDecode(res.body);
    } on FormatException {
      // A proxy's block page or a captive portal answers 200 with HTML.
      throw ManagementException(
        '${res.request?.url ?? baseUrl} answered HTTP ${res.statusCode} with '
        '${res.headers['content-type'] ?? 'a body'} that is not JSON. '
        'Something between this machine and the API (a proxy, a login page) '
        'answered in its place.',
      );
    }
    if (decoded is Map<String, dynamic>) return decoded;
    return <String, dynamic>{'data': decoded};
  }

  /// The longest we will sit on a `Retry-After` before giving up and telling
  /// the caller what is actually happening.
  ///
  /// DRF sends `Retry-After` with the *full* remaining throttle window, which
  /// for a drained daily cap can be 45+ minutes. Honouring that verbatim — as
  /// this used to — makes every command look like it hung: no output, no exit,
  /// nothing to distinguish "rate-limited for 45 minutes" from "the server
  /// stopped responding". A caller that knows it is throttled can retry later;
  /// a caller staring at a dead terminal cannot.
  static const Duration _maxRetryAfterWait = Duration(seconds: 90);

  Future<void> _backoff(final int attempt, {final String? retryAfter}) async {
    if (retryAfter != null) {
      final int? secs = int.tryParse(retryAfter);
      if (secs != null) {
        final Duration wait = Duration(seconds: secs);
        if (wait > _maxRetryAfterWait) {
          throw ManagementException(
            'Rate limited for another ${secs}s (${(secs / 60).ceil()} min) — '
            'not waiting it out.\n'
            'The daily request cap is spent. Re-run this command after that '
            'window, and prefer one bulk call (`fl import`, '
            '`fl languages add --auto-translate`) over looping single-key '
            'commands, which is what exhausts the cap.',
          );
        }
        stderr.writeln('Rate limited; retrying in ${secs}s…');
        await Future<void>.delayed(wait);
        return;
      }
    }
    // Exponential backoff: 0.4s, 0.8s, 1.6s ...
    await Future<void>.delayed(Duration(milliseconds: 200 * (1 << attempt)));
  }
}
