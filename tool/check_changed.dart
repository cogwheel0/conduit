// Runs CI's fast checks for what this branch changed.
//
//   dart tool/check_changed.dart         compare with the merge base with origin/main
//   dart tool/check_changed.dart <ref>   compare with the merge base with <ref>
//   dart tool/check_changed.dart --list  print the steps without running them
//
// Committed, uncommitted and untracked files all count. From them it picks:
// the platform UI seam, the file length cap, the native screens' styling, the
// package boundaries and the ARB checks when their inputs changed; the analyzer
// for each workspace member that changed and for every member that depends on
// one; the test files beside the changed files, those that read the app's ARB
// files when one changed, or the whole suite of a member whose tests sit
// beside no source file; the protocol's generated Rust and
// Swift, the palettes' generated Swift and the iOS and core strings generated
// from the ARBs; and the format and build checks of the relay and of the
// desktop app's Cargo workspace.
//
// Each step's result goes to the ledger that `dart tool/evidence.dart
// --draft` reads.
//
// CI still runs the full test suites and the jobs listed at the end of the
// summary. Steps run one at a time: analyzers started together race to build
// the plugin they share under ~/.dartServer.
//
// Run it from the repository root, after tool/setup_worktree.dart.
import 'dart:async';
import 'dart:io';

import 'affected_tests.dart' show ImportGraph;
import 'evidence.dart' show recordChecks, sourcesNow, stepIdentity;
import 'file_length_check.dart' show isCapped;
import 'run_test_shards.dart' show isolatedTempEnvironment;

/// The app's directory in a [Workspace]; packages are `packages/<name>`.
const String appMember = '.';

/// Members whose tests check goldens and tables rather than sit beside a
/// source file. Any change in one runs its whole suite, which takes seconds.
const Set<String> wholeSuiteMembers = {'packages/conduit_protocol'};

/// The paths that start the Desktop workflow (.github/workflows/desktop.yml).
const List<String> desktopWorkflowPaths = [
  'desktop/',
  'packages/conduit_protocol/',
  'ios/ConduitProtocol/',
  // The app's strings are generated from the ARBs, and its bundle carries
  // conduitd, built from the core and markdown packages.
  'lib/l10n/',
  'apps/daemon/',
  'packages/conduit_services/lib/',
  'packages/conduit_services/pubspec.yaml',
  'packages/conduit_core/lib/',
  'packages/conduit_core/pubspec.yaml',
  // The core's shared case files, which the desktop app's tests run.
  'packages/conduit_core/test/fixtures/',
  'packages/conduit_markdown/lib/',
  'packages/conduit_markdown/pubspec.yaml',
  '.github/workflows/desktop.yml',
  '.github/workflows/release-desktop.yml',
  '.github/actions/build-runner-cache/',
];

/// One command of the plan.
class Step {
  const Step(
    this.name,
    this.command, {
    this.directory = '.',
    this.optional = false,
    this.needs,
    this.needsIn = '.',
  });

  final String name;
  final List<String> command;

  /// Where the command runs, from the repository root.
  final String directory;

  /// Whether the step is skipped, not failed, when its program is missing.
  /// Only for a toolchain a Flutter checkout can do without.
  final bool optional;

  /// Another program the command runs, such as the generator's rustfmt. An
  /// [optional] step is skipped when it is missing too.
  final String? needs;

  /// Where [needs] is probed: the generator runs rustfmt in `desktop/`,
  /// where the pinned toolchain applies.
  final String needsIn;

  @override
  String toString() =>
      '$name: ${directory == '.' ? '' : '(in $directory) '}${command.join(' ')}';
}

class Plan {
  const Plan(this.steps, this.leftToCi);

  final List<Step> steps;

  /// CI jobs the changed files reach that this tool does not run.
  final List<String> leftToCi;
}

/// The pub workspace: the app, its packages and which depends on which.
class Workspace {
  Workspace(this.dependencies);

  /// Reads each member's name and dependencies from its pubspec, given as
  /// member directory to pubspec text. [appMember] is the app.
  factory Workspace.fromPubspecs(Map<String, String> pubspecs) {
    final directoryOf = <String, String>{
      for (final entry in pubspecs.entries)
        if (RegExp(r'^name:\s*(\S+)', multiLine: true).firstMatch(entry.value)
            case final match?)
          match.group(1)!: entry.key,
    };
    return Workspace({
      for (final entry in pubspecs.entries)
        entry.key: {
          for (final name in _dependencyNames(entry.value)) ?directoryOf[name],
        },
    });
  }

