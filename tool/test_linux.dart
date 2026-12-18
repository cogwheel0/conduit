// Runs pure-Dart package tests inside a local Linux `dart` Docker container
// completely offline (`--network=none`), mounting the checkout and pub cache
// read-only, to catch macOS-vs-Linux differences (such as `InternetAddress`
// parsing, path handling, or POSIX errno differences) before pushing to CI.
//
//   dart run tool/test_linux.dart --package=packages/conduit_core test/foo_test.dart
//   dart run tool/test_linux.dart [--image=dart:3.14.0] <package-dir> [test args...]
//
// Requires Docker and a locally pulled `dart` image (no network access is
// used). Pure-Dart tests that load native SQLite assets still need a Linux
// `libsqlite3.so`; this runner is intended for fast pre-push checks of
// platform-sensitive pure-Dart code.
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Result of remapping host paths in `.dart_tool/package_config.json` to
/// container paths (`/work` and `/root/.pub-cache`).
class RewrittenPackageConfig {
  const RewrittenPackageConfig(this.configJson, this.testBinPath);

  final String configJson;
  final String testBinPath;
}

/// Remaps file URIs under [repoRoot] and [pubCacheDir] in [jsonSource] to
/// `/work` and `/root/.pub-cache`, and returns the container path to
/// `package:test`'s `bin/test.dart`.
RewrittenPackageConfig rewritePackageConfig(
  String jsonSource, {
  required String repoRoot,
  required String pubCacheDir,
}) {
  final decoded = jsonDecode(jsonSource) as Map<String, dynamic>;
  final packages = decoded['packages'] as List<dynamic>;
  final repoPrefix = Uri.directory(p.normalize(repoRoot)).toString().replaceAll(
    RegExp(r'/$'),
    '',
  );
  final pubPrefix = Uri.directory(p.normalize(pubCacheDir))
      .toString()
      .replaceAll(RegExp(r'/$'), '');

  final containerConfigDir = Uri.directory('/work/.dart_tool/');
  String? testBinPath;
  for (final raw in packages) {
    final pkg = raw as Map<String, dynamic>;
    final uri = pkg['rootUri'] as String?;
    if (uri == null) continue;
    var mapped = uri;
    if (uri == pubPrefix || uri.startsWith('$pubPrefix/')) {
      mapped = 'file:///root/.pub-cache${uri.substring(pubPrefix.length)}';
      pkg['rootUri'] = mapped;
    } else if (uri == repoPrefix || uri.startsWith('$repoPrefix/')) {
      mapped = 'file:///work${uri.substring(repoPrefix.length)}';
      pkg['rootUri'] = mapped;
    } else if (!Uri.parse(uri).hasScheme) {
      mapped = containerConfigDir
          .resolve(uri)
          .toString()
          .replaceAll(RegExp(r'/$'), '');
      pkg['rootUri'] = mapped;
    }
    if (pkg['name'] == 'test') {
      final path = Uri.parse(mapped).path.replaceAll(RegExp(r'/$'), '');
      testBinPath = '$path/bin/test.dart';
    }
  }
  if (testBinPath == null) {
    throw StateError('package:test not found in package_config.json.');
  }
  return RewrittenPackageConfig(jsonEncode(decoded), testBinPath);
}

/// Builds the `docker run` argument list for an offline Linux Dart test run.
List<String> buildDockerArgs({
  required String repoRoot,
  required String pubCacheDir,
  required String packageConfigPath,
  required String packageDir,
  required String testBinPath,
  required String image,
  required List<String> testArgs,
}) {
  final normalizedPkg = packageDir.replaceAll(RegExp(r'^/+|/+$'), '');
  return [
    'run',
    '--rm',
    '--pull=never',
    '--network=none',
    '-v',
    '$repoRoot:/work:ro',
    '-v',
    '$pubCacheDir:/root/.pub-cache:ro',
    '--tmpfs',
    '/tmp:rw,mode=1777',
    '--tmpfs',
    '/work/$normalizedPkg/.dart_tool:rw,mode=1777',
    '-v',
    '$packageConfigPath:/work/.dart_tool/package_config.json:ro',
    '-e',
    'PUB_CACHE=/root/.pub-cache',
    '-e',
    'TMPDIR=/tmp',
    '-w',
    '/work/$normalizedPkg',
    image,
    'dart',
    '--packages=/work/.dart_tool/package_config.json',
    testBinPath,
    ...testArgs,
  ];
}

String _defaultDartImage() {
  final version = Platform.version.split(' ').first;
  return 'dart:$version';
}

Future<void> main(List<String> args) async {
  String? packageDir;
  var image = _defaultDartImage();
  final testArgs = <String>[];
  for (final arg in args) {
    if (arg.startsWith('--package=')) {
      packageDir = arg.substring('--package='.length);
    } else if (arg.startsWith('--image=')) {
      image = arg.substring('--image='.length);
    } else if (arg == '-h' || arg == '--help') {
      stdout.writeln(
        'Usage: dart run tool/test_linux.dart [--image=dart:X.Y.Z] '
        '--package=<packages/name> [test args...]',
      );
      return;
    } else if (packageDir == null && !arg.startsWith('-')) {
      packageDir = arg;
    } else {
      testArgs.add(arg);
    }
  }

  if (packageDir == null || packageDir.isEmpty || packageDir == '.') {
    stderr.writeln(
      'Specify a pure-Dart package directory (for example --package=packages/conduit_core).',
    );
    exitCode = 64;
    return;
  }

  final repoRoot = Directory.current.absolute.path;
  final configFile = File(p.join(repoRoot, '.dart_tool', 'package_config.json'));
  if (!configFile.existsSync()) {
    stderr.writeln(
      'Missing .dart_tool/package_config.json. Run `dart tool/setup_worktree.dart` first.',
    );
    exitCode = 1;
    return;
  }

  final pubCacheDir =
      Platform.environment['PUB_CACHE'] ??
      p.join(Platform.environment['HOME'] ?? '', '.pub-cache');
  if (!Directory(pubCacheDir).existsSync()) {
    stderr.writeln('Cannot find pub cache at $pubCacheDir.');
    exitCode = 1;
    return;
  }

  final imageCheck = await Process.run('docker', ['image', 'inspect', image]);
  if (imageCheck.exitCode != 0) {
    stderr.writeln(
      'Docker image "$image" is not available locally (offline mode never pulls).\n'
      'Pass --image=<local-dart-image> or pull it once with `docker pull $image`.',
    );
    exitCode = 1;
    return;
  }

  final rewritten = rewritePackageConfig(
    configFile.readAsStringSync(),
    repoRoot: repoRoot,
    pubCacheDir: pubCacheDir,
  );
  final tempDir = Directory.systemTemp.createTempSync('conduit_linux_test_');
  try {
    final cfgFile = File(p.join(tempDir.path, 'package_config.json'))
      ..writeAsStringSync(rewritten.configJson);
    final dockerArgs = buildDockerArgs(
      repoRoot: repoRoot,
      pubCacheDir: pubCacheDir,
      packageConfigPath: cfgFile.path,
      packageDir: packageDir,
      testBinPath: rewritten.testBinPath,
      image: image,
      testArgs: testArgs,
    );
    final process = await Process.start(
      'docker',
      dockerArgs,
      mode: ProcessStartMode.inheritStdio,
    );
    exitCode = await process.exitCode;
  } finally {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  }
}
