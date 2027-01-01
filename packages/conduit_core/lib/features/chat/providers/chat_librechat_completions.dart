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

/// Fetches [conversationId] into the LibreChat database, after a turn ended, and
/// tries again where that fails and the server had [taken] the turn: a new chat's
/// messages are not on this device yet.
Future<void> _keepLibreChatConversation(
  LibreChatSyncEngine? engine,
  String conversationId,
  Future<void> Function(Duration) sleep, {
  required bool taken,
}) async {
  for (final wait in const [1, 2, 4, 8, null]) {
    final read = await _pullLibreChatConversation(engine, conversationId);
    if (read != null || !taken || wait == null || engine!.isClosed) return;
    await sleep(Duration(seconds: wait));
    if (engine.isClosed) return;
  }
}

/// Fetches [conversationId] into the LibreChat database: whether the server has it,
/// null where that could not be read.
Future<bool?> _pullLibreChatConversation(
  LibreChatSyncEngine? engine,
  String conversationId,
) async {
  try {
    return await engine?.pullChat(conversationId) ?? false;
  } catch (error, stackTrace) {
    DebugLogger.error(
      'pull-after-turn-failed',
      scope: 'librechat/turn',
      error: error,
      stackTrace: stackTrace,
    );
    return null;
  }
}
