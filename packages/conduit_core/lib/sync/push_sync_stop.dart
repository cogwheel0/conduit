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
