/// Pure-Dart mapping between Open WebUI chat blobs and normalized row data.
///
/// Implements CDT-RFC-001 §6.1 (Phase 0 foundations). The "blob" is the
/// `chat` JSON column of the upstream `chat` table (the dict exposed as
/// `ChatResponse.chat`); the upstream server enforces no schema on its
/// contents, so this mapper must preserve unknown and malformed data
/// verbatim. The governing invariant is lossless round-tripping:
///
/// ```dart
/// DeepCollectionEquality().equals(
///   ChatBlobMapper.rowsToBlob(ChatBlobMapper.blobToRows(...)),
///   originalBlob,
/// ) == true
/// ```
///
/// This library is intentionally free of drift and Flutter imports so it can
/// be unit-tested as plain Dart.
library;

import 'dart:convert';

import 'package:conduit_markdown/conduit_markdown.dart'
    show comparableAssistantBody;

import 'package:conduit_core/services/answer_copies.dart'
    show showsMoreTextThan, storedAnswerShows;

/// Normalized chat-level row data (CDT-RFC-001 §6.1).
///
/// Envelope fields ([title], [folderId], [pinned], [archived], [createdAt],
/// [updatedAt]) come from the API envelope (`ChatResponse` /
/// `ChatTitleIdResponse`), never from the blob itself. Timestamps are epoch
/// seconds, matching the upstream chat row.
class ChatRowData {
  const ChatRowData({
    required this.id,
    required this.title,
    this.folderId,
    this.pinned = false,
    this.archived = false,
    this.currentMessageId,
    required this.createdAt,
    required this.updatedAt,
    this.rawExtra = const <String, dynamic>{},
  });

  /// Server-assigned chat id.
  final String id;

  /// Title from the API envelope. The blob's own `title` VALUE is stashed
  /// verbatim in [ChatRows.blobTitleValue] for reconstruction; this field is
  /// never used to rebuild the blob.
  final String title;

  /// Folder id from the API envelope, if any.
  final String? folderId;

  /// Pinned flag from the API envelope.
  final bool pinned;

  /// Archived flag from the API envelope.
  final bool archived;

  /// `blob['history']['currentId']` — the leaf message id of the active
  /// branch, when present and well-formed (a `String` or `null`).
  final String? currentMessageId;

  /// Envelope `created_at`, epoch seconds.
  final int createdAt;

  /// Envelope `updated_at`, epoch seconds.
  final int updatedAt;

  /// All top-level blob keys except `title` and (well-formed) `history`,
  /// verbatim — e.g. `models`, `params`, legacy linear `messages`, `tags`,
  /// `timestamp`, `files`, `system`, and any unknown future keys.
  ///
  /// As a defensive special case, a malformed `history` value that is not a
  /// `Map` (e.g. `null` or a list) — or a `Map` with any non-`String` key,
  /// which can only come from Dart-built blobs, never from `jsonDecode` —
  /// is preserved verbatim here instead, with [ChatRows.blobHadHistory] left
  /// `false`, so the round-trip invariant still holds for corrupt blobs.
  final Map<String, dynamic> rawExtra;
}

/// Normalized message-level row data (CDT-RFC-001 §6.1).
class MessageRowData {
  const MessageRowData({
    required this.id,
    required this.chatId,
    this.parentId,
    required this.role,
    required this.content,
    this.model,
    required this.createdAt,
    required this.orderIndex,
    this.payload = const <String, dynamic>{},
  });

  /// Message id — the entry's key in `history.messages`, which is canonical
  /// upstream even when the embedded `message['id']` disagrees with it.
  final String id;

  /// Owning chat id.
  final String chatId;

  /// `message['parentId']` when it is a `String`; `null` otherwise (roots
  /// have `parentId: null` upstream).
  final String? parentId;

  /// `message['role']` (`user`, `assistant`, ...). Entries without a
  /// `String` role never become rows; see [ChatRows.unmappableMessages].
  final String role;

  /// Query/FTS projection of `message['content']`: the value itself when it
  /// is a `String`, otherwise `jsonEncode` of it. [payload] remains the
  /// source of truth.
  final String content;

  /// `message['model']` when it is a `String` (assistant messages).
  final String? model;

  /// `message['timestamp']` (upstream epoch seconds, stored verbatim without
  /// unit normalization); falls back to the chat envelope `created_at` when
  /// absent or non-numeric.
  final int createdAt;

  /// Iteration position of this entry in the original `history.messages`
  /// map (counting unmappable entries too).
  final int orderIndex;

  /// The complete original message JSON, verbatim and untouched.
  final Map<String, dynamic> payload;
}

