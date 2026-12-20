// Finds every Dart test file in the pub workspace that can be affected by a
// set of changed files, using the static import/export/part graph plus
// conservative fallbacks for configs, pubspecs, ARBs, and test fixtures.
//
//   dart run tool/affected_tests.dart          compare with origin/main
//   dart run tool/affected_tests.dart <ref>    compare with <ref>
//   dart run tool/affected_tests.dart --json   machine-readable summary
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:path/path.dart' as p;

import 'check_changed.dart' show Workspace, appMember, wholeSuiteMembers;

/// Extracts `(uri, bidirectional)` from the top-level directives of a Dart
/// source using the analyzer parser so comments, strings, conditional URIs,
/// and multiple directives on one line are handled according to Dart grammar.
List<({String uri, bool bidirectional})> _extractDirectives(String source) {
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  final result = <({String uri, bool bidirectional})>[];
  for (final directive in unit.directives) {
    if (directive is NamespaceDirective) {
      final primary = directive.uri.stringValue;
      if (primary != null && primary.isNotEmpty) {
        result.add((uri: primary, bidirectional: false));
      }
      for (final config in directive.configurations) {
        final uri = config.uri.stringValue;
        if (uri != null && uri.isNotEmpty) {
          result.add((uri: uri, bidirectional: false));
        }
      }
    } else if (directive is PartDirective) {
      final uri = directive.uri.stringValue;
      if (uri != null && uri.isNotEmpty) {
        result.add((uri: uri, bidirectional: true));
      }
    } else if (directive is PartOfDirective) {
      final uri = directive.uri?.stringValue;
      if (uri != null && uri.isNotEmpty) {
        result.add((uri: uri, bidirectional: true));
      }
    }
  }
  return result;
}

/// Static dependency graph of Dart files across all pub workspace members.
class ImportGraph {
  ImportGraph._(
    this.workspace,
    this.reverseDeps,
    this.testsByMember,
    this.allFiles,
  );

  /// Builds a graph from in-memory [sources] (repo-relative posix paths to
  /// Dart source contents), for unit testing and offline evaluation.
  factory ImportGraph.fromSources(
    Map<String, String> sources, {
    required Workspace workspace,
    required Map<String, String> packageNames,
  }) {
    final libDirByPackage = <String, String>{
      for (final entry in packageNames.entries)
        entry.value: entry.key == appMember ? 'lib' : '${entry.key}/lib',
    };

    final reverseDeps = <String, Set<String>>{};
    final testsByMember = <String, Set<String>>{
      for (final member in workspace.dependencies.keys) member: <String>{},
    };
    final allFiles = sources.keys.toSet();

    void addEdge(String target, String dependent) {
      if (target == dependent) return;
      (reverseDeps[target] ??= <String>{}).add(dependent);
    }

    String? resolveUri(String from, String uri) {
      if (uri.startsWith('dart:')) return null;
      if (uri.startsWith('package:')) {
        final rest = uri.substring('package:'.length);
        final slash = rest.indexOf('/');
        if (slash <= 0) return null;
        final pkg = rest.substring(0, slash);
        final libDir = libDirByPackage[pkg];
        if (libDir == null) return null;
        return p.posix.normalize('$libDir/${rest.substring(slash + 1)}');
      }
      if (uri.contains(':')) return null;
      return p.posix.normalize(p.posix.join(p.posix.dirname(from), uri));
    }

    for (final entry in sources.entries) {
      final path = entry.key;
      final member = workspace.memberOf(path);
      if (member != null && _isTestFile(path, member)) {
        testsByMember[member]!.add(_memberRelative(path, member));
      }
      for (final dir in _extractDirectives(entry.value)) {
        final target = resolveUri(path, dir.uri);
        if (target == null) continue;
        addEdge(target, path);
        if (dir.bidirectional) addEdge(path, target);
      }
    }

    // Every test in a member implicitly executes that member's
    // `flutter_test_config.dart` before running, so any dependency of the
    // bootstrap affects all tests in that member.
    for (final member in workspace.dependencies.keys) {
      final configPath = member == appMember
          ? 'test/flutter_test_config.dart'
          : '$member/test/flutter_test_config.dart';
      if (!allFiles.contains(configPath)) continue;
      for (final relTest in testsByMember[member]!) {
        final fullTest = member == appMember ? relTest : '$member/$relTest';
        addEdge(configPath, fullTest);
      }
    }

    return ImportGraph._(workspace, reverseDeps, testsByMember, allFiles);
  }

