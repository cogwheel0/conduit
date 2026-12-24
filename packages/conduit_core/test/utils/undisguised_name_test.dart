import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/utils/undisguised_name.dart';
import 'package:test/test.dart';

/// The Mac app runs the same cases (`views/terminal/names.rs`).
void main() {
  test('a shown name cannot pass for another', () {
    final file = File('test/fixtures/undisguised_name.json');
    final cases = (jsonDecode(file.readAsStringSync()) as Map)['cases'] as List;
    for (final row in cases.cast<Map<String, dynamic>>()) {
      final name = row['text'] as String;
      check(undisguisedName(name)).equals(row['shown'] as String);
      check(spelledOutName(name)).equals(row['spelled'] as String);
    }
  });
}