/// [incoming] with the `meta` object of the message's [stored] payload kept.
///
/// Open WebUI keeps a message-level `meta` (a realtime call's spoken
/// transcripts, for one) that Conduit's message model mirrors only in part.
/// A row rebuilt from local state would drop it, and the next push would drop
/// it from the server too, since the server replaces each message whole.
/// Keys [incoming] sets in its own `meta` win. Returns [incoming] itself when
/// [stored] has no `meta` to keep.
Map<String, dynamic> withStoredMessageMeta(
  Map<String, dynamic> incoming,
  String? stored,
) {
  // Most rows never had a `meta`; skip decoding those.
  if (stored == null || !stored.contains('"meta"')) return incoming;
  final Object? decoded;
  try {
    decoded = jsonDecode(stored);
  } on FormatException {
    return incoming;
  }
  final storedMeta = decoded is Map ? decoded['meta'] : null;
  if (storedMeta is! Map || storedMeta.isEmpty) return incoming;
  final incomingMeta = incoming['meta'];
  return <String, dynamic>{
    ...incoming,
    'meta': <String, dynamic>{
      for (final entry in storedMeta.entries) entry.key.toString(): entry.value,
      if (incomingMeta is Map)
        for (final entry in incomingMeta.entries)
          entry.key.toString(): entry.value,
    },
  };
}

/// [incoming] with the stored payload's `contextSummary` kept.
///
/// Open WebUI writes a compaction's summary onto a message of the chat (its
/// `contextSummary`), and replaces each message whole on the next update. A
/// row rebuilt from a message read before the compaction would drop it, and
/// a push would then drop it on the server, so a summary [incoming] does not
/// set stays as stored. Returns [incoming] itself when there is none to keep.
Map<String, dynamic> withStoredContextSummary(
  Map<String, dynamic> incoming,
  String? stored,
) {
  const key = 'contextSummary';
  if (incoming[key] is String || stored == null || !stored.contains('"$key"')) {
    return incoming;
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(stored);
  } on FormatException {
    return incoming;
  }
  final summary = decoded is Map ? decoded[key] : null;
  if (summary is! String || summary.isEmpty) return incoming;
  return <String, dynamic>{...incoming, key: summary};
}

/// [incoming] with the text its answer had before an edit or a server's filter
/// changed it (`originalContent`), as [stored] has it, for as long as the answer
/// has the same words. A row rebuilt from the page's message would drop it, here
/// and with the next push on the server.
Map<String, dynamic> withStoredOriginalText(
  Map<String, dynamic> incoming,
  String? stored,
) {
  const key = 'originalContent';
  if (incoming[key] != null || stored == null || !stored.contains('"$key"')) {
    return incoming;
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(stored);
  } on FormatException {
    return incoming;
  }
  return switch (decoded) {
    {key: final String before, 'content': final Object? words}
        when words == incoming['content'] =>
      <String, dynamic>{...incoming, key: before},
    _ => incoming,
  };
}

/// The parts of an answer Open WebUI keeps in columns of their own. Since
/// 0.13.5 it keeps each one that an update leaves out; any other field goes
/// when it is left out. `meta` and `contextSummary` are such columns too, but
/// the server's to write, and kept here ([withStoredMessageMeta],
/// [withStoredContextSummary]).
const _keptWhenLeftOut = {
  'error',
  'files',
  'sources',
  'embeds',
  'statusHistory',
  'output',
  'usage',
};

/// [incoming] with each part of the message that only its [stored] payload
/// has named as empty, so that the server drops it too. A list is emptied as a
/// list, whatever was stored: servers up to 0.13.4 go through `files` without
/// asking for null.
///
/// An `output` that shows the words [incoming] has is not named as empty: a
/// writer that holds only an answer's text leaves it out without dropping it
/// ([_outputBehind]).
/// Returns [incoming] itself when nothing is gone.
Map<String, dynamic> withGoneFieldsNamed(
  Map<String, dynamic> incoming,
  String? stored,
) {
  if (stored == null ||
      !_keptWhenLeftOut.any(
        (key) => !incoming.containsKey(key) && stored.contains('"$key"'),
      )) {
    return incoming;
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(stored);
  } on FormatException {
    return incoming;
  }
  if (decoded is! Map) return incoming;
  final Map<dynamic, dynamic> old = decoded;
  bool gone(String key) => !incoming.containsKey(key) && old.containsKey(key);
  return <String, dynamic>{
    ...incoming,
    for (final key in _keptWhenLeftOut)
      if (key != 'output' && gone(key))
        key: key == 'error' || key == 'usage' ? null : const <Object?>[],
    if (gone('output')) 'output': ?_outputBehind(old, incoming),
  };
}

/// The output of [stored] once [incoming], which names none, takes its place:
/// the same one while it shows what [incoming] has, for the writer after this
/// one has to know that the server has it, and an empty one when it shows
/// anything else. Null, to leave it out, when it shows the same words and more
/// in its reasoning and tool blocks: those were not shown here, and a push
/// still has to find that out.
List<Object?>? _outputBehind(
  Map<dynamic, dynamic> stored,
  Map<String, dynamic> incoming,
) {
  const none = <Object?>[];
  final (output, text) = (stored['output'], incoming['content']);
  if (output is! List || output.isEmpty || text is! String) return none;
  final content = stored['content'];
  final shown = storedAnswerShows(content is String ? content : '', [
    for (final item in output)
      if (item is Map) Map<String, dynamic>.from(item),
  ]);
  if (comparableAssistantBody(shown) != comparableAssistantBody(text) ||
      showsMoreTextThan(text, shown)) {
    return none;
  }
  return showsMoreTextThan(shown, text) ? null : output;
}