  /// Reads all Dart files across the workspace (and local path packages under
  /// [root], such as `third_party/`) using `.dart_tool/package_config.json`.
  factory ImportGraph.read(String root, {Workspace? workspace}) {
    final absRoot = p.normalize(p.absolute(root));
    final ws = workspace ?? Workspace.read(absRoot);
    final packageNames = <String, String>{};
    for (final member in ws.dependencies.keys) {
      final pubspecPath = member == appMember
          ? '$absRoot/pubspec.yaml'
          : '$absRoot/$member/pubspec.yaml';
      final content = File(pubspecPath).readAsStringSync();
      final match = RegExp(
        r'^name:\s*(\S+)',
        multiLine: true,
      ).firstMatch(content);
      if (match != null) packageNames[member] = match.group(1)!;
    }

    final extraPackageDirs = <String>[];
    final configFile = File(
      p.join(absRoot, '.dart_tool', 'package_config.json'),
    );
    if (configFile.existsSync()) {
      try {
        final decoded = jsonDecode(configFile.readAsStringSync());
        if (decoded is Map<String, dynamic> && decoded['packages'] is List) {
          final configDir = configFile.absolute.parent.uri;
          for (final entry in decoded['packages'] as List) {
            if (entry is! Map<String, dynamic>) continue;
            final name = entry['name'];
            final rootUri = entry['rootUri'];
            if (name is! String || rootUri is! String) continue;
            final resolved = configDir.resolve(rootUri);
            if (resolved.scheme != 'file') continue;
            final absDir = p.normalize(resolved.toFilePath());
            if (!p.isWithin(absRoot, absDir)) continue;
            final relDir =
                p.relative(absDir, from: absRoot).split(p.separator).join('/');
            if (packageNames.containsKey(relDir)) continue;
            packageNames[relDir] = name;
            extraPackageDirs.add(relDir);
          }
        }
      } on Object {
        // Best-effort discovery of non-workspace path packages.
      }
    }

    final sources = <String, String>{};
    void scanDir(String relativeDir) {
      final dir = Directory(p.join(absRoot, relativeDir));
      if (!dir.existsSync()) return;
      for (final entity in dir.listSync(recursive: true, followLinks: false)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final rel = p
            .relative(entity.path, from: absRoot)
            .split(p.separator)
            .join('/');
        // Skip temporary shard directories and isolated tool sub-packages.
        if (rel.contains('/.shards_') ||
            rel.startsWith('tool/pigeon_codegen/')) {
          continue;
        }
        sources[rel] = entity.readAsStringSync();
      }
    }

    for (final member in ws.dependencies.keys) {
      if (member == appMember) {
        scanDir('lib');
        scanDir('test');
        scanDir('tool');
      } else {
        scanDir('$member/lib');
        scanDir('$member/test');
      }
    }
    for (final dir in extraPackageDirs) {
      scanDir('$dir/lib');
    }

    return ImportGraph.fromSources(
      sources,
      workspace: ws,
      packageNames: packageNames,
    );
  }

  final Workspace workspace;
  final Map<String, Set<String>> reverseDeps;
  final Map<String, Set<String>> testsByMember;
  final Set<String> allFiles;

  /// Returns a map of workspace member directory (`'.'`, `'packages/...'`,
  /// `'apps/...'`) to sorted member-relative test paths affected by [changed].
  Map<String, List<String>> affectedTests(List<String> changed) {
    final fullSuiteMembers = <String>{};
    final seeds = <String>{};

    void addSeedWithGeneratedSiblings(String path) {
      seeds.add(path);
      if (path.endsWith('.dart') &&
          !path.endsWith('.g.dart') &&
          !path.endsWith('.freezed.dart')) {
        final stem = path.substring(0, path.length - '.dart'.length);
        for (final ext in ['.g.dart', '.freezed.dart']) {
          final sibling = '$stem$ext';
          if (allFiles.contains(sibling)) seeds.add(sibling);
        }
      }
    }

    for (final path in changed) {
      if (path == 'pubspec.lock') {
        fullSuiteMembers.addAll(workspace.dependencies.keys);
        continue;
      }
      if (path == 'build.yaml' ||
          path == 'dart_test.yaml' ||
          path == 'test/flutter_test_config.dart') {
        fullSuiteMembers.add(appMember);
        continue;
      }
      if (path == 'l10n.yaml' ||
          RegExp(r'^lib/l10n/app_[^/]+\.arb$').hasMatch(path)) {
        fullSuiteMembers.add(appMember);
        continue;
      }
      final member = workspace.memberOf(path);
      final baseName = path.split('/').last;
      if (member != null) {
        if (baseName == 'pubspec.yaml' || baseName == 'build.yaml') {
          fullSuiteMembers.addAll(workspace.withDependents({member}));
          continue;
        }
        if (baseName == 'dart_test.yaml') {
          fullSuiteMembers.add(member);
          continue;
        }
        if (wholeSuiteMembers.contains(member)) {
          fullSuiteMembers.add(member);
        }
        if (!path.endsWith('.dart') ||
            !allFiles.contains(path) ||
            !_isIndexedDartSource(path, member)) {
          // Non-Dart resources (fixtures, assets, scripts) and Dart files
          // outside indexed lib/test/tool roots (e.g. bin/, package tool/,
          // integration_test/, example/, benchmark/, scripts/, or deleted
          // files) have no reliable static import edges and fall back to the
          // member and its dependents.
          fullSuiteMembers.addAll(workspace.withDependents({member}));
          continue;
        }
      } else {
        // Any non-member path not provably mapped in the import graph (such as
        // push/test-vectors/, assets/model_logos/, or desktop palettes) falls
        // back to all suites so opt-in selection never silently drops a reader.
        if (path.endsWith('.dart') && allFiles.contains(path)) {
          addSeedWithGeneratedSiblings(path);
        } else if (baseName == 'pubspec.yaml') {
          final libPrefix = '${p.posix.dirname(path)}/lib/';
          final mapped = allFiles.where((f) => f.startsWith(libPrefix)).toList();
          if (mapped.isNotEmpty) {
            for (final file in mapped) {
              addSeedWithGeneratedSiblings(file);
            }
          } else {
            fullSuiteMembers.addAll(workspace.dependencies.keys);
          }
        } else {
          fullSuiteMembers.addAll(workspace.dependencies.keys);
        }
        continue;
      }
      addSeedWithGeneratedSiblings(path);
    }

    final visited = <String>{...seeds};
    final queue = seeds.toList();
    while (queue.isNotEmpty) {
      final current = queue.removeLast();
      final dependents = reverseDeps[current];
      if (dependents == null) continue;
      for (final dep in dependents) {
        if (visited.add(dep)) queue.add(dep);
      }
    }

    final selected = <String, Set<String>>{};
    for (final member in fullSuiteMembers) {
      final all = testsByMember[member];
      if (all != null && all.isNotEmpty) {
        (selected[member] ??= <String>{}).addAll(all);
      }
    }
    for (final path in visited) {
      final member = workspace.memberOf(path);
      if (member == null || !_isTestFile(path, member)) continue;
      final rel = _memberRelative(path, member);
      if (testsByMember[member]?.contains(rel) ?? false) {
        (selected[member] ??= <String>{}).add(rel);
      }
    }

    final orderedKeys = selected.keys.toList()
      ..sort((a, b) => (a == appMember ? '~' : a).compareTo(b == appMember ? '~' : b));
    return {
      for (final key in orderedKeys) key: selected[key]!.toList()..sort(),
    };
  }
}