  /// Reads the workspace from the pubspecs under [root].
  factory Workspace.read(String root) {
    final rootPubspec = File('$root/pubspec.yaml').readAsStringSync();
    final members = RegExp(r'^\s+-\s+(\S+)\s*$', multiLine: true)
        .allMatches(_block(rootPubspec, 'workspace'))
        .map((match) => match.group(1)!);
    return Workspace.fromPubspecs({
      appMember: rootPubspec,
      for (final member in members)
        member: File('$root/$member/pubspec.yaml').readAsStringSync(),
    });
  }

  /// Each member's directory to the directories of the members it imports.
  final Map<String, Set<String>> dependencies;

  /// The member that analyzes [path], or null when no analyzer reads it.
  String? memberOf(String path) {
    for (final member in dependencies.keys) {
      if (member != appMember && path.startsWith('$member/')) return member;
    }
    const rootFiles = {
      'pubspec.yaml',
      'pubspec.lock',
      'analysis_options.yaml',
      'l10n.yaml',
    };
    final inApp =
        path.startsWith('lib/') ||
        path.startsWith('test/') ||
        rootFiles.contains(path) ||
        // analysis_options.yaml leaves pigeon_codegen to its own pubspec.
        (path.startsWith('tool/') &&
            path.endsWith('.dart') &&
            !path.startsWith('tool/pigeon_codegen/'));
    return inApp ? appMember : null;
  }

  /// [members] and every member that depends on one of them, however far.
  Set<String> withDependents(Set<String> members) {
    final affected = {...members};
    var grew = true;
    while (grew) {
      grew = false;
      for (final entry in dependencies.entries) {
        if (entry.value.any(affected.contains) && affected.add(entry.key)) {
          grew = true;
        }
      }
    }
    return affected;
  }
}

/// The desktop Cargo workspace: member directories, crate names, and which
/// crates depend on which.
class DesktopWorkspace {
  DesktopWorkspace(this.crateByDir, this.dependencies);

  factory DesktopWorkspace.fromTomls(
    String rootCargoToml,
    Map<String, String> memberTomls,
  ) {
    final crateByDir = <String, String>{};
    for (final entry in memberTomls.entries) {
      final match = RegExp(
        r'^name\s*=\s*"([^"]+)"',
        multiLine: true,
      ).firstMatch(entry.value);
      if (match != null) crateByDir[entry.key] = match.group(1)!;
    }
    final crateNames = crateByDir.values.toSet();
    final dependencies = <String, Set<String>>{};
    for (final entry in memberTomls.entries) {
      final crate = crateByDir[entry.key];
      if (crate == null) continue;
      final deps = <String>{};
      for (final candidate in crateNames) {
        if (candidate == crate) continue;
        final pattern = RegExp(
          '^${RegExp.escape(candidate)}\\s*(?:=|\\.)',
          multiLine: true,
        );
        if (pattern.hasMatch(entry.value)) deps.add(candidate);
      }
      dependencies[crate] = deps;
    }
    return DesktopWorkspace(crateByDir, dependencies);
  }

  static DesktopWorkspace? read(String root) {
    try {
      return _read(root);
    } on FileSystemException {
      // Every run reads this, also one that changes nothing in `desktop/`.
      return null;
    }
  }

  static DesktopWorkspace? _read(String root) {
    final rootFile = File('$root/desktop/Cargo.toml');
    if (!rootFile.existsSync()) return null;
    final rootToml = rootFile.readAsStringSync();
    final membersMatch = RegExp(
      r'members\s*=\s*\[([^\]]*)\]',
      dotAll: true,
    ).firstMatch(rootToml);
    if (membersMatch == null) return null;
    final memberTomls = <String, String>{};
    for (final m in RegExp(r'"([^"]+)"').allMatches(membersMatch.group(1)!)) {
      final dir = m.group(1)!;
      final file = File('$root/desktop/$dir/Cargo.toml');
      if (file.existsSync()) memberTomls[dir] = file.readAsStringSync();
    }
    return DesktopWorkspace.fromTomls(rootToml, memberTomls);
  }

  /// Workspace-relative directory (`crates/app`) to crate name (`conduit-desktop`).
  final Map<String, String> crateByDir;

  /// Crate name to the workspace crate names it depends on.
  final Map<String, Set<String>> dependencies;

  /// The sorted crate names affected by [changed] paths under `desktop/`, or
  /// `null` when the whole workspace must be checked.
  ///
  /// Any path outside `desktop/` falls back to `--workspace` because
  /// `crates/app/build.rs` and `include_str!` read ARBs, assets, and fixtures
  /// from outside `desktop/`.
  List<String>? affectedCrates(List<String> changed) {
    final touched = <String>{};
    for (final path in changed) {
      if (!path.startsWith('desktop/')) return null;
      final relative = path.substring('desktop/'.length);
      final match = crateByDir.entries
          .where((e) => relative.startsWith('${e.key}/'))
          .firstOrNull;
      if (match == null) return null;
      touched.add(match.value);
    }
    if (touched.isEmpty) return null;
    final affected = {...touched};
    var grew = true;
    while (grew) {
      grew = false;
      for (final entry in dependencies.entries) {
        if (entry.value.any(affected.contains) && affected.add(entry.key)) {
          grew = true;
        }
      }
    }
    if (affected.length >= dependencies.length) return null;
    return affected.toList()..sort();
  }
}

