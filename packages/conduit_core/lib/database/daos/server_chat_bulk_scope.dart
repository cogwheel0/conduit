import 'package:meta/meta.dart';

/// What an account-wide server action reaches in the local copy, and which
/// local work it would take with it. Counts are of chats, not of operations.
@immutable
class ServerChatBulkScope {
  const ServerChatBulkScope({
    required this.serverChats,
    required this.unsyncedEdits,
    required this.queuedResponses,
    required this.chatsWithUnsentWork,
    required this.runningResponses,
    required this.pendingDeletes,
    required this.localOnlyChatIds,
    this.unsentWork = const <String>{},
  });

  /// Stored chats the action reaches: server ids this account owns.
  final int serverChats;

  /// Reached chats holding an edit, or a create the server does not have yet.
  final int unsyncedEdits;

  /// Reached chats with a response queued, parked or running.
  final int queuedResponses;

  /// Reached chats with either, each counted once: a chat with both an
  /// unsent edit and a queued response is one chat.
  final int chatsWithUnsentWork;

  /// Of [queuedResponses], those whose request is in flight now.
  final int runningResponses;

  /// Reached chats the user already deleted that the server has yet to hear.
  final int pendingDeletes;

  /// Chats that exist only on this device. The action never reaches them.
  final List<String> localOnlyChatIds;

  /// Opaque entries representing unsent work on reached chats: each unsynced
  /// chat's content digest and each pending outbox op's identity and payload
  /// digest.
  final Set<String> unsentWork;

  /// Whether deleting the reached chats would discard work not on the server.
  bool get hasWorkTheServerLacks => unsyncedEdits > 0 || queuedResponses > 0;
}
