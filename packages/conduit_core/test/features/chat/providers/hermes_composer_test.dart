import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_approval_cost.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:test/test.dart';

typedef _Json = Map<String, dynamic>;

void main() {
  final file = jsonDecode(
    File('test/fixtures/hermes_composer.json').readAsStringSync(),
  ) as _Json;
  final now = DateTime.parse(file['now'] as String);
  ChatMessage message(String id, _Json metadata) => ChatMessage(
    id: id,
    role: 'assistant',
    content: '',
    timestamp: now,
    metadata: metadata,
  );

  for (final c in (file['prompts'] as List).cast<_Json>()) {
    test(c['name'] as String, () {
      final messages = [
        for (final (i, meta) in (c['messages'] as List).cast<_Json>().indexed)
          message('$i', meta),
      ];
      final selected = findPendingHermesComposerPrompt(messages, now: now);
      check(selected == null ? null : messages.indexOf(selected))
          .equals(c['expected'] as int?);
    });
  }
  for (final c in (file['choices'] as List).cast<_Json>()) {
    test('approval choices ${c['input']}', () {
      check(
        hermesApprovalChoices(c['input'], overLimit: c['overLimit'] as bool),
      ).deepEquals(c['expected']);
    });
  }
  final owner = file['owner'] as _Json;
  for (final (i, c) in (file['transitions'] as List).cast<_Json>().indexed) {
    test('approval transition $i', () {
      final current = {...owner, ...?c['changed'] as _Json?};
      final before = message(current['messageId'] as String, {
        'transport': current['transport'],
        kHermesApprovalMeta: {
          'runId': current['runId'],
          'approvalId': current['approvalId'],
          'state': c['from'],
        },
      });
      final after = transitionHermesApproval(
        before,
        messageId: owner['messageId'] as String,
        runId: owner['runId'] as String,
        approvalId: owner['approvalId'] as String,
        expectedState: c['expectedState'] as String,
        nextState: c['next'] as String,
      );
      final approval = after?.metadata?[kHermesApprovalMeta] as _Json?;
      check(approval?['state'] as String?).equals(c['expected'] as String?);
    });
  }
  for (final e in (file['failures'] as _Json).entries) {
    test('approval failure ${e.key}', () {
      check(hermesApprovalFailureState(e.key)).equals(e.value as String);
    });
  }
}
