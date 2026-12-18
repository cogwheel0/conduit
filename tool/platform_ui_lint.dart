// Enforces platform UI imports and control use outside the shared facade.
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:analyzer/diagnostic/diagnostic.dart' show Severity;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

const _seam = 'lib/shared/widgets/platform_ui/';
const _widgetPackages = {'material_ui', 'cupertino_ui'};
const _controls = {
  'ElevatedButton',
  'OutlinedButton',
  'FilledButton',
  'TextButton',
  'IconButton',
  'FloatingActionButton',
  'Switch',
  'SwitchListTile',
  'Checkbox',
  'CheckboxListTile',
  'Slider',
  'ActionChip',
  'ChoiceChip',
  'FilterChip',
  'InputChip',
  'Chip',
  'SegmentedButton',
  'ButtonSegment',
  'CupertinoButton',
  'CupertinoSwitch',
  'CupertinoSlider',
  'CupertinoSlidingSegmentedControl',
  'CupertinoSegmentedControl',
  'CircularProgressIndicator',
  'LinearProgressIndicator',
  'CupertinoActivityIndicator',
  'Card',
  'ExpansionTile',
  'NavigationBar',
  'NavigationDestination',
  'Dialog',
  'AlertDialog',
  'AppBar',
  'SimpleDialog',
  'SimpleDialogOption',
  'DropdownButton',
  'DropdownButtonFormField',
  'DropdownMenuItem',
  'PopupMenuButton',
  'PopupMenuDivider',
  'PopupMenuEntry',
  'PopupMenuItem',
  'PopupMenuItemBuilder',
  'PopupMenuItemSelected',
  'showMenu',
};

bool _widgetUri(String uri) {
  final parsed = Uri.tryParse(uri);
  if (parsed == null ||
      parsed.scheme != 'package' ||
      parsed.pathSegments.isEmpty) {
    return false;
  }
  final package = parsed.pathSegments.first;
  return _widgetPackages.contains(package) ||
      (package == 'flutter' &&
          (parsed.path == 'flutter/material.dart' ||
              parsed.path == 'flutter/cupertino.dart' ||
              parsed.path.startsWith('flutter/src/material/') ||
              parsed.path.startsWith('flutter/src/cupertino/')));
}

// These generators own their imports. Authored files cannot opt out by comment.
bool _generated(String path, String absolutePath) {
  if (RegExp(r'^lib/l10n/app_localizations(?:_[a-z_]+)?\.dart$')
      .hasMatch(path)) {
    return true;
  }
  if (!path.endsWith('.g.dart') && !path.endsWith('.freezed.dart')) {
    return false;
  }
  final unit = parseString(content: File(absolutePath).readAsStringSync()).unit;
  return unit.directives.any((directive) => directive is PartOfDirective);
}

String _repositoryPath(String path, String root) =>
    p.relative(path, from: root).split(p.separator).join('/');

