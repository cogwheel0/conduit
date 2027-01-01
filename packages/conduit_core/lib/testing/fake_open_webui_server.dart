/// In-memory fake of the Open WebUI chats API for unit tests.
///
/// Semantics are mirrored from the vendored server source
/// (`openwebui-src/backend/open_webui/routers/chats.py` and
/// `openwebui-src/backend/open_webui/models/chats.py`):
///
/// * `getChatList` mirrors `GET /api/v1/chats/list`
///   (`get_session_user_chat_list` -> `get_chat_title_id_list_by_user_id`):
///   archived chats are always excluded, chats with a `folder_id` are
///   excluded unless `includeFolders`, pinned chats are excluded unless
///   `includePinned`, ordering is `updated_at DESC, id ASC`, and when a
///   page is given the page size is exactly 60 with `skip = (page - 1) * 60`.
/// * `createChat` mirrors `POST /api/v1/chats/new` (`create_new_chat` ->
///   `insert_new_chat`): the server generates the row id with uuid4 (any
///   `id` inside the blob is stored verbatim inside the blob but never used
///   as the row id), title is `blob['title']` when the key is present else
///   `'New Chat'`, and `created_at`/`updated_at` are stamped from the clock.
///   A non-null `folderId` must reference a folder registered via
///   [FakeOpenWebUiServer.seedFolder]; otherwise a
///   [FakeOpenWebUiHttpException] with status 404 is thrown, mirroring the
///   folder ownership check in `routers/chats.py` (`create_new_chat`:
///   `if form_data.folder_id is not None: if not await
///   Folders.get_folder_by_id_and_user_id(...): raise HTTPException(404)`).
/// * `updateChat` mirrors `POST /api/v1/chats/{id}` (`update_chat_by_id`)
///   of 0.14.3: the stored blob becomes `{**existing, **incoming}`, a
///   SHALLOW top-level merge, but for the history. Its messages are merged
///   by id, so one the update leaves out stays (since 0.10.0), and the
///   chat's end moves to the last reply below the current message (since
///   0.13.4). `updated_at` is restamped only when messages were sent, and
///   the title re-derived from the merged blob. There is no concurrency
///   control: stale writes are never rejected. An assistant message stored,
///   or sent, as not done keeps its stored copy.
/// * `getChatById` mirrors `GET /api/v1/chats/{id}`: the history comes from
///   the message rows (`fake_open_webui_history.dart`), and the chat's end is
///   repaired as on a save. A legacy `messages` list is read as a history.
/// * `deleteChat` mirrors `DELETE /api/v1/chats/{id}`: missing ids fail
///   (the route raises 404), existing ids are removed.
///
/// Null bytes in strings are stripped on write, mirroring
/// `ChatTable._clean_null_bytes` / `sanitize_data_for_db`.
library;

import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:conduit_core/models/user.dart';
import 'package:uuid/uuid.dart';

import 'fake_open_webui_history.dart';

/// Error equivalent of an upstream `HTTPException` (e.g. the 404 raised by
/// `create_new_chat` for an unknown or unowned `folder_id`).
class FakeOpenWebUiHttpException implements Exception {
  FakeOpenWebUiHttpException(this.statusCode, this.detail);

  final int statusCode;
  final String detail;

  @override
  String toString() => 'FakeOpenWebUiHttpException($statusCode): $detail';
}

/// Internal mutable chat row, shaped like the vendored `Chat` table.
class _ChatRecord {
  _ChatRecord({
    required this.id,
    required this.title,
    required this.chat,
    required this.createdAt,
    required this.updatedAt,
    this.folderId,
    this.pinned = false,
    this.archived = false,
    this.lastReadAt,
    this.ownerId,
    this.takesReplies = false,
    this.meta = const <String, dynamic>{},
  });

  final String id;
  String title;
  Map<String, dynamic> chat;
  int createdAt;
  int updatedAt;
  String? folderId;
  bool pinned;
  bool archived;
  int? lastReadAt;

  /// Another user's id for a chat they shared with this account through a
  /// folder; null for the account's own. Only its own reach its lists.
  final String? ownerId;

  /// Another person's chat, shared with Allow replies.
  bool takesReplies;

  /// The chat row's own `meta`, as `insert_new_chat`'s `internal_meta` sets
  /// it for a chat the server keeps for itself (a sub-agent's).
  final Map<String, dynamic> meta;
}

/// Internal mutable note row, shaped like the vendored `Note` table
/// (`models/notes.py`). `pinned` models the per-user `PinnedNote` join (the
/// fake has a single user). All timestamps are NANOSECONDS (R-09).
class _NoteRecord {
  _NoteRecord({
    required this.id,
    required this.title,
    required this.data,
    required this.meta,
    required this.createdAt,
    required this.updatedAt,
    this.pinned = false,
    Map<String, dynamic>? extra,
  }) : extra = extra ?? <String, dynamic>{};

  final String id;
  String title;
  Map<String, dynamic> data;
  Map<String, dynamic> meta;

  /// NANOSECONDS.
  final int createdAt;
  int updatedAt;
  bool pinned;

  /// Round-trip carrier for unknown top-level keys the server preserves but
  /// the sync client never touches (e.g. `access_grants`, `access_control`).
  /// Mirrors the note mapper's `rawExtra` (non-neg 2).
  final Map<String, dynamic> extra;
}

class FakeOpenWebUiServer {
  /// [nowEpochSeconds] injects an external clock. When omitted, an internal
  /// monotonic counter is used, advanced explicitly via [tick].
  FakeOpenWebUiServer({int Function()? nowEpochSeconds})
    : _externalClock = nowEpochSeconds;

  static const String userId = 'fake-user';

  /// Who that is, signed in.
  static const user = User(
    id: userId,
    username: 'ada',
    email: 'ada@example.test',
    role: 'user',
  );

  /// Page size used by `get_session_user_chat_list` when `page` is provided.
  static const int pageSize = 60;

  /// Page size used by `get_notes` (vendored `routers/notes.py`, `limit = 60`).
  static const int notePageSize = 60;

  final int Function()? _externalClock;
  int _internalClock = 0;
  final Uuid _uuid = const Uuid();
  final Map<String, _ChatRecord> _chats = <String, _ChatRecord>{};
  final Map<String, Map<String, dynamic>> _folders =
      <String, Map<String, dynamic>>{};
  final Map<String, _NoteRecord> _notes = <String, _NoteRecord>{};

  /// Serve notes as an Open WebUI 0.12.5 server does: every note read or
  /// created comes back with its pages (`normalize_pages`), and an update
  /// that sends `pages`, `pages_revision` or `files`, or a content save
  /// without `page_id` on a note with several pages, is refused. Off, notes
  /// behave as on earlier servers (a shallow `data` merge).
  bool notePagesEnabled = false;