/// The text under the top-level [key] of a pubspec, up to the next one.
String _block(String pubspec, String key) {
  final lines = pubspec.split('\n');
  final start = lines.indexWhere((line) => line.startsWith('$key:'));
  if (start < 0) return '';
  final rest = lines.skip(start + 1);
  return rest
      .takeWhile((line) => line.isEmpty || line.startsWith(RegExp(r'[\s#]')))
      .join('\n');
}

/// What a member imports from its library and from its tests.
Iterable<String> _dependencyNames(String pubspec) =>
    RegExp(r'^  ([A-Za-z0-9_]+):', multiLine: true)
        .allMatches(
          '${_block(pubspec, 'dependencies')}\n'
          '${_block(pubspec, 'dev_dependencies')}',
        )
        .map((match) => match.group(1)!);

bool _reachesAnalyzer(String path) {
  const configs = {
    'pubspec.yaml',
    'pubspec.lock',
    'analysis_options.yaml',
    'build.yaml',
    'l10n.yaml',
  };
  return path.endsWith('.dart') ||
      // The app's localization code is generated from the ARB files.
      path.endsWith('.arb') ||
      configs.contains(path.split('/').last);
}

/// The licence texts outside the packages, and what the native ones are written
/// from. No import leads from them to the tests that read them.
const _notices = {
  'THIRD_PARTY_NOTICES.md',
  'native/THIRD_PARTY_NOTICES.md',
  'ios/THIRD_PARTY_NOTICES.md',
  'ios/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved',
  'android/app/src/foss/assets/flutter_assets/android/licenses.md',
  'android/app/src/play/assets/flutter_assets/android/licenses.md',
};
const _noticesTests = [
  'test/core/services/bundled_licenses_test.dart',
  'test/tool/native_licenses_test.dart',
];

