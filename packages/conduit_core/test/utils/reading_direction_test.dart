import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/utils/reading_direction.dart';
import 'package:test/test.dart';

void main() {
  final cases =
      (jsonDecode(
            File('test/fixtures/reading_direction.json').readAsStringSync(),
          ) as Map<String, dynamic>)['cases']
          as List;
  for (final row in cases.cast<Map<String, dynamic>>()) {
    test(row['name'], () {
      check(readsRightToLeft(row['text'] as String))
          .equals(row['rightToLeft'] as bool?);
    });
  }
}
