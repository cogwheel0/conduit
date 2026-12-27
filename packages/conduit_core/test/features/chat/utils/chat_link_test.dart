import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:test/test.dart';

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/openwebui_chat_link.json').readAsStringSync(),
  ) as Map<String, dynamic>;

  for (final entry in (fixture['cases'] as List).cast<Map<String, dynamic>>()) {
    test('chat link: ${entry['name']}', () {
      final link = parseChatLink(entry['link'] as String);
      final (String? kind, String? id) = switch (link) {
        OwnChatLink(:final chatId) => ('chat', chatId),
        SharedChatLink(:final shareId) => ('shared', shareId),
        null => (null, null),
      };
      check(kind).equals(entry['kind'] as String?);
      check(id).equals(entry['id'] as String?);
      if (link == null) return;
      check('${link.server}').equals(entry['server'] as String);
      // What it writes is the same link.
      check(parseChatLink('${link.url}')!.url).equals(link.url);
      for (final (key, on) in [('on', true), ('notOn', false)]) {
        for (final address in (entry[key] as List).cast<String>()) {
          check(because: '$key $address', link.isOn(address)).equals(on);
        }
      }
    });
  }

  for (final entry in (fixture['paths'] as List).cast<Map<String, dynamic>>()) {
    test('chat link in a message of the server: ${entry['name']}', () {
      final link = parseChatLink(
        entry['link'] as String,
        onServer: entry['server'] as String,
      );
      check(switch (link) {
        OwnChatLink(:final chatId) => ('chat', chatId, '${link.server}'),
        SharedChatLink(:final shareId) => ('shared', shareId, '${link.server}'),
        null => (null, null, null),
      }).equals((
        entry['kind'] as String?,
        entry['id'] as String?,
        entry['on'] as String?,
      ));
    });
  }
}