/// The compaction summaries Open WebUI stored in a chat blob's
/// `history.messages`, by message id.
Map<String, String> contextSummariesOfBlob(Object? blob) {
  final history = blob is Map ? blob['history'] : null;
  final messages = history is Map ? history['messages'] : null;
  if (messages is! Map) return const <String, String>{};
  return <String, String>{
    for (final entry in messages.entries)
      if (entry.value case {'contextSummary': final String summary}
          when summary.isNotEmpty)
        entry.key.toString(): summary,
  };
}

/// Result of decomposing one chat blob into rows (CDT-RFC-001 §6.1).
class ChatRows {
  const ChatRows({
    required this.chat,
    this.messages = const <MessageRowData>[],
    this.unmappableMessages = const <String, dynamic>{},
    this.unmappableMessageOrder = const <String, int>{},
    required this.blobHadTitle,
    this.blobTitleValue,
    required this.blobHadHistory,
    this.historyHadMessages = false,
    this.historyHadCurrentId = false,
    this.historyExtra = const <String, dynamic>{},
  });

  /// Chat-level row.
  final ChatRowData chat;

  /// Message rows derived from `blob['history']['messages']`.
  final List<MessageRowData> messages;

  /// Entries of `history.messages` that cannot become rows (value is not a
  /// `Map`, its `role` is not a `String` — e.g. `null` garbage or partial
  /// "ghost" nodes written by upstream upserts — or, defensively, a Dart-built
  /// message `Map` with a non-`String` key), preserved verbatim and keyed by
  /// their original key.
  final Map<String, dynamic> unmappableMessages;

  /// Original iteration position for each [unmappableMessages] entry.
  ///
  /// Old persisted rows may not have this metadata; [rowsToBlob] falls back to
  /// appending those entries after mapped messages in insertion order.
  final Map<String, int> unmappableMessageOrder;

  /// Whether the original blob had a top-level `title` key. [rowsToBlob]
  /// only re-emits `title` when this is `true`, so the mapper never invents
  /// the key. The re-emitted value is [blobTitleValue], never
  /// [ChatRowData.title]: upstream enforces no schema, so a blob `title` can
  /// be `null`, a non-string, or diverge from the envelope title.
  final bool blobHadTitle;

  /// The verbatim value of the blob's own top-level `title` key (only
  /// meaningful when [blobHadTitle] is `true`). Usually identical to the
  /// envelope title, but preserved exactly so the round trip holds when it
  /// is `null`, a non-string, or a divergent string.
  final Object? blobTitleValue;

  /// Whether the original blob had a well-formed (`Map`, all-`String`-keyed)
  /// top-level `history` key. [rowsToBlob] only rebuilds `history` when this
  /// is `true`. Legacy blobs with no `history` at all yield zero message
  /// rows and `false` here.
  final bool blobHadHistory;

  /// Whether `blob['history']` itself contained a `messages` key.
  /// [rowsToBlob] only synthesizes the rebuilt `messages` map when this is
  /// `true`, so a history that never had the key does not gain one.
  final bool historyHadMessages;

  /// Whether `blob['history']` itself contained a `currentId` key.
  /// [rowsToBlob] only re-emits `currentId` when this is `true`, so
  /// absent-vs-`null` is not conflated.
  final bool historyHadCurrentId;

  /// Extra keys that lived inside `blob['history']` besides `messages` and
  /// `currentId`, verbatim.
  ///
  /// Defensive special cases for corrupt data: a non-`Map`
  /// `history['messages']` value (or a Dart-built `Map` with non-`String`
  /// keys) or a non-`String`, non-null `history['currentId']` value is
  /// preserved verbatim here under its original key, and [rowsToBlob] will
  /// not overwrite it.
  final Map<String, dynamic> historyExtra;

  /// These rows with [pinned], [archived] and [folderId].
  ChatRows withEnvelope({
    required bool pinned,
    required bool archived,
    required String? folderId,
  }) =>
      pinned == chat.pinned &&
          archived == chat.archived &&
          folderId == chat.folderId
      ? this
      : ChatRows(
          chat: ChatRowData(
            id: chat.id,
            title: chat.title,
            folderId: folderId,
            pinned: pinned,
            archived: archived,
            currentMessageId: chat.currentMessageId,
            createdAt: chat.createdAt,
            updatedAt: chat.updatedAt,
            rawExtra: chat.rawExtra,
          ),
          messages: messages,
          unmappableMessages: unmappableMessages,
          unmappableMessageOrder: unmappableMessageOrder,
          blobHadTitle: blobHadTitle,
          blobTitleValue: blobTitleValue,
          blobHadHistory: blobHadHistory,
          historyHadMessages: historyHadMessages,
          historyHadCurrentId: historyHadCurrentId,
          historyExtra: historyExtra,
        );

