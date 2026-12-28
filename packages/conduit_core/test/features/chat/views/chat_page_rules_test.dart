import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show OpenWebUiChatSettingsMenuEntry;
import 'package:conduit_core/features/chat/views/chat_page_rules.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:test/test.dart';

/// Runs the shared cases in `test/fixtures/chat_page/`, which the native
/// iPhone page is held to as well (the menu's items and the share sheet's
/// rows; the bar's buttons reach it decided).
void main() {
  List<Map<String, dynamic>> cases(String name) =>
      ((jsonDecode(
                File('test/fixtures/chat_page/$name.json').readAsStringSync(),
              ) as Map<String, dynamic>)['cases']
              as List<dynamic>)
          .cast<Map<String, dynamic>>();

  bool flag(Map<String, dynamic> inputs, String key) =>
      inputs[key] as bool? ?? false;

  group('bar actions', () {
    for (final testCase in cases('bar_actions')) {
      test(testCase['name'] as String, () {
        final inputs = testCase['inputs'] as Map<String, dynamic>;
        final id = inputs['chat'] as String?;
        final now = DateTime.utc(2026, 12, 11);
        final actions = chatBarActions(
          chat: id == null
              ? null
              : Conversation(
                  id: id,
                  title: 'Kite knots',
                  createdAt: now,
                  updatedAt: now,
                ),
          hasMessages: flag(inputs, 'hasMessages'),
          held: flag(inputs, 'held'),
          temporary: flag(inputs, 'temporary'),
          temporaryChatEnforced: flag(inputs, 'temporaryChatEnforced'),
          temporaryChatAllowed: !flag(inputs, 'temporaryChatNotAllowed'),
          hermes: flag(inputs, 'hermes'),
          libreChat: flag(inputs, 'libreChat'),
          reservedDirect: flag(inputs, 'reservedDirect'),
          computerAvailable: flag(inputs, 'computerAvailable'),
        );
        check({
          'temporary': actions.temporary.name,
          'computer': actions.computer,
          'newChat': actions.newChat,
          'temporaryLocked': actions.temporaryLocked,
        }).deepEquals(testCase['expected'] as Map<String, dynamic>);
      });
    }
  });

  group('More menu', () {
    for (final testCase in cases('more_items')) {
      test(testCase['name'] as String, () {
        final inputs = testCase['inputs'] as Map<String, dynamic>;
        final items = chatPageMoreItems(
          chat: flag(inputs, 'chat'),
          temporary: flag(inputs, 'temporary'),
          hermes: flag(inputs, 'hermes'),
          readOnly: flag(inputs, 'readOnly'),
          pinned: flag(inputs, 'pinned'),
          archived: flag(inputs, 'archived'),
          share: flag(inputs, 'share'),
          generateTitle: flag(inputs, 'generateTitle'),
          duplicate: flag(inputs, 'duplicate'),
          move: flag(inputs, 'move'),
          delete: inputs['delete'] as bool? ?? true,
          export: flag(inputs, 'export'),
          chatSettings: OpenWebUiChatSettingsMenuEntry.values.byName(
            inputs['chatSettings'] as String? ?? 'none',
          ),
          hermesContext: flag(inputs, 'hermesContext'),
          unread: inputs['unread'] as bool?,
        );
        check(items.map((item) => item.name).toList())
            .deepEquals(testCase['expected'] as List<dynamic>);
      });
    }
  });

  group('share sheet rows', () {
    for (final testCase in cases('share_sheet_rows')) {
      test(testCase['name'] as String, () {
        final inputs = testCase['inputs'] as Map<String, dynamic>;
        final rows = chatShareSheetRows(
          unavailable: flag(inputs, 'unavailable'),
          linked: flag(inputs, 'linked'),
          canPublish: flag(inputs, 'canPublish'),
          audienceOffered: flag(inputs, 'audienceOffered'),
        );
        check(rows.map((row) => row.name).toList())
            .deepEquals(testCase['expected'] as List<dynamic>);
      });
    }
  });
}
