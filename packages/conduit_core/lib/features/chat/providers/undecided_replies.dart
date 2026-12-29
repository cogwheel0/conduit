import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider;
import 'package:riverpod/riverpod.dart';

/// Replies in other people's shared chats that may have arrived, by the chat's
/// id: each its question and the answer that says so. Nothing of such a chat is
/// stored, so they are kept here: while the app runs, and for the sign-in they
/// were sent under.
final undecidedRepliesProvider = Provider<Map<String, List<List<ChatMessage>>>>(
  (ref) {
    ref.watch(openWebUiAuthSessionEpochProvider);
    return {};
  },
);

/// [chat], just read from the server as [response], followed by those of
/// [undecided] that the server doesn't have. The others are decided, and go.
Conversation withUndecidedReplies(
  Map<String, List<List<ChatMessage>>> undecided,
  Conversation chat,
  Map<String, dynamic>? response,
) {
  final replies = undecided[chat.id];
  if (replies == null) return chat;
  // Somebody may have gone on from an earlier message since.
  final stored = switch (response) {
    {'chat': {'history': {'messages': final Map messages}}} => messages,
    _ => const <String, Object?>{},
  };
  replies.removeWhere(
    (reply) =>
        stored.containsKey(reply.first.id) ||
        chat.messages.any((message) => message.id == reply.first.id),
  );
  return chat.copyWith(
    messages: [...chat.messages, for (final reply in replies) ...reply],
  );
}