Future<void> main(List<String> args) async {
  var root = Directory.current.path;
  var allowlist = 'tool/platform_ui_allowlist.yaml';
  var inventory = false;
  var useCache = false;
  String? baseRef;
  for (var i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--help' || '-h':
        stdout.writeln(
          'Usage: dart tool/platform_ui_lint.dart [--root <dir>] '
          '[--allowlist <path>] [--base-ref <ref>] [--inventory] [--cache]\n'
          '\n'
          'Runs full live analyzer resolution by default (used by CI and\n'
          'tool/check_changed.dart). Pass --cache for local iteration on a\n'
          'quiet checkout; --cache reuses per-file symbol counts under\n'
          '.dart_tool/platform_ui_lint_cache.json and assumes no concurrent\n'
          'edits occur while the analyzer reads files.',
        );
        return;
      case '--root':
        root = args[++i];
      case '--allowlist':
        allowlist = args[++i];
      case '--inventory':
        inventory = true;
      case '--cache':
        useCache = true;
      case '--no-cache':
        useCache = false;
      case '--base-ref':
        baseRef = args[++i];
      default:
        throw ArgumentError('Unknown argument: ${args[i]}');
    }
  }
  root = p.normalize(p.absolute(root));
  void Function()? commitCache;
  final counts = await _inventoryViolations(
    root,
    useCache: useCache,
    allowlistPath: allowlist,
    onPendingCacheWrite: (write) => commitCache = write,
  );
  if (inventory) {
    commitCache?.call();
    stdout.writeln(const JsonEncoder.withIndent('  ').convert(counts));
    return;
  }
  final file = File(p.join(root, allowlist));
  if (!file.existsSync()) {
    stderr.writeln('Missing allow-list: ${file.path}');
    exitCode = 1;
    return;
  }
  final errors = checkAllowlist(counts, file.readAsStringSync());
  if (baseRef == null &&
      FileSystemEntity.typeSync(p.join(root, '.git')) !=
          FileSystemEntityType.notFound) {
    baseRef = 'HEAD';
  }
  if (baseRef != null) {
    final previous = Process.runSync('git', [
      'show',
      '$baseRef:$allowlist',
    ], workingDirectory: root);
    if (previous.exitCode == 0) {
      if (errors.isEmpty) {
        errors.addAll(
          checkAllowlistGrowth(
            previous.stdout as String,
            file.readAsStringSync(),
          ),
        );
      }
    } else {
      // Only initial introduction may lack the file. An invalid ref fails.
      final validRef = Process.runSync('git', [
        'rev-parse',
        '--verify',
        baseRef,
      ], workingDirectory: root);
      if (validRef.exitCode != 0) errors.add('Invalid baseline ref: $baseRef');
    }
  }
  for (final error in errors) {
    stderr.writeln(error);
  }
  stdout.writeln(
    'platform_ui: ${counts.length} violations, '
    '${counts.values.fold(0, (a, b) => a + b)} occurrences; '
    '${errors.length} errors',
  );
  if (errors.isNotEmpty) {
    exitCode = 1;
  } else {
    commitCache?.call();
  }
}

Future<Map<String, int>> inventoryViolations(
  String root, {
  bool useCache = false,
  String allowlistPath = 'tool/platform_ui_allowlist.yaml',
}) async {
  void Function()? commitCache;
  final counts = await _inventoryViolations(
    root,
    useCache: useCache,
    allowlistPath: allowlistPath,
    onPendingCacheWrite: (write) => commitCache = write,
  );
  commitCache?.call();
  return counts;
}

