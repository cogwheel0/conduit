import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/services/file_refusal.dart';
import 'package:test/test.dart';

void main() {
  final cases = [
    for (final raw
        in (jsonDecode(
              File('test/fixtures/transcript/file_refusals.json')
                  .readAsStringSync(),
            ) as Map<String, dynamic>)['cases']
            as List<dynamic>)
      raw as Map<String, dynamic>,
  ];
  for (final wanted in cases) {
    test('the stored text of ${wanted['name']}', () {
      expect(
        fileRefusalStoredText(
          FileRefusal(
            FileRefusalReason.values.byName(wanted['reason'] as String),
            name: wanted['file'] as String?,
            limit: wanted['limit'] as int?,
          ),
        ),
        wanted['expected'],
      );
    });
  }

  test('every reason has a shared case', () {
    expect(
      {for (final wanted in cases) wanted['reason']},
      {for (final reason in FileRefusalReason.values) reason.name},
    );
  });

  test('a limit in bytes is said in whole megabytes', () {
    for (final (bytes, limit) in [
      (8 * 1024 * 1024, 8),
      (8 * 1024 * 1024 + 1, 9),
    ]) {
      expect(
        FileRefusal.over(FileRefusalReason.fileTooLarge, bytes).limit,
        limit,
      );
    }
  });
}
