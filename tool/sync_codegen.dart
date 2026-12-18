// Runs `flutter pub get`, `flutter gen-l10n`, and `dart run build_runner build`
// only for the workspace packages whose inputs changed since the last sync or
// whose generated `*.g.dart` / `*.freezed.dart` outputs are missing.
//
//   dart run tool/sync_codegen.dart          sync what changed
//   dart run tool/sync_codegen.dart --list   print what would run without running
//
// Safe to run after `git merge origin/main` or switching branches: never skips
// a package when any declared generated part is missing on disk, when any
// non-generated Dart file in its `lib/` changed, or when its upstream codegen
// package's inputs changed.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'check_changed.dart' show Workspace, appMember;
import 'setup_worktree.dart' show codegenPackages;

const int _stampVersion = 3;

final RegExp _generatedPart = RegExp(
  r'''^\s*part\s+['"]([^'"]+\.(?:g|freezed)\.dart)['"]\s*;''',
  multiLine: true,
);

/// Steps that need to run to bring generated code up to date.
class SyncPlan {
  const SyncPlan({
    required this.pubGet,
    required this.genL10n,
    required this.codegenPackages,
  });

  final bool pubGet;
  final bool genL10n;
  final List<String> codegenPackages;

  bool get isEmpty => !pubGet && !genL10n && codegenPackages.isEmpty;
}

/// Decides which sync steps are required from input hashes and on-disk output
/// presence.
SyncPlan planSync({
  required Map<String, String> inputHashes,
  required Map<String, String> savedHashes,
  required List<String> codegenOrder,
  required Set<String> missingGeneratedPackages,
  required bool packageConfigExists,
  required bool l10nOutputExists,
}) {
  final pubGet =
      !packageConfigExists || inputHashes['pub'] != savedHashes['pub'];
  final genL10n =
      !l10nOutputExists || inputHashes['l10n'] != savedHashes['l10n'];
  final packages = <String>[
    for (final pkg in codegenOrder)
      if (missingGeneratedPackages.contains(pkg) ||
          inputHashes['codegen:$pkg'] != savedHashes['codegen:$pkg'])
        pkg,
  ];
  return SyncPlan(pubGet: pubGet, genL10n: genL10n, codegenPackages: packages);
}

/// Returns package-relative paths of any `*.g.dart` or `*.freezed.dart` part
/// declared in `[packageRoot]/lib` that does not currently exist on disk.
List<String> missingGeneratedParts(String packageRoot) {
  final libDir = Directory(p.join(packageRoot, 'lib'));
  if (!libDir.existsSync()) return const [];
  final missing = <String>[];
  for (final entity in libDir.listSync(recursive: true, followLinks: false)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    final name = p.basename(entity.path);
    if (name.endsWith('.g.dart') || name.endsWith('.freezed.dart')) continue;
    final source = entity.readAsStringSync();
    for (final match in _generatedPart.allMatches(source)) {
      final partUri = match.group(1)!;
      final partFile = File(p.normalize(p.join(entity.parent.path, partUri)));
      if (!partFile.existsSync()) {
        missing.add(
          p.relative(partFile.path, from: packageRoot).split(p.separator).join('/'),
        );
      }
    }
  }
  return missing..sort();
}

String _hashFiles(String root, Iterable<String> relativePaths) {
  final sorted = relativePaths.toSet().toList()..sort();
  final buffer = StringBuffer();
  for (final rel in sorted) {
    final file = File(p.join(root, rel));
    if (!file.existsSync()) continue;
    buffer.writeln('$rel:${sha256.convert(file.readAsBytesSync())}');
  }
  return sha256.convert(utf8.encode(buffer.toString())).toString();
}

/// Returns repo-relative paths of any expected `app_localizations*.dart`
/// files derived from `lib/l10n/app_*.arb` that are missing on disk.
List<String> missingL10nOutputs(String root) {
  final l10nDir = Directory(p.join(root, 'lib', 'l10n'));
  if (!l10nDir.existsSync()) return const [];
  final languages = <String>{};
  for (final entity in l10nDir.listSync(followLinks: false)) {
    if (entity is! File) continue;
    final match = RegExp(r'^app_([A-Za-z0-9_]+)\.arb$')
        .firstMatch(p.basename(entity.path));
    if (match != null) {
      // Flutter gen-l10n emits one file per language code (e.g. app_zh_Hant.arb
      // writes into app_localizations_zh.dart).
      languages.add(match.group(1)!.split('_').first.toLowerCase());
    }
  }
  if (languages.isEmpty) return const [];
  final expected = <String>[
    'lib/l10n/app_localizations.dart',
    for (final lang in languages) 'lib/l10n/app_localizations_$lang.dart',
  ]..sort();
  return [
    for (final rel in expected)
      if (!File(p.join(root, rel)).existsSync()) rel,
  ];
}

