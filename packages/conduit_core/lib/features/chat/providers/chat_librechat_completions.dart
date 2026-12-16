part of 'chat_providers.dart';

/// A LibreChat reply this app followed that finished, or failed, on its
/// own: one stopped never comes.
final class LibreChatTurnCompletion {
  const LibreChatTurnCompletion({
    required this.accountId,
    required this.conversationId,
    required this.message,
    this.title,
  });

  /// The LibreChat account the reply was written for.
  final String accountId;

  /// The chat, as the server names it.
  final String conversationId;

  /// The reply: its content, or its error.
  final ChatMessage message;

  /// The chat's title, when known.
  final String? title;

  bool get failed => message.error != null;
}

/// Every scope's registry announces here, the root's included: a chat
/// session scope never overrides it.
final _libreChatCompletionsProvider =
    Provider<StreamController<LibreChatTurnCompletion>>((ref) {
      final completions = StreamController<LibreChatTurnCompletion>.broadcast();
      ref.onDispose(completions.close);
      return completions;
    });

/// LibreChat replies as they end without being stopped, from every chat
/// scope. No server pushes about them.
final libreChatTurnCompletionsProvider =
    Provider<Stream<LibreChatTurnCompletion>>(
      (ref) => ref.watch(_libreChatCompletionsProvider).stream,
    );

extension on LibreChatRunRegistry {
  void _announceCompletion(LibreChatRun run, {String? title}) {
    final accountId = run.accountId;
    final conversationId = run.conversationId;
    final message = run.assistant;
    if (run._stopRequested ||
        accountId == null ||
        conversationId == null ||
        message == null) {
      return;
    }
    _ref
        .read(_libreChatCompletionsProvider)
        .add(
          LibreChatTurnCompletion(
            accountId: accountId,
            conversationId: conversationId,
            message: message,
            title: title,
          ),
        );
  }
}