Future<Map<String, int>> _inventoryViolations(
  String root, {
  required bool useCache,
  required String allowlistPath,
  required void Function(void Function() write) onPendingCacheWrite,
}) async {
  final counts = <String, int>{};
  final allLibFiles =
      Directory(p.join(root, 'lib'))
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()
          .where((file) {
            final path = _repositoryPath(file.path, root);
            return path.endsWith('.dart') && !_generated(path, file.path);
          })
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  final files = [
    for (final file in allLibFiles)
      if (!_repositoryPath(file.path, root).startsWith(_seam)) file,
  ];
  final units = <String, CompilationUnit>{};
  final fileDigests = <String, String>{};
  for (final file in allLibFiles) {
    final path = _repositoryPath(file.path, root);
    final source = file.readAsStringSync();
    fileDigests[p.normalize(file.path)] = sha256
        .convert(utf8.encode(source))
        .toString();
    final parsed = parseString(content: source, path: file.path);
    if (!path.startsWith(_seam) && parsed.errors.isNotEmpty) {
      throw FormatException('Cannot lint invalid Dart: $path');
    }
    units[p.normalize(file.path)] = parsed.unit;
  }

  Set<String> widgetExports(String path, Set<String> visiting) {
    if (_repositoryPath(path, root).startsWith(_seam)) return {};
    final normalized = p.normalize(path);
    if (!visiting.add(normalized) || !File(normalized).existsSync()) return {};
    var unit = units[normalized];
    if (unit == null) {
      final source = File(normalized).readAsStringSync();
      fileDigests[normalized] = sha256.convert(utf8.encode(source)).toString();
      unit = parseString(content: source, path: normalized).unit;
      units[normalized] = unit;
    }
    final result = <String>{};
    for (final directive in unit.directives.whereType<ExportDirective>()) {
      for (final uri in [
        directive.uri.stringValue,
        ...directive.configurations.map((c) => c.uri.stringValue),
      ]) {
        if (uri == null) continue;
        if (_widgetUri(uri)) {
          result.add(uri);
          continue;
        }
        final target = _localPath(uri, normalized, root);
        if (target != null) result.addAll(widgetExports(target, visiting));
      }
    }
    visiting.remove(normalized);
    return result;
  }

  for (final file in files) {
    final normalized = p.normalize(file.path);
    final path = _repositoryPath(normalized, root);
    void record(String kind, String value) {
      final key = '$path|$kind|$value';
      counts.update(key, (n) => n + 1, ifAbsent: () => 1);
    }

    final unit = units[normalized]!;
    for (final directive in unit.directives.whereType<UriBasedDirective>()) {
      if (directive is! ImportDirective && directive is! ExportDirective) {
        continue;
      }
      final uris = [
        directive.uri.stringValue,
        if (directive is NamespaceDirective)
          ...directive.configurations.map((c) => c.uri.stringValue),
      ];
      for (final uri in uris.toSet()) {
        if (uri == null) continue;
        if (_widgetUri(uri)) {
          record('package', uri);
          continue;
        }
        final target = _localPath(uri, normalized, root);
        if (target != null && widgetExports(target, {}).isNotEmpty) {
          record('package', 'barrel:$uri');
        }
      }
    }
  }

  if (files.isNotEmpty) {
    final cacheDir = Directory(p.join(root, '.dart_tool'));
    final cacheFile = File(p.join(cacheDir.path, 'platform_ui_lint_cache.json'));
    final cacheEnabled = useCache && cacheDir.existsSync();
    final cached = cacheEnabled ? _readSymbolCache(cacheFile) : <String, _CachedSymbols>{};
    final packageRoots = _workspacePackageRoots(root);
    final partOwners = <String, Set<String>>{};
    for (final entry in units.entries) {
      for (final directive in entry.value.directives.whereType<PartDirective>()) {
        final uri = directive.uri.stringValue;
        if (uri == null) continue;
        final target = _resolveInWorkspace(uri, entry.key, root, packageRoots);
        if (target != null) {
          (partOwners[target] ??= <String>{}).add(entry.key);
        }
      }
    }
    final envDigest = environmentDigest(root, allowlistPath: allowlistPath);
    final uncached = <(File, String, String, Set<String>)>[];
    final nextCache = <String, _CachedSymbols>{};

    for (final file in files) {
      final normalized = p.normalize(file.path);
      final path = _repositoryPath(normalized, root);
      final closure = cacheEnabled
          ? _closureDigest(
              normalized,
              root: root,
              envDigest: envDigest,
              units: units,
              fileDigests: fileDigests,
              packageRoots: packageRoots,
              partOwners: partOwners,
            )
          : (digest: '', visited: const <String>{});
      final hit = cacheEnabled ? cached[path] : null;
      if (hit != null && hit.hash == closure.digest) {
        nextCache[path] = hit;
        for (final entry in hit.symbols.entries) {
          counts['$path|symbol|${entry.key}'] = entry.value;
        }
      } else {
        uncached.add((file, path, closure.digest, closure.visited));
      }
    }

    if (uncached.isNotEmpty) {
      final collection = AnalysisContextCollection(
        includedPaths: [p.join(root, 'lib')],
      );
      final newlyResolved = <(String, String, Set<String>, Map<String, int>)>[];
      try {
        for (final (file, path, digest, visited) in uncached) {
          final resolved = await collection
              .contextFor(file.path)
              .currentSession
              .getResolvedUnit(file.path);
          if (resolved is! ResolvedUnitResult) {
            throw StateError('Cannot resolve $path: $resolved');
          }
          final symbols = <String, int>{};
          resolved.unit.accept(
            _ControlVisitor((name) {
              symbols.update(name, (n) => n + 1, ifAbsent: () => 1);
            }),
          );
          for (final entry in symbols.entries) {
            counts['$path|symbol|${entry.key}'] = entry.value;
          }
          final hasResolutionErrors = resolved.diagnostics.any(
            (diagnostic) => diagnostic.severity == Severity.error,
          );
          if (cacheEnabled && !hasResolutionErrors) {
            newlyResolved.add((path, digest, visited, symbols));
          }
        }
      } finally {
        await collection.dispose();
      }
      // Verify the checkout state did not change between pre-resolution
      // hashing and analyzer completion before publishing cached symbols.
      if (cacheEnabled &&
          newlyResolved.isNotEmpty &&
          environmentDigest(root, allowlistPath: allowlistPath) == envDigest) {
        final verifiedPaths = <String, bool>{};
        bool unchangedOnDisk(String absPath) => verifiedPaths.putIfAbsent(
          absPath,
          () {
            final expected = fileDigests[absPath];
            final file = File(absPath);
            if (!file.existsSync()) return expected == null;
            if (expected == null) return false;
            return sha256.convert(file.readAsBytesSync()).toString() ==
                expected;
          },
        );
        for (final (path, digest, visited, symbols) in newlyResolved) {
          if (visited.every(unchangedOnDisk)) {
            nextCache[path] = _CachedSymbols(digest, symbols);
          }
        }
      }
    }

    if (cacheEnabled && (uncached.isNotEmpty || cached.length != nextCache.length)) {
      onPendingCacheWrite(() => _writeSymbolCache(cacheFile, nextCache));
    }
  }
  return Map.fromEntries(
    counts.entries.toList()..sort((a, b) => a.key.compareTo(b.key)),
  );
}

