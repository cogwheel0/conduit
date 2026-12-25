part of 'push_sync.dart';

/// A chat's pin and archive, which the server only toggles.
extension _Flags on PushSync {
  Future<void> _setChatPinned(
    SyncApiClient client,
    String chatId, {
    required bool desired,
  }) async {
    var livePinned = await client.getChatPinned(chatId);
    if (livePinned != desired) {
      final taken = await client.togglePin(chatId) != null;
      try {
        livePinned = await client.getChatPinned(chatId);
      } on SyncTerminalException {
        // Only the look at a pin the server took is refused.
        if (!taken) rethrow;
        return;
      }
    }
    if (livePinned != desired) {
      DebugLogger.warning(
        'pin-confirm-mismatch',
        scope: 'sync/push',
        data: {'chatId': chatId, 'desired': desired, 'actual': livePinned},
      );
      await _storeChatPinMirror(chatId, livePinned);
    }
  }

  Future<void> _setChatArchived(
    SyncApiClient client,
    String chatId, {
    required bool desired,
    Map<String, dynamic>? initialRaw,
  }) async {
    var liveRaw = initialRaw ?? await client.getChatRaw(chatId);
    if (liveRaw == null) {
      DebugLogger.warning(
        'archive-confirm-404',
        scope: 'sync/push',
        data: {'chatId': chatId},
      );
      return;
    }

    var liveArchived = liveRaw['archived'] == true;
    if (liveArchived != desired) {
      await client.toggleArchive(chatId);
      liveRaw = await client.getChatRaw(chatId);
      if (liveRaw == null) {
        DebugLogger.warning(
          'archive-post-toggle-404',
          scope: 'sync/push',
          data: {'chatId': chatId},
        );
        return;
      }
      liveArchived = liveRaw['archived'] == true;
    }

    if (liveArchived != desired) {
      DebugLogger.warning(
        'archive-confirm-mismatch',
        scope: 'sync/push',
        data: {'chatId': chatId, 'desired': desired, 'actual': liveArchived},
      );
      await _storeChatArchiveMirror(chatId, liveArchived);
    }
  }

  Future<void> _storeChatArchiveMirror(String chatId, bool archived) {
    return (_db.update(_db.chats)..where((t) => t.id.equals(chatId))).write(
      ChatsCompanion(archived: Value(archived)),
    );
  }

  Future<void> _storeChatPinMirror(String chatId, bool pinned) {
    return (_db.update(_db.chats)..where((t) => t.id.equals(chatId))).write(
      ChatsCompanion(pinned: Value(pinned)),
    );
  }
}