  /// Whether moving a chat into a folder unpins it, as Open WebUI did before
  /// 0.14.1 ([moveChatToFolder]). Off, the move keeps the pin, as 0.14.1
  /// does.
  bool moveUnpins = true;

  /// Whether a chat holds its messages itself, as before Open WebUI 0.13.5:
  /// one without a `history`, or with a legacy `messages` list, is then read
  /// as it was stored. Set before the chats are made.
  bool messagesInChat = false;

  // ---- Notes clock (CDT-RFC-001 R-09: NANOSECONDS, a SEPARATE clock domain
  // from the chat seconds clock above — the two are NEVER unit-converted nor
  // compared). `time.time_ns()` in the vendored `models/notes.py`. ----
  int _noteClockNs = 0;

  static const DeepCollectionEquality _deepEq = DeepCollectionEquality();

  /// Advances the internal chat clock (SECONDS). Only meaningful when no
  /// external clock was injected.
  void tick([int seconds = 1]) {
    _internalClock += seconds;
  }

  /// Advances the note clock (NANOSECONDS). Independent of [tick] / the chat
  /// clock so a test can prove the two domains never touch (R-09). Defaults to
  /// a 1-second step expressed in ns.
  void tickNoteNs([int nanoseconds = 1000 * 1000 * 1000]) {
    _noteClockNs += nanoseconds;
  }

  int _nowNoteNs() => _noteClockNs;

  /// Test helper: registers [id] as an existing folder owned by the fake
  /// user, so [createChat] accepts it as a `folderId`. A minimal raw folder
  /// map is synthesized for [getFolders].
  void seedFolder(String id) {
    _folders.putIfAbsent(
      id,
      () => <String, dynamic>{
        'id': id,
        'name': id,
        'parent_id': null,
        'created_at': _now(),
        'updated_at': _now(),
      },
    );
  }

  /// Test helper: registers a verbatim raw folder map (must carry a String
  /// `id`), mirroring what `GET /api/v1/folders/` would return.
  void seedFolderRaw(Map<String, dynamic> raw) {
    final id = raw['id'];
    if (id is! String || id.isEmpty) {
      throw ArgumentError.value(raw, 'raw', 'folder map needs a String id');
    }
    _folders[id] = _deepCopy(raw);
  }

  /// Mirrors `GET /api/v1/folders/`: every folder owned by the fake user as
  /// raw maps.
  List<Map<String, dynamic>> getFolders() {
    return [for (final raw in _folders.values) _deepCopy(raw)];
  }

  int _now() => _externalClock?.call() ?? _internalClock;

  /// Mirrors `GET /api/v1/chats/list` semantics from
  /// `get_chat_title_id_list_by_user_id`.
  List<Map<String, dynamic>> getChatList({
    int? page,
    bool includePinned = false,
    bool includeFolders = false,
  }) {
    var records = _chats.values
        // include_archived defaults to false on this route.
        .where((c) => !c.archived && c.ownerId == null)
        // `filter_by(folder_id=None)` unless include_folders.
        .where((c) => includeFolders || c.folderId == null)
        // `or_(pinned == False, pinned == None)` unless include_pinned.
        .where((c) => includePinned || !c.pinned)
        .toList();

    // `order_by(Chat.updated_at.desc(), Chat.id)`.
    records.sort((a, b) {
      final byUpdated = b.updatedAt.compareTo(a.updatedAt);
      if (byUpdated != 0) return byUpdated;
      return a.id.compareTo(b.id);
    });

    if (page != null) {
      final skip = (page - 1) * pageSize;
      if (skip >= records.length || skip < 0) {
        records = <_ChatRecord>[];
      } else {
        records = records.sublist(skip).take(pageSize).toList();
      }
    }

    // `ChatTitleIdResponse` shape.
    return records
        .map(
          (c) => <String, dynamic>{
            'id': c.id,
            'title': c.title,
            'updated_at': c.updatedAt,
            'created_at': c.createdAt,
            'last_read_at': c.lastReadAt,
          },
        )
        .toList();
  }

  /// Mirrors `GET /api/v1/chats/archived` semantics from
  /// `get_archived_session_user_chat_list` ->
  /// `get_archived_chat_list_by_user_id` (`routers/chats.py` /
  /// `models/chats.py`): archived-only, default ordering
  /// `updated_at DESC, id ASC` (the sync client always sends
  /// `order_by=updated_at&direction=desc`, which matches), page size exactly
  /// 60 with `skip = (page - 1) * 60` (a missing page defaults to 1
  /// upstream), `ChatTitleIdResponse` shape. The upstream archived query
  /// selects no `last_read_at`, so the validated model carries its `null`
  /// default.
  List<Map<String, dynamic>> getArchivedChatList({int? page}) {
    var records = _chats.values
        .where((c) => c.archived && c.ownerId == null)
        .toList();

    // `order_by(Chat.updated_at.desc(), Chat.id)`.
    records.sort((a, b) {
      final byUpdated = b.updatedAt.compareTo(a.updatedAt);
      if (byUpdated != 0) return byUpdated;
      return a.id.compareTo(b.id);
    });

    final skip = ((page ?? 1) - 1) * pageSize;
    if (skip >= records.length || skip < 0) {
      records = <_ChatRecord>[];
    } else {
      records = records.sublist(skip).take(pageSize).toList();
    }

    return records
        .map(
          (c) => <String, dynamic>{
            'id': c.id,
            'title': c.title,
            'updated_at': c.updatedAt,
            'created_at': c.createdAt,
            'last_read_at': null,
          },
        )
        .toList();
  }

  /// Mirrors `GET /api/v1/chats/search?text=` (`search_user_chats` ->
  /// `get_chats_by_user_id_and_search_text`) for a phrase: the account's
  /// own chats whose title or any message holds it (case-insensitive), in
  /// `updated_at DESC, id` order, one page of [pageSize],
  /// `ChatTitleIdResponse` shape (which says nothing of archiving). The
  /// word `archived:true` lists archived chats only; without it (or with
  /// `archived:false`) none are. The `tag:`, `folder:`, `pinned:` and
  /// `shared:` filters and the word-by-word fallback are not ported.
  List<Map<String, dynamic>> searchChats(String text) {
    final words = text.trim().toLowerCase().split(RegExp(r'\s+'));
    final archived = words.contains('archived:true');
    final phrase = words
        .where((word) => !word.startsWith('archived:'))
        .join(' ');
    bool holds(_ChatRecord c) {
      if (c.title.toLowerCase().contains(phrase)) return true;
      final messages = (c.chat['history'] as Map?)?['messages'];
      if (messages is! Map) return false;
      return messages.values.any(
        (message) =>
            message is Map &&
            '${message['content'] ?? ''}'.toLowerCase().contains(phrase),
      );
    }

    final records =
        _chats.values
            .where((c) => c.archived == archived && c.ownerId == null && holds(c))
            .toList()
          ..sort((a, b) {
            final byUpdated = b.updatedAt.compareTo(a.updatedAt);
            if (byUpdated != 0) return byUpdated;
            return a.id.compareTo(b.id);
          });
    return [
      for (final c in records.take(pageSize))
        <String, dynamic>{
          'id': c.id,
          'title': c.title,
          'updated_at': c.updatedAt,
          'created_at': c.createdAt,
          'last_read_at': c.lastReadAt,
        },
    ];
  }

