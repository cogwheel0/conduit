// Caps hand-written Dart, Swift, Rust and Kotlin files, tests included, at
// [maxLines] lines. tool/file_length_allowlist.yaml lists the files already
// over it, each with a ceiling. A listed file may shrink but not grow, a file
// back under the cap leaves the list, and no file joins it.
//
//   dart tool/file_length_check.dart                   check against HEAD's list
//   dart tool/file_length_check.dart --base-ref <ref>  check against <ref>'s list
//   dart tool/file_length_check.dart --write           rewrite the list from today's counts
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

const int maxLines = 1500;
const String allowlistPath = 'tool/file_length_allowlist.yaml';

const _extensions = {'.dart', '.swift', '.rs', '.kt'};

/// Generated, vendored and reference code, which nobody shortens by hand.
const _skippedPrefixes = [
  'lib/l10n/',
  'third_party/',
  'openwebui-src/',
  'librechat-src/',
  'hermes-src/',
];
const _generatedSuffixes = [
  '.g.dart',
  '.freezed.dart',
  '.g.swift',
  '.g.kt',
  '.generated.swift',
];
const _generatedNames = {
  'Generated.swift',
  'generated.rs',
  'WireEntries.swift',
  'wire_entries.rs',
};
const _generatedPaths = {
  'packages/conduit_core/lib/l10n/core_strings.dart',
  'packages/conduit_protocol/lib/src/generated/wire_entries.dart',
  'packages/conduit_protocol/test/src/protocol_goldens.dart',
};

/// Whether the cap applies to [path], a repository path with `/`.
bool isCapped(String path) {
  if (!_extensions.contains(p.posix.extension(path))) return false;
  if (_skippedPrefixes.any(path.startsWith)) return false;
  if (path.split('/').contains('vendor')) return false;
  if (_generatedSuffixes.any(path.endsWith)) return false;
  if (_generatedNames.contains(p.posix.basename(path))) return false;
  return !_generatedPaths.contains(path);
}

/// Lines as `wc -l` counts them, plus a last line with no newline.
int countLines(String text) {
  final newlines = '\n'.allMatches(text).length;
  return text.isEmpty || text.endsWith('\n') ? newlines : newlines + 1;
}

Map<String, int> readAllowlist(String source) {
  final document = loadYaml(source);
  final files = document is YamlMap ? document['files'] : null;
  if (document is! YamlMap || document['version'] != 1 || files is! YamlMap) {
    throw const FormatException('Invalid file length allow-list');
  }
  final result = <String, int>{};
  for (final MapEntry(:key, :value) in files.entries) {
    if (key is! String || value is! int) {
      throw FormatException('Invalid entry: $key: $value');
    }
    result[key] = value;
  }
  return result;
}

/// Errors for [lengths], each capped file's line count, against [allowlist].
List<String> checkLengths(
  Map<String, int> lengths,
  Map<String, int> allowlist,
) {
  final errors = <String>[];
  for (final MapEntry(key: path, value: lines) in lengths.entries) {
    final ceiling = allowlist[path];
    if (ceiling == null) {
      if (lines > maxLines) {
        errors.add(
          '$path is $lines lines, over the cap of $maxLines. Split it.',
        );
      }
    } else if (lines > ceiling) {
      errors.add(
        '$path grew to $lines lines, past its ceiling of $ceiling. '
        'Split it rather than raise the ceiling.',
      );
    } else if (lines <= maxLines) {
      errors.add(
        '$path is $lines lines, under the cap: remove it from $allowlistPath.',
      );
    }
  }
  for (final path in allowlist.keys) {
    if (!lengths.containsKey(path)) {
      errors.add(
        '$path is gone or no longer capped: remove it from $allowlistPath.',
      );
    }
  }
  return errors;
}

/// Errors for entries [candidate] adds to, or raises above, [baseline].
/// [lengthAtBase] gives a file's lines on the baseline: an entry may be as
/// high as the file already was there, which is how the list catches up with
/// a base branch that grew a file before the list reached it.
List<String> checkAllowlistGrowth(
  Map<String, int> baseline,
  Map<String, int> candidate, {
  int? Function(String path)? lengthAtBase,
}) => [
  for (final MapEntry(key: path, value: ceiling) in candidate.entries)
    if (ceiling > (baseline[path] ?? maxLines) &&
        ceiling > (lengthAtBase?.call(path) ?? 0))
      baseline[path] == null
          ? '$path joined $allowlistPath; the list only shrinks'
          : '$path: ceiling raised from ${baseline[path]} to $ceiling',
];

String formatAllowlist(Map<String, int> lengths) {
  final over = lengths.entries.where((e) => e.value > maxLines).toList()
    ..sort((a, b) => a.key.compareTo(b.key));
  return [
    '# Files allowed over the $maxLines-line cap that',
    '# tool/file_length_check.dart enforces, each with the most lines it may',
    '# have. This list only shrinks.',
    'version: 1',
    over.isEmpty ? 'files: {}' : 'files:',
    for (final entry in over) '  ${entry.key}: ${entry.value}',
    '',
  ].join('\n');
}

String? _git(List<String> args, String root) {
  final result = Process.runSync('git', [
    '-c',
    'core.quotepath=off',
    ...args,
  ], workingDirectory: root);
  return result.exitCode == 0 ? result.stdout as String : null;
}

Future<void> main(List<String> args) async {
  var root = Directory.current.path;
  var write = false;
  String? baseRef;
  for (var i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--root':
        root = args[++i];
      case '--base-ref':
        baseRef = args[++i];
      case '--write':
        write = true;
      default:
        stderr.writeln('Unknown argument: ${args[i]}');
        exitCode = 64;
        return;
    }
  }

  final listed = _git([
    'ls-files',
    '-z',
    '--cached',
    '--others',
    '--exclude-standard',
  ], root);
  if (listed == null) {
    stderr.writeln('Cannot list the files: git failed.');
    exitCode = 1;
    return;
  }
  final lengths = <String, int>{
    for (final path in listed.split('\x00').toSet())
      if (isCapped(path) && File(p.join(root, path)).existsSync())
        path: countLines(File(p.join(root, path)).readAsStringSync()),
  };

  final file = File(p.join(root, allowlistPath));
  if (write) {
    file.writeAsStringSync(formatAllowlist(lengths));
    return;
  }

  final errors = <String>[];
  try {
    final allowlist = readAllowlist(file.readAsStringSync());
    errors.addAll(checkLengths(lengths, allowlist));
    final previous = _git([
      'show',
      '${baseRef ?? 'HEAD'}:$allowlistPath',
    ], root);
    if (previous != null) {
      errors.addAll(
        checkAllowlistGrowth(
          readAllowlist(previous),
          allowlist,
          lengthAtBase: (path) {
            final text = _git(['show', '${baseRef ?? 'HEAD'}:$path'], root);
            return text == null ? null : countLines(text);
          },
        ),
      );
    } else if (_git(['rev-parse', '--verify', baseRef ?? 'HEAD'], root) ==
        null) {
      errors.add('Invalid baseline ref: $baseRef');
    }
  } on Exception catch (error) {
    errors.add('$error');
  }
  errors.forEach(stderr.writeln);
  stdout.writeln(
    'file length: ${lengths.length} files, '
    '${lengths.values.where((n) => n > maxLines).length} over $maxLines lines; '
    '${errors.length} errors',
  );
  if (errors.isNotEmpty) exitCode = 1;
}
