import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/composer/openwebui_prompt_answers.dart';
import 'package:conduit_core/features/chat/providers/openwebui_prompt_resolution.dart';
import 'package:conduit_core/features/chat/services/answer_arrival.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

const _pick = OpenWebUiPromptQuestion(
  id: 'q1',
  header: 'Pick',
  question: 'Which?',
  options: [
    OpenWebUiPromptOption(label: 'A', description: 'first'),
    OpenWebUiPromptOption(label: 'B', description: 'second'),
  ],
  allowOther: false,
);

const _free = OpenWebUiPromptQuestion(
  id: 'q2',
  header: 'Why',
  question: 'Explain',
  options: [],
  allowOther: true,
);

const _ask = OpenWebUiComposerPrompt(
  identity: 'p1',
  kind: OpenWebUiComposerPromptKind.askUser,
  questions: [_pick, _free],
);

void main() {
  // The rule the native iPhone page copies for its question card
  // (`ChatPromptQuestions.swift`), whose tests read the same cases.
  test('the shared question cases hold', () {
    final file =
        jsonDecode(
              File(
                'test/fixtures/transcript/prompt_answers.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    final cases = (file['cases'] as List).cast<Map<String, dynamic>>();
    check(cases).length.equals(13);
    for (final testCase in cases) {
      final name = testCase['name'] as String;
      final questions = <OpenWebUiPromptQuestion>[
        for (final q in (testCase['questions'] as List).cast<Map>())
          OpenWebUiPromptQuestion(
            id: q['id'] as String,
            header: q['id'] as String,
            question: q['id'] as String,
            options: <OpenWebUiPromptOption>[
              for (var i = 0; i < (q['options'] as int); i++)
                OpenWebUiPromptOption(label: 'Option $i', description: ''),
            ],
            allowOther: q['allowOther'] as bool,
          ),
      ];
      final answers = OpenWebUiPromptAnswers(
        OpenWebUiComposerPrompt(
          identity: name,
          kind: OpenWebUiComposerPromptKind.askUser,
          questions: questions,
        ),
      );
      OpenWebUiPromptQuestion question(Map step) =>
          questions.firstWhere((q) => q.id == step['question']);
      for (final step in (testCase['steps'] as List).cast<Map>()) {
        switch (step['do']) {
          case 'option':
            final q = question(step);
            final index = step['index'] as int;
            answers.selectOption(q, q.options[index], index);
          case 'focusOther':
            answers.selectOther(question(step), step['text'] as String);
          case 'typeOther':
            answers.updateOther(question(step), step['text'] as String);
          case 'next':
            answers.next();
          case 'previous':
            answers.previous();
          default:
            fail('$name: unknown step ${step['do']}');
        }
      }
      final expected = testCase['expected'] as Map<String, dynamic>;
      check(because: name, answers.questionIndex)
          .equals(expected['questionIndex'] as int);
      check(because: name, answers.progressLabel)
          .equals(expected['progress'] as String?);
      check(because: name, answers.canGoPrevious)
          .equals(expected['canGoPrevious'] as bool);
      check(because: name, answers.hasNext)
          .equals(expected['hasNext'] as bool);
      check(because: name, answers.canGoNext)
          .equals(expected['canGoNext'] as bool);
      check(because: name, answers.complete)
          .equals(expected['complete'] as bool);
      final sent = <String, Object?>{
        for (final entry in answers.submission().entries)
          entry.key: entry.value['type'] == 'option'
              ? <String, Object?>{'optionIndex': entry.value['option_index']}
              : <String, Object?>{'text': entry.value['text']},
      };
      check(because: name, sent).deepEquals(
        (expected['submission'] as Map).cast<String, Object?>(),
      );
    }
  });

  group('OpenWebUiPromptAnswers', () {
    test('walks the questions and completes with every answer', () {
      final answers = OpenWebUiPromptAnswers(_ask);
      check(answers.question).equals(_pick);
      check(answers.progressLabel).equals('1/2');
      check(answers.canGoNext).isFalse();
      check(answers.complete).isFalse();

      answers.selectOption(_pick, _pick.options[1], 1);
      check(answers.isOptionSelected('q1', 1)).isTrue();
      check(answers.isOptionSelected('q1', 0)).isFalse();
      check(answers.canGoNext).isTrue();

      answers.next();
      check(answers.question).equals(_free);
      check(answers.canGoPrevious).isTrue();
      check(answers.hasNext).isFalse();

      answers.selectOther(_free, '  ');
      check(answers.complete).isFalse();
      answers.updateOther(_free, '  because ');
      check(answers.complete).isTrue();

      answers.previous();
      check(answers.questionIndex).equals(0);
    });

    test('submission trims other text and drops text on options', () {
      final answers = OpenWebUiPromptAnswers(_ask)
        ..selectOption(_pick, _pick.options[0], 0)
        ..updateOther(_free, ' why not ');
      check(answers.submission()).deepEquals({
        'q1': {
          'type': 'option',
          'option_index': 0,
          'label': 'A',
          'description': 'first',
        },
        'q2': {'type': 'other', 'text': 'why not'},
      });
    });

    test('a decision prompt has no question or progress', () {
      final answers = OpenWebUiPromptAnswers(
        const OpenWebUiComposerPrompt(
          identity: 'p2',
          kind: OpenWebUiComposerPromptKind.toolApproval,
        ),
      );
      check(answers.question).isNull();
      check(answers.progressLabel).isNull();
      check(answers.complete).isFalse();
    });

    test('run is single-flight and marks a failure', () async {
      final answers = OpenWebUiPromptAnswers(_ask);
      var changes = 0;
      var calls = 0;
      final first = answers.run(() async {
        calls++;
        await Future<void>.delayed(Duration.zero);
        throw StateError('offline');
      }, onChanged: () => changes++);
      check(answers.busy).isTrue();
      await answers.run(() => calls++);
      await first;
      check(calls).equals(1);
      check(answers.busy).isFalse();
      check(answers.failed).isTrue();
      check(changes).equals(2);

      await answers.run(() {});
      check(answers.busy).isTrue();
      check(answers.failed).isFalse();
    });

    test('an answer that may have arrived is only sent again as it is',
        () async {
      final answers = OpenWebUiPromptAnswers(_ask);
      final sent = <String>[];
      Object failure = DioException(
        requestOptions: RequestOptions(path: '/resolve'),
        type: DioExceptionType.receiveTimeout,
      );
      await answers.run(() {
        sent.add('yes');
        throw failure;
      });
      check(answers.unsure).isTrue();
      check(answers.failed).isFalse();
      await answers.run(() => sent.add('no'));
      check(sent).deepEquals(['yes']);

      // Sent again, it never went out: nothing more is known of the first.
      failure = DioException(
        requestOptions: RequestOptions(path: '/resolve'),
        type: DioExceptionType.connectionTimeout,
      );
      await answers.sendAgain();
      check(answers.unsure).isTrue();
      check(answers.failed).isTrue();
      await answers.run(() => sent.add('no'));
      check(sent).deepEquals(['yes', 'yes']);

      // It had: the prompt is about to go.
      failure = const PromptAlreadySettled();
      await answers.sendAgain();
      check(sent).deepEquals(['yes', 'yes', 'yes']);
      check(answers.busy).isTrue();
      check(answers.unsure).isFalse();
    });
  });

  test('canUsePersistedOpenWebUiPrompt needs the loaded owning chat', () {
    check(
      canUsePersistedOpenWebUiPrompt(
        isLoadingConversation: false,
        ownerConversationId: 'c1',
        activeConversationId: 'c1',
      ),
    ).isTrue();
    check(
      canUsePersistedOpenWebUiPrompt(
        isLoadingConversation: true,
        ownerConversationId: 'c1',
        activeConversationId: 'c1',
      ),
    ).isFalse();
    check(
      canUsePersistedOpenWebUiPrompt(
        isLoadingConversation: false,
        ownerConversationId: 'c1',
        activeConversationId: 'c2',
      ),
    ).isFalse();
  });

  test('openWebUiDecisionAction: ask-user cancel rejects', () {
    check(openWebUiDecisionAction(_ask, true))
        .equals(OpenWebUiToolCallAction.reject);
    const approval = OpenWebUiComposerPrompt(
      identity: 'p3',
      kind: OpenWebUiComposerPromptKind.toolApproval,
    );
    check(openWebUiDecisionAction(approval, true))
        .equals(OpenWebUiToolCallAction.approve);
    check(openWebUiDecisionAction(approval, false))
        .equals(OpenWebUiToolCallAction.reject);
  });
}