  /// Mirrors `POST /api/v1/chats/new`. The id is always server-generated.
  ///
  /// Throws [FakeOpenWebUiHttpException] (404) when [folderId] is non-null
  /// and not registered via [seedFolder], mirroring the route's
  /// `has_folder_write_access` check in `routers/chats.py`
  /// (`create_new_chat`).
  Map<String, dynamic> createChat(
    Map<String, dynamic> chatBlob, {
    String? folderId,
  }) {
    if (folderId != null && !_folders.containsKey(folderId)) {
      throw FakeOpenWebUiHttpException(404, 'Not found');
    }
    final blob = _cleanNullBytes(_deepCopy(chatBlob)) as Map<String, dynamic>;
    setAuthors(blob, userId);
    final now = _now();
    final record = _ChatRecord(
      id: _uuid.v4(),
      title: _titleFromBlob(blob),
      chat: messagesInChat ? blob : _asRows(blob, now, userId),
      createdAt: now,
      updatedAt: now,
      folderId: folderId,
    );
    _chats[record.id] = record;
    // As it was sent: only a read builds it from the rows.
    return _toChatResponse(record, chat: blob);
  }

  /// Mirrors `GET /api/v1/chats/{id}`. Returns null when missing/deleted.
  Map<String, dynamic>? getChatById(String id) {
    final record = _chats[id];
    if (record == null) return null;
    return _toChatResponse(record);
  }

  /// Mirrors `POST /api/v1/chats/{id}` (see the library's notes). Null when
  /// missing. The answer is the chat as it was merged, not as it reads next:
  /// what a message's row keeps of a key the update left out is not in it.
  Map<String, dynamic>? updateChat(String id, Map<String, dynamic> blob) =>
      _update(id, blob, fromClient: true);

  /// The messages of chat [id] with the save [blob] merged in, saving nothing.
  Map<String, dynamic> savedOver(String id, Map<String, dynamic> blob) =>
      mergeHistory(
            (getChatById(id)!['chat'] as Map)['history']
                as Map<String, dynamic>,
            blob['history'] as Map<String, dynamic>,
          )['messages']
          as Map<String, dynamic>;

  /// [blob] saved into chat [id] by the server itself, as a running answer's
  /// task saves its text: [updateChat] without its guard for unfinished
  /// answers, which only a client's update meets.
  Map<String, dynamic>? saveFromTask(String id, Map<String, dynamic> blob) =>
      _update(id, blob, fromClient: false);

  Map<String, dynamic>? _update(
    String id,
    Map<String, dynamic> blob, {
    required bool fromClient,
  }) {
    final record = _chats[id];
    if (record == null) return null;
    var sent = _cleanNullBytes(_deepCopy(blob)) as Map<String, dynamic>;
    if (fromClient) setAuthors(sent, userId);
    final owner = record.ownerId ?? userId;
    final touches =
        sent.containsKey('history') || sent.containsKey('messages');
    if (messagesInChat) {
      final updated = {...record.chat, ...sent};
      if (sent['history'] case final Map history) {
        final stored = record.chat['history'];
        updated['history'] = _mergedOver(
          {if (stored is Map) ...stored},
          Map<String, dynamic>.from(history),
          owner: owner,
          fromClient: fromClient,
        );
      }
      record.chat = updated;
      record.title = _titleFromBlob(updated);
      if (touches) record.updatedAt = _now();
      return _toChatResponse(record, chat: updated);
    }
    final stored = record.chat['history'] as Map<String, dynamic>;
    final rows = stored['messages'] as FakeMessages;
    if (!sent.containsKey('history') && sent['messages'] is List) {
      // Only a chat kept by its list takes it.
      final listed = sentMessages(sent);
      if (rows.isEmpty || listed.keys.any(rows.containsKey)) {
        sent = {
          ...sent,
          'history': {'messages': listed},
        };
      }
    }
    final updated = {...record.chat, ...sent};
    if (sent['history'] case final Map history) {
      final kept = {...stored, 'messages': readRows(rows)};
      final incoming = Map<String, dynamic>.from(history);
      final merged = _mergedOver(
        kept,
        incoming,
        owner: owner,
        fromClient: fromClient,
      );
      updated['history'] = merged;
      for (final key in sentMessages({'history': incoming}).keys) {
        final message = (merged['messages'] as FakeMessages)[key]!;
        if (!_deepEq.equals(message, (kept['messages'] as FakeMessages)[key])) {
          upsertRow(rows, key, _deepCopy(message), now: _now(), owner: owner);
        }
      }
      stored['currentId'] = merged['currentId'];
    }
    record.chat = {...updated, 'history': stored}..remove('messages');
    record.title = _titleFromBlob(updated);
    if (touches) record.updatedAt = _now();
    return _toChatResponse(
      record,
      chat: sent.containsKey('history') ? updated : null,
    );
  }

  /// [incoming] merged over [kept], with the messages only the server's own
  /// save may change as they were, and the chat's end repaired.
  static Map<String, dynamic> _mergedOver(
    Map<String, dynamic> kept,
    Map<String, dynamic> incoming, {
    required String owner,
    required bool fromClient,
  }) {
    var merged = mergeHistory(kept, incoming);
    if (fromClient) {
      final messages = merged['messages'] as FakeMessages;
      for (final MapEntry(:key, :value)
          in sentMessages({'history': kept}).entries) {
        final unfinished =
            value['role'] == 'assistant' &&
            (value['done'] == false || messages[key]!['done'] == false);
        // Unlike [authorOf], the save asks for no author but `user_id`.
        final author = value['user_id'];
        final others = author is String && author.isNotEmpty && author != owner;
        if (unfinished || others) {
          messages[key] = value;
        }
      }
      merged = mergeHistory(merged, const {});
    }
    repairCurrentId(merged);
    return merged;
  }

  /// [blob] with its messages as rows, as `insert_new_chat` keeps them.
  Map<String, dynamic> _asRows(
    Map<String, dynamic> blob,
    int now,
    String owner,
  ) {
    final rows = <String, Map<String, dynamic>>{};
    for (final MapEntry(:key, :value) in sentMessages(blob).entries) {
      upsertRow(rows, key, value, now: now, owner: owner);
    }
    return {
      ...blob,
      'history': <String, dynamic>{
        'messages': rows,
        'currentId': sentCurrentId(blob),
      },
    }..remove('messages');
  }

