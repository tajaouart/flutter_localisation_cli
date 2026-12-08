/// ICU MessageFormat, read far enough to check a translation against its
/// source: the arguments, the plurals and selects with their cases, `#`, and
/// text quoted with apostrophes.
///
/// Apostrophes follow ICU's default (DOUBLE_OPTIONAL): `''` is one
/// apostrophe, a single one starts quoted text only before `{`, `}`, `|` or,
/// inside a plural, `#`, and is a plain apostrophe anywhere else (`l'essai`).
library;

sealed class IcuNode {
  const IcuNode();
}

class IcuText extends IcuNode {
  const IcuText(this.text);
  final String text;
}

/// `{name}`, or `{name, number, ...}` and the other formatted arguments.
class IcuArgument extends IcuNode {
  const IcuArgument(this.name, {this.format});
  final String name;
  final String? format;
}

/// `#` inside a plural: the number.
class IcuPound extends IcuNode {
  const IcuPound();
}

/// `{name, plural|select|selectordinal, case{...} ...}`.
class IcuChoice extends IcuNode {
  const IcuChoice(this.name, this.kind, this.cases, {this.offset = 0});
  final String name;
  final String kind;
  final Map<String, List<IcuNode>> cases;
  final int offset;
}

class IcuSyntaxError implements Exception {
  IcuSyntaxError(this.message, this.offset);
  final String message;
  final int offset;

  @override
  String toString() => '$message (at character ${offset + 1})';
}

const Set<String> kIcuChoiceKinds = <String>{
  'plural',
  'select',
  'selectordinal',
};

const Set<String> _pluralKeywords = <String>{
  'zero',
  'one',
  'two',
  'few',
  'many',
  'other',
};

final RegExp _space = RegExp(r'\s');
final RegExp _nameChar = RegExp(r'[A-Za-z0-9_]');

/// Parses [message]; throws [IcuSyntaxError].
List<IcuNode> parseIcu(final String message) {
  final _Parser p = _Parser(message);
  final List<IcuNode> nodes = p.message(0);
  if (p.i < message.length) {
    throw IcuSyntaxError('a } closes nothing', p.i);
  }
  return nodes;
}

class _Parser {
  _Parser(this.s);
  final String s;
  int i = 0;

  /// Text and arguments up to an unmatched `}` or the end. [plural] is the
  /// depth of plurals around, where `#` is the number.
  List<IcuNode> message(final int plural) {
    final List<IcuNode> out = <IcuNode>[];
    final StringBuffer text = StringBuffer();
    void flush() {
      if (text.isEmpty) return;
      out.add(IcuText(text.toString()));
      text.clear();
    }

    while (i < s.length) {
      final String c = s[i];
      if (c == "'") {
        if (i + 1 < s.length && s[i + 1] == "'") {
          text.write("'");
          i += 2;
          continue;
        }
        final String? next = i + 1 < s.length ? s[i + 1] : null;
        if (next == '{' ||
            next == '}' ||
            next == '|' ||
            (next == '#' && plural > 0)) {
          // Quoted until the next lone apostrophe, or to the end as ICU does.
          i++;
          while (i < s.length) {
            if (s[i] == "'") {
              if (i + 1 < s.length && s[i + 1] == "'") {
                text.write("'");
                i += 2;
                continue;
              }
              i++;
              break;
            }
            text.write(s[i]);
            i++;
          }
          continue;
        }
        text.write(c);
        i++;
      } else if (c == '{') {
        flush();
        out.add(argument(plural));
      } else if (c == '}') {
        break;
      } else if (c == '#' && plural > 0) {
        flush();
        out.add(const IcuPound());
        i++;
      } else {
        text.write(c);
        i++;
      }
    }
    flush();
    return out;
  }

  void skipSpace() {
    while (i < s.length && _space.hasMatch(s[i])) {
      i++;
    }
  }