List<String> _libDartFiles(String root, String pkg, {bool includeGenerated = true}) {
  final libRel = pkg == appMember ? 'lib' : '$pkg/lib';
  final dir = Directory(p.join(root, libRel));
  if (!dir.existsSync()) return const [];
  final out = <String>[];
  for (final entity in dir.listSync(recursive: true, followLinks: false)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    final rel = p.relative(entity.path, from: root).split(p.separator).join('/');
    if (RegExp(r'^lib/l10n/app_localizations(?:_[a-z_]+)?\.dart$')
        .hasMatch(rel)) {
      continue;
    }
    if (!includeGenerated &&
        (rel.endsWith('.g.dart') || rel.endsWith('.freezed.dart'))) {
      continue;
    }
    out.add(rel);
  }
  return out;
}

List<String> _thirdPartyPubspecs(String root) {
  final thirdPartyDir = Directory(p.join(root, 'third_party'));
  if (!thirdPartyDir.existsSync()) return const [];
  final out = <String>[];
  void walk(Directory dir, int depth) {
    if (depth > 4) return;
    for (final entity in dir.listSync(followLinks: false)) {
      if (entity is File && p.basename(entity.path) == 'pubspec.yaml') {
        out.add(p.relative(entity.path, from: root).split(p.separator).join('/'));
      } else if (entity is Directory) {
        final name = p.basename(entity.path);
        if (name.startsWith('.') || name == 'build') continue;
        walk(entity, depth + 1);
      }
    }
  }

  walk(thirdPartyDir, 0);
  return out..sort();
}

String _toolchainVersion() {
  final buffer = StringBuffer()..writeln(Platform.version);
  // Flutter bundles its Dart SDK at `<flutter>/bin/cache/dart-sdk/bin/dart`.
  final dartBin = File(Platform.resolvedExecutable).parent;
  final flutterVersion = File(
    p.normalize(p.join(dartBin.path, '..', '..', 'flutter.version.json')),
  );
  if (flutterVersion.existsSync()) {
    buffer.writeln(sha256.convert(flutterVersion.readAsBytesSync()));
  }
  return sha256.convert(utf8.encode(buffer.toString())).toString();
}

/// Computes content hashes for `pub`, `l10n`, and each package in
/// [codegenOrder], folding in the Dart/Flutter SDK version, `third_party/`
/// pubspecs, `.gitmodules`, every workspace dependency's `lib/` and
/// `build.yaml`, and (when [includeGeneratedOutputs] is true) existing
/// generated outputs so edits or corruption invalidate the stamp.
Map<String, String> computeInputHashes(
  String root,
  Workspace workspace,
  List<String> codegenOrder, {
  String? sdkVersion,
  bool includeGeneratedOutputs = true,
}) {
  final sdk = sdkVersion ?? _toolchainVersion();
  final pubFiles = [
    'pubspec.yaml',
    if (includeGeneratedOutputs) 'pubspec.lock',
    '.gitmodules',
    for (final m in workspace.dependencies.keys)
      if (m != appMember) '$m/pubspec.yaml',
    ..._thirdPartyPubspecs(root),
  ];
  final l10nDir = Directory(p.join(root, 'lib', 'l10n'));
  final l10nFiles = [
    'l10n.yaml',
    if (l10nDir.existsSync())
      for (final entity in l10nDir.listSync(followLinks: false))
        if (entity is File &&
            (RegExp(r'^app_[^/]+\.arb$').hasMatch(p.basename(entity.path)) ||
                (includeGeneratedOutputs &&
                    RegExp(r'^app_localizations(?:_[a-z_]+)?\.dart$')
                        .hasMatch(p.basename(entity.path)))))
          'lib/l10n/${p.basename(entity.path)}',
  ];

  final memberLibHashes = <String, String>{
    for (final member in workspace.dependencies.keys)
      member: _hashFiles(root, [
        if (member == appMember) ...[
          'pubspec.yaml',
          'build.yaml',
        ] else ...[
          '$member/pubspec.yaml',
          '$member/build.yaml',
        ],
        ..._libDartFiles(root, member, includeGenerated: includeGeneratedOutputs),
      ]),
  };

  Set<String> transitiveDeps(String pkg) {
    final visited = <String>{};
    final queue = <String>[...(workspace.dependencies[pkg] ?? const <String>{})];
    while (queue.isNotEmpty) {
      final dep = queue.removeLast();
      if (!visited.add(dep)) continue;
      queue.addAll(workspace.dependencies[dep] ?? const <String>{});
    }
    return visited;
  }

  final inputHashes = <String, String>{
    'pub': sha256
        .convert(utf8.encode('$sdk\n${_hashFiles(root, pubFiles)}'))
        .toString(),
    'l10n': sha256
        .convert(utf8.encode('$sdk\n${_hashFiles(root, l10nFiles)}'))
        .toString(),
  };

  for (final pkg in codegenOrder) {
    final ownFiles = <String>[
      'pubspec.lock',
      if (pkg == appMember) ...['pubspec.yaml', 'build.yaml'] else ...[
        '$pkg/pubspec.yaml',
        '$pkg/build.yaml',
      ],
      ..._libDartFiles(root, pkg, includeGenerated: includeGeneratedOutputs),
    ];
    final ownHash = _hashFiles(root, ownFiles);
    final deps = transitiveDeps(pkg).toList()..sort();
    final depLines = [
      for (final dep in deps) '$dep:${memberLibHashes[dep] ?? ''}',
    ];
    inputHashes['codegen:$pkg'] = sha256
        .convert(utf8.encode('$sdk\n$ownHash\n${depLines.join('\n')}'))
        .toString();
  }
  return inputHashes;
}

