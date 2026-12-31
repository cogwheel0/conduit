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

  /// After a save of [chatId], [stored] here with [prints] as it began: what
  /// the server is known to have by its answer, [landed]: each message it shows
  /// as it says here, in the same place. What is known of one it was not sent
  /// ([leftOut]), or not the text of ([textless]), stays as it was ([messages]):
  /// the copy the one here came from.
  /// A message that went out as another copy ([sent]) may be stored as that by
  /// now, and is read again.
  Future<void> _afterSave(
    String chatId,
    List<MessageRow> messages,
    ChatRows stored,
    Map<String, String> prints,
    Map<String, MessageRowData>? landed,
    ChatRows sent,
    Set<String> leftOut, {
    Set<String> textless = const {},
  }) async {
    final now = {
      for (final message in stored.messages)
        message.id: (
          print: prints[message.id],
          parentId: message.parentId,
          payload: message.payload,
        ),
    };
    for (final message in sent.messages) {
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
    final before = {for (final row in messages) row.id: row.serverPrint};
    await _db.messagesDao.noteServerCopy(chatId, {
      for (final MapEntry(key: id, value: (:print, :parentId, :payload))
          in now.entries)
        id: ?switch (landed?[id]) {
          final copy? when copy.parentId == parentId && _has(copy, payload) =>
            print,
          _ =>
            leftOut.contains(id) || textless.contains(id) ? before[id] : null,
        },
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

/// The messages a save of [chat], stored as [messages], names: those marked as
/// changed here, and the answers [settled] here. What changed on the server
/// since stays. Null for all: of an update queued before edits were named
/// ([legacy]), which may be of any, and of a chat kept as a list, which gets
/// its history from this save.
Set<String>? _namesOf(
  ChatRows chat,
  List<MessageRow> messages,
  Set<String> settled, {
  required bool legacy,
}) => legacy || chat.messagesListIds.isNotEmpty
    ? null
    : {
        ...settled,
        for (final row in messages)
          if (row.dirty) row.id,
      };

/// Those of the messages [named] of [rows] whose text is the one the server
/// last gave ([messages]), and so not this device's to say: another was
/// changed beside it, such as the merged answers. Any other goes with its text,
/// also where nothing is known of the server's.
Set<String> _withServersText(
  ChatRows rows,
  List<MessageRow> messages,
  Set<String> named,
) {
  final prints = {for (final row in messages) row.id: row.serverPrint};
  return {
    for (final message in rows.messages)
      if (named.contains(message.id) &&
          printsText(prints[message.id], message.payload))
        message.id,
  };
}

/// Those of [rows], sent without their text ([textless]), that the server now
/// has without any by [chat]: they were deleted there meanwhile, and made anew.
Set<String> _leftWithoutText(
  Map<String, dynamic> chat,
  ChatRows rows,
  Set<String> textless,
) {
  if (textless.isEmpty) return const {};
  final there = PushSync._serverMessages(rows.chat.id, chat['chat']);
  bool empty(Map<String, dynamic> message) => kMessageTextFields.every(
    (field) => const [null, ''].contains(message[field]),
  );
  return {
    for (final message in rows.messages)
      if (textless.contains(message.id) && !empty(message.payload))
        if (there[message.id] case final copy? when empty(copy.payload))
          message.id,
  };
}

MessageRowData _under(MessageRowData message, String? parentId) =>
    MessageRowData(
      id: message.id,
      chatId: message.chatId,
      parentId: parentId,
      role: message.role,
      content: message.content,
      model: message.model,
      createdAt: message.createdAt,
      orderIndex: message.orderIndex,
      payload: {...message.payload, 'parentId': parentId},
    );

/// Whether message [id] of [messages] was made here and is not known to be on
/// the server.
bool _isNew(List<MessageRow> messages, String? id) =>
    messages.any((row) => row.id == id && row.dirty && row.serverPrint == null);

/// Makes [blob] a save of the messages [named] and the chat's own settings. The
/// server keeps the others. Without a history it would not date the chat, and
/// no other device would read it again. The message shown last goes only when
/// it is this device's to say ([shown]).
void _nameOnly(
  Map<String, dynamic> blob,
  Set<String> named, {
  required bool shown,
}) {
  final history = blob['history'];
  final messages = history is Map ? history['messages'] : null;
  blob
    ..remove('messages')
    ..['history'] = {
      'messages': {
        if (messages is Map)
          for (final MapEntry(:key, :value) in messages.entries)
            if (named.contains(key)) key: value,
      },
      if (shown && history is Map && history.containsKey('currentId'))
        'currentId': history['currentId'],
    };
}

/// Whether a save of [blob] would change nothing: it names no message and nothing
/// of the chat.
bool _saysNothing(Map<String, dynamic> blob) => switch (blob) {
  {'history': final Map history} when blob.length == 1 =>
    history.length == 1 &&
        switch (history['messages']) {
          final Map messages => messages.isEmpty,
          _ => false,
        },
  _ => blob.isEmpty,
};

String _printOf(Map<String, dynamic> message) =>
    messagePrint(message, switch (message['parentId']) {
      final String parent => parent,
      _ => null,
    });

/// What a save of [rows] without the messages [leftOut] still owes by
/// [response], its answer, and the rows to send it from.
///
/// - A message left out that the server lacks and never had, by what is known of
///   it ([messages]). One it had was deleted elsewhere, and stays so.
/// - One, but for the answers [finishedHere], which are weighed apart, that says
///   something else here ([prints]) than the copy it came from,
///   while the server still has that copy: only this device changed it, though
///   no write marked it. With any other copy there, the server's stands.
/// - One it took under a parent deleted elsewhere: under the nearest message
///   still there, as a pull places it.
({ChatRows rows, Set<String> owed}) _owedAfter(
  Map<String, dynamic> response,
  ChatRows rows,
  Set<String> leftOut,
  List<MessageRow> messages,
  Map<String, String> prints,
  Set<String> finishedHere,
) {
  final nothing = (rows: rows, owed: const <String>{});
  final history = (response['chat'] as Map?)?['history'];
  final there = history is Map ? history['messages'] : null;
  if (there is! Map || leftOut.isEmpty) return nothing;
  final had = {
    for (final row in messages)
      if (row.serverPrint != null) row.id,
  };
  final unmarked = {
    for (final row in messages)
      if (row.serverPrint case final from?
          when !samePrint(from, prints[row.id]) &&
              leftOut.contains(row.id) &&
              !finishedHere.contains(row.id))
        if (there[row.id] case final Map copy
            when samePrint(from, _printOf(Map<String, dynamic>.from(copy))))
          row.id,
  };
  if (unmarked.isNotEmpty) {
    DebugLogger.warning(
      'unmarked-changes',
      scope: 'sync/push',
      data: {'count': unmarked.length},
    );
  }
  final owed = {
    ...unmarked,
    for (final id in leftOut)
      if (!there.containsKey(id) && !had.contains(id)) id,
  };
  final parents = {for (final m in rows.messages) m.id: m.parentId};
  String? nearest(String? id) {
    final seen = <String>{};
    while (id != null &&
        !there.containsKey(id) &&
        !owed.contains(id) &&
        seen.add(id)) {
      id = parents[id];
    }
    return id;
  }

  final placed = [
    for (final message in rows.messages)
      if (owed.contains(message.id) || !leftOut.contains(message.id))
        if (nearest(message.parentId) case final parent
            when parent != message.parentId)
          _under(message, parent),
  ];
  if (owed.isEmpty && placed.isEmpty) return nothing;
  final moved = {for (final message in placed) message.id: message};
  return (
    rows: rows.withMessages([
      for (final message in rows.messages) moved[message.id] ?? message,
    ]),
    owed: {...owed, ...moved.keys},
  );
}

/// Whether the chat the server answered with ([response], its messages
/// [landed]) has the messages of [rows] and no other, and shows the same one
/// last. To one it was sent, not among [leftOut], it adds what it knows itself.
bool _isAsHere(
  ChatRows rows,
  Map<String, MessageRowData>? landed,
  Map<String, dynamic> response,
  Set<String> leftOut,
) {
  bool same(MessageRowData copy, MessageRowData message) =>
      copy.parentId == message.parentId &&
      (!leftOut.contains(message.id) &&
              _ServerCopy._has(copy, message.payload) ||
          PushSync._deepEquality.equals(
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