  /// These rows without the messages [ids], entries that are not rows
  /// included, and without any mention of them: a row's `childrenIds` drops
  /// them, a row that followed one follows its nearest ancestor kept, and a
  /// `currentId` naming one moves to that ancestor,
  /// then on down the last of each one's kept children, as Open WebUI's own
  /// delete moves it: an answer kept beside a removed one stays shown.
  /// Ancestors that lead back to a removed message leave no `currentId`.
  /// The legacy top-level `messages` list loses them the same way: a copy
  /// with no usable `currentId` is read from it.
  ChatRows withoutMessages(Set<String> ids) {
    final legacy = chat.rawExtra['messages'];
    final keptLegacy = legacyMessagesWithout(legacy, ids);
    final named =
        unmappableMessages.keys.any(ids.contains) ||
        messages.any(
          (message) => ids.contains(message.id) || _namesChildren(message, ids),
        ) ||
        !identical(keptLegacy, legacy);
    if (!named) return this;
    final parents = <String, String?>{
      for (final entry in unmappableMessages.entries)
        entry.key: switch (entry.value) {
          {'parentId': final String parentId} => parentId,
          _ => null,
        },
      for (final message in messages) message.id: message.parentId,
    };
    final childrenOf = <String, Iterable<String>>{
      for (final MapEntry(:key, :value) in [
        ...unmappableMessages.entries,
        for (final message in messages) MapEntry(message.id, message.payload),
      ])
        if (value case {'childrenIds': final List children})
          key: children.whereType<String>(),
    };
    final visited = <String>{};
    String? keptFrom(String? id) {
      visited.clear();
      while (id != null && ids.contains(id)) {
        id = visited.add(id) ? parents[id] : null;
      }
      return id;
    }

    // In the order the removed messages list them, as Open WebUI's own delete
    // takes them, then any that no message lists.
    final order = <String>{};
    void follow(String id) {
      if (!order.add(id) || !ids.contains(id)) return;
      (childrenOf[id] ?? const <String>[]).forEach(follow);
    }

    for (final MapEntry(key: id, value: parentId) in parents.entries) {
      if (ids.contains(id) && !ids.contains(parentId)) follow(id);
    }
    order.addAll(parents.keys);
    final moved = {
      for (final id in order)
        if (!ids.contains(id) &&
            ids.contains(parents[id]) &&
            parents.containsKey(parents[id]))
          id: keptFrom(parents[id]),
    };
    final kept = {
      for (final message in messages)
        if (!ids.contains(message.id))
          message.id: _relinked(message, ids, moved),
    };
    var currentId = keptFrom(chat.currentMessageId);
    if (currentId != chat.currentMessageId) {
      while (currentId != null && visited.add(currentId)) {
        final children = kept[currentId]?.payload['childrenIds'];
        final next = children is List
            ? children.whereType<String>().where(kept.containsKey).lastOrNull
            : null;
        if (next == null) break;
        currentId = next;
      }
    }
    return ChatRows(
      chat: ChatRowData(
        id: chat.id,
        title: chat.title,
        folderId: chat.folderId,
        pinned: chat.pinned,
        archived: chat.archived,
        currentMessageId: currentId,
        createdAt: chat.createdAt,
        updatedAt: chat.updatedAt,
        rawExtra: identical(keptLegacy, legacy)
            ? chat.rawExtra
            : <String, dynamic>{...chat.rawExtra, 'messages': keptLegacy},
      ),
      messages: [...kept.values],
      unmappableMessages: {
        for (final entry in unmappableMessages.entries)
          if (!ids.contains(entry.key))
            entry.key: switch (entry.value) {
              final Map<String, dynamic> raw => _relinkedPayload(
                entry.key,
                raw,
                ids,
                moved,
              ),
              final other => other,
            },
      },
      unmappableMessageOrder: {
        for (final entry in unmappableMessageOrder.entries)
          if (!ids.contains(entry.key)) entry.key: entry.value,
      },
      blobHadTitle: blobHadTitle,
      blobTitleValue: blobTitleValue,
      blobHadHistory: blobHadHistory,
      historyHadMessages: historyHadMessages,
      historyHadCurrentId: historyHadCurrentId,
      historyExtra: historyExtra,
    );
  }

  /// [legacy], a chat's top-level `messages` list, without the messages
  /// [ids], and without them in any entry's `childrenIds`. [legacy] itself
  /// when it names none of them, or is no list.
  static Object? legacyMessagesWithout(Object? legacy, Set<String> ids) {
    if (legacy is! List ||
        !legacy.any(
          (entry) =>
              entry is Map &&
              (ids.contains(entry['id']) || _listsAny(entry, ids)),
        )) {
      return legacy;
    }
    return [
      for (final entry in legacy)
        if (entry is! Map)
          entry
        else if (!ids.contains(entry['id']))
          _listsAny(entry, ids)
              ? <String, dynamic>{
                  for (final e in entry.entries) e.key.toString(): e.value,
                  'childrenIds': [
                    for (final child in entry['childrenIds'])
                      if (!ids.contains(child)) child,
                  ],
                }
              : entry,
    ];
  }

