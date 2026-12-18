import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../tool/affected_tests.dart';
import '../../tool/check_changed.dart';

void main() {
  final workspace = Workspace.fromPubspecs({
    appMember: '''
name: conduit
workspace:
  - packages/conduit_core
  - packages/conduit_services
dependencies:
  conduit_core:
  conduit_services:
''',
    'packages/conduit_core': 'name: conduit_core\n',
    'packages/conduit_services': '''
name: conduit_services
dependencies:
  conduit_core:
''',
  });

  final packageNames = {
    appMember: 'conduit',
    'packages/conduit_core': 'conduit_core',
    'packages/conduit_services': 'conduit_services',
  };

  final files = <String, String>{
    'packages/conduit_core/lib/models/chat.dart': '''
part 'chat_ext.dart';
''',
    'packages/conduit_core/lib/models/chat_ext.dart': '''
part of 'chat.dart';
''',
    'packages/conduit_core/lib/core.dart': '''
export 'models/chat.dart';
''',
    'packages/conduit_core/lib/unrelated.dart': 'const x = 1;\n',
    'packages/conduit_core/test/support/helpers.dart': '''
import 'package:conduit_core/core.dart';
''',
    'packages/conduit_core/test/chat_test.dart': '''
import 'support/helpers.dart';
''',
    'packages/conduit_core/test/unrelated_test.dart': '''
import 'package:conduit_core/unrelated.dart';
''',
    'packages/conduit_services/lib/chat_service.dart': '''
import 'package:conduit_core/core.dart';
''',
    'packages/conduit_services/test/chat_service_test.dart': '''
import 'package:conduit_services/chat_service.dart';
''',
    'packages/conduit_services/test/other_test.dart': 'void main() {}\n',
    'lib/chat_page.dart': '''
import 'package:conduit_services/chat_service.dart';
''',
    'test/chat_page_test.dart': '''
import 'package:conduit/chat_page.dart';
''',
    'test/other_page_test.dart': 'void main() {}\n',
  };

  test('follows parts, exports, test helpers, and cross-package imports', () {
    final graph = ImportGraph.fromSources(
      files,
      workspace: workspace,
      packageNames: packageNames,
    );

    final affected = graph.affectedTests([
      'packages/conduit_core/lib/models/chat_ext.dart',
    ]);

    check(affected[appMember]).isNotNull().deepEquals(['test/chat_page_test.dart']);
    check(affected['packages/conduit_core'])
        .isNotNull()
        .deepEquals(['test/chat_test.dart']);
    check(affected['packages/conduit_services'])
        .isNotNull()
        .deepEquals(['test/chat_service_test.dart']);
  });

  test('a leaf change selects only tests that import it', () {
    final graph = ImportGraph.fromSources(
      files,
      workspace: workspace,
      packageNames: packageNames,
    );

    final affected = graph.affectedTests([
      'packages/conduit_core/lib/unrelated.dart',
    ]);

    check(affected.keys.toList()).deepEquals(['packages/conduit_core']);
    check(affected['packages/conduit_core'])
        .isNotNull()
        .deepEquals(['test/unrelated_test.dart']);
  });

  test('changing a shared fixture or test config falls back conservatively', () {
    final graph = ImportGraph.fromSources(
      files,
      workspace: workspace,
      packageNames: packageNames,
    );

    final configChange = graph.affectedTests(['test/flutter_test_config.dart']);
    check(configChange[appMember]).isNotNull().deepEquals([
      'test/chat_page_test.dart',
      'test/other_page_test.dart',
    ]);

    final fixtureChange = graph.affectedTests([
      'packages/conduit_core/test/fixtures/sample.json',
    ]);
    check(fixtureChange['packages/conduit_core']).isNotNull().deepEquals([
      'test/chat_test.dart',
      'test/unrelated_test.dart',
    ]);
    // Dependent packages (conduit_services and app) read packages/conduit_core/test/fixtures/.
    check(fixtureChange['packages/conduit_services']).isNotNull().deepEquals([
      'test/chat_service_test.dart',
      'test/other_test.dart',
    ]);
    check(fixtureChange[appMember]).isNotNull().deepEquals([
      'test/chat_page_test.dart',
      'test/other_page_test.dart',
    ]);

    // Root build.yaml must trigger the app suite even though Workspace.memberOf returns null.
    final rootBuildYaml = graph.affectedTests(['build.yaml']);
    check(rootBuildYaml[appMember]).isNotNull().deepEquals([
      'test/chat_page_test.dart',
      'test/other_page_test.dart',
    ]);

    // Edits to a third_party path package reach tests that import it.
    final thirdPartyGraph = ImportGraph.fromSources(
      {
        ...files,
        'third_party/vad/lib/vad.dart': 'class Vad {}\n',
        'test/vad_test.dart': "import 'package:vad/vad.dart';\n",
      },
      workspace: workspace,
      packageNames: {
        ...packageNames,
        'third_party/vad': 'vad',
      },
    );
    check(
      thirdPartyGraph.affectedTests(['third_party/vad/lib/vad.dart'])[appMember],
    ).isNotNull().deepEquals(['test/vad_test.dart']);

    // Changing a dependency of test/flutter_test_config.dart affects every app test.
    final bootstrapGraph = ImportGraph.fromSources(
      {
        ...files,
        'lib/bootstrap_dep.dart': 'void installHost() {}\n',
        'test/flutter_test_config.dart':
            "import 'package:conduit/bootstrap_dep.dart';\n",
      },
      workspace: workspace,
      packageNames: packageNames,
    );
    check(
      bootstrapGraph.affectedTests(['lib/bootstrap_dep.dart'])[appMember],
    ).isNotNull().deepEquals([
      'test/chat_page_test.dart',
      'test/other_page_test.dart',
    ]);

    // dart_test.yaml selects the member's full suite.
    check(
      graph.affectedTests(['packages/conduit_core/dart_test.yaml'])[
          'packages/conduit_core'],
    ).isNotNull().deepEquals(['test/chat_test.dart', 'test/unrelated_test.dart']);

    // Executable and other unindexed Dart directories inside a member (bin/,
    // package tool/, integration_test/, example/, benchmark/, scripts/) must
    // fall back to that member and its dependents rather than selecting nothing.
    for (final unindexed in [
      'packages/conduit_core/bin/cli.dart',
      'packages/conduit_core/tool/gen.dart',
      'packages/conduit_core/integration_test/e2e_test.dart',
      'packages/conduit_core/example/main.dart',
      'packages/conduit_core/benchmark/bench.dart',
      'packages/conduit_core/scripts/helper.dart',
    ]) {
      final result = graph.affectedTests([unindexed]);
      check(result['packages/conduit_core']).isNotNull().deepEquals([
        'test/chat_test.dart',
        'test/unrelated_test.dart',
      ]);
      check(result['packages/conduit_services']).isNotNull().deepEquals([
        'test/chat_service_test.dart',
        'test/other_test.dart',
      ]);
      check(result[appMember]).isNotNull().deepEquals([
        'test/chat_page_test.dart',
        'test/other_page_test.dart',
      ]);
    }

    // Root-level executable/script directories (bin/, integration_test/,
    // example/, benchmark/, scripts/) fall back to all workspace suites.
    for (final rootUnindexed in [
      'bin/cli.dart',
      'integration_test/app_test.dart',
      'example/main.dart',
      'benchmark/bench.dart',
      'scripts/release.sh',
    ]) {
      final result = graph.affectedTests([rootUnindexed]);
      check(result['packages/conduit_core']).isNotNull().deepEquals([
        'test/chat_test.dart',
        'test/unrelated_test.dart',
      ]);
      check(result[appMember]).isNotNull().deepEquals([
        'test/chat_page_test.dart',
        'test/other_page_test.dart',
      ]);
    }

    // Unmapped non-member paths (e.g. push/test-vectors/ or assets/) fall back
    // to all workspace suites so external fixture readers are never skipped.
    final externalFixture = graph.affectedTests([
      'push/test-vectors/preview_cases.json',
    ]);
    check(externalFixture['packages/conduit_core']).isNotNull().deepEquals([
      'test/chat_test.dart',
      'test/unrelated_test.dart',
    ]);
    check(externalFixture[appMember]).isNotNull().deepEquals([
      'test/chat_page_test.dart',
      'test/other_page_test.dart',
    ]);
  });

  test('ImportGraph.read resolves third_party path packages from a relative root', () {
    final temp = Directory.systemTemp.createTempSync('affected-tests-rel-');
    addTearDown(() => temp.deleteSync(recursive: true));
    void write(String rel, String content) {
      File(p.join(temp.path, rel))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(content);
    }

    write('pubspec.yaml', 'name: conduit\nworkspace: []\n');
    write(
      '.dart_tool/package_config.json',
      jsonEncode({
        'configVersion': 2,
        'packages': [
          {'name': 'conduit', 'rootUri': '../', 'packageUri': 'lib/'},
          {
            'name': 'vad',
            'rootUri': '../third_party/vad',
            'packageUri': 'lib/',
          },
        ],
      }),
    );
    write('third_party/vad/lib/vad.dart', 'class Vad {}\n');
    write('test/vad_test.dart', "import 'package:vad/vad.dart';\n");
    write('test/unrelated_test.dart', 'void main() {}\n');

    final relRoot = p.relative(temp.path, from: Directory.current.path);
    final graph = ImportGraph.read(relRoot);
    check(
      graph.affectedTests(['third_party/vad/lib/vad.dart'])[appMember],
    ).isNotNull().deepEquals(['test/vad_test.dart']);
  });

  test('ignores directive-like text inside comments and handles conditional and same-line imports', () {
    final graph = ImportGraph.fromSources(
      {
        'lib/a.dart': 'const a = 1;\n',
        'lib/b.dart': 'const b = 2;\n',
        'lib/d.dart': 'const d = 3;\n',
        'lib/c.dart': '''
// import 'a.dart';
import 'b.dart'
  if (dart.library.io) 'a.dart'; import 'd.dart';
''',
        'test/c_test.dart': "import 'package:conduit/c.dart';\n",
      },
      workspace: workspace,
      packageNames: packageNames,
    );

    check(graph.affectedTests(['lib/a.dart'])[appMember])
        .isNotNull()
        .deepEquals(['test/c_test.dart']);
    check(graph.affectedTests(['lib/b.dart'])[appMember])
        .isNotNull()
        .deepEquals(['test/c_test.dart']);
    check(graph.affectedTests(['lib/d.dart'])[appMember])
        .isNotNull()
        .deepEquals(['test/c_test.dart']);
  });
}
