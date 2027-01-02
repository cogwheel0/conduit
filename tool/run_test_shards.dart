// Runs a package's whole test suite through a few combined entrypoints.
//
//   dart tool/run_test_shards.dart [--package=DIR] [--shards=N] [test options]
//
// `flutter test` and `dart test` compile test files one at a time and load a
// full program for each, so with a few hundred files most of the run is
// per-file overhead rather than tests. This groups the files into N generated
// entrypoints in a temporary test/.shards_*/ directory (each file's tests run
// inside a group named after it), runs them, and deletes them afterwards.
// Options other than --package and --shards go to `flutter test` or `dart test`
// unchanged.
//
// Files sharing an entrypoint share an isolate. Custom test bindings, another
// current directory, global IO overrides, and library-level test annotations need
// an isolate of their own. In Flutter packages, files that open real sockets share
// one apart from the others: the test binding answers every request with 400, and
// they lift that. Those without a binding, which count on the real thing, share
// another. So do files that replace the web view's platform, which can't be put
// back.
// Every test must set up the preferences and statics it relies on, and put back
// what it changed.
//
// Run a single file with plain `flutter test <file>` or `dart test <file>`.
import 'dart:async';
import 'dart:io';

final RegExp _customTestBinding = RegExp(
  r'\bextends\s+(?:\w+\.)?(?:Automated|Live)?TestWidgetsFlutterBinding\b',
);

final RegExp _opensSockets = RegExp(
  r'HttpServer\.bind|ServerSocket\.bind|SecureServerSocket|HttpClient\(|'
  r'Socket\.connect|WebSocket\.connect|RawDatagramSocket|HttpOverrides|'
  r'AudioPlaybackPort\.hostFactory\s*=',
);

/// Whether a file has a test binding, which refuses real HTTP in its isolate from
/// then on.
final RegExp _hasBinding = RegExp(r'\btestWidgets\b|TestWidgetsFlutterBinding');

final RegExp _replacesWebView = RegExp(r'InAppWebViewPlatform\.instance\s*=');

/// The kinds of files of a Flutter package that share an isolate apart.
final List<bool Function(String source)> _sharedApart = [
  _replacesWebView.hasMatch,
  (source) => _opensSockets.hasMatch(source) && _hasBinding.hasMatch(source),
  _opensSockets.hasMatch,
];

final RegExp _requiresOwnIsolate = RegExp(
  r'IOOverrides\.global\s*=|Directory\.current\s*=',
);

final RegExp _requiresOwnIsolateDart = RegExp(
  r'HttpOverrides\.global\s*=|AudioPlaybackPort\.hostFactory\s*=',
);

// Library-level package:test annotations apply only when the file is run as
// its own entrypoint, not when imported by a shard wrapper. `@TestOn('vm')` is
// a no-op on the VM runner we always invoke, so it stays shardable.
final RegExp _libraryTestAnnotation = RegExp(
  r"^\s*@(?:Skip|Timeout|OnPlatform|Tags)\b|^\s*@TestOn\(\s*(?!['"
  '"'
  r"]vm['"
  '"'
  r"]\s*\))",
  multiLine: true,
);

bool _isFlutterPackage(String packageDir) {
  final pubspec = File('$packageDir/pubspec.yaml');
  if (!pubspec.existsSync()) return true;
  return RegExp(
    r'^\s+sdk:\s*flutter\b',
    multiLine: true,
  ).hasMatch(pubspec.readAsStringSync());
}

