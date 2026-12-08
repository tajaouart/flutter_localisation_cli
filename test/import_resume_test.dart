// An interrupted `fl import --translate` started over: the import went up
// again and a second job was queued beside the first, which the service was
// still running.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_localisation_cli/src/call_budget.dart';
import 'package:flutter_localisation_cli/src/exceptions.dart';
import 'package:flutter_localisation_cli/src/management_client.dart';
import 'package:flutter_localisation_cli/src/operations.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final String _arb =
    jsonEncode(<String, dynamic>{'@@locale': 'en', 'a': 'A', 'b': 'B'});

http.Response _json(final Object body, [final int status = 200]) =>
    http.Response(jsonEncode(body), status);

/// Rows for keys a and b: fr has both translated, de one.
List<Map<String, dynamic>> _rows(final String code) => <Map<String, dynamic>>[
      if (_withRows)
        for (final String k in <String>['a', 'b'])
          <String, dynamic>{
            'id': code.codeUnitAt(0) * 10 + k.codeUnitAt(0),
            'key': k,
            'value': code == 'en'
                ? k.toUpperCase()
                : code == 'fr' || k == 'a'
                    ? '${k.toUpperCase()} ($code)'
                    : k.toUpperCase(),
          },
    ];
bool _withRows = false;

http.Response _project() => _json(<String, dynamic>{
      'id': 7,
      'name': 'P',
      'flavors': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 3,
          'name': 'default',
          'languages': <Map<String, dynamic>>[
            for (final String code in <String>['en', 'fr', 'de'])
              <String, dynamic>{
                'code': code,
                'is_base_language': code == 'en',
                'translations': _rows(code),
              },
          ],
        },
      ],
    });

class _Service {
  int imports = 0;
  final List<String> polls = <String>[];
  final List<String> resumes = <String>[];
  http.Response Function() resume = () => _json(<String, dynamic>{
        'status': 'queued',
        'job_id': 'j1b',
        'status_url': '/api/ai_batch_translate_async/j1b/',
        'pending': 3,
        'resumed_from': 'j1',
      }, 202);

  /// Answers for the job's polls, one per poll, the last one repeated.
  List<http.Response Function()> job = <http.Response Function()>[];

  late final MockClient mock = MockClient((final http.Request req) async {
    if (req.url.path == '/api/projects/7/') return _project();
    if (req.url.path == '/api/project/7/import-arb/') {
      imports++;
      return _json(<String, dynamic>{
        'translation': <String, dynamic>{
          'status': 'queued',
          'pending': 4,
          'job_id': 'j$imports',
          'status_url': '/api/ai_batch_translate_async/j$imports/',
        },
      });
    }
    if (req.url.path.endsWith('/resume/')) {
      resumes.add(req.url.path);
      return resume();
    }
    if (req.url.path.startsWith('/api/ai_batch_translate_async/')) {
      polls.add(req.url.path);
      final int i = polls.length - 1;
      return job[i < job.length ? i : job.length - 1]();
    }
    return http.Response('not found', 404);
  });
}

http.Response _done() => _json(<String, dynamic>{
      'state': 'done',
      'results': <String, dynamic>{'success_count': 4, 'failed_count': 0},
    });

http.Response _running(final int done) => _json(<String, dynamic>{
      'state': 'running',
      'progress': <String, dynamic>{
        'done': done,
        'total': 4,
        'locales': <String, dynamic>{
          'fr': <String, dynamic>{'done': done > 2 ? 2 : done, 'total': 2},
          'de': <String, dynamic>{'done': done > 2 ? done - 2 : 0, 'total': 2},
        },
      },
    });