/// Picks the checks for [changed], the changed paths from the repository
/// root. [exists] says whether a path is still there; deleted files count as
/// changes but have no test to run. [base] is the commit the branch is
/// compared with. [arbTests] are the test files that read the app's ARB files.
Plan planChecks(
  List<String> changed, {
  required Workspace workspace,
  required bool Function(String path) exists,
  required String base,
  DesktopWorkspace? desktopWorkspace,
  ImportGraph? importGraph,
  Set<String> arbTests = const {},
}) {
  bool any(bool Function(String path) test) => changed.any(test);
  final steps = <Step>[];

  if (any(
    (path) =>
        (path.startsWith('lib/') && path.endsWith('.dart')) ||
        path.startsWith('tool/platform_ui_'),
  )) {
    steps.add(
      Step('Platform UI seam', [
        'dart',
        'tool/platform_ui_lint.dart',
        '--base-ref',
        base,
      ]),
    );
  }

  if (any((path) => isCapped(path) || path.startsWith('tool/file_length_'))) {
    steps.add(
      Step('File length', [
        'dart',
        'tool/file_length_check.dart',
        '--base-ref',
        base,
      ]),
    );
  }

  if (any(
    (path) =>
        path.startsWith('ios/ConduitScreens/') ||
        path.startsWith('tool/native_styling_'),
  )) {
    steps.add(
      Step('Native screen styling', [
        'dart',
        'tool/native_styling_lint.dart',
        '--base-ref',
        base,
      ]),
    );
  }

  if (any(
    (path) =>
        ((path.startsWith('lib/') || path.startsWith('packages/')) &&
            path.endsWith('.dart')) ||
        path.split('/').last == 'pubspec.yaml' ||
        (path.startsWith('ios/Runner/') && path.endsWith('.swift')) ||
        path == 'tool/check_package_boundaries.dart',
  )) {
    steps.add(
      const Step('Package boundaries', [
        'dart',
        'tool/check_package_boundaries.dart',
      ]),
    );
  }

  if (any(
    (path) =>
        (path.startsWith('lib/l10n/') && path.endsWith('.arb')) ||
        path == 'tool/verify_arb_descriptions.dart' ||
        path == 'tool/validate_arb_locales.dart',
  )) {
    steps
      ..add(
        const Step('ARB descriptions', [
          'dart',
          'tool/verify_arb_descriptions.dart',
        ]),
      )
      ..add(
        const Step('ARB locales', [
          'dart',
          'tool/validate_arb_locales.dart',
        ]),
      );
  }

  if (any(_touchesIosStrings)) {
    steps.add(
      const Step('iOS strings', [
        'dart',
        'tool/generate_ios_strings.dart',
        '--check',
      ]),
    );
  }

  if (any(_touchesIosAppStrings)) {
    steps.add(
      const Step('iPhone app strings', [
        'dart',
        'run',
        'tool/generate_ios_app_strings.dart',
        '--check',
      ]),
    );
  }

  if (any(_touchesAndroidStrings)) {
    steps.add(
      const Step('Android strings', [
        'dart',
        'run',
        'tool/generate_android_strings.dart',
        '--check',
      ]),
    );
  }

  if (any(_touchesCoreStrings)) {
    steps.add(
      const Step('Core strings', [
        'dart',
        'tool/generate_core_strings.dart',
        '--check',
      ]),
    );
  }

  final changedMembers = {
    // The workspace resolves into one lockfile, so a new version there can
    // reach any member.
    if (changed.contains('pubspec.lock')) ...workspace.dependencies.keys,
    for (final path in changed)
      if (_reachesAnalyzer(path)) ?workspace.memberOf(path),
  };
  // Packages before the app, so the summary reads from the bottom of the
  // dependency graph up. Multiple non-app packages run in one `dart analyze`
  // invocation so the analyzer reuses parsed dependencies across them.
  final affected = workspace.withDependents(changedMembers).toList()
    ..sort((a, b) => _order(a).compareTo(_order(b)));
  final affectedPackages = [
    for (final member in affected)
      if (member != appMember) member,
  ];
  if (affectedPackages.length == 1) {
    final member = affectedPackages.single;
    steps.add(
      Step('Analyze ${_label(member)}', [
        'dart',
        'analyze',
        '--fatal-infos',
      ], directory: member),
    );
  } else if (affectedPackages.length > 1) {
    steps.add(
      Step('Analyze packages (${affectedPackages.map(_label).join(', ')})', [
        'dart',
        'analyze',
        '--fatal-infos',
        ...affectedPackages,
      ]),
    );
  }
  if (affected.contains(appMember)) {
    // The app carries riverpod_lint findings that do not fail CI yet.
    steps.add(
      const Step('Analyze app', [
        'flutter',
        'analyze',
        '--no-fatal-warnings',
        '--no-fatal-infos',
      ]),
    );
  }

  final members = workspace.dependencies.keys.toList()
    ..sort((a, b) => _order(a).compareTo(_order(b)));
  final transitiveTests = importGraph?.affectedTests(changed);
  final arbChanged = any(RegExp(r'^lib/l10n/app_[^/]+\.arb$').hasMatch);
  final noticesChanged = any(_notices.contains);
  for (final member in members) {
    final readers = {
      if (noticesChanged && member == appMember)
        for (final path in _noticesTests)
          if (exists(path)) path,
      if (arbChanged)
        for (final path in arbTests)
          if (workspace.memberOf(path) == member)
            member == appMember ? path : path.substring(member.length + 1),
    };
    if (wholeSuiteMembers.contains(member)) {
      final graphSelected = transitiveTests?[member]?.isNotEmpty ?? false;
      if (graphSelected ||
          changed.any((path) => workspace.memberOf(path) == member)) {
        steps.add(
          Step('Test ${_label(member)} (whole suite)', const [
            'dart',
            'test',
          ], directory: member),
        );
      }
      continue;
    }
    if (transitiveTests != null) {
      final files = {...?transitiveTests[member], ...readers}.toList()..sort();
      if (files.isEmpty) continue;
      final totalInMember = importGraph!.testsByMember[member]?.length ?? 0;
      // Above 24 files, compiling separate test entrypoints is slower than
      // running the member's sharded suite (which is a strict superset).
      if ((totalInMember > 0 && files.length >= totalInMember) ||
          files.length > 24) {
        steps.add(
          Step(
            'Test ${_label(member)} (sharded suite; ${files.length} affected)',
            [
              'dart',
              'tool/run_test_shards.dart',
              if (member != appMember) '--package=$member',
            ],
          ),
        );
      } else {
        steps.addAll(_testSteps(member, files));
      }
      continue;
    }
    final tests = {...readers};
    for (final path in changed) {
      if (workspace.memberOf(path) != member) continue;
      final relative = member == appMember
          ? path
          : path.substring(member.length + 1);
      final test = _testsFor(relative, inApp: member == appMember)
          .where((test) => exists(member == appMember ? test : '$member/$test'))
          .firstOrNull;
      if (test != null) tests.add(test);
    }
    if (tests.isEmpty) continue;
    final files = tests.toList()..sort();
    steps.addAll(_testSteps(member, files));
  }

  if (any((path) => path.startsWith('relay/'))) {
    steps
      ..add(
        const Step(
          'Relay format',
          ['cargo', 'fmt', '--check'],
          directory: 'relay',
          optional: true,
        ),
      )
      ..add(
        const Step(
          'Relay lint',
          [
            'cargo',
            'clippy',
            '--all-targets',
            '--locked',
            '--',
            '-D',
            'warnings',
          ],
          directory: 'relay',
          optional: true,
        ),
      );
  }

  if (any(
    (path) =>
        path.startsWith('packages/conduit_protocol/') ||
        path == 'desktop/crates/protocol/src/generated.rs',
  )) {
    steps.add(
      const Step(
        'Protocol Rust types',
        ['dart', 'tool/generate_rust.dart', '--check'],
        directory: 'packages/conduit_protocol',
        optional: true,
        needs: 'rustfmt',
        needsIn: 'desktop',
      ),
    );
  }

  if (any(
    (path) =>
        path.startsWith('packages/conduit_protocol/') ||
        path.startsWith('ios/ConduitProtocol/'),
  )) {
    steps.add(
      const Step(
        'Protocol Swift types',
        ['dart', 'tool/generate_swift.dart', '--check'],
        directory: 'packages/conduit_protocol',
      ),
    );
  }

  if (any(
    (path) =>
        path.startsWith('packages/conduit_theme/') ||
        path.startsWith('ios/ConduitTheme/'),
  )) {
    steps.add(
      const Step(
        'Theme Swift tokens',
        ['dart', 'bin/export_theme_swift.dart', '--check'],
        directory: 'packages/conduit_theme',
      ),
    );
  }

  // The Mac app's copies of the core's scripts: a test of the core holds them
  // to their source.
  if (any((path) => path.startsWith('desktop/crates/app/assets/embed/'))) {
    steps.add(
      const Step('Embed scripts', [
        'dart',
        'test',
        'test/features/web_embed/web_embed_source_test.dart',
      ], directory: 'packages/conduit_core'),
    );
  }

  if (any((path) => path.startsWith('desktop/'))) {
    final crates = desktopWorkspace?.affectedCrates(changed);
    steps
      ..add(
        const Step(
          'Desktop format',
          ['cargo', 'fmt', '--all', '--check'],
          directory: 'desktop',
          optional: true,
        ),
      )
      ..add(
        Step(
          'Desktop build',
          [
            'cargo',
            'check',
            if (crates == null)
              '--workspace'
            else
              for (final crate in crates) ...['-p', crate],
            '--all-targets',
            // The app's tests do not compile without its test harness.
            if (crates == null || crates.contains('conduit-desktop')) ...[
              '--features',
              'conduit-desktop/harness',
            ],
            '--locked',
          ],
          directory: 'desktop',
          optional: true,
        ),
      );
  }

  final cacheActionChanged = any(
    (path) => path.startsWith('.github/actions/build-runner-cache/'),
  );

  return Plan(steps, [
    // A fixture or a helper under test/ can change what any test does.
    if (affected.isNotEmpty ||
        cacheActionChanged ||
        any(
          (path) => workspace.dependencies.keys.any(
            (member) => path.startsWith(
              member == appMember ? 'test/' : '$member/test/',
            ),
          ),
        ))
      'the full Dart test suites',
    if (any((path) => path.startsWith('packages/conduit_markdown/')))
      'Web-safe packages (conduit_markdown compiled to JS and run)',
    // Mirrors the changes job's `android` output in .github/workflows/ci.yml.
    if (cacheActionChanged ||
        any(
          (path) =>
              path.startsWith('android/') ||
              path.startsWith('native/tailscale/') ||
              path.startsWith('pigeons/') ||
              path.startsWith('third_party/') ||
              path.startsWith('push/test-vectors/') ||
              path == 'native/THIRD_PARTY_NOTICES.md' ||
              path == 'tool/native_licenses.dart' ||
              path == '.gitmodules' ||
              path == 'pubspec.yaml' ||
              path == 'pubspec.lock' ||
              path == '.github/workflows/ci.yml',
        ))
      'Android native tests and the foss build',
    if (affected.contains('apps/daemon') || cacheActionChanged) ...[
      'Desktop daemon (macOS build and smoke test)',
      'Desktop daemon (Windows build and smoke test)',
      'Dart packages (conduitd built and started on Linux)',
    ],
    if (any((path) => path.startsWith('relay/') || path.startsWith('push/')))
      'Push relay tests (cargo test)',
    if (any(
      (path) =>
          path.startsWith('server-plugins/') ||
          path.startsWith('push/') ||
          path.startsWith('assets/server_plugins/') ||
          path == 'packages/conduit_core/test/fixtures/question_mentions.json',
    ))
      'Push server plugins (pytest and the --check scripts)',
    if (any(
      (path) =>
          path.startsWith('ios/ConduitPushCore/') || path.startsWith('push/'),
    ))
      'Push Swift core (swift test)',
    if (any(
      (path) =>
          path.startsWith('packages/conduit_protocol/') ||
          path.startsWith('packages/conduit_services/test/fixtures/') ||
          path.startsWith('ios/ConduitProtocol/'),
    ))
      'Protocol Swift (swift test)',
    if (any(
      (path) =>
          path.startsWith('packages/conduit_theme/') ||
          path.startsWith('ios/ConduitTheme/'),
    ))
      'Theme Swift (swift test)',
    if (any(
      (path) =>
          path.startsWith('ios/ConduitStrings/') ||
          path == 'tool/generate_ios_strings.dart' ||
          path == 'tool/src/arb_messages.dart',
    ))
      'iOS strings Swift (swift test)',
    // Mirrors the changes job's `screens_swift` output: the screens' models
    // and the three packages they are built on.
    if (any(
      (path) =>
          path.startsWith('ios/ConduitScreens/') ||
          path.startsWith('ios/ConduitProtocol/') ||
          path.startsWith('ios/ConduitStrings/') ||
          path.startsWith('ios/ConduitTheme/') ||
          path.startsWith('packages/conduit_protocol/') ||
          path.startsWith('packages/conduit_core/test/fixtures/'),
    ))
      'Screens Swift (swift test)',
    // Mirrors the changes job's `computer_viewer` output: the viewer, its
    // bundle, and the surface whose injected scripts its tests read.
    if (any(
      (path) =>
          path.startsWith('tool/computer_viewer/') ||
          path.startsWith('assets/computer/') ||
          path == 'lib/features/terminal/widgets/computer_surface.dart',
    ))
      'Computer viewer (npm test, build and the shipped bundle)',
    if (any((path) => desktopWorkflowPaths.any(path.startsWith)))
      'Desktop workflow (cargo tests, builds and the generated code)',
  ]);
}