  /// These rows with the history Open WebUI's web client builds for a chat
  /// stored with no `history` (absent or `null`), only a top-level `messages`
  /// list (`convertMessagesToHistory`): each entry in order, under its own
  /// `parentId` or else the entry before it, the last one current. The rows
  /// this device holds go in after them. A row with an entry's id is this
  /// device's copy of it and stays where the list puts it, unless it names
  /// another parent there; any other row whose parent is in neither follows
  /// the list's last entry, the message shown last. Each message lists the
  /// children the result gives it.
  ///
  /// Open WebUI 0.13.4 adds a turn only under a parent its history holds
  /// (`insert_chat_turn`, 409 "Parent message no longer exists."), and its
  /// update stores a history sent where there was none. [ChatBlobMapper.
  /// rowsToBlob] gives every reader this view, so what this device shows,
  /// sends and pushes agree. A chat with neither a history nor such a list
  /// (an empty chat another client created) gets the history of these rows
  /// alone. These rows themselves when the chat has a history, however
  /// malformed, or no row: a pull's copy reads as the server stored it.
  ChatRows withHistoryFromMessagesList() {
    if (!_hasNoHistory || messages.isEmpty) return this;
    final converted = <String, Map<String, dynamic>>{};
    String? last;
    for (final (id, entry) in _messagesList) {
      converted[id] = <String, dynamic>{
        ...entry,
        'id': id,
        'parentId': entry['parentId'] ?? last,
        'childrenIds': <String>[],
      };
      last = id;
    }
    final listParents = {
      for (final entry in converted.entries) entry.key: entry.value['parentId'],
    };
    final own = [...messages]
      ..sort((a, b) => a.orderIndex.compareTo(b.orderIndex));
    for (final row in own) {
      converted.remove(row.id);
    }
    final ids = {...converted.keys, for (final row in own) row.id};
    final placed = <MessageRowData>[
      for (final row in own)
        if (row.parentId != null && ids.contains(row.parentId))
          row
        else if (listParents.containsKey(row.id))
          _withParentId(
            row,
            listParents[row.id] is String
                ? listParents[row.id] as String
                : null,
          )
        else if (row.parentId == null || last == null)
          row
        else
          _withParentId(row, last),
    ];
    final order = [...converted.keys, for (final row in placed) row.id];
    final parentOf = <String, Object?>{
      for (final entry in converted.entries) entry.key: entry.value['parentId'],
      for (final row in placed) row.id: row.parentId,
    };
    final byParent = <Object?, List<String>>{};
    for (final child in order) {
      (byParent[parentOf[child]] ??= <String>[]).add(child);
    }
    List<String> childrenOf(String id, Object? listed) {
      final children = <String>[
        if (listed is List)
          for (final child in listed)
            if (child is String && parentOf[child] == id) child,
      ];
      final named = children.toSet();
      for (final child in byParent[id] ?? const <String>[]) {
        if (!named.contains(child)) children.add(child);
      }
      return children;
    }

    for (final message in converted.values) {
      message['childrenIds'] = childrenOf(message['id'] as String, null);
    }
    final fromList = ChatBlobMapper.blobToRows(
      chatId: chat.id,
      blob: {
        'history': {'messages': converted},
      },
      title: chat.title,
      createdAt: chat.createdAt,
      updatedAt: chat.updatedAt,
    );
    final count = converted.length;
    final current = ids.contains(chat.currentMessageId)
        ? chat.currentMessageId
        : last;
    return ChatRows(
      chat: ChatRowData(
        id: chat.id,
        title: chat.title,
        folderId: chat.folderId,
        pinned: chat.pinned,
        archived: chat.archived,
        currentMessageId: current,
        createdAt: chat.createdAt,
        updatedAt: chat.updatedAt,
        rawExtra: chat.rawExtra,
      ),
      messages: [
        ...fromList.messages,
        for (final (index, row) in placed.indexed)
          _withChildren(
            _withOrderIndex(row, count + index),
            childrenOf(row.id, row.payload['childrenIds']),
          ),
      ],
      unmappableMessages: fromList.unmappableMessages,
      unmappableMessageOrder: fromList.unmappableMessageOrder,
      blobHadTitle: blobHadTitle,
      blobTitleValue: blobTitleValue,
      blobHadHistory: true,
      historyHadMessages: true,
      historyHadCurrentId: true,
      historyExtra: const <String, dynamic>{},
    );
  }

  /// The ids of the top-level `messages` list of a chat with no history
  /// (absent or `null`), as [withHistoryFromMessagesList] names them.
  Set<String> get messagesListIds => {
    if (_hasNoHistory)
      for (final (id, _) in _messagesList) id,
  };

