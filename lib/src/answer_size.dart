import 'dart:convert';

/// The longest answer the MCP server sends, in characters of indented JSON.
///
/// An agent's client refuses a tool result past its own limit (Claude Code:
/// 25,000 tokens) and the agent then sees an error instead of the answer. A
/// dry run of `retranslate` on a project of 63 languages listed 2,600 planned
/// rows in 340,000 characters; an import listed 1,650 keys the file lacks.
const int kAnswerBudget = 60000;

const JsonEncoder _indented = JsonEncoder.withIndent('  ');

/// [data] with its longest lists cut until it fits [budget], and a
/// `shortened` entry saying which lists lost how many items. Returned as it
/// is when it fits already, or when no list is left to cut.
Map<String, dynamic> fitAnswer(
  final Map<String, dynamic> data, {
  final int budget = kAnswerBudget,
  final int keep = 20,
}) {
  if (_indented.convert(data).length <= budget) return data;
  final Map<String, dynamic> copy =
      jsonDecode(jsonEncode(data)) as Map<String, dynamic>;
  final Map<String, int> left = <String, int>{};
  while (_indented.convert(copy).length > budget) {
    final ({String path, List<dynamic> list})? longest =
        _longest(copy, '', keep);
    if (longest == null) break;
    final int kept =
        (longest.list.length ~/ 2).clamp(keep, longest.list.length);
    left[longest.path] = (left[longest.path] ?? 0) + longest.list.length - kept;
    longest.list.removeRange(kept, longest.list.length);
  }
  if (left.isEmpty) return data;
  return <String, dynamic>{
    ...copy,
    'shortened': <String>[
      for (final MapEntry<String, int> e in left.entries)
        '${e.key}: the last ${e.value} item(s) are left out so the answer '
            'fits. Narrow the call (one locale, one key) to see them.',
    ].join('\n'),
  };
}

/// The list under [node] with the largest JSON, among those longer than
/// [keep].
({String path, List<dynamic> list})? _longest(
  final Object? node,
  final String path,
  final int keep,
) {
  ({String path, List<dynamic> list})? best;
  int bestSize = 0;
  void visit(final Object? value, final String at) {
    if (value is Map) {
      value.forEach((final Object? k, final Object? v) =>
          visit(v, at.isEmpty ? '$k' : '$at.$k'));
    } else if (value is List) {
      if (value.length > keep) {
        final int size = jsonEncode(value).length;
        if (size > bestSize) {
          bestSize = size;
          best = (path: at, list: value);
        }
      }
      for (final Object? item in value) {
        visit(item, at);
      }
    }
  }

  visit(node, path);
  return best;
}
