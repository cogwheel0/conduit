part of 'chat_providers.dart';

/// Writes the demo's answer [id] word by word, as a server's comes, until it is
/// stopped or its chat is left.
Future<void> _writeDemoAnswer(dynamic ref, String text, String id) async {
  final notifier = ref.read(chatMessagesProvider.notifier);
  for (final word in text.split(' ')) {
    await Future<void>.delayed(const Duration(milliseconds: 40));
    final last =
        (ref.read(chatMessagesProvider) as List<ChatMessage>).lastOrNull;
    if (last?.id != id) return;
    if (!last!.isStreaming) break;
    notifier.appendToLastMessage('$word ');
  }
  notifier.finishStreaming();
  await _saveConversationLocally(ref);
}

// Fallback: Save current conversation to local storage
Future<void> _saveConversationLocally(dynamic ref) async {
  var ownerDisposed = false;
  if (ref is Ref) {
    ref.onDispose(() => ownerDisposed = true);
  }
  final dynamic ownerContext = _isWidgetRef(ref) ? ref.context : null;

  try {
    final messages = ref.read(chatMessagesProvider);
    final activeConversation = ref.read(activeConversationProvider);

    if (messages.isEmpty) return;

    // Create or update conversation locally
    final conversation =
        activeConversation ??
        Conversation(
          id: const Uuid().v4(),
          title: _generateConversationTitle(messages),
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
          messages: messages,
        );

    final copiedConversation = conversation.copyWith(
      messages: messages,
      updatedAt: DateTime.now(),
    );
    final updatedConversation = activeConversation == null
        ? copiedConversation
        : inheritNativeHermesConversationProvenance(
            activeConversation,
            copiedConversation,
          );

    final db = _readAppDatabaseOrNull(ref);
    if (db != null && !isTemporaryChat(updatedConversation.id)) {
      final lastReadAt = updatedConversation.lastReadAt;
      // ChatLocks discipline: serialize with pull merges / turn echoes so a
      // stale optimistic stub can never overwrite a just-merged server row.
      final ChatLocks locks = ref.read(chatLocksProvider);
      await locks.runExclusive(updatedConversation.id, () async {
        await db.chatsDao.upsertEnvelopeStub(
          activityOnlyIfPresent: true,
          id: updatedConversation.id,
          title: updatedConversation.title,
          createdAt:
              updatedConversation.createdAt.millisecondsSinceEpoch ~/ 1000,
          updatedAt:
              updatedConversation.updatedAt.millisecondsSinceEpoch ~/ 1000,
          pinned: updatedConversation.pinned,
          archived: updatedConversation.archived,
          folderId: Value(updatedConversation.folderId),
          lastReadAt: lastReadAt == null
              ? null
              : lastReadAt.millisecondsSinceEpoch ~/ 1000,
        );
      });
    }

    // This helper can outlive a voice-mode/service notifier while awaiting the
    // database lock. Once that owner is gone, its completion must not mutate
    // app state or schedule another pull through the disposed Ref.
    if (ownerDisposed || (ownerContext != null && !ownerContext.mounted)) {
      return;
    }
    if (ref.read(reviewerModeProvider)) {
      // Read again, the demo's list would be without it. Nothing keeps a read there.
      final kept = updatedConversation.copyWith(
        title: updatedConversation.title == kNewChatTitle
            ? _generateConversationTitle(messages)
            : updatedConversation.title,
        lastReadAt: updatedConversation.updatedAt,
      );
      ref.read(activeConversationProvider.notifier).set(kept);
      ref.read(conversationsProvider.notifier).upsertConversation(kept);
      return;
    }
    ref.read(activeConversationProvider.notifier).set(updatedConversation);
    refreshConversationsCache(ref);
  } catch (e) {
    DebugLogger.error(
      'Failed to save conversation locally',
      scope: 'chat/providers',
      error: e,
    );
  }
}

String _generateConversationTitle(List<ChatMessage> messages) {
  final firstUserMessage = messages.firstWhere(
    (msg) => msg.role == 'user',
    orElse: () => ChatMessage(
      id: '',
      role: 'user',
      content: 'New Chat',
      timestamp: DateTime.now(),
    ),
  );

  // Use first 50 characters of the first user message as title
  final title = firstUserMessage.content.length > 50
      ? '${firstUserMessage.content.substring(0, 50)}...'
      : firstUserMessage.content;

  return title.isEmpty ? 'New Chat' : title;
}
