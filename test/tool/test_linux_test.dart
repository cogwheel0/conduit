import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/test_linux.dart';

void main() {
  test('rewritePackageConfig remaps repo and pub-cache URIs to container paths', () {
    final input = jsonEncode({
      'configVersion': 2,
      'packages': [
        {
          'name': 'conduit_core',
          'rootUri': 'file:///Users/dev/conduit/packages/conduit_core',
          'packageUri': 'lib/',
        },
        {
          'name': 'test',
          'rootUri': 'file:///Users/dev/.pub-cache/hosted/pub.dev/test-1.26.0',
          'packageUri': 'lib/',
        },
        {
          'name': 'conduit',
          'rootUri': '../',
          'packageUri': 'lib/',
        },
      ],
    });

    final result = rewritePackageConfig(
      input,
      repoRoot: '/Users/dev/conduit',
      pubCacheDir: '/Users/dev/.pub-cache',
    );

    final decoded = jsonDecode(result.configJson) as Map<String, dynamic>;
    final packages = decoded['packages'] as List<dynamic>;
    check((packages[0] as Map<String, dynamic>)['rootUri'])
        .equals('file:///work/packages/conduit_core');
    check((packages[1] as Map<String, dynamic>)['rootUri'])
        .equals('file:///root/.pub-cache/hosted/pub.dev/test-1.26.0');
    check((packages[2] as Map<String, dynamic>)['rootUri'])
        .equals('file:///work');
    check(result.testBinPath)
        .equals('/root/.pub-cache/hosted/pub.dev/test-1.26.0/bin/test.dart');
  });

  test('buildDockerArgs overlays workspace package_config for child compilers and disables pulls', () {
    final args = buildDockerArgs(
      repoRoot: '/Users/dev/conduit',
      pubCacheDir: '/Users/dev/.pub-cache',
      packageConfigPath: '/tmp/cfg/package_config.json',
      packageDir: 'packages/conduit_core',
      testBinPath: '/root/.pub-cache/hosted/pub.dev/test-1.26.0/bin/test.dart',
      image: 'dart:3.14.0',
      testArgs: const ['test/foo_test.dart'],
    );
    check(args).contains('--pull=never');
    check(args).contains('/tmp/cfg/package_config.json:/work/.dart_tool/package_config.json:ro');
    check(args).contains('--packages=/work/.dart_tool/package_config.json');
  });
}
