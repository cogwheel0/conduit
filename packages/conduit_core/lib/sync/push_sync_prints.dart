part of 'push_sync.dart';

/// What a save of a chat learns of the server's copy ([Messages.serverPrint]).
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

  /// Before a save sends [messages] of [chatId]: of those that say something
  /// else than the server's copy, that copy is not known from now on. A save
  /// that fails may have reached the server all the same.
  ///
  /// Counts those among them that no write marked as changed here, but for the
  /// answers [finishedHere], which a push looks after itself.
  Future<void> _beforeSave(
    String chatId,
    List<MessageRow> messages,
    Map<String, String> prints,
    Set<String> finishedHere,
  ) async {
    final changed = [
      for (final row in messages)
        if (row.serverPrint != null && row.serverPrint != prints[row.id]) row,
    ];
    final unmarked = changed
        .where((row) => !row.dirty && !finishedHere.contains(row.id))
        .length;
    if (unmarked > 0) {
      DebugLogger.warning(
        'unmarked-changes',
        scope: 'sync/push',
        data: {'count': unmarked},
      );
    }
    await _db.messagesDao.forgetServerCopy(chatId, [
      for (final row in changed) row.id,
    ]);
  }

  /// After a save of [chatId], stored as [messages] and [sent]: what the
  /// server is known to have by [landed], the chat as it answered. One that
  /// said nothing new is known still, while the server has it at all; any
  /// other, and an answer [finishedHere], which may have gone as another copy,
  /// only when the answer holds what it says.
  Future<void> _afterSave(
    String chatId,
    List<MessageRow> messages,
    ChatRows sent,
    Map<String, String> prints,
    Map<String, MessageRowData>? landed, {
    Set<String> finishedHere = const {},
  }) {
    final known = {
      for (final row in messages)
        if (row.serverPrint != null &&
            row.serverPrint == prints[row.id] &&
            !finishedHere.contains(row.id))
          row.id,
    };
    return _db.messagesDao.noteServerCopy(chatId, {
      if (landed != null)
        for (final message in sent.messages)
          if ((prints[message.id], landed[message.id])
              case (final String print, final MessageRowData copy)
              when known.contains(message.id) || _has(copy, message))
            message.id: print,
    });
  }

  /// Whether the server's [copy] has all that [message] says. It adds to a
  /// message what it knows itself, such as who wrote it.
  static bool _has(MessageRowData copy, MessageRowData message) {
    final there = asSent(copy.payload);
    return copy.parentId == message.parentId &&
        asSent(message.payload).entries.every(
          (said) =>
              const {'childrenIds', 'parentId'}.contains(said.key) ||
              PushSync._deepEquality.equals(there[said.key], said.value),
        );
  }
}