const int _cacheVersion = 3;

class _CachedSymbols {
  const _CachedSymbols(this.hash, this.symbols);

  final String hash;
  final Map<String, int> symbols;
}

Map<String, _CachedSymbols> _readSymbolCache(File file) {
  if (!file.existsSync()) return {};
  try {
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is! Map<String, dynamic> ||
        decoded['version'] != _cacheVersion ||
        decoded['files'] is! Map<String, dynamic>) {
      return {};
    }
    final result = <String, _CachedSymbols>{};
    for (final entry in (decoded['files'] as Map<String, dynamic>).entries) {
      final value = entry.value;
      if (value is! Map<String, dynamic>) continue;
      final hash = value['hash'];
      final rawSymbols = value['symbols'];
      if (hash is! String || rawSymbols is! Map<String, dynamic>) continue;
      final symbols = <String, int>{};
      var valid = true;
      for (final sym in rawSymbols.entries) {
        if (sym.value is! int) {
          valid = false;
          break;
        }
        symbols[sym.key] = sym.value as int;
      }
      if (valid) result[entry.key] = _CachedSymbols(hash, symbols);
    }
    return result;
  } on Object {
    return {};
  }
}

void _writeSymbolCache(File file, Map<String, _CachedSymbols> entries) {
  final encoded = jsonEncode({
    'version': _cacheVersion,
    'files': {
      for (final entry in entries.entries)
        entry.key: {'hash': entry.value.hash, 'symbols': entry.value.symbols},
    },
  });
  final temp = File('${file.path}.tmp.$pid');
  try {
    temp.writeAsStringSync(encoded);
    temp.renameSync(file.path);
  } on Object {
    if (temp.existsSync()) {
      try {
        temp.deleteSync();
      } on Object {
        // Best-effort cleanup of our temporary cache file.
      }
    }
  }
}