Future<void> main(List<String> args) async {
  // Fixed rather than derived from the core count, so CI and every machine
  // group the same files and a failure caused by another file's leftover
  // state reproduces anywhere.
  var shardCount = 8;
  var packageDir = '.';
  final runnerArgs = <String>[];
  for (final arg in args) {
    if (arg.startsWith('--shards=')) {
      shardCount = int.parse(arg.substring('--shards='.length));
      if (shardCount < 1) {
        stderr.writeln('--shards must be at least 1.');
        exitCode = 64;
        return;
      }
    } else if (arg.startsWith('--package=')) {
      packageDir = arg.substring('--package='.length);
      if (packageDir.isEmpty) {
        stderr.writeln('--package must not be empty.');
        exitCode = 64;
        return;
      }
    } else {
      runnerArgs.add(arg);
    }
  }

  final isFlutter = _isFlutterPackage(packageDir);
  final testRoot = Directory('$packageDir/test');
  final testRootPath = testRoot.path.replaceAll(r'\', '/');
  final sources = <String, String>{
    for (final file in testRoot.listSync(recursive: true))
      if (file is File && file.path.endsWith('_test.dart'))
        'test/${file.path.replaceAll(r'\', '/').substring(testRootPath.length + 1)}':
            file.readAsStringSync(),
  };
  if (sources.isEmpty) {
    // Without files the runner would look for a suite of its own.
    stderr.writeln('No test files under ${testRoot.path}.');
    exitCode = 64;
    return;
  }
  final plan = planTestShards(
    sources,
    shardCount: shardCount,
    isFlutter: isFlutter,
  );

  // Under test/ so flutter_test_config.dart applies; per run so concurrent
  // runs in one checkout keep their own. A dedicated temp directory isolates
  // `dart_test.kernel.*` build artifacts so a failed or interrupted run never
  // leaves multi-GB kernel folders behind in the shared system TMPDIR.
  final shardDirectory = testRoot.createTempSync('.shards_');
  final tempDirectory = Directory.systemTemp.createTempSync('conduit_test_tmp_');
  final shardDirName = shardDirectory.uri.pathSegments.lastWhere(
    (segment) => segment.isNotEmpty,
  );
  final entrypoints = <String>[];
  Process? child;
  final subscriptions = <StreamSubscription<ProcessSignal>>[];

  void cleanup() {
    for (final dir in [shardDirectory, tempDirectory]) {
      if (dir.existsSync()) {
        try {
          dir.deleteSync(recursive: true);
        } on FileSystemException {
          // Best-effort cleanup; a racing file handle may still be closing.
        }
      }
    }
  }

  for (final signal in [
    ProcessSignal.sigint,
    if (!Platform.isWindows) ...[ProcessSignal.sighup, ProcessSignal.sigterm],
  ]) {
    subscriptions.add(
      signal.watch().listen((received) async {
        final running = child;
        if (running != null) {
          running.kill(received);
          await running.exitCode.timeout(
            const Duration(seconds: 5),
            onTimeout: () {
              running.kill(ProcessSignal.sigkill);
              return running.exitCode;
            },
          );
        }
        cleanup();
        final status = received == ProcessSignal.sigterm
            ? 143
            : received == ProcessSignal.sighup
            ? 129
            : 130;
        exit(status);
      }),
    );
  }

  try {
    for (var index = 0; index < plan.shards.length; index++) {
      final relativeEntrypoint = 'test/$shardDirName/shard_$index.dart';
      File('${shardDirectory.path}/shard_$index.dart').writeAsStringSync(
        renderShard(plan.shards[index], isFlutter: isFlutter),
      );
      entrypoints.add(relativeEntrypoint);
    }
    stdout.writeln(
      'Running ${sources.length} test files as ${plan.shards.length} shards '
      'and ${plan.standalone.length} standalone files.',
    );
    final executable = isFlutter
        ? (Platform.isWindows ? 'flutter.bat' : 'flutter')
        : (Platform.isWindows ? 'dart.bat' : 'dart');
    final process = await Process.start(
      executable,
      ['test', ...entrypoints, ...plan.standalone, ...runnerArgs],
      workingDirectory: packageDir,
      environment: isolatedTempEnvironment(tempDirectory.path),
      mode: ProcessStartMode.inheritStdio,
    );
    child = process;
    exitCode = await process.exitCode;
  } finally {
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    cleanup();
  }
}

/// Environment map that redirects temp directories to [tempPath] so test
/// kernel caches live under a per-run folder deleted on exit or signal.
Map<String, String> isolatedTempEnvironment(
  String tempPath, {
  Map<String, String>? base,
  bool? isWindows,
}) {
  final env = Map<String, String>.from(base ?? Platform.environment);
  env['TMPDIR'] = tempPath;
  if (isWindows ?? Platform.isWindows) {
    env['TEMP'] = tempPath;
    env['TMP'] = tempPath;
  }
  return env;
}

/// Test files grouped into combined entrypoints, plus the files that must
/// keep their own.
class TestShardPlan {
  const TestShardPlan(this.shards, this.standalone);

  /// Each shard's test file paths, heaviest shard first. Those that share an
  /// isolate apart are shards too.
  final List<List<String>> shards;

  /// Files that run as their own entrypoint.
  final List<String> standalone;
}

/// Splits [sources] (test file path to contents) into at most [shardCount]
/// runs of alphabetically adjacent files with similar total size. Adding a
/// file then moves only files near a shard boundary, so each file keeps
/// nearly the same neighbours from run to run. Files that share an isolate apart
/// come on top, a shard for each kind. Every file is scheduled exactly once.
TestShardPlan planTestShards(
  Map<String, String> sources, {
  required int shardCount,
  bool isFlutter = true,
}) {
  bool needsOwnIsolate(String source) =>
      _requiresOwnIsolate.hasMatch(source) ||
      _libraryTestAnnotation.hasMatch(source) ||
      (isFlutter ? _customTestBinding : _requiresOwnIsolateDart).hasMatch(
        source,
      );

  final paths = sources.keys.toList()..sort();
  final standalone = [
    for (final path in paths)
      if (needsOwnIsolate(sources[path]!)) path,
  ];
  final apart = [for (final _ in _sharedApart) <String>[]];
  final shardable = <String>[];
  for (final path in paths) {
    if (standalone.contains(path)) continue;
    final kind = isFlutter
        ? _sharedApart.indexWhere((isOfKind) => isOfKind(sources[path]!))
        : -1;
    (kind < 0 ? shardable : apart[kind]).add(path);
  }

  final total = shardable.fold(0, (sum, path) => sum + sources[path]!.length);
  final shards = <({int size, List<String> paths})>[];
  var current = <String>[];
  var size = 0;
  var cumulative = 0;
  for (final path in shardable) {
    final length = sources[path]!.length;
    // Cut where the running total lands nearest the next even split.
    final boundary = total * (shards.length + 1) / shardCount;
    if (current.isNotEmpty &&
        cumulative + length - boundary > boundary - cumulative) {
      shards.add((size: size, paths: current));
      current = <String>[];
      size = 0;
    }
    current.add(path);
    size += length;
    cumulative += length;
  }
  if (current.isNotEmpty) shards.add((size: size, paths: current));
  for (final paths in apart) {
    if (paths.isEmpty) continue;
    shards.add((
      size: paths.fold(0, (sum, path) => sum + sources[path]!.length),
      paths: paths,
    ));
  }
  shards.sort((a, b) => b.size.compareTo(a.size));

  final plan = TestShardPlan([
    for (final shard in shards) shard.paths,
  ], standalone);
  final scheduled = [...plan.shards.expand((paths) => paths), ...standalone];
  if (scheduled.length != paths.length ||
      !scheduled.toSet().containsAll(paths)) {
    throw StateError('Shard plan does not schedule every test file once.');
  }
  return plan;
}

/// The source of a shard entrypoint that runs each of [paths] (relative to
/// the package root) in a group named after the file.
String renderShard(List<String> paths, {bool isFlutter = true}) {
  final testImport = isFlutter
      ? 'package:flutter_test/flutter_test.dart'
      : 'package:test/test.dart';
  final buffer = StringBuffer()
    ..writeln('// Generated by tool/run_test_shards.dart. Do not edit.')
    ..writeln("import '$testImport';")
    ..writeln();
  for (var index = 0; index < paths.length; index++) {
    final relative = paths[index].replaceFirst('test/', '../');
    buffer.writeln("import '$relative' as t$index;");
  }
  buffer
    ..writeln()
    ..writeln('void main() {');
  for (var index = 0; index < paths.length; index++) {
    final name = paths[index].replaceFirst('test/', '');
    buffer.writeln("  group('$name', t$index.main);");
  }
  buffer.writeln('}');
  return buffer.toString();
}