/// Orders codegen packages bottom-up in dependency order so an upstream
/// package finishes generating before a dependent package reads its outputs.
List<String> _topologicalOrder(
  List<String> packages,
  Workspace workspace,
) {
  final remaining = packages.toSet();
  final ordered = <String>[];
  while (remaining.isNotEmpty) {
    final ready = remaining
        .where(
          (pkg) =>
              !(workspace.dependencies[pkg] ?? const <String>{})
                  .any(remaining.contains),
        )
        .toList()
      ..sort();
    if (ready.isEmpty) {
      ordered.addAll(remaining.toList()..sort());
      break;
    }
    ordered.addAll(ready);
    remaining.removeAll(ready);
  }
  return ordered;
}

Map<String, String> _readStamp(File file) {
  if (!file.existsSync()) return const {};
  try {
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is! Map<String, dynamic> ||
        decoded['version'] != _stampVersion ||
        decoded['hashes'] is! Map<String, dynamic>) {
      return const {};
    }
    return {
      for (final e in (decoded['hashes'] as Map<String, dynamic>).entries)
        if (e.value is String) e.key: e.value as String,
    };
  } on Object {
    return const {};
  }
}

void _writeStamp(File file, Map<String, String> hashes) {
  file.parent.createSync(recursive: true);
  final temp = File('${file.path}.tmp.$pid');
  temp.writeAsStringSync(
    jsonEncode({'version': _stampVersion, 'hashes': hashes}),
  );
  temp.renameSync(file.path);
}

Future<bool> _run(String label, List<String> command, String directory) async {
  stdout.writeln('== $label');
  final watch = Stopwatch()..start();
  final process = await Process.start(
    command.first,
    command.sublist(1),
    workingDirectory: directory,
    mode: ProcessStartMode.inheritStdio,
    runInShell:
        Platform.isWindows &&
        const {'flutter', 'dart'}.contains(command.first),
  );
  final code = await process.exitCode;
  stdout.writeln(
    '${code == 0 ? 'pass' : 'FAIL'}  $label  ${watch.elapsed.inSeconds}s',
  );
  return code == 0;
}

