import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/affected_tests.dart';
import '../../tool/check_changed.dart';

final Workspace _workspace = Workspace.fromPubspecs({
  appMember: '''
name: conduit
workspace:
  - packages/conduit_core
  - packages/conduit_markdown
  - packages/conduit_protocol
  - packages/conduit_theme
  - apps/daemon
dependencies:
  flutter:
    sdk: flutter
  conduit_core:
dev_dependencies:
  conduit_theme:
''',
  'packages/conduit_core': '''
name: conduit_core
dependencies:
  # Parsers shared with the renderer.
  conduit_markdown:
  dio: ^5.9.0
''',
  'packages/conduit_markdown': 'name: conduit_markdown\ndependencies:\n',
  'packages/conduit_protocol': 'name: conduit_protocol\n',
  'packages/conduit_theme': 'name: conduit_theme\n',
  'apps/daemon': '''
name: conduitd
dependencies:
  conduit_core:
  conduit_protocol:
''',
});

Plan _plan(List<String> changed, {Set<String> missing = const {}}) =>
    planChecks(
      changed,
      workspace: _workspace,
      exists: (path) => !missing.contains(path),
      base: 'abc123',
    );

List<String> _names(Plan plan) => [for (final step in plan.steps) step.name];

void main() {
  test('a package change analyzes it and everything that depends on it', () {
    // This package keeps lib/src/ but puts its tests straight under test/.
    final plan = _plan(
      ['packages/conduit_markdown/lib/src/blocks.dart'],
      missing: {'packages/conduit_markdown/test/src/blocks_test.dart'},
    );

    check(_names(plan)).deepEquals([
      'File length',
      'Package boundaries',
      'Analyze packages (daemon, conduit_core, conduit_markdown)',
      'Analyze app',
      'Test conduit_markdown (1 file)',
    ]);
    check(plan.steps[2].directory).equals('.');
    check(plan.steps[2].command).deepEquals([
      'dart',
      'analyze',
      '--fatal-infos',
      'apps/daemon',
      'packages/conduit_core',
      'packages/conduit_markdown',
    ]);
    final test = plan.steps.last;
    check(test.directory).equals('packages/conduit_markdown');
    check(test.command).deepEquals(['dart', 'test', 'test/blocks_test.dart']);
    check(plan.leftToCi).deepEquals([
      'the full Dart test suites',
      'Web-safe packages (conduit_markdown compiled to JS and run)',
      'Desktop daemon (macOS build and smoke test)',
      'Desktop daemon (Windows build and smoke test)',
      'Dart packages (conduitd built and started on Linux)',
      // conduitd is built from conduit_markdown, and the bundle carries it.
      'Desktop workflow (cargo tests, builds and the generated code)',
    ]);
  });

  test('a package only tests import still reaches its importer', () {
    final plan = _plan(['packages/conduit_theme/pubspec.yaml']);

    check(_names(plan)).deepEquals([
      'Package boundaries',
      'Analyze conduit_theme',
      'Analyze app',
      'Theme Swift tokens',
    ]);

    // One lockfile resolves the whole workspace.
    final lock = _plan(['pubspec.lock']);
    check(_names(lock)).deepEquals([
      'Analyze packages (daemon, conduit_core, conduit_markdown, conduit_protocol, conduit_theme)',
      'Analyze app',
    ]);
    // It can also change the Android plugin set.
    check(lock.leftToCi).contains('Android native tests and the foss build');
  });

  test('a package tested only by goldens runs its whole suite', () {
    final plan = _plan([
      'packages/conduit_protocol/goldens/chatDto.json',
      'packages/conduit_protocol/lib/src/chats.dart',
    ]);

    check(_names(plan)).deepEquals([
      'File length',
      'Package boundaries',
      'Analyze packages (daemon, conduit_protocol)',
      'Test conduit_protocol (whole suite)',
      'Protocol Rust types',
      'Protocol Swift types',
    ]);
    check(plan.steps[3].command).deepEquals(['dart', 'test']);
    // The generator formats with rustfmt: a checkout without Rust skips it.
    check(plan.steps[4].optional).isTrue();
    check(plan.steps[4].needs).equals('rustfmt');
    // Probed where the generator runs it, under the pinned toolchain.
    check(plan.steps[4].needsIn).equals('desktop');
    // The Swift generator needs Dart alone.
    check(plan.steps[5].optional).isFalse();
    check(
      plan.leftToCi,
    ).contains('Desktop workflow (cargo tests, builds and the generated code)');
  });

  test('an app change runs the seam and the tests beside what changed', () {
    final plan = _plan(
      [
        'lib/features/chat/chat_page.dart',
        'lib/features/chat/deleted.dart',
        'test/features/notes/notes_test.dart',
        'test/support/fake_time.dart',
        'tool/run_test_shards.dart',
      ],
      missing: {'test/features/chat/deleted_test.dart'},
    );

    check(_names(plan)).deepEquals([
      'Platform UI seam',
      'File length',
      'Package boundaries',
      'Analyze app',
      'Test app (3 files)',
    ]);
    check(plan.steps.first.command).deepEquals([
      'dart',
      'tool/platform_ui_lint.dart',
      '--base-ref',
      'abc123',
    ]);
    check(plan.steps.last.command).deepEquals([
      'flutter',
      'test',
      'test/features/chat/chat_page_test.dart',
      'test/features/notes/notes_test.dart',
      'test/tool/run_test_shards_test.dart',
    ]);
    check(plan.leftToCi).contains('the full Dart test suites');
  });

  test('a translation change runs the ARB checks and the analyzer', () {
    final plan = _plan(['lib/l10n/app_de.arb']);
    check(_names(plan)).deepEquals([
      'ARB descriptions',
      'ARB locales',
      'iOS strings',
      'iPhone app strings',
      'Android strings',
      'Core strings',
      'Analyze app',
    ]);
    // The desktop app builds its strings from the same files.
    check(
      plan.leftToCi,
    ).contains('Desktop workflow (cargo tests, builds and the generated code)');

    // The desktop's own strings are not the iPhone's, nor the core's.
    check(_names(_plan(['lib/l10n/desktop/desktop_de.arb'])))
      ..not((it) => it.contains('iOS strings'))
      ..not((it) => it.contains('Core strings'));
    // One edited by hand is checked against the ARBs.
    check(
      _names(_plan(['ios/Runner/de.lproj/Localizable.strings'])),
    ).contains('iPhone app strings');
    // A resource changed by hand is checked against the ARBs.
    check(
      _names(_plan(['android/app/src/main/res/values-de/strings.xml'])),
    ).contains('Android strings');
    // The core's list of keys is checked against its table.
    check(
      _names(_plan(['packages/conduit_core/lib/l10n/core_strings_keys.txt'])),
    ).contains('Core strings');
  });

  test('changes outside Dart run only their own checks', () {
    final relay = _plan(['relay/Cargo.toml']);
    check(_names(relay)).deepEquals(['Relay format', 'Relay lint']);
    check(relay.steps.every((step) => step.optional)).isTrue();
    check(relay.steps.first.directory).equals('relay');
    check(relay.leftToCi).deepEquals(['Push relay tests (cargo test)']);

    final desktop = _plan(['desktop/crates/protocol/src/generated.rs']);
    check(_names(desktop))
        .deepEquals(['Protocol Rust types', 'Desktop format', 'Desktop build']);
    check(desktop.steps.every((step) => step.optional)).isTrue();
    check(desktop.leftToCi).deepEquals([
      'Desktop workflow (cargo tests, builds and the generated code)',
    ]);

    final embed = _plan(['desktop/crates/app/assets/embed/height.js']);
    check(_names(embed))
        .deepEquals(['Embed scripts', 'Desktop format', 'Desktop build']);
    check(embed.steps.first.directory).equals('packages/conduit_core');
    check(embed.steps.first.optional).isFalse();

    final swift = _plan([
      'ios/ConduitProtocol/Sources/ConduitProtocol/Generated.swift',
    ]);
    check(_names(swift)).deepEquals(['Protocol Swift types']);
    check(swift.leftToCi).deepEquals([
      'Protocol Swift (swift test)',
      'Screens Swift (swift test)',
      'Desktop workflow (cargo tests, builds and the generated code)',
    ]);

    // The viewer's tests read the surface's injected scripts from its
    // source, so the job runs for it too.
    check(
      _plan(['lib/features/terminal/widgets/computer_surface.dart']).leftToCi,
    ).contains('Computer viewer (npm test, build and the shipped bundle)');

    final palette = _plan(['packages/conduit_theme/lib/src/registry.dart']);
    check(_names(palette)).contains('Theme Swift tokens');
    check(palette.leftToCi).contains('Theme Swift (swift test)');

    final theme = _plan([
      'ios/ConduitTheme/Sources/ConduitTheme/Generated.swift',
    ]);
    check(_names(theme)).deepEquals(['Theme Swift tokens']);
    check(theme.steps.single.optional).isFalse();
    check(theme.leftToCi)
        .deepEquals(['Theme Swift (swift test)', 'Screens Swift (swift test)']);

    final strings = _plan(['ios/ConduitStrings/keys.txt']);
    check(_names(strings)).deepEquals(['iOS strings']);
    check(strings.leftToCi).deepEquals([
      'iOS strings Swift (swift test)',
      'Screens Swift (swift test)',
    ]);

    // A screen's own code needs only the length cap, its styling check and
    // its package's tests.
    final screens = _plan([
      'ios/ConduitScreens/Sources/ConduitScreens/ArchivedChatsModel.swift',
    ]);
    check(_names(screens)).deepEquals(['File length', 'Native screen styling']);
    check(screens.leftToCi).deepEquals(['Screens Swift (swift test)']);

    final docs = _plan(['README.md', 'docs/BUILDING.md']);
    check(docs.steps).isEmpty();
    check(docs.leftToCi).isEmpty();

    final plugins = _plan(['server-plugins/hermes/sync.py']);
    check(plugins.steps).isEmpty();
    check(plugins.leftToCi)
        .deepEquals(['Push server plugins (pytest and the --check scripts)']);

    // The plugin reads picked names as the app does, by the app's own cases.
    check(
      _plan(['packages/conduit_core/test/fixtures/question_mentions.json'])
          .leftToCi,
    ).contains('Push server plugins (pytest and the --check scripts)');

    // Nothing maps a fixture to the tests that read it. The core's shared
    // case files are also read by the tests of the desktop app and of the
    // native iPhone screens.
    final fixture = _plan(['packages/conduit_core/test/fixtures/chat.json']);
    check(fixture.steps).isEmpty();
    check(fixture.leftToCi).deepEquals([
      'the full Dart test suites',
      'Screens Swift (swift test)',
      'Desktop workflow (cargo tests, builds and the generated code)',
    ]);
    // The services' are read by the Swift protocol package's tests.
    check(
      _plan(['packages/conduit_services/test/fixtures/x.json']).leftToCi,
    ).contains('Protocol Swift (swift test)');

    // The core's code is built into conduitd, which the bundle carries.
    check(
      _plan(['packages/conduit_core/lib/src/x.dart']).leftToCi,
    ).contains('Desktop workflow (cargo tests, builds and the generated code)');

    // Editing the build-runner-cache action reaches Dart suites, Android,
    // Desktop daemon, and Desktop workflow jobs in CI.
    final cacheAction = _plan(['.github/actions/build-runner-cache/action.yml']);
    check(cacheAction.leftToCi).deepEquals([
      'the full Dart test suites',
      'Android native tests and the foss build',
      'Desktop daemon (macOS build and smoke test)',
      'Desktop daemon (Windows build and smoke test)',
      'Dart packages (conduitd built and started on Linux)',
      'Desktop workflow (cargo tests, builds and the generated code)',
    ]);
  });

  test('changed licence texts run the tests that read them', () {
    const android = 'Android native tests and the foss build';
    const swiftPackages =
        'ios/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved';
    for (final (path, inAndroid) in [
      ('THIRD_PARTY_NOTICES.md', false),
      ('native/THIRD_PARTY_NOTICES.md', true),
      ('ios/THIRD_PARTY_NOTICES.md', false),
      (swiftPackages, false),
      ('android/app/src/foss/assets/flutter_assets/android/licenses.md', true),
    ]) {
      final plan = _plan([path]);
      check(because: path, plan.steps.single.command).deepEquals([
        'flutter',
        'test',
        'test/core/services/bundled_licenses_test.dart',
        'test/tool/native_licenses_test.dart',
      ]);
      check(because: path, plan.leftToCi.contains(android)).equals(inAndroid);
    }
    // Android's job compares Gradle's list with the texts through it.
    check(_plan(['tool/native_licenses.dart']).leftToCi).contains(android);
  });

  test('host-agnostic Swift is checked against the package boundaries', () {
    check(_names(_plan(['ios/Runner/Bridges/VoiceBridge.swift'])))
        .deepEquals(['File length', 'Package boundaries']);
  });

  test('Desktop build scopes cargo check to changed crates and their dependents', () {
    final desktop = DesktopWorkspace.fromTomls(
      '''
[workspace]
members = ["crates/components", "crates/gallery", "crates/protocol", "crates/daemon", "crates/app"]
''',
      {
        'crates/components': 'name = "conduit-components"\n',
        'crates/gallery':
            'name = "conduit-gallery"\nconduit-components.workspace = true\n',
        'crates/protocol': 'name = "conduit-protocol"\n',
        'crates/daemon':
            'name = "conduit-daemon"\nconduit-protocol = { path = "../protocol" }\n',
        'crates/app':
            'name = "conduit-desktop"\nconduit-daemon = { path = "../daemon" }\nconduit-protocol = { path = "../protocol" }\nconduit-components.workspace = true\n',
      },
    );

    final gallery = planChecks(
      ['desktop/crates/gallery/src/main.rs'],
      workspace: _workspace,
      desktopWorkspace: desktop,
      exists: (_) => true,
      base: 'abc123',
    );
    check(gallery.steps.last.command).deepEquals([
      'cargo',
      'check',
      '-p',
      'conduit-gallery',
      '--all-targets',
      '--locked',
    ]);

    final components = planChecks(
      ['desktop/crates/components/src/lib.rs'],
      workspace: _workspace,
      desktopWorkspace: desktop,
      exists: (_) => true,
      base: 'abc123',
    );
    check(components.steps.last.command).deepEquals([
      'cargo',
      'check',
      '-p',
      'conduit-components',
      '-p',
      'conduit-desktop',
      '-p',
      'conduit-gallery',
      '--all-targets',
      '--features',
      'conduit-desktop/harness',
      '--locked',
    ]);

    // A workspace-level file or vendored crate falls back to --workspace.
    final lock = planChecks(
      ['desktop/Cargo.lock'],
      workspace: _workspace,
      desktopWorkspace: desktop,
      exists: (_) => true,
      base: 'abc123',
    );
    check(lock.steps.last.command).deepEquals([
      'cargo',
      'check',
      '--workspace',
      '--all-targets',
      '--features',
      'conduit-desktop/harness',
      '--locked',
    ]);

    // A change outside desktop/ (e.g. ARBs read by crates/app/build.rs) must
    // fall back to --workspace rather than scoping only to the touched crate.
    final crossRoot = planChecks(
      ['desktop/crates/gallery/src/main.rs', 'lib/l10n/app_en.arb'],
      workspace: _workspace,
      desktopWorkspace: desktop,
      exists: (_) => true,
      base: 'abc123',
    );
    check(
      crossRoot.steps.where((s) => s.name == 'Desktop build').single.command,
    ).deepEquals(lock.steps.last.command);
  });

  test('many changed test files of a package run in parts, each file once, and '
      'those of the app in one', () {
    List<String> files(String member, int count) => [
      for (var i = 0; i < count; i++)
        '${member}test/part_${'$i'.padLeft(2, '0')}_test.dart',
    ];
    List<Step> tests(List<String> changed) => [
      for (final step
          in planChecks(
            changed,
            workspace: _workspace,
            exists: (_) => true,
            base: 'abc123',
          ).steps)
        if (step.command.length > 1 && step.command[1] == 'test') step,
    ];

    final core = tests(files('packages/conduit_core/', 45));
    check(core.map((step) => step.command.length - 2)).deepEquals([20, 20, 5]);
    check(core.expand((step) => step.command.skip(2))).deepEquals(files('', 45));
    check(core.map((step) => step.name)).deepEquals([
      for (final part in [1, 2, 3])
        'Test conduit_core (45 files, part $part)',
    ]);
    check(tests(files('packages/conduit_core/', 20)).single.name)
        .equals('Test conduit_core (20 files)');
    check(tests(files('', 45)).single.command).length.equals(47);
    // A changed file with no test gives no run, never a bare one.
    check(
      planChecks(
        ['packages/conduit_core/lib/lonely.dart'],
        workspace: _workspace,
        exists: (_) => false,
        base: 'abc123',
      ).steps.where((step) => step.command.contains('test')),
    ).isEmpty();
  });

  test('a changed ARB file of the app runs the tests that read them', () {
    List<List<String>> tests(List<String> changed) => [
      for (final step in planChecks(
        changed,
        workspace: _workspace,
        exists: (_) => true,
        base: 'abc123',
        arbTests: {
          'test/polish_test.dart',
          'packages/conduit_core/test/words_test.dart',
        },
      ).steps)
        if (step.command[1] == 'test')
          [step.directory, ...step.command.skip(2)],
    ];
    check(tests(['lib/l10n/app_pl.arb'])).deepEquals([
      ['packages/conduit_core', 'test/words_test.dart'],
      ['.', 'test/polish_test.dart'],
    ]);
    // They don't read the Mac app's own strings.
    check(tests(['lib/l10n/desktop/desktop_pl.arb'])).isEmpty();
  });

  test('importGraph selects transitively affected tests across packages', () {
    final graph = ImportGraph.fromSources(
      {
        'packages/conduit_markdown/lib/src/blocks.dart': 'const x = 1;\n',
        'packages/conduit_markdown/test/blocks_test.dart':
            "import 'package:conduit_markdown/src/blocks.dart';\n",
        'packages/conduit_markdown/test/other_test.dart': 'void main() {}\n',
        'packages/conduit_core/lib/render.dart':
            "import 'package:conduit_markdown/src/blocks.dart';\n",
        'packages/conduit_core/test/render_test.dart':
            "import 'package:conduit_core/render.dart';\n",
        'packages/conduit_core/test/unrelated_test.dart': 'void main() {}\n',
        'packages/conduit_protocol/test/golden_test.dart': 'void main() {}\n',
      },
      workspace: _workspace,
      packageNames: {
        appMember: 'conduit',
        'packages/conduit_core': 'conduit_core',
        'packages/conduit_markdown': 'conduit_markdown',
        'packages/conduit_protocol': 'conduit_protocol',
        'packages/conduit_theme': 'conduit_theme',
        'apps/daemon': 'conduitd',
      },
    );

    final plan = planChecks(
      ['packages/conduit_markdown/lib/src/blocks.dart'],
      workspace: _workspace,
      importGraph: graph,
      exists: (_) => true,
      base: 'abc123',
    );
    check(_names(plan)).contains('Test conduit_core (1 file)');
    check(_names(plan)).contains('Test conduit_markdown (1 file)');

    // pubspec.lock selects whole-suite members through the import graph.
    final lockPlan = planChecks(
      ['pubspec.lock'],
      workspace: _workspace,
      importGraph: graph,
      exists: (_) => true,
      base: 'abc123',
    );
    check(_names(lockPlan)).contains('Test conduit_protocol (whole suite)');
  });
}
