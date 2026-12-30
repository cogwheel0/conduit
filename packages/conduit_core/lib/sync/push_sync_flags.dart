part of 'push_sync.dart';

/// A chat's pin and archive, which the server only toggles.
extension _Flags on PushSync {
  /// The server answered a switch with a 404, and it is as it was.
  static const _notTaken = SyncTerminalException(
    statusCode: 404,
    message: 'the change of the chat was not taken',
  );

  Future<void> _setChatPinned(
    SyncApiClient client,
    String chatId, {
    required bool desired,
    int? opSeq,
  }) async {
    var livePinned = await client.getChatPinned(chatId);
    var taken = true;
    if (livePinned != desired) {
      taken = await client.togglePin(chatId) != null;
      try {
        livePinned = await client.getChatPinned(chatId);
      } on SyncTerminalException {
        // Only the look at a pin the server took is refused.
        if (!taken) rethrow;
        return;
      }
    }
    if (livePinned != desired) {
      if (!taken) throw _notTaken;
      DebugLogger.warning(
        'pin-confirm-mismatch',
        scope: 'sync/push',
        data: {'chatId': chatId, 'desired': desired, 'actual': livePinned},
      );
      await _storeServerPlace(chatId, pinned: livePinned, opSeq: opSeq);
    }
  }

  Future<void> _setChatArchived(
    SyncApiClient client,
    String chatId, {
    required bool desired,
    Map<String, dynamic>? initialRaw,
    int? opSeq,
    bool alone = false,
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
    var taken = true;
    if (liveArchived != desired) {
      taken = await client.toggleArchive(chatId) != null;
      liveRaw = await client.getChatRaw(chatId);
      if (liveRaw == null) {
        DebugLogger.warning(
          'archive-post-toggle-404',
          scope: 'sync/push',
          data: {'chatId': chatId},
        );
        if (alone) throw _PushPlace._notFoundNow(chatId);
        return;
      }
      liveArchived = liveRaw['archived'] == true;
    }
    // The server takes a chat out of its folder with either, which an earlier
    // try may have asked for without hearing of it.
    if (opSeq != null) {
      await _storeServerPlace(
        chatId,
        folderId: Value(liveRaw['folder_id'] as String?),
        opSeq: opSeq,
      );
    }

    if (liveArchived != desired) {
      if (!taken) throw _notTaken;
      DebugLogger.warning(
        'archive-confirm-mismatch',
        scope: 'sync/push',
        data: {'chatId': chatId, 'desired': desired, 'actual': liveArchived},
      );
      await _storeServerPlace(chatId, archived: liveArchived, opSeq: opSeq);
    }
  }

  /// Stores what the server says, but for what was changed here again since the
  /// update [opSeq] was queued.
  Future<void> _storeServerPlace(
    String chatId, {
    bool? pinned,
    bool? archived,
    Value<String?> folderId = const Value.absent(),
    required int? opSeq,
  }) async {
    if (opSeq != null) {
      await _db.chatsDao.applyServerPinAndArchive(
        chatId,
        pinned: pinned,
        archived: archived,
        folderId: folderId,
        settledSeq: opSeq,
      );
      return;
    }
    await _db.chatsDao.updateEnvelope(
      chatId,
      pinned: Value.absentIfNull(pinned),
      archived: Value.absentIfNull(archived),
      folderId: folderId,
    );
  }
}