bool _isIndexedDartSource(String path, String member) {
  if (member == appMember) {
    return path.startsWith('lib/') ||
        path.startsWith('test/') ||
        (path.startsWith('tool/') && !path.startsWith('tool/pigeon_codegen/'));
  }
  return path.startsWith('$member/lib/') || path.startsWith('$member/test/');
}

bool _isTestFile(String path, String member) {
  final prefix = member == appMember ? 'test/' : '$member/test/';
  return path.startsWith(prefix) && path.endsWith('_test.dart');
}

String _memberRelative(String path, String member) =>
    member == appMember ? path : path.substring(member.length + 1);

void main(List<String> args) {
  var asJson = false;
  String? ref;
  for (final arg in args) {
    if (arg == '--json') {
      asJson = true;
    } else if (arg.startsWith('-') || ref != null) {
      stderr.writeln('Usage: dart run tool/affected_tests.dart [--json] [<ref>]');
      exitCode = 64;
      return;
    } else {
      ref = arg;
    }
  }

  final target =
      ref ??
      ['origin/main', 'main'].where((name) {
        return _git(['rev-parse', '--verify', '--quiet', name]) != null;
      }).firstOrNull;
  final base = target == null ? null : _git(['merge-base', 'HEAD', target]);
  if (base == null) {
    stderr.writeln('Cannot find a merge base with ${target ?? 'origin/main'}.');
    exitCode = 1;
    return;
  }
  final tracked = _git(['diff', '--name-only', base]) ?? '';
  final untracked = _git(['ls-files', '--others', '--exclude-standard']) ?? '';
  final changed = {
    ...tracked.split('\n').where((l) => l.isNotEmpty),
    ...untracked.split('\n').where((l) => l.isNotEmpty),
  }.toList()
    ..sort();

  final graph = ImportGraph.read('.');
  final affected = graph.affectedTests(changed);

  if (asJson) {
    stdout.writeln(
      const JsonEncoder.withIndent('  ').convert({
        'base': base,
        'changedCount': changed.length,
        'totalTestsByMember': {
          for (final entry in graph.testsByMember.entries)
            entry.key: entry.value.length,
        },
        'affected': affected,
      }),
    );
    return;
  }

  if (affected.isEmpty) {
    stdout.writeln('No Dart test files affected by ${changed.length} changed files.');
    return;
  }
  var totalSelected = 0;
  var totalInAffectedMembers = 0;
  for (final entry in affected.entries) {
    final total = graph.testsByMember[entry.key]?.length ?? 0;
    totalSelected += entry.value.length;
    totalInAffectedMembers += total;
    stdout.writeln('${entry.key}: ${entry.value.length}/$total tests');
    for (final test in entry.value) {
      stdout.writeln('  $test');
    }
  }
  stdout.writeln(
    'Total: $totalSelected/$totalInAffectedMembers tests in affected packages.',
  );
}

String? _git(List<String> args) {
  final result = Process.runSync('git', ['-c', 'core.quotepath=off', ...args]);
  return result.exitCode == 0 ? (result.stdout as String).trim() : null;
}
