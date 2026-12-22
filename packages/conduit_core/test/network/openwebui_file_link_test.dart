import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/network/openwebui_file_link.dart';
import 'package:test/test.dart';

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/openwebui_file_link.json').readAsStringSync(),
  ) as Map<String, dynamic>;

  for (final raw in fixture['cases'] as List<dynamic>) {
    final testCase = raw as Map<String, dynamic>;
    test(testCase['name'] as String, () {
      expect(
        openWebUiLinkedFileId(
          testCase['link'] as String,
          serverUrls: (testCase['servers'] as List<dynamic>).cast<String>(),
        ),
        testCase['id'],
      );
    });
  }
}
