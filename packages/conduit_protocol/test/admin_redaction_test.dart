@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import 'src/protocol_fixtures.dart';

/// The `admin.*` types hold other people's names, emails and groups (and
/// a search, which may be an email): none prints a field, in Dart or in
/// the Rust and Swift the generators write from the same marker.
void main() {
  test('every admin fixture prints its type and nothing else', () {
    final admin = protocolFixtures.entries.where(
      (e) => e.key.startsWith('admin'),
    );
    expect(admin, isNotEmpty);
    for (final MapEntry(:key, :value) in admin) {
      expect(
        '$value',
        matches(RegExp(r'^Admin\w+\(<redacted>\)$')),
        reason: key,
      );
    }
  });

  test('every admin type carries the marker the Rust and Swift generators '
      'read', () {
    final source = File('lib/src/admin.dart').readAsStringSync();
    final classes = RegExp(r'((?:@\w+\s*\n)+)abstract class (\w+)\s+with')
        .allMatches(source)
        .toList();
    expect(classes, isNotEmpty);
    for (final c in classes) {
      expect(c.group(1), contains('@redactedOutsideDart'), reason: c.group(2));
    }
    expect(classes.map((c) => c.group(2)), hasLength(47));
  });
}
