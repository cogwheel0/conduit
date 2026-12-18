// Build receipts and a ledger of what was verified on which sources.
//
//   dart run tool/evidence.dart built <target>   after a build: write its receipt
//   dart run tool/evidence.dart check <target>   before a run: exit 1 when the
//                                                 build is older than its sources
//   dart run tool/evidence.dart record <target> <name> <pass|fail|skip>
//   dart run tool/evidence.dart --draft [--affected-tests] [<ref>]
//                                                 what was and was not verified
//
// A target is ios-sim, android-play, android-foss or mac, or `source` for a
// check that reads the whole checkout. tool/check_changed.dart records its
// own steps under `source`.
//
// The receipts and the ledger live in .t3/, which git ignores. They hold
// target names, labels, outcomes, paths, hashes and commits: never command
// output or anything a label could not carry.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'affected_tests.dart' show ImportGraph;
import 'check_changed.dart' show DesktopWorkspace, Workspace, planChecks;

const String sourceTarget = 'source';

/// The command BUILDING.md or BUILDING-DESKTOP.md gives for each build,
/// run from the repository root.
const Map<String, String> rebuildCommands = {
  'ios-sim': 'XCODE_XCCONFIG_FILE="\$PWD/ios/Flutter/ArmOnly.xcconfig" flutter run -d ios',
  'android-play': 'flutter run -d android',
  'android-foss': 'flutter build apk --release -P conduitPushVariant=foss',
  'mac':
      '(cd apps/daemon && dart build cli) && '
      '(cd desktop && crates/app/run.sh --build-only)',
};

const String receiptsDirectory = '.t3/build-receipts';
const String ledgerPath = '.t3/evidence.jsonl';

/// Paths that start with one of [include] and none of [exclude]. Each entry
/// is a file or a directory, without a trailing slash.
class Inputs {
  const Inputs(this.include, [this.exclude = const []]);

  final List<String> include;
  final List<String> exclude;

  bool matches(String path) {
    bool under(String entry) => path == entry || path.startsWith('$entry/');
    return include.any(under) && !exclude.any(under) && !_notBuilt(path);
  }

  Inputs operator +(Inputs other) =>
      Inputs([...include, ...other.include], [...exclude, ...other.exclude]);
}

/// What CI's filters list but no build reads: tests and their goldens, the
/// repository's tools and CI itself.
bool _notBuilt(String path) {
  final segments = path.split('/');
  return segments.any(const {'test', 'tests', 'goldens'}.contains) ||
      const {'.github', 'tool'}.contains(segments.first) ||
      segments.last == 'analysis_options.yaml';
}

/// The paths of the `<output>=$(touches …)` line in ci.yml's changes job.
Inputs ciFilter(String ciYaml, String output) {
  final line = RegExp(
    r'^\s*echo "'
    '$output'
    r'=\$\(touches (.*)\)"$',
    multiLine: true,
  ).firstMatch(ciYaml);
  if (line == null) {
    throw FormatException('ci.yml has no `$output` filter');
  }
  final include = <String>[], exclude = <String>[];
  for (final token in line.group(1)!.split(RegExp(r'\s+'))) {
    final path = token.replaceAll("'", '');
    if (path.startsWith(':(exclude)')) {
      exclude.add(path.substring(':(exclude)'.length));
    } else if (path.isNotEmpty) {
      include.add(path);
    }
  }
  return Inputs(include, exclude);
}

/// The `on: push: paths:` of desktop.yml.
Inputs desktopWorkflowFilter(String desktopYaml) {
  final push = RegExp(
    r'^  push:\n((?:    .*\n|\s*\n)*)',
    multiLine: true,
  ).firstMatch(desktopYaml);
  final paths = [
    for (final match in RegExp(
      r"^\s+- '([^']+)'",
      multiLine: true,
    ).allMatches(push?.group(1) ?? ''))
      match.group(1)!.replaceFirst(RegExp(r'/\*\*$'), ''),
  ];
  if (paths.isEmpty) {
    throw const FormatException('desktop.yml has no push paths');
  }
  return Inputs(paths);
}