/// The inputs and outputs of tool/generate_ios_strings.dart: the app's ARB
/// files (not the desktop's), the package it writes, and the generator.
bool _touchesIosStrings(String path) =>
    RegExp(r'^lib/l10n/app_[^/]+\.arb$').hasMatch(path) ||
    path.startsWith('ios/ConduitStrings/') ||
    path == 'tool/generate_ios_strings.dart' ||
    path == 'tool/src/arb_messages.dart';

/// The inputs and outputs of tool/generate_ios_app_strings.dart: the app's ARB
/// files, the files it writes, and the generator.
bool _touchesIosAppStrings(String path) =>
    RegExp(r'^lib/l10n/app_[^/]+\.arb$').hasMatch(path) ||
    RegExp(
      r'^ios/Runner/[^/]+\.lproj/(Localizable|AppShortcuts)\.strings$',
    ).hasMatch(path) ||
    path == 'tool/generate_ios_app_strings.dart' ||
    path == 'tool/generate_ios_strings.dart' ||
    path == 'tool/src/arb_messages.dart';

/// The inputs and outputs of tool/generate_android_strings.dart: the app's ARB
/// files, the resources it writes among, and the generator.
bool _touchesAndroidStrings(String path) =>
    RegExp(r'^lib/l10n/app_[^/]+\.arb$').hasMatch(path) ||
    path.startsWith('android/app/src/main/res/values') ||
    path == 'tool/generate_android_strings.dart' ||
    path == 'tool/src/arb_messages.dart';

