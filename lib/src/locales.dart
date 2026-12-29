/// Locale identity for the CLI: the same canonical BCP-47 rules the backend
/// applies in `localization/locales.py`.
///
/// Both ends have to agree on the spelling or the client and the server end up
/// holding different rows for one locale. The CLI's own failure was narrower
/// but just as real: locale codes arrived here as whatever the user typed, so
/// `fl languages add pt_br` compared `pt_br` against the project's `pt-BR`,
/// found no match, and asked the API to create a locale that already existed.
library;

/// language[-Script][-REGION] — `pt`, `pt-BR`, `zh-Hant`, `es-419`.
final RegExp _codePattern = RegExp(
  r'^([A-Za-z]{2,3})(?:[-_]([A-Za-z]{4}))?(?:[-_]([A-Za-z]{2}|\d{3}))?$',
);

/// Thrown when a string cannot be read as a locale code.
class InvalidLocaleCode implements Exception {
  InvalidLocaleCode(this.code);

  final String code;

  @override
  String toString() => 'InvalidLocaleCode: "$code" is not a locale code. '
      "Expected forms: 'fr', 'pt-BR', 'zh-Hant', 'es-419'.";
}

/// Normalise any accepted spelling to canonical BCP-47.
///
/// `pt_br` / `PT-BR` / `pt-br` -> `pt-BR`, `zh_hant` -> `zh-Hant`.
String canonicalize(final String code) {
  final RegExpMatch? match = _codePattern.firstMatch(code.trim());
  if (match == null) throw InvalidLocaleCode(code);

  final StringBuffer out = StringBuffer(match.group(1)!.toLowerCase());
  final String? script = match.group(2);
  if (script != null) {
    out
      ..write('-')
      ..write(script[0].toUpperCase())
      ..write(script.substring(1).toLowerCase());
  }
  final String? region = match.group(3);
  if (region != null) {
    out
      ..write('-')
      ..write(int.tryParse(region) != null ? region : region.toUpperCase());
  }
  return out.toString();
}

/// Canonical form, or the input untouched when it is not a locale code.
///
/// Used on paths that must not fail on junk: rejecting it is the API's job,
/// and its error message names the field, which a client-side throw would not.
String canonicalizeOrKeep(final String code) {
  try {
    return canonicalize(code);
  } on InvalidLocaleCode {
    return code;
  }
}

/// Split locale arguments that arrived glued together.
///
/// `fl languages add "fr de es"` and `fl languages add fr,de,es` both reach
/// the command as one argument. Sent as-is the backend echoes the whole
/// string back as "not a valid locale code", which hides the actual cause.
List<String> splitLocaleArgs(final Iterable<String> args) => args
    .expand((final String a) => a.split(RegExp(r'[\s,]+')))
    .where((final String a) => a.isNotEmpty)
    .toList();

/// Filename suffix `gen_l10n` expects: `pt-BR` -> `pt_BR`, for `app_pt_BR.arb`.
///
/// Hyphens are what BCP-47 uses and underscores are what the Dart tooling
/// reads; a file named `app_pt-BR.arb` is not picked up by `gen_l10n` at all.
String arbSuffix(final String code) =>
    canonicalizeOrKeep(code).replaceAll('-', '_');

/// The locale an ARB file says it holds: `@@locale` inside it, else the
/// suffix of its name (`app_en.arb` -> `en`, `app_pt_BR.arb` -> `pt-BR`).
///
/// The name only counts when the suffix is spelled the way `gen_l10n` reads
/// it (`pt_BR`, not `pt_br`), which keeps most ordinary words out.
({String code, String source})? inferArbLocale(
  final Object? parsed,
  final String? fileName,
) {
  final Object? declared = parsed is Map ? parsed['@@locale'] : null;
  if (declared is String) {
    try {
      return (code: canonicalize(declared), source: '@@locale');
    } on InvalidLocaleCode {
      // Fall through to the name.
    }
  }
  if (fileName == null || !fileName.endsWith('.arb')) return null;
  final List<String> parts =
      fileName.substring(0, fileName.length - 4).split('_');
  for (int i = parts.length > 3 ? parts.length - 3 : 0; i < parts.length; i++) {
    final String suffix = parts.sublist(i).join('_');
    try {
      final String code = canonicalize(suffix);
      if (arbSuffix(code) == suffix) {
        return (code: code, source: 'the file name');
      }
    } on InvalidLocaleCode {
      continue;
    }
  }
  return null;
}

/// The ARB of [code] beside the base language's [templateName]: same
/// prefix, the other locale's suffix (`app_de.arb` -> `app_en.arb`).
String siblingArbName(
  final String templateName,
  final String baseCode,
  final String code,
) {
  final String baseTail = '${arbSuffix(baseCode)}.arb';
  final String prefix = templateName.endsWith(baseTail)
      ? templateName.substring(0, templateName.length - baseTail.length)
      : 'app_';
  return '$prefix${arbSuffix(code)}.arb';
}

/// The language subtag: `en` for `en-GB`, `pt` for `pt_BR`.
String languageOf(final String code) =>
    canonicalizeOrKeep(code).split('-').first.toLowerCase();

/// True when [code] is a regional or script variant of the language [baseCode]
/// is written in (`en-GB` and `en-US` for an `en` base, `fr-CA` for `fr-FR`).
///
/// A variant that reads the same as the base is usually right, not
/// untranslated: most English strings are already valid British English.
bool isVariantOf(final String code, final String baseCode) =>
    canonicalizeOrKeep(code) != canonicalizeOrKeep(baseCode) &&
    languageOf(code) == languageOf(baseCode);