/// Each build target's inputs, from the path filters CI already keeps:
/// the phone builds from the `mobile` filter (plus ios/, or the `android`
/// filter), the Mac app from the Desktop workflow's and conduitd's.
///
/// The phone builds also read what those filters leave out: the notices
/// pubspec.yaml bundles as an asset, and on iOS the Go sources the Runner
/// scheme builds into ConduitTailscale.xcframework (the `android` filter has
/// them).
Map<String, Inputs> targetInputs({
  required String ciYaml,
  required String desktopYaml,
}) {
  final mobile = ciFilter(ciYaml, 'mobile');
  const notices = Inputs(['THIRD_PARTY_NOTICES.md']);
  final android = mobile + ciFilter(ciYaml, 'android') + notices;
  return {
    'ios-sim': mobile + notices + const Inputs(['ios', 'native/tailscale']),
    'android-play': android,
    'android-foss': android,
    'mac': desktopWorkflowFilter(desktopYaml) + ciFilter(ciYaml, 'daemon'),
  };
}

Map<String, Inputs> readTargetInputs([String root = '.']) => targetInputs(
  ciYaml: File('$root/.github/workflows/ci.yml').readAsStringSync(),
  desktopYaml: File('$root/.github/workflows/desktop.yml').readAsStringSync(),
);

/// The files of [files] that [inputs] covers, or all of them for null.
Map<String, String> select(Map<String, String> files, Inputs? inputs) => {
  for (final entry in files.entries)
    if (inputs == null || inputs.matches(entry.key)) entry.key: entry.value,
};

/// One hash for a set of path-to-blob entries, independent of order.
String inputHash(Map<String, String> files) {
  final paths = files.keys.toList()..sort();
  final text = StringBuffer();
  for (final path in paths) {
    text
      ..write(path)
      ..write('\u0000')
      ..write(files[path])
      ..write('\n');
  }
  return sha256
      .convert(utf8.encode(text.toString()))
      .toString()
      .substring(0, 16);
}

/// What differs between a receipt's files and the files now.
List<String> changedFiles(Map<String, String> before, Map<String, String> now) {
  return {
    for (final path in {...before.keys, ...now.keys})
      if (before[path] != now[path])
        '$path (${!before.containsKey(path)
            ? 'added'
            : !now.containsKey(path)
            ? 'removed'
            : 'changed'})',
  }.toList()..sort();
}

/// Every tracked file and every untracked file git does not ignore, as path
/// to the blob id of what is on disk now. A submodule is the commit checked
/// out in it.
/// Only files that differ from the index are read and hashed.
Map<String, String> checkoutFiles([String root = '.']) {
  final files = <String, String>{};
  for (final entry in _gitZ(['ls-files', '-s'], root)) {
    // <mode> <blob> <stage>\t<path>
    final tab = entry.indexOf('\t');
    final path = entry.substring(tab + 1);
    files[path] = entry.split(' ')[1];
    // A submodule counts as the commit checked out in it, which is what a
    // build reads; after a branch switch the index can pin another.
    // An empty submodule folder has no `.git`, and git there would answer
    // with this repository's own commit.
    if (entry.startsWith('160000 ') &&
        FileSystemEntity.typeSync('$root/$path/.git') !=
            FileSystemEntityType.notFound) {
      final head = Process.runSync('git', [
        'rev-parse',
        'HEAD',
      ], workingDirectory: '$root/$path');
      if (head.exitCode == 0) files[path] = (head.stdout as String).trim();
    }
  }
  final dirty = {
    ..._gitZ([
      'diff',
      '--name-only',
      '--no-renames',
      '--ignore-submodules',
    ], root),
    ..._gitZ(['ls-files', '--others', '--exclude-standard'], root),
  };
  final present = <String>[];
  for (final path in dirty) {
    final type = FileSystemEntity.typeSync('$root/$path', followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      files.remove(path);
    } else if (type != FileSystemEntityType.directory) {
      present.add(path);
    }
  }
  for (var start = 0; start < present.length; start += 500) {
    final chunk = present.skip(start).take(500).toList();
    final result = Process.runSync('git', [
      'hash-object',
      '--',
      ...chunk,
    ], workingDirectory: root);
    if (result.exitCode != 0) {
      throw ProcessException('git', ['hash-object'], '${result.stderr}');
    }
    final blobs = LineSplitter.split(result.stdout as String).toList();
    for (var i = 0; i < chunk.length; i++) {
      files[chunk[i]] = blobs[i];
    }
  }
  return files;
}

