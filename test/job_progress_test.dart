// fl import --translate of 645 keys into 23 locales ran for over ten minutes
// with one line per change of a bare count and no idea of the end.
import 'package:flutter_localisation_cli/src/job_progress.dart';
import 'package:test/test.dart';

void main() {
  late DateTime now;
  late List<String> out;
  JobProgress progress({required final bool tty}) => JobProgress(
        tty: tty,
        write: out.add,
        clock: () => now,
        width: 200,
      );

  setUp(() {
    now = DateTime(2026, 12, 8, 10);
    out = <String>[];
  });

  test('a log gets a line now and then with done/total and the time left', () {
    final JobProgress p = progress(tty: false);
    p.update(0, 14835);
    now = now.add(const Duration(seconds: 5));
    p.update(500, 14835);
    now = now.add(const Duration(seconds: 5));
    p.update(1000, 14835);
    now = now.add(const Duration(seconds: 30));
    p.update(4000, 14835);
    p.finish();
    expect(out.first, startsWith('Translating 0/14835 (0%)'));
    // Not a line per poll: the two in the first 15 seconds are skipped.
    expect(out, hasLength(2));
    expect(out.last, contains('4000/14835 (26%)'));
    expect(out.last, contains('left'));
    expect(out.every((final String l) => !l.contains('\r')), isTrue);
  });

  test('a terminal gets one line written over', () {
    final JobProgress p = progress(tty: true);
    p.update(0, 100);
    now = now.add(const Duration(seconds: 10));
    p.update(50, 100);
    now = now.add(const Duration(seconds: 10));
    p.update(100, 100);
    p.finish();
    expect(out.take(3).every((final String l) => l.startsWith('\r')), isTrue);
    expect(out[1], contains('50/100 (50%)'));
    expect(out[1], contains('about 10 s left'));
    expect(out.last, '\n');
  });

  test('says how each language stands when the service tells', () {
    final JobProgress p = progress(tty: false);
    p.update(700, 1290, locales: <String, ({int done, int total})>{
      'fr': (done: 645, total: 645),
      'de': (done: 55, total: 645),
    });
    expect(out.single, contains('fr ✓'));
    expect(out.single, contains('de 55/645'));
  });

  test('a language finishing is said at once in a log', () {
    final JobProgress p = progress(tty: false);
    p.update(10, 1290, locales: <String, ({int done, int total})>{
      'fr': (done: 10, total: 645),
      'de': (done: 0, total: 645),
    });
    now = now.add(const Duration(seconds: 2));
    p.update(645, 1290, locales: <String, ({int done, int total})>{
      'fr': (done: 645, total: 645),
      'de': (done: 0, total: 645),
    });
    expect(out, hasLength(2));
    expect(out.last, contains('fr ✓'));
  });

  test('parses the locales the service reports, as a map or a list', () {
    expect(
        parseLocaleProgress(<String, dynamic>{
          'fr': <String, dynamic>{'done': 1, 'total': 2},
        }),
        <String, ({int done, int total})>{'fr': (done: 1, total: 2)});
    expect(
        parseLocaleProgress(<dynamic>[
          <String, dynamic>{'locale': 'de', 'done': 3, 'total': 4},
        ]),
        <String, ({int done, int total})>{'de': (done: 3, total: 4)});
    expect(parseLocaleProgress(null), isEmpty);
  });

  test('durations read like a person says them', () {
    expect(describeDuration(const Duration(seconds: 42)), '42 s');
    expect(describeDuration(const Duration(minutes: 4, seconds: 10)), '4 min');
    expect(
        describeDuration(const Duration(hours: 1, minutes: 5)), '1 h 05 min');
  });
}