  bool get _hasNoHistory => !blobHadHistory && chat.rawExtra['history'] == null;

  /// The object entries of the top-level `messages` list, each with the id
  /// [ChatBlobMapper.listEntryIds] gives it.
  List<(String, Map<String, dynamic>)> get _messagesList {
    final legacy = chat.rawExtra['messages'];
    if (legacy is! List) return const [];
    final ids = ChatBlobMapper.listEntryIds(legacy);
    return [
      for (final (index, entry) in legacy.indexed)
        if (ids[index] case final id?)
          (id, Map<String, dynamic>.from(entry as Map)),
    ];
  }

  static MessageRowData _withChildren(
    MessageRowData row,
    List<String> children,
  ) {
    final listed = row.payload['childrenIds'];
    if (listed is List &&
        listed.length == children.length &&
        Iterable<int>.generate(children.length)
            .every((i) => listed[i] == children[i])) {
      return row;
    }
    return MessageRowData(
      id: row.id,
      chatId: row.chatId,
      parentId: row.parentId,
      role: row.role,
      content: row.content,
      model: row.model,
      createdAt: row.createdAt,
      orderIndex: row.orderIndex,
      payload: <String, dynamic>{...row.payload, 'childrenIds': children},
    );
  }

  static MessageRowData _withParentId(MessageRowData row, String? parentId) =>
      MessageRowData(
        id: row.id,
        chatId: row.chatId,
        parentId: parentId,
        role: row.role,
        content: row.content,
        model: row.model,
        createdAt: row.createdAt,
        orderIndex: row.orderIndex,
        payload: <String, dynamic>{...row.payload, 'parentId': parentId},
      );

  static MessageRowData _withOrderIndex(MessageRowData row, int orderIndex) =>
      MessageRowData(
        id: row.id,
        chatId: row.chatId,
        parentId: row.parentId,
        role: row.role,
        content: row.content,
        model: row.model,
        createdAt: row.createdAt,
        orderIndex: orderIndex,
        payload: row.payload,
      );

  static bool _namesChildren(MessageRowData message, Set<String> ids) =>
      _listsAny(message.payload, ids);

  static bool _listsAny(Map<dynamic, dynamic> message, Set<String> ids) {
    final children = message['childrenIds'];
    return children is List && children.any(ids.contains);
  }

  static MessageRowData _relinked(
    MessageRowData message,
    Set<String> ids,
    Map<String, String?> moved,
  ) {
    final payload = _relinkedPayload(message.id, message.payload, ids, moved);
    if (identical(payload, message.payload)) return message;
    return MessageRowData(
      id: message.id,
      chatId: message.chatId,
      parentId: moved.containsKey(message.id)
          ? moved[message.id]
          : message.parentId,
      role: message.role,
      content: message.content,
      model: message.model,
      createdAt: message.createdAt,
      orderIndex: message.orderIndex,
      payload: payload,
    );
  }

  /// The message [id] without its children [ids], and with those [moved] to it
  /// or to a parent of its own; [payload] itself when that changes nothing.
  static Map<String, dynamic> _relinkedPayload(
    String id,
    Map<String, dynamic> payload,
    Set<String> ids,
    Map<String, String?> moved,
  ) {
    final adopted = [
      for (final MapEntry(:key, :value) in moved.entries)
        if (value == id) key,
    ];
    final moves = moved.containsKey(id);
    if (!moves && adopted.isEmpty && !_listsAny(payload, ids)) return payload;
    final children = payload['childrenIds'];
    return <String, dynamic>{
      ...payload,
      if (moves) 'parentId': moved[id],
      if (children is List || adopted.isNotEmpty)
        'childrenIds': [
          if (children is List)
            for (final child in children)
              if (!ids.contains(child)) child,
          ...adopted,
        ],
    };
  }
}

/// Pure mapping between Open WebUI chat blobs and normalized rows
/// (CDT-RFC-001 §6.1).
class ChatBlobMapper {
  const ChatBlobMapper._();