/// A build target's receipt, or the ledger's view of one.
class Receipt {
  const Receipt(this.target, this.head, this.hash, this.files);

  factory Receipt.fromJson(Map<String, Object?> json) => Receipt(
    json['target']! as String,
    json['head']! as String,
    json['inputs']! as String,
    (json['files']! as Map).cast<String, String>(),
  );

  final String target;
  final String head;
  final String hash;
  final Map<String, String> files;

  Map<String, Object?> toJson() => {
    'target': target,
    'head': head,
    'inputs': hash,
    'files': files,
  };
}

/// Why the Tailscale library an iOS simulator build links is not current,
/// or null when it is or the build links none. Without Go,
/// native/tailscale/ensure_ios.sh links the library built before and marks
/// the build's settings, so the app's build alone cannot say the native code
/// is current.
String? staleTailscaleLibrary([String root = '.']) {
  final settings = File('$root/ios/Frameworks/ConduitTailscale.xcconfig');
  final library = Directory(
    '$root/ios/Frameworks/ConduitTailscale.xcframework',
  );
  if (!settings.existsSync() || !library.existsSync()) return null;
  final written = settings.readAsStringSync();
  if (!written.contains('CONDUIT_TAILSCALE_LDFLAGS')) return null;
  // The mark stays until a build runs the script again, so a library rebuilt
  // by hand afterwards does not clear it.
  if (written.contains('CONDUIT_TAILSCALE_STALE = YES')) {
    return 'the last build linked a Tailscale library older than its '
        'sources, as no Go toolchain was found: $_rebuildLibrary';
  }
  final built = library.statSync().modified;
  final sources = Directory('$root/native/tailscale');
  if (sources.existsSync()) {
    for (final entity in sources.listSync()) {
      final name = entity.uri.pathSegments.last;
      if (entity is File &&
          (name.endsWith('.go') ||
              const {'go.mod', 'go.sum', 'build.sh'}.contains(name)) &&
          entity.statSync().modified.isAfter(built)) {
        return 'native/tailscale/$name is newer than the Tailscale library '
            'the build links: $_rebuildLibrary';
      }
    }
  }
  final app = _newestSimulatorApp(root);
  if (app == null) {
    return 'no simulator build of the app is in build/ios to compare with '
        'its Tailscale library (Xcode.app builds elsewhere); build it with '
        '`flutter build ios --simulator` or `flutter run`';
  }
  if (built.isAfter(app)) {
    return 'the app was built before its Tailscale library was rebuilt, so '
        'it links the one before: build the app again';
  }
  return null;
}

const _rebuildLibrary =
    'install Go or run native/tailscale/build.sh ios, then build the app again';

/// When the newest simulator build of the app in build/ios last linked its
/// code: `flutter build`'s copy or the products of the build Flutter runs.
/// An app Xcode.app builds into its own DerivedData is not seen.
DateTime? _newestSimulatorApp(String root) {
  DateTime? newest;
  for (final app in const [
    'build/ios/iphonesimulator/Runner.app',
    'build/ios/Debug-iphonesimulator/Runner.app',
  ]) {
    for (final binary in const ['Runner.debug.dylib', 'Runner']) {
      final file = File('$root/$app/$binary');
      if (!file.existsSync()) continue;
      final modified = file.statSync().modified;
      if (newest == null || modified.isAfter(newest)) newest = modified;
    }
  }
  return newest;
}

/// Why a build is not fresh, as lines to print; empty when it is fresh.
List<String> staleness(
  String target,
  Receipt? receipt,
  Map<String, String> now, {
  int limit = 10,
}) {
  final rebuild = ['Rebuild it:', '  ${rebuildCommands[target]}'];
  if (receipt == null) {
    return [
      'No receipt for $target. Build it, then run '
          '`dart run tool/evidence.dart built $target`.',
      ...rebuild,
    ];
  }
  final changed = changedFiles(receipt.files, now);
  if (changed.isEmpty) return const [];
  return [
    '$target was built at ${_short(receipt.head)}; ${changed.length} of its '
        'input files changed since:',
    for (final path in changed.take(limit)) '  $path',
    if (changed.length > limit) '  and ${changed.length - limit} more',
    ...rebuild,
    'Then run `dart run tool/evidence.dart built $target`.',
  ];
}

