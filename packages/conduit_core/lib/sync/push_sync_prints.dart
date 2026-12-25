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

/// Whether each message of [rows], a chat stored as [messages], is known to
/// say what the server had when this device last knew it.
///
/// Not while one is still marked as changed here: a save of it that failed may
/// yet arrive, and one that says the same again has to be sent over it.
bool _saysNothingNew(
  ChatRows rows,
  List<MessageRow> messages,
  Map<String, String> prints,
) {
  final had = {for (final row in messages) row.id: row.serverPrint};
  return rows.messages.isNotEmpty &&
      !messages.any((row) => row.dirty) &&
      rows.messages.every(
        (message) =>
            had[message.id] != null && had[message.id] == prints[message.id],
      );
}

/// Makes [blob] a save of the chat's own settings. Without a history the
/// server would not date the chat, and no other device would read it again.
///
/// The message shown last goes with a branch chosen here, and with an update
/// that names no setting: one that follows from the messages, such as an answer
/// taken back, whose delete may have moved the server to another branch.
void _nameNoMessage(Map<String, dynamic> blob, ChatUpdateEdits edit) {
  final history = blob['history'];
  blob
    ..remove('messages')
    ..['history'] = {
      'messages': <String, dynamic>{},
      if ((edit.branch || edit.flags.isEmpty) &&
          history is Map &&
          history.containsKey('currentId'))
        'currentId': history['currentId'],
    };
}

/// Whether the chat the server answered with ([response], its messages
/// [landed]) has the messages of [rows] and no other, and shows the same one
/// last.
bool _isAsHere(
  ChatRows rows,
  Map<String, MessageRowData>? landed,
  Map<String, dynamic> response,
) {
  bool same(MessageRowData copy, MessageRowData message) =>
      copy.parentId == message.parentId &&
      (PushSync._deepEquality.equals(
            asSent(copy.payload),
            asSent(message.payload),
          ) ||
          messagePrint(copy.payload, null) ==
              messagePrint(message.payload, null));
  final history = (response['chat'] as Map?)?['history'];
  return landed != null &&
      landed.length == rows.messages.length &&
      history is Map &&
      history['currentId'] == rows.chat.currentMessageId &&
      rows.messages.every(
        (message) => switch (landed[message.id]) {
          final copy? => same(copy, message),
          null => false,
        },
      );
}
