// Finds every Dart test file in the pub workspace that can be affected by a
// set of changed files, using the static import/export/part graph plus
// conservative fallbacks for configs, pubspecs, ARBs, and test fixtures.
//
//   dart run tool/affected_tests.dart          compare with origin/main
//   dart run tool/affected_tests.dart <ref>    compare with <ref>
//   dart run tool/affected_tests.dart --json   machine-readable summary
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'check_changed.dart' show Workspace, appMember, wholeSuiteMembers;

final RegExp _directivePattern = RegExp(
  r'''(?:^|\n)[ \t]*(?:import|export|part(?:\s+of)?)\s+([^;]+);''',
  multiLine: true,
);

final RegExp _stringLiteral = RegExp(r'''['"]([^'"]+)['"]''');

/// Strips `//` line comments and `/* ... */` block comments from [source]
/// without disturbing string literals on directive lines.
String _stripComments(String source) {
  final out = StringBuffer();
  var i = 0;
  final n = source.length;
  while (i < n) {
    final c = source.codeUnitAt(i);
    if (c == 0x27 || c == 0x22) {
      // String literal: copy verbatim so `//` inside URIs survives.
      final quote = c;
      out.writeCharCode(c);
      i++;
      while (i < n) {
        final ch = source.codeUnitAt(i);
        out.writeCharCode(ch);
        i++;
        if (ch == 0x5c && i < n) {
          out.writeCharCode(source.codeUnitAt(i));
          i++;
        } else if (ch == quote) {
          break;
        }
      }
      continue;
    }
    if (c == 0x2f && i + 1 < n) {
      final next = source.codeUnitAt(i + 1);
      if (next == 0x2f) {
        i += 2;
        while (i < n && source.codeUnitAt(i) != 0x0a) {
          i++;
        }
        continue;
      }
      if (next == 0x2a) {
        i += 2;
        while (i + 1 < n &&
            !(source.codeUnitAt(i) == 0x2a &&
                source.codeUnitAt(i + 1) == 0x2f)) {
          if (source.codeUnitAt(i) == 0x0a) out.writeCharCode(0x0a);
          i++;
        }
        i = i + 2 <= n ? i + 2 : n;
        continue;
      }
    }
    out.writeCharCode(c);
    i++;
  }
  return out.toString();
}

/// Extracts `(uris, isPart)` from the top-level directives of a Dart file.
List<({String uri, bool bidirectional})> _extractDirectives(String source) {
  final cleaned = _stripComments(source);
  final result = <({String uri, bool bidirectional})>[];
  for (final match in _directivePattern.allMatches(cleaned)) {
    final header = match.group(0)!.trimLeft();
    final isPart = header.startsWith('part');
    final body = match.group(1)!;
    for (final literal in _stringLiteral.allMatches(body)) {
      final uri = literal.group(1)!;
      if (uri.isNotEmpty) {
        result.add((uri: uri, bidirectional: isPart));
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

    return ImportGraph._(workspace, reverseDeps, testsByMember, allFiles);
  }

  /// Reads all Dart files across the workspace under [root].
  factory ImportGraph.read(String root, {Workspace? workspace}) {
    final ws = workspace ?? Workspace.read(root);
    final packageNames = <String, String>{};
    for (final member in ws.dependencies.keys) {
      final pubspecPath = member == appMember
          ? '$root/pubspec.yaml'
          : '$root/$member/pubspec.yaml';
      final content = File(pubspecPath).readAsStringSync();
      final match = RegExp(
        r'^name:\s*(\S+)',
        multiLine: true,
      ).firstMatch(content);
      if (match != null) packageNames[member] = match.group(1)!;
    }

    final sources = <String, String>{};
    void scanDir(String relativeDir) {
      final dir = Directory(p.join(root, relativeDir));
      if (!dir.existsSync()) return;
      for (final entity in dir.listSync(recursive: true, followLinks: false)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final rel = p.relative(entity.path, from: root).split(p.separator).join('/');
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
      if (path == 'test/flutter_test_config.dart') {
        fullSuiteMembers.add(appMember);
        continue;
      }
      if (path == 'l10n.yaml' ||
          RegExp(r'^lib/l10n/app_[^/]+\.arb$').hasMatch(path)) {
        fullSuiteMembers.add(appMember);
        continue;
      }
      if (path.startsWith('packages/conduit_core/test/fixtures/') ||
          path.startsWith('packages/conduit_markdown/test/corpus/')) {
        fullSuiteMembers.add(appMember);
      }
      final member = workspace.memberOf(path);
      if (member == null) continue;
      final baseName = path.split('/').last;
      if (baseName == 'pubspec.yaml' || baseName == 'build.yaml') {
        fullSuiteMembers.addAll(workspace.withDependents({member}));
        continue;
      }
      if (wholeSuiteMembers.contains(member)) {
        fullSuiteMembers.add(member);
      }
      if (!path.endsWith('.dart')) {
        final testPrefix = member == appMember ? 'test/' : '$member/test/';
        if (path.startsWith(testPrefix)) {
          fullSuiteMembers.add(member);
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
