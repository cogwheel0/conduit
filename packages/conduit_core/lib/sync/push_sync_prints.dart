part of 'push_sync.dart';

/// What a push of a chat learns of the server's copy ([Messages.serverPrint]):
/// nothing is known from before the first request that may change it, a Stop or
/// a save, until the server has answered with what it holds. A request that
/// fails may have reached it all the same.
extension _ServerCopy on PushSync {
  /// What each of [messages] says as stored, by id ([messagePrint]): worked
  /// out off this isolate for a long chat.
  Future<Map<String, String>> _printsOf(List<MessageRow> messages) async {
    final stored = [for (final row in messages) storedMessage(row)];
    final offload = _printsOffload;
    var length = 0;
    final long =
        messages.length > kLocalConversationWorkerThreshold ||
        messages.any(
          (row) =>
              (length += row.payload.length) >
              kLocalConversationWorkerPayloadThreshold,
        );
    return offload != null && long
        ? await offload(stored)
        : storedMessagePrints(stored);
  }

  /// Before a save of [chatId], stored as [messages]. Counts those that say
  /// something else than the server's copy though no write marked them as
  /// changed here, but for the answers [finishedHere], which a push looks after
  /// itself.
  Future<void> _beforeSave(
    String chatId,
    List<MessageRow> messages,
    Map<String, String> prints,
    Set<String> finishedHere,
  ) async {
    final unmarked = messages
        .where(
          (row) =>
              row.serverPrint != null &&
              row.serverPrint != prints[row.id] &&
              !row.dirty &&
              !finishedHere.contains(row.id),
        )
        .length;
    if (unmarked > 0) {
      DebugLogger.warning(
        'unmarked-changes',
        scope: 'sync/push',
        data: {'count': unmarked},
      );
    }
    await _db.messagesDao.forgetServerCopy(chatId);
  }

  /// After a save of [chatId], [stored] here with [prints] as it began: the
  /// server is known to have each message that its answer, [landed], shows as
  /// it says here, in the same place. One that went out as another copy
  /// ([sent]) may be stored as that by now, and is read again.
  Future<void> _afterSave(
    String chatId,
    ChatRows stored,
    Map<String, String> prints,
    Map<String, MessageRowData>? landed, {
    Iterable<MessageRowData> sent = const [],
  }) async {
    final now = {
      for (final message in stored.messages)
        message.id: (
          print: prints[message.id],
          parentId: message.parentId,
          payload: message.payload,
        ),
    };
    for (final message in sent) {
      if (identical(message.payload, now[message.id]?.payload)) continue;
      final row = await _db.messagesDao.getMessage(chatId, message.id);
      final payload = row == null ? null : jsonDecode(row.payload);
      if (payload is! Map<String, dynamic>) continue;
      now[message.id] = (
        print: messagePrint(payload, row!.parentId),
        parentId: row.parentId,
        payload: payload,
      );
    }
    await _db.messagesDao.noteServerCopy(chatId, {
      for (final MapEntry(key: id, value: (:print, :parentId, :payload))
          in now.entries)
        if (landed?[id] case final copy?
            when copy.parentId == parentId && _has(copy, payload))
          id: ?print,
    });
  }

  /// Whether the server's [copy] has all that [message], one's JSON, says. It
  /// adds to a message what it knows itself, such as who wrote it.
  static bool _has(MessageRowData copy, Map<String, dynamic> message) {
    final there = asSent(copy.payload);
    return asSent(message).entries.every(
      (said) =>
          const {'childrenIds', 'parentId'}.contains(said.key) ||
          PushSync._deepEquality.equals(there[said.key], said.value),
    );
  }
}
