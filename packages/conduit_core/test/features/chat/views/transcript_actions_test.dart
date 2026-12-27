import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart';
import 'package:conduit_core/features/chat/views/transcript_actions.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:test/test.dart';

/// Runs the shared cases for a transcript's actions in
/// `test/fixtures/transcript/`, which a Swift chat page is held to as well.
void main() {
  group('footer actions', () {
    final file = _file('footer_actions.json');
    for (final testCase in _list(file['cases'])) {
      test(testCase['name'] as String, () {
        final f = {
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
