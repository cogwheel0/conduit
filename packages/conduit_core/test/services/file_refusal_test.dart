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

  for (final reason in FileRefusalReason.values) {
    test('a stored error of ${reason.name} is read back with its values', () {
      for (final (name, limit) in [
        ('tide table (2).pdf', 8),
        ('a.b is larger than 3 MB. Attach a smaller file..txt', 10),
        (null, 1),
      ]) {
        final text = fileRefusalStoredText(
          FileRefusal(reason, name: name, limit: limit),
        );
        final read = fileRefusalOfStoredText(' $text ');
        expect(read?.reason, reason);
        // The same sentence again: nothing of it was lost.
        expect(fileRefusalStoredText(read!), text);
      }
    });
  }

  test('any other text is not a refusal', () {
    for (final text in [
      null,
      '',
      'HTTP 500: overloaded',
      // A server's own text: no limit has a number like it.
      'You can attach up to ${'9' * 30} images.',
    ]) {
      expect(fileRefusalOfStoredText(text), isNull);
    }
  });
}
