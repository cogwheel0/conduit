import 'package:uuid/uuid.dart';

import '../../../models/chat_message.dart';
import 'hermes_decision_projection.dart';
import 'hermes_kept_turn.dart' show hermesRowsEndInWords;
import 'hermes_message_mapper.dart';
import 'hermes_pending_decision_store.dart';
import 'hermes_run_transport.dart';

/// [messages], a gateway's session [sessionId] as it is stored, with the turn it runs
/// [after] a row of them as one answer that is being written, and on it what it
/// [waits] for the person on. No device of ours has that turn: something else began it.
///
/// Hermes stores a row for each step of a turn. The answer keeps one id across them,
/// so that whoever shows it goes on with the same one. It is whole once the session
/// isn't [running], or the next question is there.
List<ChatMessage> withHermesRunningAnswer(
  List<ChatMessage> messages, {
  required String sessionId,
  required String modelId,
  required int after,
  required bool running,
  List<HermesPendingDesktopDecision> waits = const [],
}) {
  final before = messages
      .takeWhile((message) => (hermesChatMessageRowId(message) ?? 0) <= after)
      .toList();
  final steps = messages
      .skip(before.length)
      .takeWhile((message) => message.role != 'user')
      .toList();
  final next = messages.skip(before.length + steps.length);
  if (next.isNotEmpty) running = false;
  final card = running
      ? hermesPendingDesktopDecisionMessages(
          waits,
          modelId: modelId,
        ).firstOrNull?.metadata
      : null;
  return [
    ...before,
    ChatMessage(
      id: const Uuid().v5(
        Namespace.url.value,
        'conduit:hermes-desktop:$sessionId:running:$after',
      ),
      role: 'assistant',
      content: [
        for (final step in steps)
          if (step.content.trim().isNotEmpty) step.content,
      ].join('\n\n'),
      timestamp: steps.firstOrNull?.timestamp ?? DateTime.now(),
      model: steps.lastOrNull?.model ?? modelId,
      isStreaming: running,
      statusHistory: [for (final step in steps) ...step.statusHistory],
      files: switch ([for (final step in steps) ...?step.files]) {
        [] => null,
        final files => files,
      },
      error: running ? null : steps.lastOrNull?.error,
      metadata: {
        // The places of its thoughts are those in the text of one row.
        if (steps.length == 1) ...?steps.single.metadata,
        'transport': kHermesTransport,
        'hermesSessionId': sessionId,
        if (running) kHermesRestoredDesktopRunningMetadataKey: true,
        ...?card,
      },
    ),
    ...next,
  ];
}

/// [answer], one of [withHermesRunningAnswer], as far as it came: nobody tells more of
/// it here.
ChatMessage hermesRunningAnswerLeft(ChatMessage answer) => answer.copyWith(
  isStreaming: false,
  metadata: {...?answer.metadata}
    ..remove(kHermesRestoredDesktopRunningMetadataKey)
    ..remove(kHermesApprovalMeta)
    ..remove(kHermesDecisionMeta),
);

/// The row of [messages], a session's transcript, after which the turn that it runs
/// begins: the last question, or an answer that was whole before. 0 for none.
int hermesRunningTurnAfter(List<ChatMessage> messages) {
  var from = messages.length;
  while (from > 0 && messages[from - 1].role != 'user') {
    if (from < messages.length &&
        hermesRowsEndInWords(messages.sublist(from - 1, from))) {
      break;
    }
    from--;
  }
  return from == 0 ? 0 : hermesChatMessageRowId(messages[from - 1]) ?? 0;
}
