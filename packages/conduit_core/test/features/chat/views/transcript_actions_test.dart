import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart';
import 'package:conduit_core/features/chat/services/chat_transcript_file.dart';
import 'package:conduit_core/features/chat/views/transcript_actions.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/structured_output.dart';
import 'package:conduit_core/services/structured_output_renderer.dart';
import 'package:conduit_markdown/conduit_markdown.dart'
    show answerParts, hasThinking;
import 'package:conduit_core/services/semantic_message_builder.dart';
import 'package:test/test.dart';

/// Fenced code to the reader of fences, while the parser that draws it goes on
/// with the table: only the check of the result finds that.
const codeTheParserMisses =
    '2. a\n|a|\n|-|\n\t~~~\n# h\n> - ```\n~~~\na && b\n'
    '<details type="reasoning"><summary>F</summary>x</details>';

/// Runs the shared cases for a transcript's actions in
/// `test/fixtures/transcript/`, which a Swift chat page is held to as well.
void main() {
  group('footer actions', () {
    final file = _file('footer_actions.json');
    // The iPhone's native page runs the shared cases, and still owes Copy with
    // Thinking (docs/parity), so its cases are here alone.
    for (final testCase in [
      ..._list(file['cases']),
      for (final (name, facts, offered) in [
        ('an answer with thinking', <String, dynamic>{}, true),
        ('one still being written', {'responseCompleted': false}, false),
        ('one that is not copied', {'copyAvailable': false}, false),
      ])
        <String, dynamic>{
          'name': 'copy with thinking: $name',
          'facts': {
            'hasThinking': true,
            'hasText': false,
            'hasShareableText': false,
            'readOnly': true,
            ...facts,
          },
          'expected': [
            {'id': 'copy', 'enabled': offered, 'stop': false},
            if (offered)
              {'id': 'copy-with-thinking', 'enabled': true, 'stop': false},
          ],
        },
    ]) {
      test(testCase['name'] as String, () {
        final f = {
          'hasThinking': false,
          ...file['base'] as Map<String, dynamic>,
          ...testCase['facts'] as Map<String, dynamic>,
        };
        final actions = assistantFooterActions((
          responseCompleted: f['responseCompleted'] as bool,
          uiStreaming: f['uiStreaming'] as bool,
          chatStreaming: f['chatStreaming'] as bool,
          readOnly: f['readOnly'] as bool,
          voiceReply: f['voiceReply'] as bool,
          allowsRegenerate: f['allowsRegenerate'] as bool,
          regenerateAvailable: f['regenerateAvailable'] as bool,
          copyAvailable: f['copyAvailable'] as bool,
          deleteAvailable: f['deleteAvailable'] as bool,
          hasError: f['hasError'] as bool,
          hasText: f['hasText'] as bool,
          textLooksLikeError: f['textLooksLikeError'] as bool,
          hasMessageId: f['hasMessageId'] as bool,
          readAloudPermitted: f['readAloudPermitted'] as bool,
          ttsInitialized: f['ttsInitialized'] as bool,
          ttsAvailable: f['ttsAvailable'] as bool,
          ttsActiveHere: f['ttsActiveHere'] as bool,
          ttsPlaying: f['ttsPlaying'] as bool,
          preparingTts: f['preparingTts'] as bool,
          mergeRunningHere: f['mergeRunningHere'] as bool,
          canMerge: f['canMerge'] as bool,
          hasUsageReport: f['hasUsageReport'] as bool,
          canFork: f['canFork'] as bool,
          hermesBranch: f['hermesBranch'] as bool,
          hermesUndo: f['hermesUndo'] as bool,
          previewingVersion: f['previewingVersion'] as bool,
          hasShareableText: f['hasShareableText'] as bool,
          hasThinking: f['hasThinking'] as bool,
        ), rejectsReasoningEffort: () => f['rejectsReasoningEffort'] as bool);
        check([
          for (final action in actions)
            (action.action, action.enabled, action.showsStop),
        ]).deepEquals([
          for (final expected in _list(testCase['expected']))
            (
              AssistantFooterAction.fromId(expected['id'] as String),
              expected['enabled'] as bool,
              expected['stop'] as bool,
            ),
        ]);
      });
    }
  });

  group('action names', () {
    test('a footer action id that does not exist is rejected', () {
      check(() => AssistantFooterAction.fromId('delte'))
          .throws<ArgumentError>();
    });
    test('a question menu action that does not exist is rejected', () {
      check(() => UserMessageAction.fromName('paste')).throws<ArgumentError>();
    });
    test('every footer action id names its action', () {
      for (final action in AssistantFooterAction.values) {
        check(AssistantFooterAction.fromId(action.id)).equals(action);
      }
    });
  });

  group('message gates', () {
    final file = _file('message_gates.json');
    for (final testCase in _list(file['gates'])) {
      test(testCase['name'] as String, () {
        check({
          'deletable': chatMessagesDeletable(
            libreChatChat: testCase['libreChatChat'] as bool,
          ),
          'editable': chatMessagesEditable(
            terminalAgentChat: testCase['terminalAgentChat'] as bool,
          ),
          'regenerate': assistantAllowsRegenerate(
            terminalAgentChat: testCase['terminalAgentChat'] as bool,
            answerModel: testCase['answerModel'] as String?,
            error: null,
            goesAgain: true,
          ),
        }).deepEquals(testCase['expected'] as Map<String, dynamic>);
      });
    }
    // The native UIs run the shared gates too, and still owe this one
    // (docs/parity), so it is here alone.
    test('a turn that may have run is not sent again', () {
      for (final code in AnswerErrorCode.values) {
        check(
          because: code.name,
          assistantAllowsRegenerate(
            terminalAgentChat: false,
            answerModel: 'hermes-agent',
            error: answerErrorFor(code, const AnswerSource('Hermes')),
            goesAgain: true,
          ),
        ).equals(code != AnswerErrorCode.hermesUnsure);
      }
    });
    // The Swift page and the Mac run the shared cases too, and gate a
    // message Open WebUI's server wrote before their copy of this rule; the
    // phone's bubble asks this one, so its case is this table's alone.
    for (final testCase in [
      ..._list(file['userMenu']),
      <String, dynamic>{
        'name': 'a message Open WebUI\'s server wrote offers nothing',
        'editing': false,
        'readOnly': false,
        'allowsEdit': true,
        'deletable': true,
        'serverWritten': true,
        'expected': <dynamic>[],
      },
    ]) {
      test('question menu: ${testCase['name']}', () {
        check(
          userMessageActions(
            editing: testCase['editing'] as bool,
            readOnly: testCase['readOnly'] as bool,
            allowsEdit: testCase['allowsEdit'] as bool,
            deletable: testCase['deletable'] as bool,
            serverWritten: testCase['serverWritten'] as bool? ?? false,
          ),
        ).deepEquals([
          for (final name in testCase['expected'] as List<dynamic>)
            UserMessageAction.fromName(name as String),
        ]);
      });
    }
  });

  group('copy text', () {
    const toolCall =
        '<details type="tool_calls" done="true">\n'
        '<summary>Tool call</summary>\n'
        '<div>lookup payload</div>\n'
        '</details>';
    test('an answer is cleaned as the clipboard takes it', () {
      const answer = 'Fill it to &quot;full&quot;.\n\n$toolCall\n\nDone.';
      check(messageCopyText([answer])).equals('Fill it to "full".\n\nDone.');
      // As written, not as drawn: no escaped dollar, linked citation or
      // spaces for its line breaks.
      const split =
          'Boats:\nabout \$5 [1].\n\n$toolCall\n\nHigh water\nat noon [1].';
      check(messageCopyText([split]))
          .equals('Boats:\nabout \$5 [1].\n\nHigh water\nat noon [1].');
    });
    test('a tool call is left out, however its tag is written', () {
      for (final tag in [
        '<details type="openai_builtin_tool" done="true">',
        '<details done="true" type="tool_calls">',
        "<details type = 'tool_calls'>",
        '<DETAILS TYPE="Tool_Calls">',
      ]) {
        final answer =
            'One.\n\n$tag\n<summary>Tool</summary>\n&quot;low&quot;\n'
            '</details>\n\nTwo.';
        check(messageCopyText([answer])).equals('One.\n\nTwo.');
        check(messageCopyText(['Write:\n\n```\n$tag</details>\n```']))
            .equals('Write:\n\n```\n$tag</details>\n```');
      }
      const other = '<details data-type="tool_calls">x</details>';
      check(messageCopyText([other])).equals(other);
    });
    test('code is copied as it was written, words without their escapes', () {
      const code = 'a && b &amp; c &lt; d';
      final answer = renderSemanticMessageBlocks([
        const SemanticTextBlock(
          'If a < b & c:\n\n```html\n$code\n```\n\n'
          '1. In a list\n\n    ```sh\n    $code\n    ```\n\n'
          '# Further in\n    $code\n\nor `$code` &amp;',
        ),
      ]);
      const copied =
          'If a < b & c:\n\n```html\n$code\n```\n\n'
          '1. In a list\n\n    ```sh\n    $code\n    ```\n\n'
          '# Further in\n    $code\n\nor `$code` &amp;';
      check(messageCopyText([answer])).equals(copied);
      check(messageCopyTextWithThinking([answer])).equals(copied);
    });
    test('a tag that begins a line of indented code is copied as written', () {
      const text =
          'So:\n\n    <details>\n    a && b &amp;\n    </details>\n\n'
          '1. So:\n   ```html\n   <details> &lt;details\n   ```\n\nEnd.';
      for (final block in [
        const SemanticTextBlock(text),
        SemanticTextBlock.openWebUI(text),
      ]) {
        final answer = renderSemanticMessageBlocks([block]);
        check(messageCopyText([answer])).equals(text);
        check(messageCopyTextWithThinking([answer])).equals(text);
      }
    });
    test('so is one in fenced code that the parser takes for none', () {
      final answer = renderSemanticMessageBlocks([
        const SemanticTextBlock(codeTheParserMisses),
      ]);
      // Escaped, or it would be drawn as a section.
      check(answer).contains('&#0060;details');
      check(messageCopyText([answer])).equals(codeTheParserMisses);
      check(messageCopyTextWithThinking([answer])).equals(codeTheParserMisses);
      check(
        writeChatTranscript(
          title: 'Tides',
          messages: [
            ChatMessage(
              id: 'a1',
              role: 'assistant',
              content: answer,
              timestamp: DateTime.utc(2026, 12),
            ),
          ],
          thinking: false,
          modelName: (_, _) => null,
        ),
      ).endsWith('$codeTheParserMisses\n');
    });
    test('a grouped response joins its rows, then cleans them', () {
      final rows = [
        '  Measure the pond. ',
        '',
        null,
        '$toolCall\n',
        'Then the liner.',
      ];
      check(joinGroupedResponseText(rows))
          .equals('Measure the pond.\n\n$toolCall\n\nThen the liner.');
      check(messageCopyText(rows))
          .equals('Measure the pond.\n\nThen the liner.');
    });
    test('with its thinking, each stretch of it stands where it was, as an '
        'exported chat has it', () {
      const answer =
          '<details type="reasoning" done="true" duration="3">\n'
          '<summary>Thought for 3 seconds</summary>\n'
          '&gt; Is it deep?\n&gt;\n&gt; Perhaps &lt; 2 m.\n</details>\n'
          'Measure it &quot;first&quot;.\n\n$toolCall\n\n'
          '<think>Now the liner.</think>\nThen the liner.';
      check(messageCopyTextWithThinking([answer])).equals(
        '> **Thought for 3 seconds**\n>\n> Is it deep?\n>\n> Perhaps < 2 m.\n\n'
        'Measure it "first".\n\n'
        '> **Thinking**\n>\n> Now the liner.\n\n'
        'Then the liner.',
      );
      check(messageCopyText([answer]))
          .equals('Measure it "first".\n\nThen the liner.');
      // Over a grouped response's rows, too.
      check(messageCopyTextWithThinking(['<think>Hm.</think>', 'Yes. ']))
          .equals('> **Thinking**\n>\n> Hm.\n\nYes.');
      // The label of thinking that goes on, once it is over; others stay.
      for (final (done, label, said) in [
        (true, 'Thinking…', 'Thinking'),
        (true, 'Thinking...', 'Thinking'),
        (false, 'Thinking…', 'Thinking…'),
        (true, 'Thinking of tides…', 'Thinking of tides…'),
      ]) {
        final answer =
            '<details type="reasoning" done="$done">\n'
            '<summary>$label</summary>\n&gt; Hm.\n</details>\nYes.';
        check(messageCopyTextWithThinking([answer]))
            .equals('> **$said**\n>\n> Hm.\n\nYes.');
      }
      // A stray backtick on both sides of a tool doesn't make it code.
      check(
        messageCopyTextWithThinking([
          'A ` b.\n<think>Hm.</think>\n'
              '$toolCall\n\nC ` d.',
        ]),
      ).equals('A ` b.\n\n> **Thinking**\n>\n> Hm.\n\nC ` d.');
      // What only looks like thinking is the answer's.
      const shown = 'Write `<think>` first.';
      check(messageCopyTextWithThinking([shown])).equals(shown);
    });
    test('what a thought quotes stays a quote in it', () {
      const thought = 'They wrote:\n\n> Low tide\n> > at noon?\n\nIt is.';
      final answer = renderSemanticMessageBlocks([
        SemanticDetailsBlock.reasoning(text: thought, done: true),
        const SemanticTextBlock('Yes.'),
      ]);
      check(answerParts(answer).first.body).equals(thought);
      check(messageCopyTextWithThinking([answer])).equals(
        '> **Thinking**\n>\n> They wrote:\n>\n> > Low tide\n> > > at noon?\n'
        '>\n> It is.\n\nYes.',
      );
    });
    test('what a tool or code gave stays out, in the thinking too', () {
      const ran =
          '<details done="true" type="code_interpreter">\n'
          '<summary>Analyzed</summary>\nprint(4)\n</details>';
      for (final (answer, copied) in [
        (
          '<think>Hm.</think>\nMeasure it.\n\n$ran\n\nIt is 4 m.',
          '> **Thinking**\n>\n> Hm.\n\nMeasure it.\n\nIt is 4 m.',
        ),
        // A server told not to look for a model's own tags leaves the tool
        // where the model called it.
        (
          '<think>How deep?\n\n$toolCall\n\n$ran\n\n'
              'See `<details type="tool_calls">`.</think>\nIt is 4 m.',
          '> **Thinking**\n>\n> How deep?\n>\n'
              '> See `<details type="tool_calls">`.\n\nIt is 4 m.',
        ),
        ('<think>\n$toolCall\n</think>\nIt is 4 m.', 'It is 4 m.'),
      ]) {
        check(messageCopyTextWithThinking([answer])).equals(copied);
      }
      check(hasThinking('<think>\n$toolCall\n</think>\nIt is 4 m.')).isFalse();
    });
    test('a link takes its address along from past the thinking', () {
      for (final (answer, copied) in [
        (
          'See [map][m].\n\n<think>Where?</think>\n\n'
              '[m]: https://example.test/map',
          'See [map](https://example.test/map).\n\n'
              '> **Thinking**\n>\n> Where?',
        ),
        (
          '[m]: https://example.test/map\n\n<think>Where?</think>\n\n'
              'See [map][m].\n\n$toolCall\n\n<think>There.</think>Done.',
          '> **Thinking**\n>\n> Where?\n\n'
              'See [map](https://example.test/map).\n\n'
              '> **Thinking**\n>\n> There.\n\nDone.',
        ),
      ]) {
        check(messageCopyTextWithThinking([answer])).equals(copied);
      }
    });
    test('thinking with nothing left to read once cleaned is no quote', () {
      for (final hidden in ['[unused]: https://example.test', '</picture>']) {
        final answer = '<think>$hidden</think>Measure it.';
        check(because: hidden, hasThinking(answer)).isFalse();
        check(
          because: hidden,
          messageCopyTextWithThinking([answer]),
        ).equals('Measure it.');
      }
    });
    test('thinking a provider keeps to itself is none to copy', () {
      for (final (item, copied) in [
        (
          {
            'content': [
              {'type': 'output_text', 'text': 'Is it deep?'},
            ],
          },
          '> **Thought for 3 seconds**\n>\n> Is it deep?\n\nMeasure it.',
        ),
        ({'encrypted_content': 'c2VhbGVk', 'summary': <Object>[]}, null),
      ]) {
        final answer = renderStructuredOutputBlocks(
          parseOpenWebUIStructuredOutput([
            {
              'type': 'reasoning',
              'duration': 3,
              'status': 'completed',
              ...item,
            },
            {
              'type': 'message',
              'content': [
                {'type': 'output_text', 'text': 'Measure it.'},
              ],
            },
          ]),
        );
        check(hasThinking(answer)).equals(copied != null);
        check(messageCopyTextWithThinking([answer]))
            .equals(copied ?? 'Measure it.');
      }
    });
    test('a question is copied exactly as typed', () {
      const typed = '  Is &lt;b&gt; bold?\n\n\n';
      check(messageCopyText([typed], question: true)).equals(typed);
    });
  });

  group('send route', () {
    final file = _file('send_route.json');
    for (final testCase in _list(file['cases'])) {
      test(testCase['name'] as String, () {
        final f = {
          ...file['base'] as Map<String, dynamic>,
          ...testCase['facts'] as Map<String, dynamic>,
        };
        final binding = f['directBinding'] as String?;
        final ChatSendRouteFacts facts = (
          temporaryChat: f['temporaryChat'] as bool,
          othersChat: f['othersChat'] as bool,
          temporaryChatEnabled: f['temporaryChatEnabled'] as bool,
          hasDatabase: f['hasDatabase'] as bool,
          reviewerMode: f['reviewerMode'] as bool,
          modelSelected: f['modelSelected'] as bool,
          hermesModel: f['hermesModel'] as bool,
          libreChatModel: f['libreChatModel'] as bool,
          libreChatChat: f['libreChatChat'] as bool,
          directBinding: binding == null
              ? null
              : DirectModelSource.values.byName(binding),
        );
        check({
          'route': chatSendRoute(facts).name,
          'turnStart': chatSendSignalsTurnStart(facts),
          'takesContext': chatSendTakesContext(facts),
        }).deepEquals(testCase['expected'] as Map<String, dynamic>);
      });
    }
  });
}

Map<String, dynamic> _file(String name) =>
    jsonDecode(File('test/fixtures/transcript/$name').readAsStringSync())
        as Map<String, dynamic>;

List<Map<String, dynamic>> _list(Object? raw) =>
    (raw as List<dynamic>? ?? const []).cast<Map<String, dynamic>>();
