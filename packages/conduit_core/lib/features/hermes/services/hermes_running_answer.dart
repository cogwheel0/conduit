import 'package:uuid/uuid.dart';

import '../../../models/chat_message.dart';
import '../models/hermes_queued_turn.dart';
import 'hermes_decision_projection.dart';
import 'hermes_kept_turn.dart' show hermesRowsEndInWords;
import 'hermes_message_mapper.dart';
import 'hermes_pending_decision_store.dart';
import 'hermes_run_transport.dart';

/// Where a turn that a gateway runs stands in its session's transcript: its [key] there,
/// the row it comes [after], and its question's words while that isn't stored yet.
typedef HermesTurnPlace = ({String key, int after, String? unstored});

/// The place in [messages], a session's transcript, of the turn that its gateway says is
/// [running]. An older one names none: then it is the turn of the last question.
HermesTurnPlace hermesTurnPlace(
  List<ChatMessage> messages,
  HermesQueuedTurn? running,
) {
  final asked = messages.lastIndexWhere((message) => message.role == 'user');
  final question = asked < 0 ? 0 : hermesChatMessageRowId(messages[asked]) ?? 0;
  final words = running?.text.trim() ?? '';
  final isOver = messages.isEmpty || hermesRowsEndInWords(messages);
  final isAnother =
      words.isNotEmpty &&
      (asked < 0 ||
          !hermesSameQuestion(
            messages[asked],
            ChatMessage(
              id: '',
              role: 'user',
              content: words,
              timestamp: messages[asked].timestamp,
              // It can have been sent with files.
              attachmentIds: const [''],
            ),
          ));
  final after = switch (running) {
    // Its question is still to be stored, or is none that is shown: it comes after all
    // that is there and whole.
    _? when isOver && (isAnother || words.isEmpty) => _newestRow(messages),
    _ => question,
  };
  return (
    key: running?.id ?? 'after-$after',
    after: after,
    unstored: isOver && isAnother ? words : null,
  );
}

int _newestRow(List<ChatMessage> messages) =>
    messages.map(hermesChatMessageRowId).nonNulls.lastOrNull ?? 0;

/// [place] in [messages], the transcript read again: its question can be stored by now.
HermesTurnPlace hermesTurnPlaceNow(
  List<ChatMessage> messages,
  HermesTurnPlace place,
) {
  if (place.unstored == null) return place;
  final question = messages
      .where((message) => message.role == 'user')
      .map(hermesChatMessageRowId)
      .nonNulls
      .where((row) => row > place.after)
      .firstOrNull;
  return question == null
      ? place
      : (key: place.key, after: question, unstored: null);
}

/// Whether [messages] still have the turn at [place], which was over: an undo or a
/// checkpoint takes it off, and a page can begin after it.
bool hasHermesTurn(List<ChatMessage> messages, HermesTurnPlace place) {
  final at = messages.indexWhere(
    (message) => hermesChatMessageRowId(message) == place.after,
  );
  final next = messages.elementAtOrNull(at + 1);
  return (at >= 0 || place.after == 0) && next != null && next.role != 'user';
}

/// [messages], a gateway's session [sessionId] as it is stored, with the turn at [place]
/// as one answer that is being written, and on it what it [waits] for the person on. No
/// device of ours has that turn: something else began it.
///
/// Hermes stores a row for each step of a turn. The answer keeps one id across them,
/// so that whoever shows it goes on with the same one. It is whole once the turn isn't
/// [running], or the next question is there. Until then what it has [said] stands after
/// the steps, as far as those don't have it yet.
List<ChatMessage> withHermesRunningAnswer(
  List<ChatMessage> messages, {
  required String sessionId,
  required String modelId,
  required HermesTurnPlace place,
  required bool running,
  List<HermesPendingDesktopDecision> waits = const [],
  List<String> said = const [],
}) {
  final before = messages
      .takeWhile(
        (message) => (hermesChatMessageRowId(message) ?? 0) <= place.after,
      )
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
  final stored = _letters(steps.map((step) => step.content).join());
  String idOf(String what) => const Uuid().v5(
    Namespace.url.value,
    'conduit:hermes-desktop:$sessionId:$what:${place.key}',
  );
  return [
    ...before,
    if (place.unstored case final words? when running)
      ChatMessage(
        id: idOf('question'),
        role: 'user',
        content: words,
        timestamp: DateTime.now(),
        model: modelId,
      ),
    ChatMessage(
      id: idOf('running'),
      role: 'assistant',
      content: [
        for (final step in steps)
          if (step.content.trim().isNotEmpty) step.content,
        if (running)
          for (final part in said)
            if (!stored.contains(_letters(part))) part.trim(),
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
        if (running) kHermesRestoredDesktopRunningMetadataKey: _wholeTurn,
        ...?card,
      },
    ),
    ...next,
  ];
}