  /// The tasks running in each chat, by chat id.
  final Map<String, List<String>> _tasks = <String, List<String>>{};

  /// The chats whose stop (`POST /api/tasks/chat/{id}/stop`) was asked, in
  /// order.
  final List<String> chatStops = <String>[];

  /// Task [taskId] runs in chat [chatId], as an answer another device
  /// started there does, until [endTask].
  void runTask(String chatId, String taskId) =>
      (_tasks[chatId] ??= <String>[]).add(taskId);

  void endTask(String chatId, String taskId) {
    final running = _tasks[chatId];
    running?.remove(taskId);
    if (running != null && running.isEmpty) _tasks.remove(chatId);
  }

  /// Mirrors `GET /api/tasks/chat/{id}`: the tasks running in [chatId].
  List<String> getTaskIdsByChat(String chatId) =>
      List<String>.of(_tasks[chatId] ?? const <String>[]);

  /// Mirrors `POST /api/tasks/chat/{id}/stop` (`main.py`,
  /// `stop_tasks_by_chat_id_endpoint`): each task running in [chatId] is
  /// stopped. With none running, each of the user's assistant messages
  /// stored as not done, on any branch, is marked done, keeping the text it
  /// has stored, and without moving the chat's `updated_at`. A tool call it
  /// waits on (`pending`, `queued` or `requires_approval`) is rejected.
  void stopTasksByChat(String chatId) {
    chatStops.add(chatId);
    final running = _tasks.remove(chatId);
    if (running != null && running.isNotEmpty) return;
    final record = _chats[chatId];
    final history = record?.chat['history'];
    final messages = history is Map ? history['messages'] : null;
    if (record == null || messages is! Map) return;
    for (final message in messages.values) {
      if (message is! Map ||
          message['role'] != 'assistant' ||
          message['done'] != false) {
        continue;
      }
      // `message.get('user_id') or chat.user_id`: an empty id names no one.
      final named = message['user_id'];
      final author = named is String && named.isNotEmpty
          ? named
          : record.ownerId ?? userId;
      if (author != userId) continue;
      message['done'] = true;
      final output = message['output'];
      if (output is! List) continue;
      for (final item in output) {
        if (item is Map &&
            item['type'] == 'function_call' &&
            const {
              'pending',
              'queued',
              'requires_approval',
            }.contains(item['status'])) {
          item['status'] = 'rejected';
          item.remove('approved');
        }
      }
    }
  }

  /// Mirrors `DELETE /api/v1/chats/{id}`: false when the id does not exist
  /// (the vendored route raises 404), true after removal.
  bool deleteChat(String id) => _chats.remove(id) != null;

  /// Mirrors `DELETE /api/v1/chats/{id}/messages/{messageId}`
  /// (`delete_message_from_history`): the message and the replies to it leave
  /// the chat's history, what follows those moves to its parent, and the last
  /// message below that parent is current. A message already gone changes
  /// nothing. False when the chat does not exist.
  bool deleteChatMessage(String chatId, String messageId) {
    final record = _chats[chatId];
    if (record == null) return false;
    final history = record.chat['history'];
    // A chat with only a list keeps the message, and the server says it is gone.
    if (history is! Map<String, dynamic>) return true;
    final messages = readRows(sentMessages({'history': history}));
    if (!messages.containsKey(messageId)) return true;
    history['messages'] = messages;
    final parentId = (messages[messageId] as Map)['parentId'];
    List<Object?> below(Object? id) => [
      if (messages[id] case {'childrenIds': final List children})
        for (final child in children)
          if (messages.containsKey(child)) child,
    ];
    final removed = {messageId, ...below(messageId)};
    final moved = [for (final id in below(messageId)) ...below(id)];
    if (messages[parentId] case final Map parent) {
      parent['childrenIds'] = [
        for (final child in below(parentId))
          if (child != messageId) child,
        ...moved,
      ];
    }
    for (final id in moved) {
      (messages[id] as Map)['parentId'] = parentId;
    }
    messages.removeWhere((id, _) => removed.contains(id));
    var current = parentId;
    var next = parentId == null
        ? [
            for (final MapEntry(:key, :value) in messages.entries)
              if ((value as Map)['parentId'] == null) key,
          ]
        : below(parentId);
    final visited = <Object?>{};
    while (next.isNotEmpty && visited.add(next.last)) {
      current = next.last;
      next = below(current);
    }
    history['currentId'] = current;
    repairCurrentId(history);
    record.updatedAt = _now();
    return true;
  }

  /// Mirrors `GET /api/v1/chats/pinned` (`get_pinned_chats_by_user_id`): the
  /// ids of pinned chats that are not archived.
  List<String> getPinnedChatIds() => [
    for (final record in _chats.values)
      if (record.pinned && !record.archived && record.ownerId == null)
        record.id,
  ];

  /// Mirrors `GET /api/v1/chats/archived/count`
  /// (`count_archived_chats_by_user_id`).
  int getArchivedChatCount() =>
      _chats.values.where((c) => c.archived && c.ownerId == null).length;

  /// Mirrors `GET /api/v1/chats/{id}/pinned`
  /// (`get_pinned_status_by_id`): the chat's `pinned` flag; throws 401 when
  /// the chat is missing/unowned (the route raises
  /// `HTTP_401_UNAUTHORIZED`).
  bool getChatPinned(String id) {
    final record = _chats[id];
    if (record == null) {
      throw FakeOpenWebUiHttpException(401, 'Unauthorized');
    }
    return record.pinned;
  }

  /// Mirrors `POST /api/v1/chats/{id}/unread` (`mark_chat_unread_by_id`):
  /// stores `last_read_at = 0`. False on a missing id (the route raises 404).
  bool markChatUnread(String id) {
    final record = _chats[id];
    if (record == null) return false;
    record.lastReadAt = 0;
    return true;
  }

  /// Mirrors `POST /api/v1/chats/read` (`mark_chats_read_by_user_id`):
  /// each of the account's own chats that is not archived read through its
  /// own `updated_at`. Answers how many it read.
  int markChatsRead() {
    var read = 0;
    for (final record in _chats.values) {
      if (record.archived || record.ownerId != null) continue;
      record.lastReadAt = record.updatedAt;
      read++;
    }
    return read;
  }

  /// Mirrors the `last_read_at` chat socket event
  /// (`update_chat_last_read_at_by_id`): stamps the chat read at the server
  /// clock. False on a missing id.
  bool markChatRead(String id) {
    final record = _chats[id];
    if (record == null) return false;
    record.lastReadAt = _now();
    return true;
  }