/// One line of the ledger.
class Entry {
  const Entry({
    required this.kind,
    required this.target,
    required this.name,
    required this.outcome,
    required this.head,
    required this.inputs,
    this.step = '',
    this.at = '',
  });

  factory Entry.fromJson(Map<String, Object?> json) => Entry(
    kind: json['kind']! as String,
    target: json['target']! as String,
    name: json['name']! as String,
    outcome: json['outcome']! as String,
    head: json['head']! as String,
    inputs: json['inputs']! as String,
    step: json['step'] as String? ?? '',
    at: json['at'] as String? ?? '',
  );

  /// `check` from tool/check_changed.dart; `record` from the command line.
  final String kind;
  final String target;
  final String name;
  final String outcome;
  final String head;
  final String inputs;

  /// A check's [stepIdentity], which tells apart two steps with one name,
  /// such as `Test app (1 file)` over different files. Empty for a record.
  final String step;
  final String at;

  Map<String, Object?> toJson() => {
    'at': at,
    'kind': kind,
    'target': target,
    'name': name,
    'outcome': outcome,
    'head': head,
    'inputs': inputs,
    if (step.isNotEmpty) 'step': step,
  };
}

/// A hash of what a check_changed.dart step runs and where. The ledger keeps
/// the hash rather than the command: it needs only to compare steps, and so
/// holds no arguments at all.
String stepIdentity(String directory, List<String> command) => sha256
    .convert(utf8.encode(jsonEncode([directory, ...command])))
    .toString()
    .substring(0, 16);

/// Whether [name] is a short label rather than something that could carry a
/// command line, an address or a path.
bool isPlainLabel(String name) =>
    RegExp(r'^[A-Za-z0-9][A-Za-z0-9 _(),-]{0,59}$').hasMatch(name);

/// The ledger for a pull request body: what ran on [hashes] (each target's
/// input hash now), what ran only on older sources, and what the branch's
/// changes reach that nothing covered. [checks] are the step names
/// tool/check_changed.dart picks for the branch, with their [stepIdentity],
/// and [reached] the build targets its changed files are inputs of. A
/// skipped entry is not verification, whatever its sources.
String draft({
  required List<Entry> ledger,
  required Map<String, String> hashes,
  required String head,
  required List<(String name, String step)> checks,
  required List<String> reached,
  required List<String> leftToCi,
}) {
  // The latest entry for each target, name and step.
  final latest = <(String, String, String), Entry>{
    for (final entry in ledger) (entry.target, entry.name, entry.step): entry,
  };
  String label(Entry entry) => entry.target == sourceTarget
      ? entry.name
      : '${entry.target}: ${entry.name}';
  final ran = [
    for (final entry in latest.values)
      if (entry.outcome != 'skip') entry,
  ];
  final current = [
    for (final entry in ran)
      if (hashes[entry.target] == entry.inputs) entry,
  ];
  final stale = [
    for (final entry in ran)
      if (hashes[entry.target] != entry.inputs) entry,
  ];
  final uncovered = [
    for (final entry in latest.values)
      if (entry.outcome == 'skip') 'skipped: ${label(entry)}',
    for (final (name, step) in checks)
      if (!latest.containsKey((sourceTarget, name, step))) 'check: $name',
    for (final target in reached)
      if (!ran.any((e) => e.target == target && e.outcome == 'pass'))
        'real-app pass on $target',
  ];

  final lines = <String>[];
  void section(String title, Iterable<String> items) {
    if (items.isEmpty) return;
    if (lines.isNotEmpty) lines.add('');
    lines
      ..add(title)
      ..addAll(items.map((item) => '- $item'));
  }

  section('Verified on these sources (${_short(head)}):', [
    for (final entry in current) '${entry.outcome}  ${label(entry)}',
  ]);
  section('Verified only on older sources:', [
    for (final entry in stale)
      '${entry.outcome}  ${label(entry)} (at ${_short(entry.head)})',
  ]);
  section('Not verified here:', [
    ...uncovered,
    if (leftToCi.isNotEmpty) 'left to CI: ${leftToCi.join('; ')}',
  ]);
  return lines.isEmpty ? 'Nothing was verified.' : lines.join('\n');
}

