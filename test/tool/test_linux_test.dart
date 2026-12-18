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
}