final RegExp _simplePlaceholder = RegExp(r'\{\s*[A-Za-z_][A-Za-z0-9_]*\s*\}');
final RegExp _letter = RegExp(r'\p{L}', unicode: true);

/// False for a value that has nothing to translate: only placeholders,
/// digits, symbols or punctuation (`{count}`, `{a} / {b}`, `100%`).
bool hasTranslatableText(final String value) =>
    _letter.hasMatch(value.replaceAll(_simplePlaceholder, ''));

/// Old or alternative language subtags and the one in use: `no` and `nb` are
/// one language, Norwegian Bokmål, which Flutter, iOS and Android read as
/// `nb`.
const Map<String, String> kLanguageAliases = <String, String>{
  'no': 'nb',
  'iw': 'he',
  'in': 'id',
  'ji': 'yi',
  'tl': 'fil',
};

/// A Chinese region and the script it writes. A new language takes the
/// script: Flutter's `zh_Hant` and iOS's `zh-Hant` serve Taiwan and Hong
/// Kong alike.
const Map<String, String> kImpliedScripts = <String, String>{
  'zh-TW': 'zh-Hant',
  'zh-HK': 'zh-Hant',
  'zh-MO': 'zh-Hant',
  'zh-CN': 'zh-Hans',
  'zh-SG': 'zh-Hans',
};

/// [canonicalize], with an alias language subtag replaced: `no` -> `nb`,
/// `no-NO` -> `nb-NO`, `iw` -> `he`. Junk comes back untouched.
String canonicalLanguage(final String code) {
  final String c = canonicalizeOrKeep(code);
  final List<String> parts = c.split('-');
  final String? to = kLanguageAliases[parts.first];
  if (to == null) return c;
  return <String>[to, ...parts.skip(1)].join('-');
}

/// The code a language typed on the command line is added under:
/// [canonicalLanguage], and a Chinese region as its script.
String languageToAdd(final String code) {
  final String c = canonicalLanguage(code);
  return kImpliedScripts[c] ?? c;
}

/// One line when [typed] is added under another code, else null.
String? aliasNote(final String typed) {
  final String to = languageToAdd(typed);
  if (to == canonicalizeOrKeep(typed)) return null;
  return '${canonicalizeOrKeep(typed)} is added as $to, the code Flutter, '
      'iOS and Android read for it.';
}

/// The code among [available] that names the language [code] names: the
/// same spelling first, else an alias (`nb` for `no`). Null when none does.
String? projectSpelling(final String code, final Iterable<String> available) {
  final String c = canonicalizeOrKeep(code);
  for (final String a in available) {
    if (canonicalizeOrKeep(a) == c) return a;
  }
  final String wanted = canonicalLanguage(code);
  for (final String a in available) {
    if (canonicalLanguage(a) == wanted) return a;
  }
  return null;
}

/// The languages [codes] holds in two spellings (`no` and `nb`), each group
/// in the order of [codes]. A region and its script (`zh-TW`, `zh-Hant`)
/// can be meant as two languages and are not counted.
List<List<String>> mixedAliases(final Iterable<String> codes) {
  final Map<String, List<String>> by = <String, List<String>>{};
  for (final String c in codes) {
    by.putIfAbsent(canonicalLanguage(c), () => <String>[]).add(c);
  }
  return <List<String>>[
    for (final List<String> g in by.values)
      if (g.length > 1) g,
  ];
}

/// What to say about the language codes of a project: two spellings of one
/// language, or an alias where the platforms read another code. Files are
/// never renamed for it; the warning says what to do.
List<String> aliasWarnings(final Iterable<String> codes) {
  final List<List<String>> mixed = mixedAliases(codes);
  final Set<String> inMixed = <String>{for (final g in mixed) ...g};
  return <String>[
    for (final List<String> g in mixed)
      '${g.join(' and ')} are one language under two codes, each with its '
          'own strings. Flutter, iOS and Android read '
          '${canonicalLanguage(g.first)}: keep that one and remove the other '
          '(`fl languages remove <code>`) once its strings are in it.',
    for (final String c in codes)
      if (!inMixed.contains(c) && canonicalLanguage(c) != canonicalizeOrKeep(c))
        '$c is an old code for ${canonicalLanguage(c)}, the one Flutter, iOS '
            'and Android read. Its files keep the name $c; to move to '
            '${canonicalLanguage(c)}, add it, copy the strings over and '
            'remove $c.',
  ];
}

/// The `_`-joined tag the file of [code] is named with: its own, unless a
/// file only exists under an old spelling of the language (`app_no.arb`
/// for `nb`), which keeps working and keeps its name.
String fileTagFor(final String code, final bool Function(String tag) exists) {
  final String own = canonicalizeOrKeep(code).replaceAll('-', '_');
  if (exists(own)) return own;
  final List<String> parts = canonicalizeOrKeep(code).split('-');
  for (final MapEntry<String, String> a in kLanguageAliases.entries) {
    if (a.value != parts.first) continue;
    final String old = <String>[a.key, ...parts.skip(1)].join('_');
    if (exists(old)) return old;
  }
  return own;
}

/// Languages that address the reader formally or informally (Sie or du), so a
/// translation with no style set has to pick one.
const Set<String> _formalOrInformal = <String>{
  ...<String>['cs', 'de', 'el', 'es', 'fr', 'hi', 'hu', 'id', 'it', 'ja', 'ko'],
  ...<String>['nl', 'pl', 'pt', 'ro', 'ru', 'sk', 'th', 'tr', 'uk', 'vi', 'zh'],
};

/// Whether [code] is written differently to a friend and to a customer.
bool choosesAddress(final String code) =>
    _formalOrInformal.contains(code.split('-').first);