/// Computes the environment portion of the symbol-cache digest for [root],
/// hashing the Dart SDK version, lint script, allow-list, control list, and
/// package configuration files.
String environmentDigest(
  String root, {
  String allowlistPath = 'tool/platform_ui_allowlist.yaml',
}) {
  final buffer = StringBuffer()
    ..writeln('v$_cacheVersion')
    ..writeln(Platform.version)
    ..writeln((_controls.toList()..sort()).join(','));
  // Hash both the target repository script (when present) and the executing
  // script/snapshot so running script A against checkout B never reuses B's
  // cached symbols under A's different implementation.
  final repoScript = File(p.join(root, 'tool', 'platform_ui_lint.dart'));
  String? repoScriptPath;
  if (repoScript.existsSync()) {
    repoScriptPath = p.normalize(repoScript.absolute.path);
    buffer.writeln('script:${sha256.convert(repoScript.readAsBytesSync())}');
  }
  if (Platform.script.scheme == 'file') {
    final runningScript = File.fromUri(Platform.script);
    if (runningScript.existsSync()) {
      final runningPath = p.normalize(runningScript.absolute.path);
      if (runningPath != repoScriptPath) {
        buffer.writeln(
          'exec:${sha256.convert(runningScript.readAsBytesSync())}',
        );
      }
    }
  }
  for (final relative in [
    allowlistPath,
    'pubspec.yaml',
    'pubspec.lock',
    '.dart_tool/package_config.json',
  ]) {
    final file = File(p.join(root, relative));
    buffer.writeln(
      file.existsSync()
          ? '$relative:${sha256.convert(file.readAsBytesSync())}'
          : '$relative:missing',
    );
  }
  return sha256.convert(utf8.encode(buffer.toString())).toString();
}

/// Maps package names whose roots live inside [root] to their `lib/` directory.
Map<String, String> _workspacePackageRoots(String root) {
  final configFile = File(p.join(root, '.dart_tool', 'package_config.json'));
  if (!configFile.existsSync()) return const {};
  try {
    final decoded = jsonDecode(configFile.readAsStringSync());
    if (decoded is! Map<String, dynamic> || decoded['packages'] is! List) {
      return const {};
    }
    final configDir = configFile.parent.uri;
    final roots = <String, String>{};
    for (final entry in decoded['packages'] as List) {
      if (entry is! Map<String, dynamic>) continue;
      final name = entry['name'];
      final rootUri = entry['rootUri'];
      final packageUri = entry['packageUri'] as String? ?? '';
      if (name is! String || rootUri is! String) continue;
      final resolvedRoot = configDir.resolve(rootUri);
      if (resolvedRoot.scheme != 'file') continue;
      final libDir = p.normalize(
        resolvedRoot.resolve(packageUri).toFilePath(),
      );
      if (p.equals(root, libDir) || p.isWithin(root, libDir)) {
        roots[name] = libDir;
      }
    }
    return roots;
  } on Object {
    return const {};
  }
}

String? _resolveInWorkspace(
  String uri,
  String source,
  String root,
  Map<String, String> packageRoots,
) {
  final parsed = Uri.tryParse(uri);
  if (parsed == null) return null;
  if (parsed.scheme == 'package') {
    if (parsed.pathSegments.length < 2) return null;
    final pkg = parsed.pathSegments.first;
    final pkgLib = packageRoots[pkg];
    if (pkgLib == null) return null;
    final target = p.normalize(
      p.joinAll([pkgLib, ...parsed.pathSegments.skip(1)]),
    );
    return p.isWithin(pkgLib, target) ? target : null;
  }
  if (parsed.scheme == 'file') {
    final target = p.normalize(parsed.toFilePath());
    return p.isWithin(root, target) ? target : null;
  }
  if (parsed.hasScheme) return null;
  final target = p.normalize(Uri.file(source).resolveUri(parsed).toFilePath());
  return p.isWithin(root, target) ? target : null;
}

