part of 'push_sync.dart';

enum _StopOutcome {
  /// The server took the chat's stop.
  taken,

  /// The account runs a task in the chat, so it was not asked.
  taskRuns,

  /// An answer in the chat waits for a tool's approval, which the stop
  /// would reject, so it was not asked.
  promptWaits,
}

/// The chat's stop for one push, asked at most once. It is chat-wide, so it
/// is asked only while the account runs no task in the chat (another
/// device's answer would stop with it) and no answer there waits for a
/// tool's approval (Open WebUI's stop rejects the call). [onTaken] runs as
/// soon as the server has taken it: the answers it finished changed there.
final class _ChatStop {
  _ChatStop(this._client, this._chatId, {required this.onTaken});

  final SyncApiClient _client;
  final String _chatId;
  final void Function() onTaken;
  Future<_StopOutcome>? _outcome;

  /// Set when an answer stopped here still waits for this stop as the push
  /// ends.
  bool owed = false;

  /// The answers stopped here that the push carries as the server has them:
  /// not sent, so their rows stay as dirty as they were.
  final Set<String> unsent = <String>{};

  /// The server's messages as this push last read them, by id.
  Map<String, MessageRowData> copies = const {};

  bool get asked => _outcome != null;

  /// Asks the stop of the chat as the server holds it, [chat] (a
  /// `ChatResponse`), unless something above says not to. A task list the
  /// server does not answer as one says nothing either way: the push stays
  /// owed. Any other failed request throws as it is, and the push is tried
  /// again.
  Future<_StopOutcome> ask(Map<String, dynamic>? chat) =>
      _outcome ??= () async {
        // Another person's waiting answer is left as it is, so it holds
        // nothing back. Who the session is is asked only when some answer
        // waits.
        if (openWebUiChatStopRejectsPrompt(chat) &&
            openWebUiChatStopRejectsPrompt(
              chat,
              userId: await _client.sessionUserId(),
            )) {
          return _StopOutcome.promptWaits;
        }
        final List<String> running;
        try {
          running = await _client.getChatTaskIds(_chatId);
        } on FormatException catch (error) {
          throw _AnswersOwed(_chatId, 'no task list: ${error.message}');
        }
        if (running.isNotEmpty) return _StopOutcome.taskRuns;
        await _client.stopChatTasks(_chatId);
        onTaken();
        return _StopOutcome.taken;
      }();
}

/// The answers [rows] sent finished that [response], the chat as the
/// server stored it, still holds as not done.
Set<String> _answersKeptUnfinished(
  ChatRows rows,
  Map<String, dynamic> response,
) {
  final stored = PushSync._serverMessages(rows.chat.id, response['chat']);
  return {
    for (final message in rows.messages)
      if (message.role == 'assistant' &&
          message.payload['done'] == true &&
          stored[message.id]?.payload['done'] == false)
        message.id,
  };
}

/// Those of the answers [ids], finished here, that a save of [rows] can only
/// harm: over the server's [copies] they say nothing new. Between that read and
/// the save the server may write the rest of one, and a save that names a
/// finished answer replaces it. One it held unfinished it takes from no save,
/// so naming it does something only when the server has finished it since.
List<MessageRowData> _addingNothing(
  ChatRows rows,
  Set<String> ids,
  Map<String, MessageRowData> copies,
) => [
  for (final message in rows.messages)
    if (ids.contains(message.id))
      if (copies[message.id] case final copy?
          when copy.payload['done'] == false || !_addsTo(message, copy))
        message,
];

/// Whether the server has finished one of the answers [leftOut] of a save since
/// it was read, with less than this device holds: it is still to be sent.
bool _finishedShort(
  List<MessageRowData> leftOut,
  Map<String, MessageRowData> copies,
) => leftOut.any(
  (message) => switch (copies[message.id]) {
    final copy? => copy.payload['done'] == true && _addsTo(message, copy),
    null => false,
  },
);

/// Whether [message] has anything for the server's finished [copy] of it: more
/// or other text, or something shown with it, as it goes out
/// ([withoutDeviceText], [withoutAnswerFailures]). Fields of this app's own,
/// and those the server drops, are nothing to it.
bool _addsTo(MessageRowData message, MessageRowData copy) {
  final sent = PushSync._finishedOver(message, copy);
  final payload =
      withoutDeviceText(withoutAnswerFailures(sent.payload))! as Map;
  return PushSync._showsOther(sent, copy) ||
      _shownBeside.any((field) => !_holds(copy.payload[field], payload[field]));
}

/// Whether the server's [stored] field has all of [ours]: of a list, each of
/// its entries.
bool _holds(Object? stored, Object? ours) {
  const equality = PushSync._deepEquality;
  return switch (ours) {
    null || '' || [] => true,
    final Map map when map.values.every((v) => v == null || v == '') => true,
    final List list when stored is List => list.every(
      (entry) => stored.any((other) => equality.equals(entry, other)),
    ),
    _ => equality.equals(ours, stored),
  };
}

const _shownBeside = [
  'error',
  'usage',
  'statusHistory',
  'annotation',
  'feedbackId',
  ...answerParts,
];

/// Takes the messages [ids] out of [blob]. The server keeps a message a save
/// leaves out, in its place.
void _leaveOut(Map<String, dynamic> blob, Set<String> ids) {
  final history = blob['history'];
  final messages = history is Map ? history['messages'] : null;
  if (messages is! Map) return;
  ids.forEach(messages.remove);
}

/// A push whose answers the server still holds unfinished until the chat's
/// stop may be asked: not a failure, so it spends no attempt and goes again
/// at the next drain from a second on, such as the one a change of the chat
/// prompts when what held it up ends.
class _AnswersOwed implements OutboxDeferralException {
  const _AnswersOwed(this.chatId, this.reason);

  final String chatId;
  final String reason;

  @override
  String toString() => 'unfinished answers owed to chat $chatId: $reason';
}