  /// Decomposes a server `ChatResponse.chat` [blob] into normalized rows.
  ///
  /// Envelope fields ([title], [folderId], [pinned], [archived],
  /// [createdAt], [updatedAt]) come from the API envelope, not the blob.
  /// Message rows come from `blob['history']['messages']` (a map keyed by
  /// message id); everything that cannot be mapped losslessly is preserved
  /// verbatim so [rowsToBlob] can reconstruct the exact original blob.
  static ChatRows blobToRows({
    required String chatId,
    required Map<String, dynamic> blob,
    required String title,
    String? folderId,
    bool pinned = false,
    bool archived = false,
    required int createdAt,
    required int updatedAt,
  }) {
    final blobHadTitle = blob.containsKey('title');
    final blobTitleValue = blob['title'];
    final historyValue = blob['history'];
    // Non-String keys cannot come from jsonDecode, but Dart-built blobs can
    // carry them; treat such a history as malformed and keep it verbatim.
    final blobHadHistory =
        historyValue is Map && _hasOnlyStringKeys(historyValue);

    final rawExtra = <String, dynamic>{};
    for (final entry in blob.entries) {
      if (entry.key == 'title') continue;
      // A well-formed history is decomposed below; a malformed (non-Map or
      // non-String-keyed) history value rides along verbatim in rawExtra so
      // the round trip stays exact.
      if (entry.key == 'history' && blobHadHistory) continue;
      rawExtra[entry.key] = entry.value;
    }

    final historyExtra = <String, dynamic>{};
    final messages = <MessageRowData>[];
    final unmappableMessages = <String, dynamic>{};
    final unmappableMessageOrder = <String, int>{};
    String? currentMessageId;
    var historyHadMessages = false;
    var historyHadCurrentId = false;

    if (blobHadHistory) {
      for (final entry in historyValue.entries) {
        final key = entry.key as String;
        final value = entry.value;
        if (key == 'currentId') {
          historyHadCurrentId = true;
          if (value == null || value is String) {
            currentMessageId = value as String?;
          } else {
            // Corrupt non-string currentId: preserve verbatim.
            historyExtra[key] = value;
          }
        } else if (key == 'messages') {
          historyHadMessages = true;
          if (value is Map && _hasOnlyStringKeys(value)) {
            var orderIndex = 0;
            for (final messageEntry in value.entries) {
              final messageKey = messageEntry.key as String;
              final messageValue = messageEntry.value;
              if (messageValue is Map &&
                  messageValue['role'] is String &&
                  _hasOnlyStringKeys(messageValue)) {
                // The map key is the canonical id upstream, even when the
                // embedded message['id'] disagrees with it.
                final payload = Map<String, dynamic>.from(messageValue);
                final contentValue = payload['content'];
                final timestampValue = payload['timestamp'];
                messages.add(
                  MessageRowData(
                    id: messageKey,
                    chatId: chatId,
                    parentId: payload['parentId'] is String
                        ? payload['parentId'] as String
                        : null,
                    role: payload['role'] as String,
                    content: contentValue is String
                        ? contentValue
                        : jsonEncode(contentValue),
                    model: payload['model'] is String
                        ? payload['model'] as String
                        : null,
                    createdAt: timestampValue is num
                        ? timestampValue.toInt()
                        : createdAt,
                    orderIndex: orderIndex,
                    payload: payload,
                  ),
                );
              } else {
                // Not a Map, no String role (null garbage, partial ghost
                // nodes, etc.), or a Dart-built Map with non-String keys:
                // cannot become a row; keep verbatim.
                unmappableMessages[messageKey] = messageValue;
                unmappableMessageOrder[messageKey] = orderIndex;
              }
              orderIndex++;
            }
          } else {
            // Corrupt messages container (non-Map, or non-String-keyed):
            // preserve verbatim.
            historyExtra[key] = value;
          }
        } else {
          historyExtra[key] = value;
        }
      }
    }

    return ChatRows(
      chat: ChatRowData(
        id: chatId,
        title: title,
        folderId: folderId,
        pinned: pinned,
        archived: archived,
        currentMessageId: currentMessageId,
        createdAt: createdAt,
        updatedAt: updatedAt,
        rawExtra: rawExtra,
      ),
      messages: messages,
      unmappableMessages: unmappableMessages,
      unmappableMessageOrder: unmappableMessageOrder,
      blobHadTitle: blobHadTitle,
      blobTitleValue: blobTitleValue,
      blobHadHistory: blobHadHistory,
      historyHadMessages: historyHadMessages,
      historyHadCurrentId: historyHadCurrentId,
      historyExtra: historyExtra,
    );
  }

  /// Whether every key of [map] is a `String`. JSON objects always satisfy
  /// this; Dart-built maps may not, and such maps are treated as malformed
  /// and preserved verbatim instead of being decomposed.
  static bool _hasOnlyStringKeys(Map<dynamic, dynamic> map) =>
      map.keys.every((key) => key is String);