  /// Mirrors `POST /api/v1/chats/{id}/pin` (`pin_chat_by_id` ->
  /// `toggle_chat_pinned_by_id`): a STATELESS TOGGLE that IGNORES the body.
  /// Returns the `ChatResponse` after the flip; null on a missing id.
  Map<String, dynamic>? togglePin(String id) {
    final record = _chats[id];
    if (record == null) return null;
    record.pinned = !record.pinned;
    return _toChatResponse(record);
  }

  /// Mirrors `POST /api/v1/chats/{id}/archive` (`archive_chat_by_id` ->
  /// `toggle_chat_archive_by_id`): a STATELESS TOGGLE that IGNORES the body.
  /// Returns the `ChatResponse` after the flip; null on a missing id.
  Map<String, dynamic>? toggleArchive(String id) {
    final record = _chats[id];
    if (record == null) return null;
    record.archived = !record.archived;
    record.folderId = null;
    return _toChatResponse(record);
  }

  /// Mirrors `POST /api/v1/chats/{id}/folder` (`update_chat_folder_id_by_id`):
  /// sets the chat's `folder_id` (a non-null target must reference a seeded
  /// folder, mirroring the ownership check). Like the vendored
  /// `update_chat_folder_id_by_id_and_user_id` (`models/chats.py`) before
  /// 0.14.1, the move ALSO forces `pinned = False` ([moveUnpins]). A move into
  /// a folder brings the chat out of the archive. Returns
  /// the `ChatResponse`; null on a missing chat id.
  Map<String, dynamic>? moveChatToFolder(String id, String? folderId) {
    final record = _chats[id];
    if (record == null) return null;
    if (folderId != null && !_folders.containsKey(folderId)) {
      throw FakeOpenWebUiHttpException(404, 'Not found');
    }
    record.folderId = folderId;
    if (folderId != null) record.archived = false;
    if (moveUnpins) record.pinned = false;
    record.updatedAt = _now();
    return _toChatResponse(record);
  }

  /// Mirrors `POST /api/v1/folders/` (`create_folder`): the server mints the
  /// id; returns the raw folder map.
  Map<String, dynamic> createFolder({
    required String name,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) {
    final now = _now();
    final id = _uuid.v4();
    final folder = <String, dynamic>{
      'id': id,
      'name': name,
      'parent_id': parentId,
      if (data != null) 'data': _deepCopy(data),
      if (meta != null) 'meta': _deepCopy(meta),
      'created_at': now,
      'updated_at': now,
    };
    _folders[id] = folder;
    return _deepCopy(folder);
  }

  /// Mirrors `POST /api/v1/folders/{id}/update` (`update_folder_by_id`): sets
  /// the name and merges `data` and `meta` into the stored maps key by key
  /// (`{**folder.data, **form.data}`), so a key not in the request keeps its
  /// stored value. No-op on a missing id.
  void updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) {
    final folder = _folders[id];
    if (folder == null) return;
    if (name != null) folder['name'] = name;
    if (data != null) {
      folder['data'] = <String, dynamic>{
        if (folder['data'] is Map)
          ...(folder['data'] as Map).cast<String, dynamic>(),
        ..._deepCopy(data),
      };
    }
    if (meta != null) {
      folder['meta'] = <String, dynamic>{
        if (folder['meta'] is Map)
          ...(folder['meta'] as Map).cast<String, dynamic>(),
        ..._deepCopy(meta),
      };
    }
    folder['updated_at'] = _now();
  }

  /// Mirrors `POST /api/v1/folders/{id}/update/parent`. No-op on a missing id.
  void updateFolderParent(String id, String? parentId) {
    final folder = _folders[id];
    if (folder == null) return;
    folder['parent_id'] = parentId;
    folder['updated_at'] = _now();
  }

  /// Mirrors `POST /api/v1/folders/{id}/update/expanded`
  /// (`update_folder_is_expanded_by_id_and_user_id`). No-op on a missing id.
  void updateFolderExpanded(String id, bool isExpanded) {
    final folder = _folders[id];
    if (folder == null) return;
    folder['is_expanded'] = isExpanded;
    folder['updated_at'] = _now();
  }

  /// Mirrors `DELETE /api/v1/folders/{id}?delete_contents=<flag>`
  /// (`delete_folder_by_id`): removes the folder and every subfolder under
  /// it. When [deleteContents] is true, their chats are deleted; when false,
  /// they are re-parented to root (`folder_id = null`). Returns false on a
  /// missing id.
  bool deleteFolder(String id, {bool deleteContents = true}) {
    if (!_folders.containsKey(id)) return false;
    final subtree = <String>{id};
    var grew = true;
    while (grew) {
      grew = false;
      for (final folder in _folders.values) {
        final parent = folder['parent_id'];
        if (parent is String &&
            subtree.contains(parent) &&
            subtree.add(folder['id'] as String)) {
          grew = true;
        }
      }
    }
    if (deleteContents) {
      _chats.removeWhere((_, record) => subtree.contains(record.folderId));
    } else {
      for (final record in _chats.values) {
        if (subtree.contains(record.folderId)) record.folderId = null;
      }
    }
    _folders.removeWhere((folderId, _) => subtree.contains(folderId));
    return true;
  }

  // ---- Notes (CDT-RFC-001 Phase 5, D-11, R-09) ----
  //
  // Semantics mirrored from `openwebui-src/backend/open_webui/routers/notes.py`
  // + `models/notes.py`. ALL timestamps are NANOSECONDS (`time.time_ns()`);
  // they are NEVER seconds and NEVER reconciled with the chat clock above.

  /// Test helper: seeds a note row with explicit NANOSECOND timestamps,
  /// bypassing the note clock. [extra] folds in unknown top-level keys
  /// (`access_grants` etc.) the server preserves verbatim.
  void seedNote({
    required String id,
    required String title,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
    required int createdAt,
    required int updatedAt,
    bool pinned = false,
    Map<String, dynamic>? extra,
  }) {
    _notes[id] = _NoteRecord(
      id: id,
      title: title,
      data: data == null ? <String, dynamic>{} : _deepCopy(data),
      meta: meta == null ? <String, dynamic>{} : _deepCopy(meta),
      createdAt: createdAt,
      updatedAt: updatedAt,
      pinned: pinned,
      extra: extra == null ? null : _deepCopy(extra),
    );
  }

