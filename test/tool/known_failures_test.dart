import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/known_failures.dart';

String _suite(int id, String path) => jsonEncode({
  'type': 'suite',
  'suite': {'id': id, 'path': path},
});

// The runner's test for loading a file is the one with no groups.
String _start(int id, int suite, String name, {bool loading = false}) =>
    jsonEncode({
      'type': 'testStart',
      'test': {
        'id': id,
        'suiteID': suite,
        'name': name,
        'groupIDs': loading ? <int>[] : [100 + suite],
      },
    });

String _done(int id, {String result = 'success', bool skipped = false}) =>
    jsonEncode({
      'type': 'testDone',
      'testID': id,
      'result': result,
      'skipped': skipped,
      'hidden': false,
    });

void main() {
  test('a sharded file and a file run alone name their tests alike', () {
    final outcomes = outcomesFromReporter(
      [
        'not json',
        _suite(0, 'test/.shards_ab12/shard_0.dart'),
        _start(1, 0, 'loading test/.shards_ab12/shard_0.dart', loading: true),
        _done(1),
        _start(2, 0, 'a_test.dart sends once'),
        _done(2, result: 'failure'),
        _start(3, 0, 'a_test.dart waits'),
        _done(3, skipped: true),
        _suite(4, '/repo/packages/core/test/b_test.dart'),
        _start(
          5,
          4,
          'loading /repo/packages/core/test/b_test.dart',
          loading: true,
        ),
        _done(5, result: 'error'),
        _start(6, 4, 'retries'),
        _done(6),
        // An error after a test passed still fails it.
        jsonEncode({'type': 'error', 'testID': 6}),
        _start(7, 4, 'loading the cache'),
        _done(7, result: 'failure'),
        _start(8, 0, 'a_test.dart loading the cache'),
        _done(8),
        // A shard that does not compile runs none of its files.
        _suite(9, 'test/.shards_ab12/shard_1.dart'),
        _start(10, 9, 'loading test/.shards_ab12/shard_1.dart', loading: true),
        _done(10, result: 'error'),
      ],
      package: 'packages/core',
      root: '/repo',
    );

    check(outcomes).deepEquals({
      'packages/core/test/a_test.dart::sends once': Outcome.fail,
      'packages/core/test/a_test.dart::waits': Outcome.skip,
      'packages/core/test/a_test.dart::loading the cache': Outcome.pass,
      'packages/core/test/b_test.dart::(loading)': Outcome.fail,
      'packages/core/test/b_test.dart::retries': Outcome.fail,
      'packages/core/test/b_test.dart::loading the cache': Outcome.fail,
      'packages/core/test/.shards_ab12/shard_1.dart::(loading)': Outcome.fail,
    });
    check(failuresIn(outcomes)).deepEquals([
      'packages/core/test/.shards_ab12/shard_1.dart::(loading)',
      'packages/core/test/a_test.dart::sends once',
      'packages/core/test/b_test.dart::(loading)',
      'packages/core/test/b_test.dart::loading the cache',
      'packages/core/test/b_test.dart::retries',
    ]);
    // A shard that did not load is never compared with main.
    check(
      classify('packages/core/test/.shards_ab12/shard_1.dart::(loading)', [
        {
          'packages/core/test/.shards_ab12/shard_1.dart::(loading)':
              Outcome.pass,
        },
      ]).verdict,
    ).equals(Verdict.unloaded);
  });

  test('a failure is new, known with its rate, or unknown', () {
    const a = 'test/a_test.dart::sends once';
    const b = 'test/b_test.dart::retries';
    const c = 'test/c_test.dart::waits';
    final runs = [
      {a: Outcome.pass, b: Outcome.fail, c: Outcome.skip},
      {a: Outcome.pass, b: Outcome.pass},
      {b: Outcome.fail},
    ];

    check(classify(a, runs))
      ..has((r) => r.verdict, 'verdict').equals(Verdict.isNew)
      ..has((r) => r.ran, 'ran').equals(2);
    check(classify(b, runs))
      ..has((r) => r.verdict, 'verdict').equals(Verdict.known)
      ..has((r) => r.failed, 'failed').equals(2)
      ..has((r) => r.ran, 'ran').equals(3);
    // Skipped on main is not run on main.
    check(classify(c, runs).verdict).equals(Verdict.unknown);
    check(classify(a, const []).verdict).equals(Verdict.unknown);
    // With some of main's results unreadable, a pass elsewhere is not proof
    // that the failure is new; a failure on main still is proof it is known.
    check(classify(a, runs, complete: false))
      ..has((r) => r.verdict, 'verdict').equals(Verdict.unknown)
      ..has((r) => r.ran, 'ran').equals(2);
    check(classify(b, runs, complete: false).verdict).equals(Verdict.known);

    check(resolveTests(['retries', 'not on main', a], runs))
        .deepEquals([b, 'not on main', a]);
  });

  test('an argument ending in .json is a results file, even a missing one', () {
    check(isResultsFileArgument('build/results.json')).isTrue();
    check(isResultsFileArgument('retries')).isFalse();
    check(isResultsFileArgument('test/a_test.dart::reads config.json'))
        .isFalse();
  });
}
