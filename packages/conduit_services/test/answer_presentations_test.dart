import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/chat/views/transcript_rows.dart';
import 'package:conduit_core/models/chat_comparison.dart'
    show kMessageUnfinishedAnswersMetadataKey;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/answer_presentations.dart';
import 'package:test/test.dart';

void main() {
  for (final row in _cases('protocol_questions')) {
    test('question actions - ${row['name']}', () {
      final question = ChatMessage(
        id: row['questionId'] as String? ?? 'q',
        role: 'user',
        content: row['content'] as String? ?? 'Which tree?',
        timestamp: DateTime.utc(2026),
        serverWritten: row['serverWritten'] as String?,
        metadata: {
          if (row['held'] == true) 'heldByServer': true,
          if (row['unconfirmed'] == true) 'libreChatPending': true,
          'authorUserId': row['author'] ?? 'owner',
        },
      );
      final messages = [
        question,
        if (row['noReply'] != true)
          ChatMessage(
            id: row['replyId'] as String? ?? 'a',
            role: row['nextRole'] as String? ?? 'assistant',
            content: row['emptyReply'] == true ? '' : 'Cedar.',
            timestamp: DateTime.utc(2026),
            isStreaming: row['streaming'] == true,
            metadata: {
              'parentId': row['parent'] ?? question.id,
              if (row['completionHeld'] == true) 'completionHeld': true,
              if (row['hidden'] == true) 'archivedVariant': true,
              if (row['unfinished'] case final List unfinished)
                kMessageUnfinishedAnswersMetadataKey: unfinished.cast<String>(),
            },
          ),
      ];
      final presentation = AnswerPresentations(
        messages: messages,
        models: const [],
        lookup: null,
        abilities: ChatAbilities(deleteMessages: row['noDelete'] != true),
        readOnly: row['readOnly'] == true,
        temporary: row['temporary'] == true,
        currentUserId: 'owner',
        botTitle: null,
        chatModel: null,
        terminalAgentChat: row['terminal'] == true,
        questionsReadOnly: row['partial'] == true,
        mergeTarget: row['merge'] == true ? 'a' : null,
        queuedIds: {if (row['queued'] == true) 'a'},
        answering: row['busy'] == true,
        includesLatest: true,
      );
      expect(presentation.questionActionsAt(0), row['expected']);
    });
  }

  const models = [Model(id: 'm', name: 'Cedar')];
  for (final row in _cases('protocol_answers')) {
    test(row['name'] as String, () {
      final hermes = row['hermes'] == true;
      final held = row['held'] == true;
      final comparison = row['comparison'] == true;
      final rejected = row['rejected'] == true;
      final answer = ChatMessage(
        id: row['missingId'] == true ? '' : 'a',
        role: 'assistant',
        timestamp: DateTime.utc(2026),
        usage: comparison ? {'total_tokens': 12} : null,
        content: held
            ? ''
            : rejected
            ? 'Error'
            : 'A small seedling.',
        model: row['model'] as String? ?? 'm',
        isStreaming: row['streaming'] == true,
        metadata: {
          if (held) 'completionHeld': true,
          if (row['voice'] == true) 'voice': {'model': 'm'},
          if (row['unfinished'] case final List unfinished)
            kMessageUnfinishedAnswersMetadataKey: unfinished.cast<String>(),
        },
      );
      final messages = [
        if (row['partial'] != true)
          ChatMessage(
            id: 'q',
            role: 'user',
            content: 'What grew?',
            timestamp: DateTime.utc(2026),
          ),
        answer,
      ];
      final result =
          AnswerPresentations(
            inlineMessageActions: (row['preferred'] as List?)?.cast<String>(),
            messages: messages,
            models: models,
            lookup: chatModelLookup(models),
            chatModel: row['chatModel'] as String?,
            terminalAgentChat: row['terminal'] == true,
            abilities: ChatAbilities(
              deleteMessages: !hermes && row['noDelete'] != true,
              merge: comparison,
              fork: comparison,
              branchFromHere: hermes,
              undoLastTurn: hermes,
            ),
            readOnly: row['readOnly'] == true,
            temporary: row['temporary'] == true,
            botTitle: hermes ? 'Juniper' : null,
            mergeTarget: row['mergeTarget'] as String?,
            answering: row['busy'] == true,
            includesLatest: row['older'] != true,
          ).at(
            messages.length - 1,
            answer,
            queued: row['queued'] == true,
            retryWithoutEffort: rejected,
            mergeable: comparison,
          )!;
      if (row.containsKey('displayName')) {
        expect(result.displayName, row['displayName']);
        expect(result.matchedModelId, row['matchedModelId']);
      }
      expect(result.canRegenerate, row['canRegenerate']);
      final actions = result.footerActions;
      final inline = result.inlineActionIds!;
      final more = result.moreActionIds!;
      expect([...inline, ...more], unorderedEquals(actions.map((a) => a.id)));
      if (row.containsKey('inline')) {
        expect(inline, row['inline']);
        expect(more, row['more']);
      }
      expect(actions.where((a) => a.enabled).map((a) => a.id), row['enabled']);
      expect(
        actions.where((a) => !a.enabled).map((a) => a.id),
        row['disabled'],
      );
      expect(actions.any((a) => a.showsStop), isFalse);
      if (row.containsKey('order')) {
        expect(actions.map((a) => a.id), row['order']);
      }
    });
  }
}

Iterable<Map<String, dynamic>> _cases(String name) {
  final fixture = File('../conduit_core/test/fixtures/transcript/$name.json');
  final cases = jsonDecode(fixture.readAsStringSync())['cases'] as List;
  return cases.cast<Map<String, dynamic>>();
}