/// The inputs and outputs of tool/generate_core_strings.dart: the app's ARB
/// files, the core's key list and table, and the generator.
bool _touchesCoreStrings(String path) =>
    RegExp(r'^lib/l10n/app_[^/]+\.arb$').hasMatch(path) ||
    path.startsWith('packages/conduit_core/lib/l10n/') ||
    path == 'tool/generate_core_strings.dart' ||
    path == 'tool/src/arb_messages.dart';

String _order(String member) => member == appMember ? '~' : member;

String _label(String member) =>
    member == appMember ? 'app' : member.split('/').last;

/// How many files one `dart test` is given. It compiles a program of about
/// 115 MB for each, and removes them only when it ends.
const _dartTestFilesPerRun = 20;

/// The steps that run [files], tests of [member]: none for no files, since
/// `dart test` without any runs the whole suite. `flutter test` removes each
/// file's program once its tests are through, so it takes them all.
List<Step> _testSteps(String member, List<String> files) {
  final inApp = member == appMember;
  final perRun = inApp ? files.length : _dartTestFilesPerRun;
  final count = '${files.length} ${files.length == 1 ? 'file' : 'files'}';
  return [
    for (var at = 0; at < files.length; at += perRun)
      Step(
        'Test ${_label(member)} ($count'
        '${files.length > perRun ? ', part ${at ~/ perRun + 1}' : ''})',
        [inApp ? 'flutter' : 'dart', 'test', ...files.skip(at).take(perRun)],
        directory: member,
      ),
  ];
}

