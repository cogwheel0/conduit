import 'dart:io';

/// Writes [content] to [path], relative to the repository root, unless it is
/// already there. With `--check` in [args] it writes nothing and exits 1
/// when the file is stale, naming [script] as the way to regenerate it.
void exportGeneratedFile(
  List<String> args, {
  required String path,
  required String content,
  required String script,
}) {
  final file = File('${_repoRoot().path}/$path');
  final current = file.existsSync() ? file.readAsStringSync() : null;
  if (args.contains('--check')) {
    if (current != content) {
      stderr.writeln('$path is stale; run dart run $script');
      exitCode = 1;
    }
    return;
  }
  if (current == content) {
    stdout.writeln('$path is up to date');
    return;
  }
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(content);
  stdout.writeln('wrote $path');
}

/// The repository root: the nearest ancestor of the working directory, or of
/// this script, that holds `packages/conduit_theme`.
Directory _repoRoot() {
  for (final start in <Directory>[
    Directory.current,
    File.fromUri(Platform.script).parent,
  ]) {
    var dir = start.absolute;
    while (true) {
      if (Directory('${dir.path}/packages/conduit_theme').existsSync()) {
        return dir;
      }
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
  }
  stderr.writeln('run this from inside the conduit repository');
  exit(64);
}
