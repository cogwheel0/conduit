import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/views/transcript_rows.dart';
import 'package:conduit_core/models/chat_comparison.dart'
    show kMessageUnfinishedAnswersMetadataKey;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/answer_presentations.dart';
import 'package:test/test.dart';

void main() {
  test("an earlier version is named by the core's rule, as the answer is", () {
    const models = [
      Model(id: 'juniper-7b', name: 'Juniper'),
      Model(id: 'lab/cedar', name: 'lab/cedar'),
    ];
    String? named(String? model, {String? stored, String? bot}) =>
        AnswerPresentations(
          messages: const [],
          models: models,
          lookup: chatModelLookup(models),
          abilities: const ChatAbilities(),
          readOnly: false,
          temporary: false,
          botTitle: bot,
          mergeTarget: null,
          chatModel: null,
          answering: false,
          includesLatest: true,
        ).versionNameOf(
          ChatMessageVersion(
            id: 'v',
            content: 'Cedar.',
            timestamp: DateTime.utc(2026),
            model: model,
            modelName: stored,
          ),
        );
    expect(named(' juniper-7b ', stored: 'Older Name'), 'Juniper');
    expect(named('lab/cedar'), 'cedar');
    expect(named('lab/retired'), 'retired');
    expect(named('lab/retired', stored: 'Old Helper'), 'Old Helper');
    expect(named('agent:term1:codex:gpt-5-1-e7ee8b01'), 'Codex · gpt-5-1');
    expect(named('juniper-7b', bot: 'Night Owl'), 'Night Owl');
    expect(named(null), isNull);
  });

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
        abilities: ChatAbilities(
          deleteMessages: row['noDelete'] != true,
          editMessages: row['noEdit'] != true,
        ),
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
            : row['thinking'] == true
            ? '<think>What was sown?</think>A small seedling.'
            : 'A small seedling.',
        model: row['model'] as String? ?? 'm',
        isStreaming: row['streaming'] == true,
        error: switch (AnswerErrorCode.parse(row['failure'])) {
          final code? => ChatMessageError(failure: AnswerFailure(code)),
          null => null,
        },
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
              regenerate: row['noRegenerate'] != true,
              readAloud: row['noReadAloud'] != true,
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

  test('the row of an answer of several messages copies with the thinking of '
      'any of them, and shares the words of any', () {
    ChatMessage message(String id, String content) => ChatMessage(
      id: id,
      role: id == 'q' ? 'user' : 'assistant',
      content: content,
      timestamp: DateTime.utc(2026),
    );
    final messages = [
      message('q', 'What grew?'),
      message('a1', '<think>What was sown?</think>I will look.'),
      message('a2', 'A small seedling.'),
    ];
    final presentations = AnswerPresentations(
      messages: messages,
      models: const [],
      lookup: null,
      abilities: const ChatAbilities(),
      readOnly: false,
      temporary: false,
      botTitle: null,
      mergeTarget: null,
      chatModel: null,
      answering: false,
      includesLatest: true,
    );
    for (final (last, parts, offered) in [
      ('A small seedling.', ['a1', 'a2'], {'share', 'copy-with-thinking'}),
      ('A small seedling.', null, {'share'}),
      ('<think>Hm.</think>', ['a1', 'a2'], {'share', 'copy-with-thinking'}),
      ('<think>Hm.</think>', null, {'copy-with-thinking'}),
    ]) {
      final shown = message('a2', last);
      final row = presentations.at(
        2,
        shown,
        wholeText: wholeAnswerText({
          for (final m in [...messages, shown]) m.id: m,
        }, parts),
        queued: false,
        retryWithoutEffort: false,
        mergeable: false,
      )!;
      check(
        {for (final a in row.footerActions) a.id}
            .intersection({'share', 'copy-with-thinking'}),
      ).deepEquals(offered);
    }
  });

  test('an answer to a file that can\'t be sent again offers no Retry', () {
    for (final (source, offered) in [
      ('hermes_desktop_file', false),
      ('hermes_local', true),
    ]) {
      final messages = [
        ChatMessage(
          id: 'q',
          role: 'user',
          content: 'What grew?',
          timestamp: DateTime.utc(2026),
          files: [
            {'source': source, 'name': 'garden.txt'},
          ],
        ),
        ChatMessage(
          id: 'a',
          role: 'assistant',
          content: '',
          timestamp: DateTime.utc(2026),
          error: const ChatMessageError(content: 'Unreachable'),
        ),
      ];
      final row = AnswerPresentations(
        messages: messages,
        models: const [],
        lookup: null,
        abilities: const ChatAbilities(),
        readOnly: false,
        temporary: false,
        botTitle: null,
        mergeTarget: null,
        chatModel: null,
        answering: false,
        includesLatest: true,
      ).at(
        1,
        messages.last,
        queued: false,
        retryWithoutEffort: false,
        mergeable: false,
      )!;
      check(because: source, row.canRegenerate).equals(offered);
      check(because: source, row.footerActions.any((a) => a.id == 'retry'))
          .equals(offered);
    }
  });

  group('the parts an answer row acts on', () {
    ChatMessage message(
      String id,
      String role, {
      String model = 'harbor-agent',
      String? serverWritten,
      bool versioned = false,
    }) => ChatMessage(
      id: id,
      role: role,
      content: '$id words',
      timestamp: DateTime.utc(2026),
      model: role == 'assistant' ? model : null,
      serverWritten: serverWritten,
      versions: [
        if (versioned)
          ChatMessageVersion(
            id: '$id-older',
            content: 'older words',
            timestamp: DateTime.utc(2026),
            model: model,
          ),
      ],
    );
    Map<String, List<String>?> parts(
      List<ChatMessage> messages, {
      List<ChatMessage>? within,
    }) {
      final owned = answerPlacesOf(
        messages,
        models: const [],
        lookup: null,
        botTitle: null,
        within: within,
      );
      return {for (final m in messages) m.id: owned.parts[m.id]};
    }

    test('a Hermes turn of several messages has one row, on its last', () {
      check(
        parts([
          message('q', 'user'),
          message('a1', 'assistant'),
          message('a2', 'assistant'),
          message('a3', 'assistant'),
        ]),
      ).deepEquals({
        'q': null,
        'a1': null,
        'a2': null,
        'a3': ['a1', 'a2', 'a3'],
      });
    });

    test('an Open WebUI reply, the report the server wrote under it and the '
        "server's reply to that are one answer", () {
      check(
        parts([
          message('q', 'user'),
          message('a1', 'assistant', model: 'kiln-model'),
          message('s1', 'user', serverWritten: 'subagent'),
          message('a2', 'assistant', model: 'kiln-model'),
        ]),
      ).deepEquals({
        'q': null,
        'a1': null,
        's1': null,
        'a2': ['a1', 'a2'],
      });
    });

    test('an answer with versions keeps its own row', () {
      check(
        parts([
          message('q', 'user'),
          message('a0', 'assistant'),
          message('a1', 'assistant', versioned: true),
        ]),
      ).deepEquals({
        'q': null,
        'a0': ['a0'],
        'a1': ['a1'],
      });
    });

    test('an ordinary answer has a row of its own, as does the next', () {
      check(
        parts([
          message('q1', 'user'),
          message('a', 'assistant'),
          message('q2', 'user'),
          message('b', 'assistant'),
        ]),
      ).deepEquals({
        'q1': null,
        'a': ['a'],
        'q2': null,
        'b': ['b'],
      });
    });

    test('an older page sends again the later parts whose place it moves', () {
      final messages = [
        message('q', 'user'),
        for (final id in ['a1', 'a2', 'a3', 'a4']) message(id, 'assistant'),
        message('s', 'user', serverWritten: 'timer'),
        message('a5', 'assistant'),
      ];
      final places = answerPlacesOf(
        messages,
        models: const [],
        lookup: null,
        botTitle: null,
      );
      check(places.from).deepEquals({'a2': 'a1', 'a3': 'a1', 'a4': 'a1'});
      // The owner acts on them all, though it starts at itself.
      check(answersAcross(messages.sublist(0, 2), places))
          .unorderedEquals(['a2', 'a3', 'a4', 'a5']);
    });

    test('an older page is placed in the window it joins: an answer running '
        'on past its edge is not owned at the edge', () {
      final q = message('q', 'user');
      final a1 = message('a1', 'assistant');
      final a2 = message('a2', 'assistant');
      check(parts([q, a1], within: [q, a1, a2]))
          .deepEquals({'q': null, 'a1': null});
    });
  });
}

Iterable<Map<String, dynamic>> _cases(String name) {
  final fixture = File('../conduit_core/test/fixtures/transcript/$name.json');
  final cases = jsonDecode(fixture.readAsStringSync())['cases'] as List;
  return cases.cast<Map<String, dynamic>>();
}