/// Where the test for [path] may be, best guess first, all from the member's
/// own directory: a changed test file itself, or the test beside a changed
/// library or tool.
List<String> _testsFor(String path, {required bool inApp}) {
  if (!path.endsWith('.dart')) return const [];
  if (path.startsWith('test/')) {
    return [if (path.endsWith('_test.dart')) path];
  }
  final stem = path.substring(0, path.length - '.dart'.length);
  if (path.startsWith('lib/')) {
    final library = stem.substring('lib/'.length);
    return [
      'test/${library}_test.dart',
      // Some packages keep lib/src/ but put its tests straight under test/.
      if (library.startsWith('src/'))
        'test/${library.substring('src/'.length)}_test.dart',
    ];
  }
  if (inApp && path.startsWith('tool/')) {
    return ['test/tool/${stem.split('/').last}_test.dart'];
  }
  return const [];
}

Future<void> main(List<String> args) async {
  var list = false;
  var affectedTests = false;
  String? ref;
  for (final arg in args) {
    if (arg == '--list') {
      list = true;
    } else if (arg == '--affected-tests') {
      affectedTests = true;
    } else if (arg.startsWith('-') || ref != null) {
      stderr.writeln(
        'Usage: dart tool/check_changed.dart [--list] [--affected-tests] [<ref>]',
      );
      exitCode = 64;
      return;
    } else {
      ref = arg;
    }
  }

  if (!File('pubspec.yaml').existsSync() || !Directory('tool').existsSync()) {
    stderr.writeln('Run this from the repository root.');
    exitCode = 64;
    return;
  }
  if (!list && !File('.dart_tool/package_config.json').existsSync()) {
    stderr.writeln(
      'This checkout is not set up. Run `dart tool/setup_worktree.dart` '
      'first, or wait for it if .t3/setup-running exists.',
    );
    exitCode = 1;
    return;
  }

  final target =
      ref ??
      ['origin/main', 'main'].where((name) {
        return _git(['rev-parse', '--verify', '--quiet', name]) != null;
      }).firstOrNull;
  final base = target == null ? null : _git(['merge-base', 'HEAD', target]);
  if (base == null) {
    stderr.writeln(
      'Cannot find a merge base with ${target ?? 'origin/main or main'}.',
    );
    exitCode = 1;
    return;
  }

  final tracked = _git(['diff', '--name-only', base]);
  final untracked = _git(['ls-files', '--others', '--exclude-standard']);
  if (tracked == null || untracked == null) {
    // An empty list here would read as "nothing changed" and pass.
    stderr.writeln('Cannot list the changed files: git failed.');
    exitCode = 1;
    return;
  }
  final changed = {..._lines(tracked), ..._lines(untracked)}.toList()..sort();
  final workspace = Workspace.read('.');
  final plan = planChecks(
    changed,
    workspace: workspace,
    desktopWorkspace: DesktopWorkspace.read('.'),
    importGraph: affectedTests
        ? ImportGraph.read('.', workspace: workspace)
        : null,
    exists: (path) => File(path).existsSync(),
    base: base,
    arbTests: _arbTests(),
  );

  stdout.writeln(
    '${changed.length} changed ${changed.length == 1 ? 'file' : 'files'} '
    'against $target (${base.substring(0, 9)}).',
  );
  if (list) {
    plan.steps.forEach(stdout.writeln);
    _printLeftToCi(plan);
    return;
  }

  final sources = sourcesNow();
  final results = <(Step, String, Duration)>[];
  for (final step in plan.steps) {
    stdout.writeln('\n== ${step.name}');
    final watch = Stopwatch()..start();
    results.add((step, await _run(step), watch.elapsed));
  }

  stdout.writeln();
  if (results.isEmpty) stdout.writeln('Nothing here has a fast check.');
  for (final (step, outcome, elapsed) in results) {
    stdout.writeln(
      '${outcome.padRight(4)}  ${step.name}  ${elapsed.inSeconds}s'
      '${outcome == 'skip' ? '  (${step.needs ?? step.command.first} is not installed)' : ''}',
    );
  }
  _printLeftToCi(plan);
  recordChecks([
    for (final (step, outcome, _) in results)
      (step.name, stepIdentity(step.directory, step.command), outcome),
  ], before: sources);
  if (results.any((result) => result.$2 == 'FAIL')) exitCode = 1;
}

void _printLeftToCi(Plan plan) {
  if (plan.leftToCi.isEmpty) return;
  stdout.writeln('Left to CI: ${plan.leftToCi.join('; ')}.');
}

