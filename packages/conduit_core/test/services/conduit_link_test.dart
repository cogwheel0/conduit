import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/services/conduit_link.dart';
import 'package:test/test.dart';

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/conduit_link.json').readAsStringSync(),
  ) as Map<String, dynamic>;

  for (final entry in (fixture['cases'] as List).cast<Map<String, dynamic>>()) {
    test('conduit link: ${entry['name']}', () {
      final (kind, id, text) = switch (parseConduitLink(
        entry['link'] as String,
      )) {
        ConduitChatLink(:final chatId) => ('chat', chatId, null),
        ConduitNewChatLink(:final text) => ('new', null, text),
        null => (null, null, null),
      };
      check((kind, id, text)).equals((
        entry['kind'] as String?,
        entry['id'] as String?,
        entry['text'] as String?,
      ));
    });
  }

  test('a long text is cut, never inside a character', () {
    final most = (fixture['cut'] as Map)['characters'] as int;
    final link = parseConduitLink('conduit://new?q=${'%F0%9F%A6%86' * 8005}');
    check(link)
        .isA<ConduitNewChatLink>()
        .has((l) => l.text, 'text')
        .equals('\u{1F986}' * most);
  });
}