  /// Mirrors `GET /api/v1/notes/` (`get_notes` -> `Notes.get_notes`): the full
  /// note list ordered `updated_at DESC`, page size 60 with
  /// `skip = (page - 1) * 60` when [page] is given (a missing page returns the
  /// whole ordered list, matching the unpaged route default).
  ///
  /// `NoteUserResponse` shape, with `data` TRUNCATED to
  /// `{'content': {'md': md[:1000]}}` (`_truncate_note_data`) so list `data` is
  /// NOT authoritative — the sync client full-fetches each changed note.
  List<Map<String, dynamic>> getNotes({int? page}) {
    var records = _notes.values.toList();
    records.sort((a, b) {
      final byUpdated = b.updatedAt.compareTo(a.updatedAt);
      if (byUpdated != 0) return byUpdated;
      return a.id.compareTo(b.id);
    });
    if (page != null) {
      final skip = (page - 1) * notePageSize;
      if (skip >= records.length || skip < 0) {
        records = <_NoteRecord>[];
      } else {
        records = records.sublist(skip).take(notePageSize).toList();
      }
    }
    return [for (final record in records) _toNoteListItem(record)];
  }

  /// The ids `GET /api/v1/notes/pinned` answers with, in one list
  /// (`get_pinned_notes_by_user_id`).
  List<String> getPinnedNoteIds() => [
    for (final record in _notes.values)
      if (record.pinned) record.id,
  ];

  /// Mirrors `GET /api/v1/notes/{id}` (`get_note_by_id`): the FULL (untruncated)
  /// `NoteResponse` map; null when missing/deleted.
  Map<String, dynamic>? getNoteById(String id) {
    final record = _notes[id];
    if (record == null) return null;
    return _toNoteResponse(record);
  }

  /// Mirrors `POST /api/v1/notes/create` (`create_new_note` ->
  /// `insert_new_note`): the server mints the id (uuid4) and BOTH ns
  /// timestamps. `title`/`data`/`meta` come from the form; `is_pinned` starts
  /// false; `access_grants` starts empty. Returns the full `NoteModel` map.
  Map<String, dynamic> createNote({
    required String title,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) {
    if (notePagesEnabled && data != null && data.containsKey('pages')) {
      // NoteForm's validator: a 422 before the route runs.
      throw FakeOpenWebUiHttpException(422, 'Create pages using page operations');
    }
    final now = _nowNoteNs();
    final record = _NoteRecord(
      id: _uuid.v4(),
      title: title,
      data: data == null
          ? <String, dynamic>{}
          : notePagesEnabled
          ? _normalizeNotePages(data, title)
          : _deepCopy(data),
      meta: meta == null ? <String, dynamic>{} : _deepCopy(meta),
      createdAt: now,
      updatedAt: now,
    );
    _notes[record.id] = record;
    return _toNoteResponse(record);
  }

  /// Mirrors `POST /api/v1/notes/{id}/update` (`update_note_by_id` ->
  /// `Notes.update_note_by_id`): `title` is replaced when present; `data`/`meta`
  /// are SHALLOW-MERGED (`{**existing, **incoming}`); `updated_at` is restamped
  /// from the note (ns) clock. Returns the updated `NoteModel`; null on a
  /// missing id (the route returns `None` -> a 404 surfaces as null).
  ///
  /// With [notePagesEnabled] it follows 0.12.5 instead: `pages`,
  /// `pages_revision` and `files` in `data` are refused (400), `content` goes
  /// to the page named by `page_id` (a 409 when it is missing on a note with
  /// several pages, or names no page), and other `data` keys merge as before.
  Map<String, dynamic>? updateNote(String id, Map<String, dynamic> patch) {
    final record = _notes[id];
    if (record == null) return null;
    if (notePagesEnabled) {
      _applyPagedNoteUpdate(record, patch);
      record.updatedAt = _nowNoteNs();
      return _toNoteResponse(record);
    }
    if (patch.containsKey('title')) {
      record.title = patch['title'] is String ? patch['title'] as String : '';
    }
    if (patch.containsKey('data')) {
      final incoming = patch['data'];
      record.data = <String, dynamic>{
        ...record.data,
        if (incoming is Map) ..._deepCopy(Map<String, dynamic>.from(incoming)),
      };
    }
    if (patch.containsKey('meta')) {
      final incoming = patch['meta'];
      record.meta = <String, dynamic>{
        ...record.meta,
        if (incoming is Map) ..._deepCopy(Map<String, dynamic>.from(incoming)),
      };
    }
    record.updatedAt = _nowNoteNs();
    return _toNoteResponse(record);
  }

  /// Mirrors `DELETE /api/v1/notes/{id}/delete` (`delete_note_by_id`): false
  /// when the id does not exist, true after removal.
  bool deleteNote(String id) => _notes.remove(id) != null;

  /// Mirrors `POST /api/v1/notes/{id}/pin` (`pin_note_by_id` ->
  /// `toggle_note_pinned_by_id`): a STATELESS per-user TOGGLE that IGNORES the
  /// body and does NOT restamp `updated_at`. Returns the `NoteModel` after the
  /// flip (`is_pinned` reflects the new state); null on a missing id.
  Map<String, dynamic>? togglePinNote(String id) {
    final record = _notes[id];
    if (record == null) return null;
    record.pinned = !record.pinned;
    return _toNoteResponse(record);
  }

  /// The 0.12.5 `Notes.update_note_by_id` over [record]. Throws the
  /// [FakeOpenWebUiHttpException] the route answers with, leaving [record]
  /// unchanged.
  void _applyPagedNoteUpdate(_NoteRecord record, Map<String, dynamic> patch) {
    final Object? rawIncoming = patch['data'];
    final Map<String, dynamic> incoming = rawIncoming is Map
        ? _deepCopy(Map<String, dynamic>.from(rawIncoming))
        : <String, dynamic>{};
    if (incoming.containsKey('pages') ||
        incoming.containsKey('pages_revision')) {
      throw FakeOpenWebUiHttpException(
        400,
        'Use page operations instead of replacing all pages',
      );
    }
    final String title = patch['title'] is String
        ? patch['title'] as String
        : record.title;
    var data = _normalizeNotePages(record.data, record.title);
    if (incoming.containsKey('content') ||
        incoming.containsKey('versions') ||
        incoming.containsKey('files')) {
      if (incoming.containsKey('files')) {
        throw FakeOpenWebUiHttpException(400, 'Attach files through page content');
      }
      final pages = (data['pages'] as List).cast<Map<String, dynamic>>();
      final Object? pageId = patch['page_id'];
      final Map<String, dynamic> page;
      if (pageId is String) {
        page = pages.firstWhere(
          (p) => p['id'] == pageId,
          orElse: () =>
              throw FakeOpenWebUiHttpException(409, 'Page no longer exists'),
        );
      } else if (pages.length != 1) {
        throw FakeOpenWebUiHttpException(
          409,
          'Select a page before editing this note',
        );
      } else {
        page = pages.single;
      }
      final Object? revision = patch['page_revision'];
      if (revision != null && revision != (page['revision'] ?? 0)) {
        throw FakeOpenWebUiHttpException(409, 'Page content changed');
      }
      if (incoming['content'] is Map) {
        page['content'] = <String, dynamic>{
          'json': null,
          'html': '',
          'md': '',
          ...Map<String, dynamic>.from(incoming['content'] as Map),
        };
        page['revision'] = ((page['revision'] as int?) ?? 0) + 1;
        page['generation'] = ((page['generation'] as int?) ?? 0) + 1;
      }
      if (incoming.containsKey('versions')) {
        page['versions'] = incoming['versions'];
      }
    }
    data = _normalizeNotePages(<String, dynamic>{
      ...data,
      for (final entry in incoming.entries)
        if (!const {'content', 'versions', 'files'}.contains(entry.key))
          entry.key: entry.value,
    }, title);
    record.data = data;
    record.title = title;
    if (patch.containsKey('meta')) {
      final Object? meta = patch['meta'];
      record.meta = <String, dynamic>{
        ...record.meta,
        if (meta is Map) ..._deepCopy(Map<String, dynamic>.from(meta)),
      };
    }
  }

  /// Dart port of 0.12.5 `normalize_pages` (`models/notes.py`), enough for
  /// sync tests: a note without pages gets a `main` page holding its content,
  /// an old `files` list is written into the main page as links, and
  /// `content` becomes the one page's content, or every page under a heading
  /// when there are several.
  static Map<String, dynamic> _normalizeNotePages(
    Map<String, dynamic> source,
    String title,
  ) {
    final data = _deepCopy(source);
    final Object? rawPages = data['pages'];
    final List<Map<String, dynamic>> pages = rawPages is List && rawPages.isNotEmpty
        ? [for (final p in rawPages) Map<String, dynamic>.from(p as Map)]
        : <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'main',
              'title': title.isEmpty ? 'Untitled' : title,
              'content': data['content'] is Map
                  ? Map<String, dynamic>.from(data['content'] as Map)
                  : <String, dynamic>{'json': null, 'html': '', 'md': ''},
              'versions': data['versions'] is List ? data['versions'] : <dynamic>[],
              'revision': 0,
              'generation': 0,
            },
          ];
    for (final page in pages) {
      if (page['id'] == 'main' && page['inherit_note_title'] != false) {
        page['title'] = title.isEmpty ? 'Untitled' : title;
      }
    }
    final Object? legacyFiles = data.remove('files');
    if (legacyFiles is List && legacyFiles.isNotEmpty) {
      // `migrate_page_files`: each file the content does not attach yet is
      // added to its markdown, its HTML and its editor JSON.
      final main = pages.first;
      final content = Map<String, dynamic>.from(main['content'] as Map);
      final attached = _contentFileIds(content).toSet();
      var changed = false;
      for (final file in legacyFiles.whereType<Map>()) {
        final id = file['id'];
        if (id is! String) continue;
        if (file['type'] == 'image') {
          // Images stay images: their `data://` references take the URL.
          final url = file['url'];
          if (url is String && url.isNotEmpty) {
            for (final key in const ['md', 'html']) {
              final text = content[key];
              if (text is String && text.contains('data://$id')) {
                content[key] = text.replaceAll('data://$id', url);
                changed = true;
              }
            }
          }
          continue;
        }
        if (!attached.add(id)) continue;
        final href = '/api/v1/files/$id/content';
        final rawName = file['name'] is String ? file['name'] as String : id;
        final md = content['md'] is String ? content['md'] as String : '';
        final html = content['html'] is String && content['html'] != ''
            ? content['html'] as String
            : _markdownToHtml(md);
        content['html'] =
            '$html<div data-file-id="${_escapeHtml(id)}">'
            '<a href="${_escapeHtml(href)}">${_escapeHtml(rawName)}</a></div>';
        final name = rawName.replaceAll('[', '').replaceAll(']', '');
        content['md'] = '$md\n\n[$name]($href)';
        final json = content['json'];
        if (json is Map) {
          final nodes = [...(json['content'] as List? ?? const [])];
          nodes.add({
            'type': 'fileAttachment',
            'attrs': {'id': id, 'name': rawName, 'size': file['size'] ?? 0},
          });
          content['json'] = {...json, 'content': nodes};
        }
        changed = true;
      }
      if (changed) {
        main['content'] = content;
        main['generation'] = ((main['generation'] as int?) ?? 0) + 1;
      }
    }
    data.remove('versions');
    data['pages'] = pages;
    data.putIfAbsent('pages_revision', () => 0);
    String mdOf(Map<String, dynamic> page) {
      final content = page['content'];
      final md = content is Map ? content['md'] : null;
      return md is String ? md : '';
    }

