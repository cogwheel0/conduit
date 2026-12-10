// Says whether failing tests also fail on main.
//
//   dart run tool/known_failures.dart [--package=DIR] <results.json | test>...
//
// A results file is what `flutter test` or `dart test` writes with
// `--file-reporter json:<file>` (or `--reporter json > <file>`), here or
// through tool/run_test_shards.dart; --package names the directory a
// `dart test` ran in when it was not the repository root. A test is
// `<file>::<name>`, or a bare name matched in every file; an argument
// ending in `.json` is a results file. Each failure is:
//
//   new      main ran it and it passed every time
//   known    it failed on main too, in N of the M runs that ran it
//   unknown  no main run with results ran it, or it passed in those that did
//            but some main results could not be read
//   unloaded a shard of tool/run_test_shards.dart did not load, so its files'
//            tests did not run and cannot be compared
//
// It reads the `test-results-*` artifacts that CI's push runs on main upload
// (the last ten runs that have them) through `gh`, and keeps them in
// $XDG_CACHE_HOME/conduit/test-results (~/.cache/conduit/test-results).
// Run it from the repository root.
//
//   dart run tool/known_failures.dart record <out.json> <DIR>=<results.json>...
//
// is CI's half: it reduces results files to test names and outcomes.
import 'dart:convert';
import 'dart:io';

/// The artifacts ci.yml uploads, one per test job.
const List<String> artifactNames = [
  'test-results-mobile',
  'test-results-packages',
];

/// The file inside each artifact.
const String resultsFileName = 'test-results.json';

/// How many main runs a failure is counted over.
const int runsCounted = 10;

/// A test's outcome in a results file.
abstract final class Outcome {
  static const String pass = 'pass';
  static const String fail = 'fail';
  static const String skip = 'skip';
}

final RegExp _shardedTest = RegExp(r'^(\S+_test\.dart) (.+)$');

/// Each test's outcome in a json reporter's [lines], keyed by
/// `<file>::<name>` with the file relative to [root]. [package] is the
/// directory the run's relative suite paths are relative to. Files that
/// tool/run_test_shards.dart grouped into one entrypoint keep their own
/// paths and names.
Map<String, String> outcomesFromReporter(
  Iterable<String> lines, {
  String package = '.',
  required String root,
}) {
  final suites = <int, String>{};
  final tests = <int, String>{};
  final outcomes = <String, String>{};

  void record(String identity, String outcome) {
    final previous = outcomes[identity];
    if (previous == Outcome.fail ||
        (previous == Outcome.pass && outcome == Outcome.skip)) {
      return;
    }
    outcomes[identity] = outcome;
  }

  for (final line in lines) {
    final Object? event;
    try {
      event = jsonDecode(line);
    } on FormatException {
      continue;
    }
    if (event is! Map<String, Object?>) continue;
    switch (event['type']) {
      case 'suite':
        final suite = event['suite'] as Map<String, Object?>;
        suites[suite['id'] as int] = _suiteFile(
          suite['path'] as String? ?? '',
          package: package,
          root: root,
        );
      case 'testStart':
        final test = event['test'] as Map<String, Object?>;
        final name = test['name'] as String? ?? '';
        // The runner's own test for loading a file has no groups.
        final groups = test['groupIDs'] as List<Object?>?;
        final identity = _identity(
          suites[test['suiteID'] as int] ?? '',
          name,
          loading: groups?.isEmpty ?? name.startsWith('loading '),
        );
        if (identity != null) tests[test['id'] as int] = identity;
      case 'testDone':
        final identity = tests[event['testID'] as int];
        if (identity == null) continue;
        record(
          identity,
          event['skipped'] == true
              ? Outcome.skip
              : event['result'] == 'success'
              ? Outcome.pass
              : Outcome.fail,
        );
      case 'error':
        final identity = tests[event['testID'] as int];
        if (identity != null) record(identity, Outcome.fail);
    }
  }
  return outcomes..removeWhere(
    (test, outcome) => isShardLoad(test) && outcome != Outcome.fail,
  );
}

/// Whether [test] is a generated shard's loading, which only matters when it
/// failed: then none of the shard's files ran.
bool isShardLoad(String test) =>
    test.contains('.shards_') && test.endsWith('::(loading)');