  String word(final String what) {
    final int start = i;
    while (i < s.length && _nameChar.hasMatch(s[i])) {
      i++;
    }
    if (i == start) {
      throw IcuSyntaxError(
          i < s.length ? '$what expected, found "${s[i]}"' : '$what expected',
          i);
    }
    return s.substring(start, i);
  }

  IcuNode argument(final int plural) {
    final int open = i;
    i++; // {
    skipSpace();
    final String name = word('an argument name');
    skipSpace();
    if (i >= s.length) throw IcuSyntaxError('the { is never closed', open);
    if (s[i] == '}') {
      i++;
      return IcuArgument(name);
    }
    if (s[i] != ',') {
      throw IcuSyntaxError('"," or "}" expected after {$name', i);
    }
    i++;
    skipSpace();
    final String kind = word('an argument type');
    skipSpace();
    if (!kIcuChoiceKinds.contains(kind)) {
      // number, date, time...: the style runs to the matching brace.
      final int start = i;
      int depth = 0;
      while (i < s.length) {
        if (s[i] == "'") {
          final int close = s.indexOf("'", i + 1);
          i = close < 0 ? s.length : close + 1;
          continue;
        }
        if (s[i] == '{') depth++;
        if (s[i] == '}') {
          if (depth == 0) break;
          depth--;
        }
        i++;
      }
      if (i >= s.length) throw IcuSyntaxError('the { is never closed', open);
      final String style = s.substring(start, i).trim();
      i++;
      return IcuArgument(name, format: style.isEmpty ? kind : '$kind$style');
    }
    if (i >= s.length || s[i] != ',') {
      throw IcuSyntaxError('"," expected after {$name, $kind', i);
    }
    i++;
    skipSpace();
    int offset = 0;
    if (kind != 'select' && s.startsWith('offset:', i)) {
      i += 'offset:'.length;
      skipSpace();
      final int start = i;
      while (i < s.length && RegExp(r'\d').hasMatch(s[i])) {
        i++;
      }
      offset = int.tryParse(s.substring(start, i)) ??
          (throw IcuSyntaxError('a number expected after offset:', start));
      skipSpace();
    }
    final Map<String, List<IcuNode>> cases = <String, List<IcuNode>>{};
    while (true) {
      skipSpace();
      if (i >= s.length) throw IcuSyntaxError('the { is never closed', open);
      if (s[i] == '}') {
        i++;
        break;
      }
      final int at = i;
      String key;
      if (s[i] == '=') {
        i++;
        final int start = i;
        while (i < s.length && RegExp(r'\d').hasMatch(s[i])) {
          i++;
        }
        if (i == start) {
          throw IcuSyntaxError('a number expected after =', start);
        }
        key = '=${s.substring(start, i)}';
      } else {
        key = word('a case name');
      }
      if (kind != 'select' &&
          !key.startsWith('=') &&
          !_pluralKeywords.contains(key)) {
        throw IcuSyntaxError(
            '"$key" is not a plural case (zero, one, two, few, many, other '
            'or =N)',
            at);
      }
      if (cases.containsKey(key)) {
        throw IcuSyntaxError('the case "$key" is written twice', at);
      }
      skipSpace();
      if (i >= s.length || s[i] != '{') {
        throw IcuSyntaxError('"{" expected after the case "$key"', i);
      }
      final int caseOpen = i;
      i++;
      cases[key] = message(kind == 'select' ? plural : plural + 1);
      if (i >= s.length) {
        throw IcuSyntaxError('the case "$key" is never closed', caseOpen);
      }
      i++; // }
    }
    if (cases.isEmpty) {
      throw IcuSyntaxError('{$name, $kind} has no case', open);
    }
    if (!cases.containsKey('other')) {
      throw IcuSyntaxError('{$name, $kind} needs an "other" case', open);
    }
    return IcuChoice(name, kind, cases, offset: offset);
  }
}

