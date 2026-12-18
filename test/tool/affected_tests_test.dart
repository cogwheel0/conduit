import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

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
    // App tests read packages/conduit_core/test/fixtures/.
    check(fixtureChange[appMember]).isNotNull().deepEquals([
      'test/chat_page_test.dart',
      'test/other_page_test.dart',
    ]);
  });

  test('ignores directive-like text inside comments and handles conditional imports', () {
    final graph = ImportGraph.fromSources(
      {
        'lib/a.dart': 'const a = 1;\n',
        'lib/b.dart': 'const b = 2;\n',
        'lib/c.dart': '''
// import 'a.dart';
import 'b.dart'
  if (dart.library.io) 'a.dart';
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
  });
}