/// Computes the transitive closure digest for [entryRelativePath] under
/// [root], reusing [preParsedUnits] if supplied (without requiring their
/// content digests to have been pre-populated).
String closureDigestFor(
  String root,
  String entryRelativePath, {
  String allowlistPath = 'tool/platform_ui_allowlist.yaml',
  Map<String, CompilationUnit>? preParsedUnits,
}) {
  final normalizedRoot = p.normalize(p.absolute(root));
  final entry = p.normalize(p.join(normalizedRoot, entryRelativePath));
  final units = <String, CompilationUnit>{
    if (preParsedUnits != null)
      for (final e in preParsedUnits.entries) p.normalize(e.key): e.value,
  };
  final packageRoots = _workspacePackageRoots(normalizedRoot);
  final partOwners = <String, Set<String>>{};
  for (final e in units.entries) {
    for (final directive in e.value.directives.whereType<PartDirective>()) {
      final uri = directive.uri.stringValue;
      if (uri == null) continue;
      final target = _resolveInWorkspace(
        uri,
        e.key,
        normalizedRoot,
        packageRoots,
      );
      if (target != null) {
        (partOwners[target] ??= <String>{}).add(e.key);
      }
    }
  }
  return _closureDigest(
    entry,
    root: normalizedRoot,
    envDigest: environmentDigest(normalizedRoot, allowlistPath: allowlistPath),
    units: units,
    fileDigests: <String, String>{},
    packageRoots: packageRoots,
    partOwners: partOwners,
  ).digest;
}

/// Content hash of [entryFile] and every file under [root] reachable through
/// its transitive import, export, part, and part-of directives.
({String digest, Set<String> visited}) _closureDigest(
  String entryFile, {
  required String root,
  required String envDigest,
  required Map<String, CompilationUnit> units,
  required Map<String, String> fileDigests,
  required Map<String, String> packageRoots,
  required Map<String, Set<String>> partOwners,
}) {
  final visited = <String>{};
  final queue = <String>[entryFile];
  while (queue.isNotEmpty) {
    final current = queue.removeLast();
    if (!visited.add(current)) continue;
    final file = File(current);
    if (!file.existsSync()) continue;
    var unit = units[current];
    if (unit == null) {
      final source = file.readAsStringSync();
      fileDigests[current] = sha256.convert(utf8.encode(source)).toString();
      unit = parseString(
        content: source,
        path: current,
        throwIfDiagnostics: false,
      ).unit;
      units[current] = unit;
    } else {
      fileDigests.putIfAbsent(
        current,
        () => sha256.convert(file.readAsBytesSync()).toString(),
      );
    }
    for (final directive in unit.directives) {
      final uris = <String?>[];
      if (directive is NamespaceDirective) {
        uris.add(directive.uri.stringValue);
        for (final config in directive.configurations) {
          uris.add(config.uri.stringValue);
        }
      } else if (directive is PartDirective) {
        uris.add(directive.uri.stringValue);
      } else if (directive is PartOfDirective) {
        final partOfUri = directive.uri?.stringValue;
        if (partOfUri != null) {
          uris.add(partOfUri);
        } else {
          for (final owner in partOwners[current] ?? const <String>{}) {
            if (!visited.contains(owner)) queue.add(owner);
          }
        }
      }
      for (final uri in uris) {
        if (uri == null) continue;
        final target = _resolveInWorkspace(uri, current, root, packageRoots);
        if (target != null && !visited.contains(target)) {
          queue.add(target);
        }
      }
    }
  }
  final ordered = visited.toList()..sort();
  final buffer = StringBuffer()..writeln(envDigest);
  for (final path in ordered) {
    buffer.writeln(
      '${_repositoryPath(path, root)}:${fileDigests[path] ?? 'missing'}',
    );
  }
  return (
    digest: sha256.convert(utf8.encode(buffer.toString())).toString(),
    visited: visited,
  );
}

String? _localPath(String uri, String source, String root) {
  if (uri.startsWith('package:conduit/')) {
    final path = p.normalize(
      p.join(root, 'lib', uri.substring('package:conduit/'.length)),
    );
    return p.isWithin(p.join(root, 'lib'), path) ? path : null;
  }
  if (Uri.parse(uri).hasScheme) return null;
  final path = p.normalize(p.join(p.dirname(source), uri));
  return p.isWithin(p.join(root, 'lib'), path) ? path : null;
}