/// Whether a command-line argument names a results file rather than a test.
bool isResultsFileArgument(String input) =>
    !input.contains('::') && input.endsWith('.json');

String _suiteFile(
  String path, {
  required String package,
  required String root,
}) {
  final normalized = path.replaceAll(r'\', '/');
  if (normalized.startsWith('/') ||
      RegExp(r'^[A-Za-z]:/').hasMatch(normalized)) {
    final base = root.replaceAll(r'\', '/');
    final prefix = base.endsWith('/') ? base : '$base/';
    return normalized.startsWith(prefix)
        ? normalized.substring(prefix.length)
        : normalized;
  }
  final directory = package
      .replaceAll(r'\', '/')
      .replaceFirst(RegExp(r'^\./'), '')
      .replaceFirst(RegExp(r'/$'), '');
  return directory.isEmpty || directory == '.'
      ? normalized
      : '$directory/$normalized';
}

/// A test's `<file>::<name>`, `<file>::(loading)` for loading the file, or
/// null for what a sharded entrypoint runs that is not a file's test.
String? _identity(String suiteFile, String name, {required bool loading}) {
  if (loading) return '$suiteFile::(loading)';
  final shard = suiteFile.indexOf('.shards_');
  if (shard >= 0) {
    final match = _shardedTest.firstMatch(name);
    if (match == null) return null;
    return '${suiteFile.substring(0, shard)}${match[1]}::${match[2]}';
  }
  return '$suiteFile::$name';
}

/// The tests in [outcomes] that failed.
List<String> failuresIn(Map<String, String> outcomes) => [
  for (final MapEntry(:key, :value) in outcomes.entries)
    if (value == Outcome.fail) key,
]..sort();

/// [tests] as identities: one that names a file stays as it is, and a bare
/// name becomes every identity in [runs] with that name (or stays, unknown).
List<String> resolveTests(List<String> tests, List<Map<String, String>> runs) {
  final known = {for (final run in runs) ...run.keys};
  return [
    for (final test in tests)
      if (test.contains('::'))
        test
      else
        ...() {
          final matches = [
            for (final identity in known)
              if (identity.substring(identity.indexOf('::') + 2) == test)
                identity,
          ]..sort();
          return matches.isEmpty ? [test] : matches;
        }(),
  ];
}

enum Verdict { isNew, known, unknown, unloaded }

/// One failure against main's [runs], newest first.
class Classification {
  const Classification(this.test, this.verdict, this.failed, this.ran);

  final String test;
  final Verdict verdict;

  /// Runs it failed in, of the [ran] runs that ran it.
  final int failed;
  final int ran;

  String get line => switch (verdict) {
    Verdict.isNew =>
      '  new      $test (passed in all $ran main runs that ran it)',
    Verdict.known =>
      '  known    $test (failed $failed of $ran main runs that ran it)',
    Verdict.unknown when ran == 0 =>
      '  unknown  $test (no main run with results ran it)',
    Verdict.unknown =>
      '  unknown  $test (passed in the $ran main runs that ran it, but not '
          'every main run\'s results could be read)',
    Verdict.unloaded =>
      '  unloaded $test (it did not load, so its tests did not run and '
          'cannot be compared)',
  };
}

/// [complete] is false when some of main's results could not be read, so a
/// test that passed in the rest may still have failed there.
Classification classify(
  String test,
  List<Map<String, String>> runs, {
  bool complete = true,
}) {
  if (isShardLoad(test)) return Classification(test, Verdict.unloaded, 0, 0);
  var ran = 0;
  var failed = 0;
  for (final run in runs.take(runsCounted)) {
    final outcome = run[test];
    if (outcome == Outcome.pass || outcome == Outcome.fail) ran++;
    if (outcome == Outcome.fail) failed++;
  }
  final verdict = failed > 0
      ? Verdict.known
      : ran == 0 || !complete
      ? Verdict.unknown
      : Verdict.isNew;
  return Classification(test, verdict, failed, ran);
}

/// A main run's merged results.
class MainRun {
  const MainRun(this.id, this.sha, this.createdAt, this.outcomes);

  final int id;
  final String sha;
  final String createdAt;
  final Map<String, String> outcomes;
}

/// Thrown when main's results cannot be read; its message says why.
class NoData implements Exception {
  const NoData(this.message);

  final String message;

  @override
  String toString() => message;
}

Future<ProcessResult> _gh(List<String> args) async {
  try {
    return await Process.run('gh', args);
  } on ProcessException {
    throw const NoData(
      'gh is not installed, so main\'s test results cannot be read.',
    );
  }
}

String _cacheDirectory() {
  final xdg = Platform.environment['XDG_CACHE_HOME'];
  final home =
      Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
  final base = xdg != null && xdg.isNotEmpty ? xdg : '$home/.cache';
  return '$base/conduit/test-results';
}

/// The last [runsCounted] main runs that uploaded results, newest first, and
/// how many of them had results that could not be read.
Future<({List<MainRun> runs, int unreadable})> fetchMainRuns() async {
  final auth = await _gh(['auth', 'status']);
  if (auth.exitCode != 0) {
    throw const NoData(
      'gh is not signed in (`gh auth login`), so main\'s test results cannot '
      'be read.',
    );
  }
  final artifacts = <({int id, String name, int run, String sha, String at})>[];
  for (final name in artifactNames) {
    final listed = await _gh([
      'api',
      'repos/{owner}/{repo}/actions/artifacts?name=$name&per_page=100',
    ]);
    if (listed.exitCode != 0) {
      throw NoData(
        'gh could not list the $name artifacts: '
        '${(listed.stderr as String).trim()}',
      );
    }
    final body = jsonDecode(listed.stdout as String) as Map<String, Object?>;
    for (final artifact in body['artifacts'] as List<Object?>) {
      artifact as Map<String, Object?>;
      final run = artifact['workflow_run'] as Map<String, Object?>?;
      if (artifact['expired'] == true ||
          run == null ||
          run['head_branch'] != 'main') {
        continue;
      }
      artifacts.add((
        id: artifact['id'] as int,
        name: name,
        run: run['id'] as int,
        sha: run['head_sha'] as String? ?? '',
        at: artifact['created_at'] as String? ?? '',
      ));
    }
  }
  final runIds = <int, String>{};
  for (final artifact in artifacts..sort((a, b) => b.at.compareTo(a.at))) {
    runIds.putIfAbsent(artifact.run, () => artifact.at);
  }
  final newest = runIds.keys.take(runsCounted).toList();
  if (newest.isEmpty) {
    throw const NoData(
      'No main run has uploaded test results yet (CI uploads them from pushes '
      'to main).',
    );
  }

  final cache = _cacheDirectory();
  final runs = <MainRun>[];
  var unreadable = 0;
  for (final runId in newest) {
    final outcomes = <String, String>{};
    var sha = '';
    var readAll = true;
    for (final artifact in artifacts.where((a) => a.run == runId)) {
      sha = artifact.sha;
      final directory = '$cache/${artifact.id}';
      final file = File('$directory/$resultsFileName');
      if (!file.existsSync()) {
        stderr.writeln('Downloading ${artifact.name} from run $runId…');
        final download = await _gh([
          'run',
          'download',
          '$runId',
          '--name',
          artifact.name,
          '--dir',
          directory,
        ]);
        if (download.exitCode != 0 || !file.existsSync()) {
          stderr.writeln(
            'Skipped ${artifact.name} from run $runId: '
            '${(download.stderr as String).trim()}',
          );
          readAll = false;
          continue;
        }
      }
      try {
        final decoded =
            jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
        (decoded['tests'] as Map<String, Object?>).forEach((test, outcome) {
          outcomes[test] = outcome as String;
        });
      } on Object {
        stderr.writeln('Skipped ${file.path}: it is not a results file.');
        readAll = false;
        // Set aside, so the next run downloads it again instead of reading
        // the same broken copy.
        try {
          file.renameSync('${file.path}.unreadable');
        } on FileSystemException {
          // It stays, and is skipped again.
        }
      }
    }
    if (!readAll) unreadable++;
    if (outcomes.isNotEmpty) {
      runs.add(MainRun(runId, sha, runIds[runId]!, outcomes));
    }
  }
  if (runs.isEmpty) {
    throw const NoData('No main run\'s test results could be downloaded.');
  }
  return (runs: runs, unreadable: unreadable);
}

Future<void> main(List<String> args) async {
  if (args.isNotEmpty && args.first == 'record') {
    exitCode = _record(args.skip(1).toList());
    return;
  }
  var package = '.';
  final inputs = <String>[];
  for (final arg in args) {
    if (arg.startsWith('--package=')) {
      package = arg.substring('--package='.length);
    } else if (arg.startsWith('-')) {
      stderr.writeln('Unknown option $arg.');
      exitCode = 64;
      return;
    } else {
      inputs.add(arg);
    }
  }
  if (inputs.isEmpty) {
    stderr.writeln(
      'Usage: dart run tool/known_failures.dart [--package=DIR] '
      '<results.json | test>...',
    );
    exitCode = 64;
    return;
  }

  final tests = <String>[];
  for (final input in inputs) {
    final file = File(input);
    if (isResultsFileArgument(input)) {
      if (!file.existsSync()) {
        stderr.writeln('$input does not exist.');
        exitCode = 66;
        return;
      }
      tests.addAll(
        failuresIn(
          outcomesFromReporter(
            file.readAsLinesSync(),
            package: package,
            root: Directory.current.path,
          ),
        ),
      );
    } else {
      tests.add(input);
    }
  }
  if (tests.isEmpty) {
    stdout.writeln('No failing tests in ${inputs.join(', ')}.');
    return;
  }

  final ({List<MainRun> runs, int unreadable}) history;
  try {
    history = await fetchMainRuns();
  } on NoData catch (error) {
    stdout.writeln('No data: $error');
    stdout.writeln(
      'Nothing is known of the failing tests, so none of them is classified '
      '(not even as new).',
    );
    exitCode = 2;
    return;
  }
  final (:runs, :unreadable) = history;
  final outcomes = [for (final run in runs) run.outcomes];
  final rows = [
    for (final test in resolveTests(tests, outcomes))
      classify(test, outcomes, complete: unreadable == 0),
  ];
  int count(Verdict verdict) => rows.where((r) => r.verdict == verdict).length;
  final newest = runs.first;
  stdout.writeln(
    '${rows.length} failing: ${count(Verdict.isNew)} new, '
    '${count(Verdict.known)} known, ${count(Verdict.unknown)} unknown, '
    '${count(Verdict.unloaded)} unloaded, against '
    'the last ${runs.length} main runs with results (newest '
    '${newest.sha.substring(0, newest.sha.length.clamp(0, 10))}, '
    '${newest.createdAt}).',
  );
  if (unreadable > 0) {
    stdout.writeln(
      'The results of $unreadable main runs could not all be read, so no '
      'failure is called new.',
    );
  }
  for (final row in rows) {
    stdout.writeln(row.line);
  }
}

int _record(List<String> args) {
  if (args.length < 2 || args.skip(1).any((a) => !a.contains('='))) {
    stderr.writeln(
      'Usage: dart run tool/known_failures.dart record <out.json> '
      '<DIR>=<results.json>...',
    );
    return 64;
  }
  final outcomes = <String, String>{};
  for (final input in args.skip(1)) {
    final separator = input.indexOf('=');
    final file = File(input.substring(separator + 1));
    if (!file.existsSync()) {
      stdout.writeln('${file.path} is missing: its tests did not run.');
      continue;
    }
    outcomes.addAll(
      outcomesFromReporter(
        file.readAsLinesSync(),
        package: input.substring(0, separator),
        root: Directory.current.path,
      )..removeWhere((test, _) => isShardLoad(test)),
    );
  }
  if (outcomes.isEmpty) {
    stdout.writeln('No test results to record.');
    return 0;
  }
  final sorted = Map.fromEntries(
    outcomes.entries.toList()..sort((a, b) => a.key.compareTo(b.key)),
  );
  File(args.first)
      .writeAsStringSync(jsonEncode({'version': 1, 'tests': sorted}));
  stdout.writeln('Recorded ${sorted.length} tests in ${args.first}.');
  return 0;
}