    // `page_paths`: each page by the titles down to it.
    final paths = <String, String>{};
    for (final page in pages) {
      final parent = paths[page['parent_id']];
      paths[page['id'] as String] = parent == null
          ? '${page['title']}'
          : '$parent / ${page['title']}';
    }
    data['content'] = pages.length == 1
        ? _deepCopy(Map<String, dynamic>.from(pages.single['content'] as Map))
        : <String, dynamic>{
            'json': null,
            'md': [
              for (final page in pages)
                '## ${paths[page['id']]}\n\n${mdOf(page)}',
            ].join('\n\n'),
            'html': '',
          };
    data['search_text'] = [
      for (final page in pages) '${paths[page['id']]}\n${mdOf(page)}',
    ].join('\n\n');
    return data;
  }

  /// The files note [id] attaches as a 0.12.5 server counts them
  /// (`get_note_files`): over every page, the `fileAttachment` nodes of its
  /// editor JSON when it has some, else the file links of its HTML, else of
  /// its markdown. Empty for a missing note.
  List<String> noteAttachedFileIds(String id) {
    final record = _notes[id];
    if (record == null) return const <String>[];
    final data = _normalizeNotePages(record.data, record.title);
    return [
      for (final page in (data['pages'] as List).cast<Map>())
        ..._contentFileIds(Map<String, dynamic>.from(page['content'] as Map)),
    ];
  }

  /// `get_content_files`: editor JSON is authoritative when present; HTML,
  /// or the markdown rendered as HTML, serves writers that send no JSON.
  static List<String> _contentFileIds(Map<String, dynamic> content) {
    final json = content['json'];
    if (json is Map) {
      final ids = <String>[];
      void walk(Object? node) {
        if (node is! Map) return;
        if (node['type'] == 'fileAttachment') {
          final attrs = node['attrs'];
          final fileId = attrs is Map ? attrs['id'] : null;
          if (fileId is String && !ids.contains(fileId)) ids.add(fileId);
        }
        for (final child in (node['content'] as List? ?? const [])) {
          walk(child);
        }
      }

      walk(json);
      return ids;
    }
    final html = content['html'] is String && content['html'] != ''
        ? content['html'] as String
        : _markdownToHtml(
            content['md'] is String ? content['md'] as String : '',
          );
    final ids = <String>[];
    for (final match in RegExp(
      r'''href\s*=\s*["']/api/v1/files/([\w-]+)/content["']''',
    ).allMatches(html)) {
      if (!ids.contains(match.group(1))) ids.add(match.group(1)!);
    }
    return ids;
  }

  static String _escapeHtml(String text) => text
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');

  /// Just enough of `markdown.markdown` for file links: each link (not an
  /// image) becomes an anchor; code is not modelled.
  static String _markdownToHtml(String md) => md.replaceAllMapped(
    RegExp(r'(?<!!)\[([^\]\n]*)\]\(([^)\s]+)\)'),
    (m) => '<a href="${m.group(2)}">${m.group(1)}</a>',
  );

  /// `NoteUserResponse` list-item shape with `data` truncated to 1000 chars of
  /// `content.md` (`_truncate_note_data`).
  Map<String, dynamic> _toNoteListItem(_NoteRecord record) => <String, dynamic>{
    'id': record.id,
    'user_id': userId,
    'title': record.title,
    'data': _truncateNoteData(record.data),
    'meta': _deepCopy(record.meta),
    'is_pinned': record.pinned,
    'access_grants': record.extra['access_grants'] ?? <dynamic>[],
    'created_at': record.createdAt,
    'updated_at': record.updatedAt,
    'user': null,
  };

  /// Full (untruncated) `NoteResponse` map, with `access_grants` and any other
  /// unknown keys spread back from [_NoteRecord.extra] (round-trip, non-neg 2).
  Map<String, dynamic> _toNoteResponse(_NoteRecord record) => <String, dynamic>{
    ..._deepCopy(record.extra),
    'id': record.id,
    // A shared note names its creator, not the signed-in user.
    'user_id': record.extra['user_id'] ?? userId,
    'title': record.title,
    // 0.12.5 `_to_note_model` normalizes on every read, without saving.
    'data': notePagesEnabled
        ? _normalizeNotePages(record.data, record.title)
        : _deepCopy(record.data),
    'meta': _deepCopy(record.meta),
    'is_pinned': record.pinned,
    'access_grants': record.extra['access_grants'] ?? <dynamic>[],
    'created_at': record.createdAt,
    'updated_at': record.updatedAt,
  };

  /// Dart port of `_truncate_note_data` (`routers/notes.py`): when
  /// `data['content']['md']` is a string, replace `data` with
  /// `{'content': {'md': md[:1000]}}`; otherwise pass `data` through unchanged.
  static Map<String, dynamic> _truncateNoteData(Map<String, dynamic> data) {
    final content = data['content'];
    final md = content is Map ? content['md'] : null;
    if (md is String) {
      final truncated = md.length > 1000 ? md.substring(0, 1000) : md;
      return <String, dynamic>{
        'content': <String, dynamic>{'md': truncated},
      };
    }
    return _deepCopy(data);
  }

  /// Test helper: seeds a chat row with explicit timestamps and flags,
  /// bypassing the clock and folder validation ([folderId], when given, is
  /// registered as an existing folder as a side effect).
  void seedChat({
    required String id,
    required Map<String, dynamic> blob,
    required int createdAt,
    required int updatedAt,
    String? folderId,
    bool pinned = false,
    bool archived = false,
    int? lastReadAt,
    String? ownerId,
    bool takesReplies = false,
    Map<String, dynamic> meta = const <String, dynamic>{},
  }) {
    if (folderId != null) {
      seedFolder(folderId);
    }
    final copy = _cleanNullBytes(_deepCopy(blob)) as Map<String, dynamic>;
    _chats[id] = _ChatRecord(
      id: id,
      title: _titleFromBlob(copy),
      chat: messagesInChat
          ? copy
          : _asRows(copy, createdAt, ownerId ?? userId),
      createdAt: createdAt,
      updatedAt: updatedAt,
      folderId: folderId,
      pinned: pinned,
      archived: archived,
      lastReadAt: lastReadAt,
      ownerId: ownerId,
      takesReplies: takesReplies,
      meta: _deepCopy(meta),
    );
  }

  /// Whether chat [id], another person's, takes this account's messages.
  void setTakesReplies(String id, bool value) =>
      _chats[id]!.takesReplies = value;

  /// `form_data.chat['title'] if 'title' in form_data.chat else 'New Chat'`
  /// — a key-presence check, mirroring `insert_new_chat`/`update_chat_by_id`.
  static String _titleFromBlob(Map<String, dynamic> blob) =>
      blob['title'] is String ? blob['title'] as String : 'New Chat';

  /// `ChatResponse` shape from the vendored `models/chats.py`.
  /// [chat], or the chat as it reads now.
  Map<String, dynamic> _toChatResponse(
    _ChatRecord record, {
    Map<String, dynamic>? chat,
  }) => <String, dynamic>{
    'id': record.id,
    'user_id': record.ownerId ?? userId,
    if (record.ownerId != null) 'write_access': record.takesReplies,
    'title': record.title,
    'chat': _named(chat ?? _read(record), record.ownerId ?? userId),
    'updated_at': record.updatedAt,
    'created_at': record.createdAt,
    'share_id': null,
    'archived': record.archived,
    'pinned': record.pinned,
    'meta': _deepCopy(record.meta),
    'folder_id': record.folderId,
    'tasks': null,
    'summary': null,
  };

  Map<String, dynamic> _named(Map<String, dynamic> chat, String owner) {
    final copy = _deepCopy(chat);
    nameAuthors(copy, owner);
    return copy;
  }

  Map<String, dynamic> _read(_ChatRecord record) {
    if (messagesInChat) {
      final copy = _deepCopy(record.chat);
      if (copy['history'] case final Map<String, dynamic> history) {
        repairCurrentId(history);
      }
      return copy;
    }
    final history = record.chat['history'] as Map<String, dynamic>;
    final read = {
      ...history,
      'messages': readRows(history['messages'] as FakeMessages),
    };
    repairCurrentId(read);
    return {...record.chat, 'history': read};
  }

  /// Deep copy via JSON round-trip so callers can never alias server state.
  static Map<String, dynamic> _deepCopy(Map<String, dynamic> value) =>
      jsonDecode(jsonEncode(value)) as Map<String, dynamic>;

  /// Mirrors `_clean_null_bytes` / `sanitize_data_for_db`: recursively strip
  /// null bytes from strings in nested dict/list structures.
  static Object? _cleanNullBytes(Object? value) {
    if (value is String) return value.replaceAll('\u0000', '');
    if (value is Map) {
      return <String, dynamic>{
        for (final entry in value.entries)
          entry.key as String: _cleanNullBytes(entry.value),
      };
    }
    if (value is List) return value.map(_cleanNullBytes).toList();
    return value;
  }
}
