/// How far a translation job on the service is: done/total, the time left,
/// and each language when the service reports them. A terminal gets one line
/// written over; a log (CI, a pipe) gets a line every so often and when a
/// language finishes.
library;

typedef LocaleProgress = Map<String, ({int done, int total})>;

class JobProgress {
  JobProgress({
    required this.tty,
    required this.write,
    final DateTime Function()? clock,
    this.width = 100,
    this.every = const Duration(seconds: 15),
  }) : _clock = clock ?? DateTime.now;

  /// One line written over with `\r` when true.
  final bool tty;

  /// Gets each line; on a terminal the text as it is, `\r` and all.
  final void Function(String text) write;

  /// Terminal columns; a longer line is cut.
  final int width;

  /// Between two lines of a log.
  final Duration every;

  final DateTime Function() _clock;

  DateTime? _firstAt;
  int _firstDone = 0;
  DateTime? _printedAt;
  int _shownLength = 0;
  Set<String> _finished = <String>{};

  /// [left] is the time left as the service reckons it, used over the
  /// client's own guess.
  void update(final int done, final int total,
      {final LocaleProgress locales = const <String, ({int done, int total})>{},
      final Duration? left}) {
    final DateTime now = _clock();
    if (_firstAt == null) {
      _firstAt = now;
      _firstDone = done;
    }
    final Set<String> finished = <String>{
      for (final MapEntry<String, ({int done, int total})> e in locales.entries)
        if (e.value.total > 0 && e.value.done >= e.value.total) e.key,
    };
    final bool newlyFinished = !_finished.containsAll(finished);
    _finished = finished;
    final String text = line(done, total, now, locales, left: left);
    if (tty) {
      if (_printedAt != null &&
          done < total &&
          now.difference(_printedAt!) < const Duration(milliseconds: 250)) {
        return;
      }
      final String cut =
          text.length > width - 1 ? '${text.substring(0, width - 2)}…' : text;
      final String pad =
          cut.length < _shownLength ? ' ' * (_shownLength - cut.length) : '';
      _shownLength = cut.length;
      write('\r$cut$pad');
      _printedAt = now;
      return;
    }
    if (_printedAt == null ||
        done >= total ||
        newlyFinished ||
        now.difference(_printedAt!) >= every) {
      write(text);
      _printedAt = now;
    }
  }

  /// Ends the line written over on a terminal.
  void finish() {
    if (tty && _printedAt != null) write('\n');
    _printedAt = null;
    _shownLength = 0;
  }

  String line(final int done, final int total, final DateTime now,
      final LocaleProgress locales,
      {final Duration? left}) {
    final Duration? remaining = left ?? _left(done, total, now);
    final int percent = total <= 0 ? 100 : (done * 100 ~/ total);
    final StringBuffer b = StringBuffer('Translating $done/$total ($percent%)');
    if (done < total) {
      b.write(remaining == null
          ? ', estimating the time left'
          : ', about ${describeDuration(remaining)} left');
    }
    if (locales.isNotEmpty) {
      final List<String> parts = <String>[
        for (final MapEntry<String, ({int done, int total})> e
            in locales.entries)
          e.value.total > 0 && e.value.done >= e.value.total
              ? '${e.key} ✓'
              : '${e.key} ${e.value.done}/${e.value.total}',
      ];
      b.write(' · ${parts.join(', ')}');
    }
    return b.toString();
  }

  Duration? _left(final int done, final int total, final DateTime now) {
    final DateTime? first = _firstAt;
    if (first == null) return null;
    final int moved = done - _firstDone;
    final int ms = now.difference(first).inMilliseconds;
    if (moved <= 0 || ms <= 0) return null;
    return Duration(milliseconds: ((total - done) * ms / moved).round());
  }
}

/// `locales` of a job's progress: `{fr: {done, total}}`, or a list of
/// `{locale|code, done, total}`. Anything else reads as none.
LocaleProgress parseLocaleProgress(final Object? raw) {
  ({int done, int total})? pair(final Object? v) {
    if (v is! Map) return null;
    final Object? done = v['done'];
    final Object? total = v['total'];
    if (done is! num || total is! num) return null;
    return (done: done.toInt(), total: total.toInt());
  }

  final LocaleProgress out = <String, ({int done, int total})>{};
  if (raw is Map) {
    raw.forEach((final Object? k, final Object? v) {
      final ({int done, int total})? p = pair(v);
      if (k is String && p != null) out[k] = p;
    });
  } else if (raw is List) {
    for (final Object? v in raw) {
      final Object? code = v is Map ? (v['locale'] ?? v['code']) : null;
      final ({int done, int total})? p = pair(v);
      if (code is String && p != null) out[code] = p;
    }
  }
  return out;
}

String describeDuration(final Duration d) {
  if (d.inSeconds < 60) return '${d.inSeconds < 1 ? 1 : d.inSeconds} s';
  if (d.inMinutes < 60) return '${d.inMinutes} min';
  return '${d.inHours} h ${(d.inMinutes % 60).toString().padLeft(2, '0')} min';
}