class _ControlVisitor extends RecursiveAstVisitor<void> {
  _ControlVisitor(this.record);
  final void Function(String) record;
  // Directive names are already accounted for by package violations. In
  // particular, hiding a control is not a use of that control.
  @override
  void visitImportDirective(ImportDirective node) {}
  @override
  void visitExportDirective(ExportDirective node) {}
  void check(Element? element) {
    if (element is ConstructorElement) element = element.enclosingElement;
    if (element is TypeAliasElement && element.aliasedType is InterfaceType) {
      element = (element.aliasedType as InterfaceType).element;
    }
    final name = element?.name;
    final uri = element?.library?.uri.toString();
    if (name != null &&
        _controls.contains(name) &&
        uri != null &&
        (_widgetUri(uri) || uri.startsWith('package:flutter/'))) {
      record(name);
    }
  }

  @override
  void visitNamedType(NamedType node) {
    check(node.element);
    super.visitNamedType(node);
  }

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    if (!node.inDeclarationContext()) check(node.element);
    super.visitSimpleIdentifier(node);
  }
}

/// The reviewed baseline may shrink but may not gain or enlarge exceptions.
List<String> checkAllowlistGrowth(String baseline, String candidate) {
  Map<String, int> entries(String source) {
    final document = loadYaml(source) as YamlMap;
    return {
      for (final e in document['exceptions'] as YamlList)
        '${e['path']}|${e.containsKey('package') ? 'package' : 'symbol'}|${e['package'] ?? e['symbol']}':
            e['count'] as int,
    };
  }

  final old = entries(baseline);
  final current = entries(candidate);
  return [
    for (final entry in current.entries)
      if (entry.value > (old[entry.key] ?? 0))
        'Expanded exception: ${entry.key} (${old[entry.key] ?? 0} to ${entry.value})',
  ];
}

final _metadataName = RegExp(r'^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$');

List<String> checkAllowlist(Map<String, int> counts, String source) {
  final errors = <String>[];
  final document = loadYaml(source);
  if (document is! YamlMap ||
      document['version'] != 1 ||
      document['exceptions'] is! YamlList) {
    return ['Invalid allow-list schema'];
  }
  final seen = <String>{};
  for (final entry in document['exceptions'] as YamlList) {
    if (entry is! YamlMap ||
        entry.keys.any(
          (key) => !{
            'path',
            'package',
            'symbol',
            'count',
            'owner',
            'reason',
            'removal',
          }.contains(key),
        )) {
      errors.add('Invalid exception: $entry');
      continue;
    }
    final path = entry['path'];
    final kind = entry.containsKey('package') ? 'package' : 'symbol';
    final value = entry[kind];
    final count = entry['count'];
    if (path is! String ||
        !path.startsWith('lib/') ||
        p.posix.normalize(path) != path ||
        path.contains(r'\') ||
        RegExp(r'[*?\[\]]').hasMatch(path) ||
        value is! String ||
        value.isEmpty ||
        entry.containsKey('package') == entry.containsKey('symbol') ||
        count is! int ||
        count <= 0 ||
        ['owner', 'reason', 'removal'].any(
          (key) =>
              entry[key] is! String || (entry[key] as String).trim().isEmpty,
        ) ||
        [
          'owner',
          'removal',
        ].any((key) => !_metadataName.hasMatch(entry[key] as String))) {
      errors.add('Invalid exception: $entry');
      continue;
    }
    final key = '$path|$kind|$value';
    if (!seen.add(key)) {
      errors.add('Duplicate exception: $key');
      continue;
    }
    final actual = counts[key];
    if (actual == null || actual < count) {
      errors.add('Stale exception: $key ($actual < $count)');
    }
    if (actual != null && actual > count) {
      errors.add('Expanded violation: $key ($actual > $count)');
    }
  }
  for (final key in counts.keys.where((key) => !seen.contains(key))) {
    errors.add('New violation: $key (${counts[key]})');
  }
  return errors;
}