void main() {
  late Directory state;
  late List<String> progress;

  setUp(() {
    _withRows = false;
    state = Directory.systemTemp.createTempSync('fl_job_state');
    progress = <String>[];
  });
  tearDown(() => state.deleteSync(recursive: true));

  Operations ops(final _Service s) => Operations(
        ManagementClient(
            baseUrl: 'http://t',
            token: 'flk_live_x',
            httpClient: s.mock,
            maxRetries: 0),
        7,
        flavor: 'default',
        budget: CallBudget.disabled(),
      )
        ..onProgress = progress.add
        ..jobPollInterval = Duration.zero
        ..jobStateDir = state;

  List<FileSystemEntity> saved() => state.existsSync()
      ? state.listSync(recursive: true).whereType<File>().toList()
      : <FileSystemEntity>[];

  test('the job is remembered while it runs and forgotten when it ends',
      () async {
    final _Service s = _Service();
    bool seenWhileRunning = false;
    s.job = <http.Response Function()>[
      () {
        seenWhileRunning = saved().isNotEmpty;
        return _running(2);
      },
      _done,
    ];
    final OpResult r = await ops(s).importArb(_arb, translate: true);
    expect(r.ok, isTrue, reason: r.message);
    expect(seenWhileRunning, isTrue);
    expect(saved(), isEmpty);
    expect(progress.join('\n'), contains('fr ✓'));
  });

  test('a run after an interrupted one follows its job, not a new import',
      () async {
    final _Service s = _Service();
    s.job = <http.Response Function()>[
      () => _running(1),
      () => throw const SocketException('the run was stopped'),
    ];
    await expectLater(ops(s).importArb(_arb, translate: true),
        throwsA(isA<ManagementException>()));
    expect(saved(), hasLength(1));

    s.job = <http.Response Function()>[() => _running(3), _done];
    s.polls.clear();
    final OpResult r = await ops(s).importArb(_arb, translate: true);
    expect(r.ok, isTrue, reason: r.message);
    expect(s.imports, 1);
    expect(s.polls.first, endsWith('/j1/'));
    expect(r.message, contains('translated 4'));
    expect(progress.join('\n'), contains('earlier run'));
    expect(saved(), isEmpty);
  });

  test('another file is not taken for the interrupted one', () async {
    final _Service s = _Service();
    s.job = <http.Response Function()>[
      () => throw const SocketException('the run was stopped'),
    ];
    await expectLater(ops(s).importArb(_arb, translate: true),
        throwsA(isA<ManagementException>()));
    s.job = <http.Response Function()>[_done];
    await ops(s).importArb(
        jsonEncode(<String, dynamic>{'@@locale': 'en', 'c': 'C'}),
        translate: true);
    expect(s.imports, 2);
  });

  test('a job the service no longer knows is started again', () async {
    final _Service s = _Service();
    s.job = <http.Response Function()>[
      () => throw const SocketException('the run was stopped'),
    ];
    await expectLater(ops(s).importArb(_arb, translate: true),
        throwsA(isA<ManagementException>()));
    s.polls.clear();
    s.job = <http.Response Function()>[
      () => _json(<String, dynamic>{'message': 'Job not found.'}, 404),
      _done,
    ];
    final OpResult r = await ops(s).importArb(_arb, translate: true);
    expect(r.ok, isTrue, reason: r.message);
    expect(s.imports, 2);
  });

  test('a job that stops moving is left, and saying so ends the run', () async {
    final _Service s = _Service();
    s.job = <http.Response Function()>[() => _running(1)];
    final OpResult r = await (ops(s)..jobStallTimeout = Duration.zero)
        .importArb(_arb, translate: true);
    expect(r.ok, isFalse);
    expect(r.message, contains('has not moved'));
    expect(saved(), isEmpty);
  });

  test('a job the service calls stalled is resumed with what it left',
      () async {
    final _Service s = _Service();
    s.job = <http.Response Function()>[
      () => _json(<String, dynamic>{
            'state': 'stalled',
            'resumable': true,
            'resume_url': '/api/ai_batch_translate_async/j1/resume/',
            'progress': <String, dynamic>{
              'done': 1,
              'total': 4,
              'updated_at': '2026-12-08T10:00:00+00:00',
            },
          }),
      () => _json(<String, dynamic>{
            'state': 'done',
            'results': <String, dynamic>{'success_count': 3, 'failed_count': 0},
          }),
    ];
    final OpResult r = await ops(s).importArb(_arb, translate: true);
    expect(r.ok, isTrue, reason: r.message);
    expect(s.resumes, <String>['/api/ai_batch_translate_async/j1/resume/']);
    expect(s.polls.last, endsWith('/j1b/'));
    expect(r.data['translated'], 4);
    expect(progress.join('\n'), contains('resumed'));
    expect(saved(), isEmpty);
  });

  test('a job resumed elsewhere is followed where it went', () async {
    final _Service s = _Service();
    s.job = <http.Response Function()>[
      () => _json(<String, dynamic>{
            'state': 'failed',
            'resumed_by': <String, dynamic>{
              'job_id': 'j9',
              'status_url': '/api/ai_batch_translate_async/j9/',
            },
          }),
      _done,
    ];
    final OpResult r = await ops(s).importArb(_arb, translate: true);
    expect(r.ok, isTrue, reason: r.message);
    expect(s.polls.last, endsWith('/j9/'));
    expect(s.resumes, isEmpty);
  });

  test('the time left is the service\'s when it gives one', () async {
    final _Service s = _Service();
    s.job = <http.Response Function()>[
      () => _json(<String, dynamic>{
            'state': 'running',
            'progress': <String, dynamic>{
              'done': 1,
              'total': 4,
              'eta_seconds': 125,
              'updated_at': '2026-12-08T10:00:00+00:00',
            },
          }),
      _done,
    ];
    await ops(s).importArb(_arb, translate: true);
    expect(progress.join('\n'), contains('about 2 min left'));
  });

  test('the end says how each language stands on the imported keys', () async {
    _withRows = true;
    final _Service s = _Service();
    s.job = <http.Response Function()>[_done];
    final OpResult r = await ops(s).importArb(_arb, translate: true);
    expect(r.ok, isTrue, reason: r.message);
    expect(r.message, endsWith('By language: fr 2/2, de 1/2 (1 left).'));
  });
}