/// Appends standard Rust toolchain bin directories that exist on disk when
/// absent from [currentPath], so non-login shells still find `cargo`/`rustfmt`.
String augmentedPath(
  String currentPath, {
  String? home,
  bool? isWindows,
  bool Function(String dir)? dirExists,
}) {
  final windows = isWindows ?? Platform.isWindows;
  final sep = windows ? ';' : ':';
  final exists = dirExists ?? (dir) => Directory(dir).existsSync();
  final entries = currentPath
      .split(sep)
      .where((entry) => entry.isNotEmpty)
      .toList();
  final seen = entries.toSet();
  final candidates = windows
      ? [if (home != null) '$home\\.cargo\\bin']
      : [
          '/opt/homebrew/opt/rustup/bin',
          '/usr/local/opt/rustup/bin',
          if (home != null) '$home/.cargo/bin',
        ];
  for (final dir in candidates) {
    if (!seen.contains(dir) && exists(dir)) {
      entries.add(dir);
      seen.add(dir);
    }
  }
  return entries.join(sep);
}

Map<String, String> _stepEnvironment() {
  final env = Map<String, String>.from(Platform.environment);
  final pathKey = Platform.isWindows
      ? env.keys.firstWhere(
          (k) => k.toLowerCase() == 'path',
          orElse: () => 'PATH',
        )
      : 'PATH';
  env[pathKey] = augmentedPath(
    env[pathKey] ?? '',
    home: env['HOME'] ?? env['USERPROFILE'],
  );
  return env;
}

/// `pass` or `FAIL`. A step whose program is not installed fails too, unless
/// it is [Step.optional], which gives `skip`.
Future<String> _run(Step step) async {
  final env = _stepEnvironment();
  final needs = step.needs;
  if (step.optional &&
      needs != null &&
      !await _installed(needs, step.needsIn, env)) {
    return 'skip';
  }
  final isTest = step.command.length >= 2 && step.command[1] == 'test';
  final tempDir = isTest
      ? Directory.systemTemp.createTempSync('conduit_test_tmp_')
      : null;
  final runEnv = tempDir == null
      ? env
      : isolatedTempEnvironment(tempDir.path, base: env);
  Process? child;
  final subscriptions = <StreamSubscription<ProcessSignal>>[];

  void cleanupTemp() {
    if (tempDir != null && tempDir.existsSync()) {
      try {
        tempDir.deleteSync(recursive: true);
      } on FileSystemException {
        // Best-effort cleanup of per-run temp folder.
      }
    }
  }

  if (tempDir != null) {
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
          cleanupTemp();
          final status = received == ProcessSignal.sigterm
              ? 143
              : received == ProcessSignal.sighup
              ? 129
              : 130;
          exit(status);
        }),
      );
    }
  }

  try {
    final process = await Process.start(
      step.command.first,
      step.command.sublist(1),
      workingDirectory: step.directory,
      environment: runEnv,
      mode: ProcessStartMode.inheritStdio,
      // flutter and dart are .bat shims on Windows and need a shell. Anything
      // else starts directly: through a shell, a missing program is a
      // non-zero exit, which would fail an optional step instead of
      // skipping it.
      runInShell:
          Platform.isWindows &&
          const {'flutter', 'dart'}.contains(step.command.first),
    );
    child = process;
    return await process.exitCode == 0 ? 'pass' : 'FAIL';
  } on ProcessException catch (error) {
    // 2 is "no such file" on POSIX and on Windows. Any other start error,
    // such as a program that may not be run, is a failure.
    if (step.optional && error.errorCode == 2) return 'skip';
    stderr.writeln('Cannot start ${step.command.first}. Is it installed?');
    return 'FAIL';
  } finally {
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    cleanupTemp();
  }
}

/// Whether [program] runs in [directory] (`--version` exits 0). A rustup
/// proxy without the pinned toolchain or component starts but fails.
Future<bool> _installed(
  String program,
  String directory,
  Map<String, String> environment,
) async {
  try {
    final result = await Process.run(
      program,
      const ['--version'],
      workingDirectory: directory,
      environment: environment,
    );
    return result.exitCode == 0;
  } on ProcessException catch (error) {
    // Missing (2); any other start error is the step's to report.
    return error.errorCode != 2;
  }
}

String? _git(List<String> args) {
  final result = Process.runSync('git', ['-c', 'core.quotepath=off', ...args]);
  return result.exitCode == 0 ? (result.stdout as String).trim() : null;
}

/// The test files that name the app's ARB files. The tools' own tests name
/// them, too, without reading them.
Set<String> _arbTests() {
  const files = ['*_test.dart', ':!test/tool'];
  final found = _git(['grep', '-lF', '--untracked', 'lib/l10n/', '--', ...files]);
  return _lines(found ?? '').toSet();
}

Iterable<String> _lines(String text) =>
    text.split('\n').where((line) => line.isNotEmpty);