/// [text] without its white space, which Hermes stores otherwise than it streams it.
String _letters(String text) => text.replaceAll(RegExp(r'\s+'), '');

/// [answer], one of [withHermesRunningAnswer], as far as it came: nobody tells more of
/// it here.
ChatMessage hermesRunningAnswerLeft(ChatMessage answer) => answer.copyWith(
  isStreaming: false,
  metadata: {...?answer.metadata}
    ..remove(kHermesRestoredDesktopRunningMetadataKey)
    ..remove(kHermesApprovalMeta)
    ..remove(kHermesDecisionMeta),
);

const _wholeTurn = 'turn';

/// Whether [message] is an answer of [withHermesRunningAnswer] that is being written,
/// which stands for all steps of its turn.
bool isHermesRunningAnswer(ChatMessage message) =>
    message.metadata?[kHermesRestoredDesktopRunningMetadataKey] == _wholeTurn;

/// [messages], a chat whose last answer runs ([restoreHermesDesktopRunningMessage]), once
/// that turn is over: its answer as far as it is there, and nothing it waited for.
List<ChatMessage> hermesMessagesOnceOver(List<ChatMessage> messages) => [
  for (final message in messages)
    if (message.metadata?['restoredDesktopDecision'] != true &&
        !isRestoredHermesDesktopRunningPlaceholder(message))
      isRestoredHermesDesktopRunningMessage(message)
          ? hermesRunningAnswerLeft(message)
          : message,
];

/// [messages] without those of the turn that comes after [turn], from its question on: the
/// chat can have been read since that began. All of them where [turn] isn't known.
List<ChatMessage> hermesMessagesThrough(
  List<ChatMessage> messages,
  HermesTurnRows? turn,
) {
  if (turn == null) return messages;
  final next = messages.indexWhere(
    (message) =>
        message.role == 'user' &&
        (hermesChatMessageRowId(message) ?? 0) > turn.last,
  );
  return next < 0 ? messages : messages.sublist(0, next);
}

/// The row of the last question in [messages].
int? hermesLastQuestionRow(Iterable<ChatMessage> messages) {
  final asked = messages.where((message) => message.role == 'user').lastOrNull;
  return asked == null ? null : hermesChatMessageRowId(asked);
}

/// [messages], up to [question], with their last answer as [stored], the session's
/// transcript from that answer's question on, has it: the rows of [turn]. Where the
/// gateway named none, it is what follows the last question. The chat can have been read
/// since [question] was stored: then they end in it, and it goes, for no answer follows it
/// there.
List<ChatMessage> withHermesAnswerRead(
  List<ChatMessage> messages,
  List<ChatMessage> stored, {
  required ChatMessage question,
  HermesTurnRows? turn,
}) {
  final after = turn?.asked ?? hermesLastQuestionRow(messages);
  final asked = messages.lastIndexWhere(
    (message) => after != null && hermesChatMessageRowId(message) == after,
  );
  if (after == null) return messages;
  if (asked < 0) {
    // The chat was opened so late in the answer that it begins within that.
    final from = stored.indexWhere(
      (message) => hermesChatMessageRowId(message) == after,
    );
    return from < 0 ||
            messages.any(
              (message) => (hermesChatMessageRowId(message) ?? 0) < after,
            )
        ? messages
        : keepHermesMessageIds(
            hermesMessagesThrough(stored.sublist(from), turn),
            messages,
          );
  }
  final rows = stored.where(
    (message) => (hermesChatMessageRowId(message) ?? 0) > after,
  );
  final answer = turn == null
      ? rows.takeWhile((message) => message.role != 'user').toList()
      : hermesMessagesThrough(rows.toList(), turn);
  if (answer.isEmpty) {
    return turn == null && hermesSameQuestion(messages[asked], question)
        ? messages.sublist(0, asked)
        : messages;
  }
  return [
    ...messages.take(asked + 1),
    ...keepHermesMessageIds(answer, messages.sublist(asked + 1)),
  ];
}