/// The commit and the hash of the whole checkout, taken before checks run
/// so their results can be stamped with what they read. Null when git fails.
(String head, String inputs)? sourcesNow() {
  try {
    return (
      _git(['rev-parse', 'HEAD']) ?? 'unknown',
      inputHash(checkoutFiles()),
    );
  } on Object {
    return null;
  }
}

/// The ledger entries for check results run on [before], or null when the
/// checkout is no longer [before] and so an earlier step may have read other
/// sources than a later one.
List<Entry>? checkEntries(
  List<(String name, String step, String outcome)> results, {
  required (String head, String inputs)? before,
  required (String head, String inputs)? after,
  required String at,
}) {
  if (before == null || after == null || before.$2 != after.$2) return null;
  return [
    for (final (name, step, outcome) in results)
      Entry(
        kind: 'check',
        target: sourceTarget,
        name: name,
        outcome: outcome,
        head: before.$1,
        inputs: before.$2,
        step: step,
        at: at,
      ),
  ];
}

/// Appends [results] to the ledger, stamped with [before], if the sources
/// did not change while they ran. Never throws: a check's result does not
/// depend on its record.
void recordChecks(
  List<(String name, String step, String outcome)> results, {
  required (String head, String inputs)? before,
}) {
  try {
    final entries = checkEntries(
      results,
      before: before,
      after: sourcesNow(),
      at: DateTime.now().toUtc().toIso8601String(),
    );
    if (entries == null) {
      stderr.writeln(
        'Not recorded in $ledgerPath: the sources changed while the checks '
        'ran. Run them again to record them.',
      );
      return;
    }
    _append(entries);
  } on Object catch (error) {
    stderr.writeln('Could not record the results in $ledgerPath: $error');
  }
}

void _append(List<Entry> entries) {
  Directory('.t3').createSync();
  File(ledgerPath).writeAsStringSync(
    entries.map((entry) => '${jsonEncode(entry.toJson())}\n').join(),
    mode: FileMode.append,
  );
}

List<Entry> _readLedger() {
  final file = File(ledgerPath);
  if (!file.existsSync()) return const [];
  return [
    for (final line in file.readAsLinesSync())
      if (line.trim().isNotEmpty)
        Entry.fromJson(jsonDecode(line) as Map<String, Object?>),
  ];
}

Receipt? _readReceipt(String target) {
  final file = File('$receiptsDirectory/$target.json');
  if (!file.existsSync()) return null;
  return Receipt.fromJson(
    jsonDecode(file.readAsStringSync()) as Map<String, Object?>,
  );
}

const String _usage = '''
Usage:
  dart run tool/evidence.dart built <target>
  dart run tool/evidence.dart check <target>
  dart run tool/evidence.dart record <target> <name> <pass|fail|skip>
  dart run tool/evidence.dart --draft [--affected-tests] [<ref>]
Targets: ios-sim, android-play, android-foss, mac; `record` also takes source.''';