  /// Reconstructs the original blob from [rows] (CDT-RFC-001 §6.1).
  ///
  /// Starts from [ChatRowData.rawExtra]; re-emits the verbatim
  /// [ChatRows.blobTitleValue] only when [ChatRows.blobHadTitle] is `true`;
  /// rebuilds `history` (extra keys first, then `messages` in original order
  /// followed by unmappable entries, then `currentId`) only when
  /// [ChatRows.blobHadHistory] is `true`, and only synthesizes the
  /// `messages` / `currentId` sub-keys when the original history actually
  /// contained them ([ChatRows.historyHadMessages] /
  /// [ChatRows.historyHadCurrentId]). Satisfies the round-trip invariant
  /// `DeepCollectionEquality().equals(rowsToBlob(blobToRows(...)), blob)`.
  ///
  /// Rows written here into a chat stored with no history are given the
  /// history [ChatRows.withHistoryFromMessagesList] builds around them.
  static Map<String, dynamic> rowsToBlob(ChatRows chatRows) {
    final rows = chatRows.withHistoryFromMessagesList();
    final blob = <String, dynamic>{...rows.chat.rawExtra};

    if (rows.blobHadTitle) {
      blob['title'] = rows.blobTitleValue;
    }

    if (rows.blobHadHistory) {
      final history = <String, dynamic>{...rows.historyExtra};

      // historyExtra only carries `messages`/`currentId` when the originals
      // were malformed and preserved verbatim; never overwrite those. And
      // never invent a sub-key the original history did not have.
      if (rows.historyHadMessages && !history.containsKey('messages')) {
        final messages = <String, dynamic>{};
        final ordered =
            <({int orderIndex, String id, Object? payload})>[
              for (final message in rows.messages)
                (
                  orderIndex: message.orderIndex,
                  id: message.id,
                  payload: message.payload,
                ),
              for (final entry in rows.unmappableMessages.entries)
                (
                  orderIndex: rows.unmappableMessageOrder[entry.key] ?? 1 << 30,
                  id: entry.key,
                  payload: entry.value,
                ),
            ]..sort((a, b) {
              final byOrder = a.orderIndex.compareTo(b.orderIndex);
              if (byOrder != 0) return byOrder;
              return a.id.compareTo(b.id);
            });
        for (final entry in ordered) {
          messages[entry.id] = entry.payload;
        }
        history['messages'] = messages;
      }
      if (rows.historyHadCurrentId && !history.containsKey('currentId')) {
        history['currentId'] = rows.chat.currentMessageId;
      }

      blob['history'] = history;
    }

    return blob;
  }

  /// The id of each entry of a chat's top-level `messages` [list]: its own,
  /// or, where it has none, its place among all the list's entries. Open
  /// WebUI 0.13.5 names them so (`str(id or index)`) when it turns such a
  /// list into messages, so a save updates those messages in place. Null for
  /// an entry that is no object with text keys.
  static List<String?> listEntryIds(List<dynamic> list) => [
    for (final (index, entry) in list.indexed)
      if (entry is! Map || !entry.keys.every((key) => key is String))
        null
      else
        switch (entry['id']) {
          final String id when id.isNotEmpty => id,
          final num id when id != 0 => '$id',
          _ => '$index',
        },
  ];

  /// Returns the ids of [parentId]'s children among [all], ordered by
  /// `createdAt` ascending with ties broken by `orderIndex` ascending
  /// (CDT-RFC-001 §6.1).
  ///
  /// Used by later phases to rebuild `childrenIds` deterministically after
  /// local tree edits.
  static List<String> deriveChildrenIds(
    String parentId,
    List<MessageRowData> all,
  ) {
    final children = all.where((m) => m.parentId == parentId).toList()
      ..sort((a, b) {
        final byCreatedAt = a.createdAt.compareTo(b.createdAt);
        if (byCreatedAt != 0) return byCreatedAt;
        final byOrderIndex = a.orderIndex.compareTo(b.orderIndex);
        if (byOrderIndex != 0) return byOrderIndex;
        return a.id.compareTo(b.id);
      });
    return [for (final child in children) child.id];
  }

  /// Whether the message tree inside [blob] is internally consistent
  /// (CDT-RFC-001 §6.1).
  ///
  /// Returns `true` iff every message's `childrenIds` exactly matches the
  /// set of messages whose `parentId` points at it (order ignored), and
  /// `history.currentId` (if set) exists in `history.messages`.
  ///
  /// Only map-shaped entries of `history.messages` participate as messages;
  /// the entry key is treated as the canonical id. A blob without a
  /// well-formed `history` map has no tree to validate and is vacuously
  /// consistent. A `childrenIds` value that is present but not a list of
  /// strings is inconsistent.
  static bool treeIsConsistent(Map<String, dynamic> blob) {
    final history = blob['history'];
    if (history is! Map) return true;

    final messagesValue = history['messages'];
    final messages = messagesValue is Map
        ? messagesValue
        : const <String, dynamic>{};

    final currentId = history['currentId'];
    if (currentId != null && !messages.containsKey(currentId)) {
      return false;
    }

    // Actual parent -> children mapping derived from parentId pointers.
    final childrenByParent = <Object?, Set<Object?>>{};
    for (final entry in messages.entries) {
      final value = entry.value;
      if (value is! Map) continue;
      final parentId = value['parentId'];
      if (parentId == null) continue;
      childrenByParent.putIfAbsent(parentId, () => <Object?>{}).add(entry.key);
    }

    for (final entry in messages.entries) {
      final value = entry.value;
      if (value is! Map) continue;
      final declaredValue = value['childrenIds'];
      final declared = <Object?>{};
      if (declaredValue is List) {
        declared.addAll(declaredValue);
      } else if (declaredValue != null) {
        // childrenIds present but not a list: malformed tree.
        return false;
      }
      final actual = childrenByParent[entry.key] ?? const <Object?>{};
      if (declared.length != actual.length || !declared.containsAll(actual)) {
        return false;
      }
    }

    return true;
  }
}