Future<void> main(List<String> args) async {
  var list = false;
  for (final arg in args) {
    if (arg == '--list') {
      list = true;
    } else {
      stderr.writeln('Usage: dart run tool/sync_codegen.dart [--list]');
      exitCode = 64;
      return;
    }
  }

  final root = Directory.current.path;
  if (!File(p.join(root, 'pubspec.yaml')).existsSync()) {
    stderr.writeln('Run this from the repository root.');
    exitCode = 64;
    return;
  }

  final workspace = Workspace.read(root);
  final allCodegen = [
    ...codegenPackages(root),
    if (RegExp(
      r'^  build_runner:',
      multiLine: true,
    ).hasMatch(File(p.join(root, 'pubspec.yaml')).readAsStringSync()))
      appMember,
  ];
  final codegenOrder = _topologicalOrder(allCodegen, workspace);

  final stampFile = File(p.join(root, '.dart_tool', 'sync_codegen_stamp.json'));
  final savedHashes = _readStamp(stampFile);

  SyncPlan buildPlan(Map<String, String> hashes) {
    final missingGenerated = <String>{};
    for (final pkg in codegenOrder) {
      final pkgRoot = pkg == appMember ? root : p.join(root, pkg);
      if (missingGeneratedParts(pkgRoot).isNotEmpty) {
        missingGenerated.add(pkg);
      }
    }
    return planSync(
      inputHashes: hashes,
      savedHashes: savedHashes,
      codegenOrder: codegenOrder,
      missingGeneratedPackages: missingGenerated,
      packageConfigExists: File(
        p.join(root, '.dart_tool', 'package_config.json'),
      ).existsSync(),
      l10nOutputExists: missingL10nOutputs(root).isEmpty,
    );
  }

  var inputHashes = computeInputHashes(root, workspace, codegenOrder);
  var plan = buildPlan(inputHashes);

  if (plan.isEmpty) {
    stdout.writeln('Generated code is up to date.');
    return;
  }

  if (list) {
    if (plan.pubGet) stdout.writeln('flutter pub get');
    if (plan.genL10n) stdout.writeln('flutter gen-l10n');
    for (final pkg in plan.codegenPackages) {
      stdout.writeln(
        '${pkg == appMember ? '' : '(in $pkg) '}dart run build_runner build',
      );
    }
    return;
  }

  // Only update stamp entries for steps that actually ran and whose source
  // inputs stayed unchanged across the command, so concurrent edits or skipped
  // steps are never certified as fresh.
  final nextStamp = Map<String, String>.from(savedHashes);

  if (plan.pubGet) {
    final preManifests = computeInputHashes(
      root,
      workspace,
      codegenOrder,
      includeGeneratedOutputs: false,
    )['pub'];
    if (!await _run('flutter pub get', const ['flutter', 'pub', 'get'], root)) {
      exitCode = 1;
      return;
    }
    // Capture the candidate pub hash before validating manifest stability, and
    // replan so any pubspec.lock change triggers affected codegen.
    inputHashes = computeInputHashes(root, workspace, codegenOrder);
    final postManifests = computeInputHashes(
      root,
      workspace,
      codegenOrder,
      includeGeneratedOutputs: false,
    )['pub'];
    if (preManifests == postManifests &&
        File(p.join(root, '.dart_tool', 'package_config.json')).existsSync()) {
      nextStamp['pub'] = inputHashes['pub']!;
    }
    plan = buildPlan(inputHashes);
  }
  if (plan.genL10n) {
    final preSources = computeInputHashes(
      root,
      workspace,
      codegenOrder,
      includeGeneratedOutputs: false,
    )['l10n'];
    if (!await _run('flutter gen-l10n', const ['flutter', 'gen-l10n'], root)) {
      exitCode = 1;
      return;
    }
    final candidateHash =
        computeInputHashes(root, workspace, codegenOrder)['l10n']!;
    final postSources = computeInputHashes(
      root,
      workspace,
      codegenOrder,
      includeGeneratedOutputs: false,
    )['l10n'];
    if (preSources == postSources && missingL10nOutputs(root).isEmpty) {
      nextStamp['l10n'] = candidateHash;
    }
  }
  for (final pkg in plan.codegenPackages) {
    final key = 'codegen:$pkg';
    final preSources = computeInputHashes(
      root,
      workspace,
      codegenOrder,
      includeGeneratedOutputs: false,
    )[key];
    final label = pkg == appMember ? 'codegen app' : 'codegen $pkg';
    final dir = pkg == appMember ? root : p.join(root, pkg);
    if (!await _run(
      label,
      const ['dart', 'run', 'build_runner', 'build'],
      dir,
    )) {
      exitCode = 1;
      return;
    }
    final candidateHash =
        computeInputHashes(root, workspace, codegenOrder)[key]!;
    final postSources = computeInputHashes(
      root,
      workspace,
      codegenOrder,
      includeGeneratedOutputs: false,
    )[key];
    if (preSources == postSources && missingGeneratedParts(dir).isEmpty) {
      nextStamp[key] = candidateHash;
    }
  }

  _writeStamp(stampFile, nextStamp);
}