Future<void> main(List<String> args) async {
  if (!File('pubspec.yaml').existsSync() || !Directory('tool').existsSync()) {
    stderr.writeln('Run this from the repository root.');
    exitCode = 64;
    return;
  }
  int usage([String? why]) {
    if (why != null) stderr.writeln(why);
    stderr.writeln(_usage);
    return 64;
  }

  final command = args.firstOrNull;
  final rest = args.skip(1).toList();
  final targets = readTargetInputs();
  final head = _git(['rev-parse', 'HEAD']) ?? 'unknown';

  switch (command) {
    case 'built' || 'check' when rest.length == 1:
      final target = rest.single;
      if (!targets.containsKey(target)) {
        exitCode = usage('Unknown build target: $target');
        return;
      }
      final now = select(checkoutFiles(), targets[target]);
      if (command == 'built') {
        final stale = target == 'ios-sim' ? staleTailscaleLibrary() : null;
        if (stale != null) {
          stderr.writeln('Not recorded: $stale.');
          exitCode = 1;
          return;
        }
        Directory(receiptsDirectory).createSync(recursive: true);
        File('$receiptsDirectory/$target.json').writeAsStringSync(
          jsonEncode(Receipt(target, head, inputHash(now), now).toJson()),
        );
        stdout.writeln(
          'Recorded the $target build of ${_short(head)} '
          '(inputs ${inputHash(now)}).',
        );
        return;
      }
      final problems = staleness(target, _readReceipt(target), now);
      if (problems.isEmpty) {
        stdout.writeln('$target is built from the current sources.');
      } else {
        stderr.writeln(problems.join('\n'));
        exitCode = 1;
      }
    case 'record' when rest.length == 3:
      final [target, name, outcome] = rest;
      if (target != sourceTarget && !targets.containsKey(target)) {
        exitCode = usage('Unknown target: $target');
        return;
      }
      if (!isPlainLabel(name)) {
        exitCode = usage(
          'The name is a short label such as "chat smoke": letters, digits, '
          'spaces and _-(),, up to 60 characters. No commands, addresses or '
          'paths.',
        );
        return;
      }
      if (!const {'pass', 'fail', 'skip'}.contains(outcome)) {
        exitCode = usage('The outcome is pass, fail or skip.');
        return;
      }
      final files = checkoutFiles();
      final now = select(files, targets[target]);
      if (target != sourceTarget) {
        final problems = staleness(target, _readReceipt(target), now);
        if (problems.isNotEmpty) {
          stderr
            ..writeln('Not recorded: a run on a stale build proves nothing.')
            ..writeln(problems.join('\n'));
          exitCode = 1;
          return;
        }
      }
      _append([
        Entry(
          kind: 'record',
          target: target,
          name: name,
          outcome: outcome,
          head: head,
          inputs: inputHash(now),
          at: DateTime.now().toUtc().toIso8601String(),
        ),
      ]);
      stdout.writeln('Recorded $outcome for $name on $target.');
    case '--draft' || 'draft' when rest.length <= 2:
      var affectedTests = false;
      String? explicitRef;
      for (final arg in rest) {
        if (arg == '--affected-tests') {
          affectedTests = true;
        } else if (explicitRef == null && !arg.startsWith('-')) {
          explicitRef = arg;
        } else {
          exitCode = usage();
          return;
        }
      }
      final ref =
          explicitRef ??
          ['origin/main', 'main'].where((name) {
            return _git(['rev-parse', '--verify', '--quiet', name]) != null;
          }).firstOrNull;
      final base = ref == null ? null : _git(['merge-base', 'HEAD', ref]);
      if (base == null) {
        stderr.writeln('Cannot find a merge base with ${ref ?? 'main'}.');
        exitCode = 1;
        return;
      }
      final changed = {
        ..._gitZ(['diff', '--name-only', base]),
        ..._gitZ(['ls-files', '--others', '--exclude-standard']),
      }.toList()..sort();
      final ws = Workspace.read('.');
      final plan = planChecks(
        changed,
        workspace: ws,
        desktopWorkspace: DesktopWorkspace.read('.'),
        importGraph: affectedTests ? ImportGraph.read('.', workspace: ws) : null,
        exists: (path) => File(path).existsSync(),
        base: base,
      );
      final files = checkoutFiles();
      stdout.writeln(
        draft(
          ledger: _readLedger(),
          hashes: {
            sourceTarget: inputHash(files),
            for (final entry in targets.entries)
              entry.key: inputHash(select(files, entry.value)),
          },
          head: head,
          checks: [
            for (final step in plan.steps)
              (step.name, stepIdentity(step.directory, step.command)),
          ],
          reached: [
            for (final entry in targets.entries)
              if (changed.any(entry.value.matches)) entry.key,
          ],
          leftToCi: plan.leftToCi,
        ),
      );
    default:
      exitCode = usage();
  }
}

String _short(String sha) => sha.length > 10 ? sha.substring(0, 10) : sha;

String? _git(List<String> args) {
  final result = Process.runSync('git', ['-c', 'core.quotepath=off', ...args]);
  return result.exitCode == 0 ? (result.stdout as String).trim() : null;
}

/// The NUL-separated entries git prints with -z. Throws when git fails: an
/// empty list would read as "nothing changed".
List<String> _gitZ(List<String> args, [String root = '.']) {
  final result = Process.runSync('git', [
    ...args.take(1),
    '-z',
    ...args.skip(1),
  ], workingDirectory: root);
  if (result.exitCode != 0) {
    throw ProcessException('git', args, '${result.stderr}', result.exitCode);
  }
  return (result.stdout as String).split('\u0000')
    ..removeWhere((entry) => entry.isEmpty);
}