/// What a message uses: each argument with the ways it is used (`argument`,
/// `plural`, `select`, `selectordinal`), and each select's cases.
class IcuShape {
  IcuShape(final List<IcuNode> nodes) {
    _walk(nodes);
  }

  final Map<String, Set<String>> uses = <String, Set<String>>{};
  final Map<String, Set<String>> selectCases = <String, Set<String>>{};

  Set<String> get names => uses.keys.toSet();

  void _walk(final List<IcuNode> nodes) {
    for (final IcuNode n in nodes) {
      switch (n) {
        case IcuArgument():
          uses.putIfAbsent(n.name, () => <String>{}).add('argument');
        case IcuChoice():
          uses.putIfAbsent(n.name, () => <String>{}).add(n.kind);
          if (n.kind == 'select') {
            selectCases
                .putIfAbsent(n.name, () => <String>{})
                .addAll(n.cases.keys);
          }
          for (final List<IcuNode> c in n.cases.values) {
            _walk(c);
          }
        case IcuText():
        case IcuPound():
      }
    }
  }
}

/// The ways [value], a translation, breaks the arguments of [source]: an
/// argument it lacks or adds, a plural or select it turns into something
/// else, a select case it adds or drops. Null when [source] is not ICU, so
/// there is nothing to compare against; [IcuSyntaxError] when [value] is
/// not ICU. Plural cases are the target language's own and are not compared.
///
/// [known] names arguments the key declares that the source text does not
/// show. [kept] says an argument is there in another spelling (`%@` for an
/// iOS argument), and [label] how to name a missing one.
List<String>? icuProblems(
  final String source,
  final String value, {
  final Set<String> known = const <String>{},
  final bool Function(String name)? kept,
  final String Function(String name)? label,
  final bool checkAdded = true,
}) {
  final IcuShape from;
  try {
    from = IcuShape(parseIcu(source));
  } on IcuSyntaxError {
    return null;
  }
  final IcuShape to = IcuShape(parseIcu(value));
  final List<String> out = <String>[];
  final List<String> missing = <String>[
    for (final String n in from.names)
      if (!to.uses.containsKey(n) && !(kept?.call(n) ?? false))
        label?.call(n) ?? '{$n}',
  ];
  if (missing.isNotEmpty) out.add('must keep ${missing.join(', ')}');
  if (checkAdded) {
    final List<String> added = <String>[
      for (final String n in to.names)
        if (!from.uses.containsKey(n) && !known.contains(n)) '{$n}',
    ];
    if (added.isNotEmpty) {
      out.add('has ${added.join(', ')}, which the source text does not');
    }
  }
  for (final MapEntry<String, Set<String>> e in from.uses.entries) {
    final Set<String>? there = to.uses[e.key];
    if (there == null) continue;
    for (final String kind in kIcuChoiceKinds) {
      if (e.value.contains(kind) && !there.contains(kind)) {
        out.add('must keep {${e.key}, $kind, ...}: it is written as '
            '${there.map((final String k) => k == 'argument' ? '{${e.key}}' : '{${e.key}, $k, ...}').join(' and ')}');
      } else if (!e.value.contains(kind) && there.contains(kind)) {
        out.add('makes {${e.key}} a $kind, which the source text does not');
      }
    }
  }
  for (final MapEntry<String, Set<String>> e in from.selectCases.entries) {
    final Set<String>? there = to.selectCases[e.key];
    if (there == null) continue;
    final List<String> extra = <String>[
      for (final String c in there)
        if (!e.value.contains(c)) c,
    ];
    final List<String> lost = <String>[
      for (final String c in e.value)
        if (!there.contains(c)) c,
    ];
    if (extra.isNotEmpty) {
      out.add('the select {${e.key}} has the case(s) ${extra.join(', ')}, '
          'which the source text does not (it has ${e.value.join(', ')})');
    }
    if (lost.isNotEmpty) {
      out.add('the select {${e.key}} lacks the case(s) ${lost.join(', ')}');
    }
  }
  return out;
}
