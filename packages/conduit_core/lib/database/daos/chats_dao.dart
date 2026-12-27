import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:drift/drift.dart';
import 'package:meta/meta.dart';

import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/database/mappers/stored_message_record.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../../sync/chat_merger.dart';
import '../../utils/message_tree_utils.dart' as message_tree;
import '../app_database.dart';
import '../mappers/answer_edit.dart';
import '../mappers/chat_blob_mapper.dart';
import '../mappers/conversation_assembler.dart';
import '../tables/chats.dart';
import '../tables/messages.dart';
import 'chat_envelope_changes.dart';
import 'chat_list_entry.dart';
import 'chats_dao_bulk_scope.dart';
import 'folders_dao.dart';
import 'outbox_dao.dart';
import 'server_chat_bulk_scope.dart';

export 'chat_list_entry.dart';
export 'server_chat_bulk_scope.dart';

part 'chats_dao.g.dart';

const _chatListColumns =
    'id, title, created_at, updated_at, pinned, archived, folder_id, '
    'last_read_at, held_unread, held_text_at, share_id';

const _archivedChatCountSql = '''
SELECT COUNT(id) AS archived_count
FROM chats
WHERE deleted = 0 AND pinned = 0 AND archived = 1
''';

final class _ChatListWindowStatement {
  const _ChatListWindowStatement(this.sql, this.variables);

  final String sql;
  final List<Variable<int>> variables;
}

_ChatListWindowStatement _chatListWindowStatement({
  required int? regularLimit,
  required int? archivedLimit,
}) {
  final variables = <Variable<int>>[];

  String unpinnedBranch({required bool archived, required int? limit}) {
    final buffer = StringBuffer('''
SELECT $_chatListColumns
FROM chats
WHERE deleted = 0 AND pinned = 0 AND archived = ${archived ? 1 : 0}
''');
    if (limit != null) {
      variables.add(Variable<int>(math.max(0, limit)));
      buffer.write('''
ORDER BY updated_at DESC, id ASC
LIMIT ?
''');
    }
    return buffer.toString();
  }

  final regularSql = unpinnedBranch(archived: false, limit: regularLimit);
  final archivedSql = unpinnedBranch(archived: true, limit: archivedLimit);
  return _ChatListWindowStatement('''
WITH pinned_rows AS (
  SELECT $_chatListColumns
  FROM chats
  WHERE deleted = 0 AND pinned = 1
),
regular_rows AS (
$regularSql
),
archived_rows AS (
$archivedSql
)
SELECT * FROM pinned_rows
UNION ALL
SELECT * FROM regular_rows
UNION ALL
SELECT * FROM archived_rows
ORDER BY updated_at DESC, id ASC
''', variables);
}

/// Minimal local envelope used by full-list server reconciliation.
class ServerChatReconcileEntry {
  const ServerChatReconcileEntry({
    required this.id,
    required this.title,
    required this.dirty,
  });

  final String id;
  final String title;
  final bool dirty;
}

/// What [ChatsDao.settleHeldTurn] did: whether the question was answered
/// meanwhile, and the empty answers it removed.
typedef HeldTurnSettle = ({bool answeredMeanwhile, Set<String> removed});

/// What saving an edited answer did.
enum AnswerTextSave {
  /// Written and queued for the server.
  saved,

  /// The answer already had that text: nothing written.
  unchanged,

  /// Its text is split around tool calls and cannot be edited as one text.
  structured,

  /// No such stored answer (absent or tombstoned chat, a question, an
  /// unknown message): nothing written.
  unavailable,
}

/// Chat row accessor (CDT-RFC-001 §6, §7.4, §10).
/// Mark All as Read's boundary ([ChatsDao.allReadBoundary]): each chat it
/// reads, with the date it reads it through and its hold as stored then,
/// and the read-state clock when it was taken.
typedef AllReadBoundary = ({
  Map<String, ({int through, bool heldUnread, int? heldTextAt})> chats,
  int began,
});

extension ChatServerCopy on ChatRow {
  /// Whether the chat took the server's id and no copy of the server's was
  /// stored since: there is nothing yet to merge a change with.
  bool get lacksServerCopy =>
      !deleted &&
      bodySynced &&
      serverUpdatedAt == null &&
      !id.startsWith('local:');
}

@DriftAccessor(tables: [Chats, Messages])
class ChatsDao extends DatabaseAccessor<AppDatabase>
    with _$ChatsDaoMixin, ChatEnvelopeChanges {
  ChatsDao(super.db);

  final _taskEventVersions = <String, int>{};
  final _pendingTaskEvents = <String, String>{};

  /// Events can precede the first local row. Keep them until a pull can store
  /// them without creating a partial chat or advancing its server watermark.
  List<dynamic>? pendingServerTasks(String chatId) {
    final encoded = _pendingTaskEvents[chatId];
    return encoded == null ? null : jsonDecode(encoded) as List<dynamic>;
  }

  /// Called under the chat lock after a pull merge that stored the server's
  /// copy, and with it these events or a newer task list.
  void clearPendingServerTasks(String chatId) =>
      _pendingTaskEvents.remove(chatId);

  /// A fetch uses this token to avoid overwriting events received while it ran.
  int taskEventVersion(String chatId) => _taskEventVersions[chatId] ?? 0;

  final _modelListVersions = <String, int>{};
  final _unconfirmedModelLists = <String>{};

  /// Counts the model lists stored here for chat [chatId], by a pick or by a
  /// turn sent with a list. A fetch takes it before it reads the chat, so a
  /// copy read before the list was stored does not put the earlier one back:
  /// Open WebUI keeps the chat's date on a model change, so nothing else
  /// tells the copies apart.
  int modelListVersion(String chatId) => _modelListVersions[chatId] ?? 0;

  /// Whether chat [chatId] holds a picked model list the server has not
  /// taken yet. Until it has, a copy the server sends, read before or after
  /// the pick, still holds the earlier list.
  bool hasUnconfirmedModelList(String chatId) =>
      _unconfirmedModelLists.contains(chatId);

  /// Stops holding chat [chatId]'s picked list over the server's: its save
  /// was given up, and the server's list, changed elsewhere maybe, applies.
  void releaseUnconfirmedModelList(String chatId) =>
      _unconfirmedModelLists.remove(chatId);

  void _noteModelListWrite(String chatId) {
    _modelListVersions[chatId] = modelListVersion(chatId) + 1;
  }

  final _pushVersions = <String, int>{};

  /// Counts the pushes of chat [chatId] that have landed on the server here.
  /// A fetch takes it before it reads the chat, so a copy read before a push
  /// landed is known for one: Open WebUI's `updated_at` is whole seconds, and
  /// a copy read just before a push in the same second carries the very
  /// stamp the push left as the merge base.
  int pushVersion(String chatId) => _pushVersions[chatId] ?? 0;

  /// A push of chat [chatId] has landed: the server holds the rows it sent.
  void notePushLanded(String chatId) {
    _pushVersions[chatId] = pushVersion(chatId) + 1;
    noteEnvelopeChanged(chatId);
  }

  final _landedMessageDeletes = <String, Set<String>>{};

  /// The newest messages of chat [chatId] whose delete has landed on the
  /// server here ([noteMessageDeletesLanded]). No op names them any more, but
  /// a copy read before the delete landed may still hold them.
  Set<String> landedMessageDeletes(String chatId) => {
    ...?_landedMessageDeletes[chatId],
  };

  /// The deletes of [messageIds] from chat [chatId] have landed on the
  /// server, as a push of it does ([notePushLanded]).
  void noteMessageDeletesLanded(String chatId, Iterable<String> messageIds) {
    final landed = _landedMessageDeletes.putIfAbsent(chatId, () => <String>{});
    for (final id in messageIds) {
      landed
        ..remove(id)
        ..add(id);
    }
    while (landed.length > 64) {
      landed.remove(landed.first);
    }
    notePushLanded(chatId);
  }

  final _localTurnVersions = <String, int>{};

  /// Counts the turns of chat [chatId] this device stored from its own copy
  /// ([MessagesDao.upsertLocalEchoTurn]). A fetch takes it before it reads
  /// the chat, so a copy read before an answer was stored here, with an
  /// error that reached this device first, does not put it back.
  int localTurnVersion(String chatId) => _localTurnVersions[chatId] ?? 0;

  /// This device stored a turn of chat [chatId] from its own copy.
  void noteLocalTurn(String chatId) {
    _localTurnVersions[chatId] = localTurnVersion(chatId) + 1;
  }

  final _latestShareLinks = <String, ({int at, String? link})>{};

  /// The link to store for chat [chatId] from a copy read at [readAt] with
  /// [read] in it: the latest one known, whether this device wrote it or a
  /// pull read it. Known only for a chat whose link this device has changed
  /// ([updateEnvelope]); any other takes [read]. A copy that does not say
  /// when it was read is older than what is known. Called in the chat's lock.
  String? _latestShareLink(String chatId, int? readAt, String? read) {
    final known = _latestShareLinks[chatId];
    return known == null || (readAt != null && readAt >= known.at)
        ? read
        : known.link;
  }

  /// A copy of chat [chatId] read at [readAt] was stored with [link]: the
  /// latest one known, unless a later one is. Called once the write has
  /// committed, still in the chat's lock: a copy the merge refused says
  /// nothing of the link.
  void _noteShareLinkRead(String chatId, int? readAt, String? link) {
    final known = _latestShareLinks[chatId];
    if (known == null || readAt == null || readAt < known.at) return;
    _latestShareLinks[chatId] = (at: readAt, link: link);
  }

  /// [server], read at [readAt], with the pin, archive and folder to store:
  /// its own, or, for each this device last set after that, [stored]'s. A
  /// folder set here also stays when [readAt] is not known, and is never one
  /// deleted here.
  ChatRows _envelopeKept(ChatRows server, int? readAt, ChatRow? stored) {
    final ChatRowData(:id, :pinned, :archived, :folderId) = server.chat;
    final set = folderSetAfterRead(id, readAt);
    return server.withEnvelope(
      pinned: stored != null && pinnedAfterRead(id, readAt)
          ? stored.pinned
          : pinned,
      archived: stored != null && archivedAfterRead(id, readAt)
          ? stored.archived
          : archived,
      folderId: stored != null && set != null
          ? stored.folderId
          : _foldersDao.folderToStore(set == null ? folderId : set.folderId),
    );
  }

  int _titleClock = 0;
  final _titleWrittenAt = <String, int>{};
  final _titlesWrittenHere = <String, String>{};

  /// Advances whenever this device writes a chat's title on the server
  /// ([noteTitleWritten]). A reader of the server's chats, one chat or a
  /// whole list, takes it before its request, and keeps the stored title of
  /// a chat whose title was written since ([titleWrittenSince]): what it
  /// read may be the title the server held before.
  int get localTitleClock => _titleClock;

  bool titleWrittenSince(String chatId, int since) =>
      (_titleWrittenAt[chatId] ?? 0) > since;

  /// This device wrote [title] as chat [chatId]'s title on the server: a
  /// rename, or a title it had generated. Called in the chat's lock, once
  /// the server took the title.
  void noteTitleWritten(String chatId, String title) {
    _titleWrittenAt[chatId] = ++_titleClock;
    _titlesWrittenHere[chatId] = title;
  }

  /// Whether [title], from a copy of chat [chatId] read at a time not known
  /// here, would change [storedTitle] where this device's last title is one
  /// of the two: a copy older than that title, or one of that title older
  /// than what a pull stored since. A pull, which knows when it read,
  /// decides instead.
  bool _replacesTitleWrittenHere(
    String chatId,
    String storedTitle,
    String title,
  ) {
    final writtenHere = _titlesWrittenHere[chatId];
    return title != storedTitle &&
        (writtenHere == storedTitle || writtenHere == title);
  }

  /// The model list stored with chat [chatId], or null when it has none.
  Future<List<Object?>?> storedChatModels(String chatId) async {
    final row = await getChat(chatId);
    if (row == null) return null;
    final Map<String, dynamic> envelope;
    try {
      envelope = _decodeRawExtraEnvelope(row.rawExtra);
    } on Object {
      // An envelope that cannot be read holds no list to keep.
      return null;
    }
    final models = envelope['models'];
    return models is List ? List<Object?>.of(models) : null;
  }

  /// The server holds chat [chatId]'s stored list now, as a copy fetched
  /// after it was written shows: it need not be held over the server's.
  void confirmModelList(String chatId) => _unconfirmedModelLists.remove(chatId);

  int _readStateClock = 0;
  final _readStateTouchedAt = <String, int>{};
  final _unreadMarksInFlight = <String, int>{};

  /// Advances on every read or unread made on this device. Capture it before
  /// requesting a chat list and pass it as `readStateSince`: the list's
  /// `last_read_at` then never undoes a read or unread made after the request,
  /// nor one whose own request has not reached the server yet.
  int get localReadStateClock => _readStateClock;

  bool _readStateChangedSince(String chatId, int since) =>
      _unreadMarksInFlight.containsKey(chatId) ||
      (_readStateTouchedAt[chatId] ?? 0) > since;

  /// Whether a mark of unread of chat [chatId] is under way ([markUnread]
  /// until its [finishUnread]).
  bool isMarkingUnread(String chatId) =>
      _unreadMarksInFlight.containsKey(chatId);

  void _touchReadState(String chatId, {bool pressed = true}) {
    _readStateTouchedAt[chatId] = ++_readStateClock;
    if (pressed) _readStatePressedAt[chatId] = _readStateClock;
  }

  /// [_readStateClock] when chat [chatId]'s read state was last asked to
  /// change here (a read, a Mark as Unread pressed), not when an unread
  /// mark's request or a Mark All as Read settled: Mark All as Read leaves
  /// only the chats changed by something pressed after its boundary.
  final _readStatePressedAt = <String, int>{};

  int _readStatesStored = 0;

  /// How many reads, unreads and deletes made on this device are stored. A
  /// chat list read once it got here shows them all
  /// ([ChatListEntry.readStatesStored]).
  int get readStatesStored => _readStatesStored;

  /// Counts a read or unread as stored, then has the chat lists read again:
  /// drift had them read when the write landed, before this count.
  void _readStateStored() {
    _readStatesStored++;
    notifyUpdates({TableUpdate.onTable(chats, kind: UpdateKind.update)});
  }

  /// [read]'s result now and after each change to the chats, made after the
  /// change, as drift's `watch()` does, and given [readStatesStored] from
  /// when it was made. A result a later change made stale is dropped.
  Stream<T> _watchChats<T>(Future<T> Function(int readStatesStored) read) {
    late final StreamController<T> controller;
    StreamSubscription<Set<TableUpdate>>? changes;
    var reading = false;
    var changed = false;
    Future<void> readLatest() async {
      if (reading) {
        changed = true;
        return;
      }
      reading = true;
      try {
        do {
          changed = false;
          final stored = _readStatesStored;
          try {
            final result = await read(stored);
            if (!changed && !controller.isClosed) controller.add(result);
          } catch (error, stackTrace) {
            if (!changed && !controller.isClosed) {
              controller.addError(error, stackTrace);
            }
          }
        } while (changed && !controller.isClosed);
      } finally {
        reading = false;
      }
    }

    controller = StreamController<T>(
      onListen: () {
        changes = tableUpdates(TableUpdateQuery.onTable(chats))
            .listen((_) => readLatest(), onDone: controller.close);
        readLatest();
      },
      onCancel: () => changes?.cancel(),
    );
    return controller.stream;
  }

  /// Pin, archive and owner of every non-tombstoned chat with a server id.
  Future<Map<String, ({bool pinned, bool archived, String? userId})>>
  serverChatPinsAndArchives() async {
    final query = selectOnly(chats)
      ..addColumns([chats.id, chats.pinned, chats.archived, chats.userId])
      ..where(chats.deleted.equals(false) & chats.id.like('local:%').not());
    final rows = await query.get();
    return {
      for (final row in rows)
        row.read(chats.id)!: (
          pinned: row.read(chats.pinned)!,
          archived: row.read(chats.archived)!,
          userId: row.read(chats.userId),
        ),
    };
  }

  /// Adopt the reported fields no update but [settledSeq] still owes.
  Future<bool> applyServerPinAndArchive(
    String chatId, {
    bool? pinned,
    bool? archived,
    Value<String?> folderId = const Value.absent(),
    String? ownerId,
    int? settledSeq,
  }) {
    return transaction(() async {
      final existing = await getChat(chatId);
      if (existing == null || existing.deleted) return false;
      final edits = existing.dirty
          ? await _outboxDao.pendingChatEdits(chatId, exceptSeq: settledSeq)
          : ChatUpdateEdits.none;
      final pin = !edits.pin && pinned != null && pinned != existing.pinned;
      final archive =
          !edits.archive && archived != null && archived != existing.archived;
      final folder =
          folderId.present &&
          !edits.folder &&
          _foldersDao.folderToStore(folderId.value) == folderId.value &&
          folderId.value != existing.folderId;
      final owner = ownerId != null && existing.userId == null;
      if (!pin && !archive && !folder && !owner) return false;
      await (update(chats)..where((t) => t.id.equals(chatId))).write(
        ChatsCompanion(
          pinned: pin ? Value(pinned) : const Value.absent(),
          archived: archive ? Value(archived) : const Value.absent(),
          folderId: folder ? folderId : const Value.absent(),
          userId: owner ? Value(ownerId) : const Value.absent(),
        ),
      );
      return true;
    });
  }

  /// NARROW projection (REQ §10.2): selectOnly() with exactly the
  /// [ChatListEntry] columns — payload/rawExtra/blobMeta/meta MUST NOT appear
  /// in the SQL. WHERE deleted = false; ORDER BY updatedAt DESC, id ASC.
  /// [regularLimit] and [archivedLimit] independently window unpinned active
  /// and archived rows. Pinned rows are always included regardless of age.
  Stream<List<ChatListEntry>> watchChatList({
    int? regularLimit,
    int? archivedLimit,
  }) {
    if (regularLimit != null || archivedLimit != null) {
      final statement = _chatListWindowStatement(
        regularLimit: regularLimit,
        archivedLimit: archivedLimit,
      );
      final query = customSelect(
        statement.sql,
        variables: statement.variables,
        readsFrom: {chats},
      );
      return _watchChats(
        (stored) async => [
          for (final row in await query.get())
            _entryFromCustomRow(row, readStatesStored: stored),
        ],
      );
    }
    final query = _activeChatsListQuery();
    return _watchChats(
      (stored) async => [
        for (final row in await query.get())
          _entryFromProjection(row, readStatesStored: stored),
      ],
    );
  }

  /// Exact live count for the independently paged archived drawer section.
  /// Pinned rows belong to the pinned section even if a stale server envelope
  /// also marks them archived, so they are deliberately excluded here.
  Stream<int> watchArchivedChatCount() {
    return customSelect(
      _archivedChatCountSql,
      readsFrom: {chats},
    ).watchSingle().map((row) => row.read<int>('archived_count'));
  }

  @visibleForTesting
  Future<List<String>> debugExplainChatListWindow({
    required int regularLimit,
    required int archivedLimit,
  }) async {
    final statement = _chatListWindowStatement(
      regularLimit: regularLimit,
      archivedLimit: archivedLimit,
    );
    final rows = await customSelect(
      'EXPLAIN QUERY PLAN ${statement.sql}',
      variables: statement.variables,
    ).get();
    return rows
        .map((row) => row.read<String>('detail'))
        .toList(growable: false);
  }

  @visibleForTesting
  Future<List<String>> debugExplainArchivedChatCount() async {
    final rows = await customSelect('EXPLAIN QUERY PLAN $_archivedChatCountSql')
        .get();
    return rows
        .map((row) => row.read<String>('detail'))
        .toList(growable: false);
  }

  /// Shared WHERE + ORDER BY for the active-chats list. Both [watchChatList]
  /// and [getChatPage] start from this so the deleted-filter and ordering stay
  /// structurally identical (the page must compose seamlessly with the watch
  /// stream; see [getChatPage]).
  JoinedSelectStatement<HasResultSet, dynamic> _activeChatsListQuery() {
    return _listProjection()
      ..where(chats.deleted.equals(false))
      ..orderBy([
        OrderingTerm.desc(chats.updatedAt),
        OrderingTerm.asc(chats.id),
      ]);
  }

  /// One-shot page using the same narrow projection and deterministic ordering
  /// as [watchChatList]. The live UI uses [watchChatList]'s regular-row window;
  /// this offset form remains useful for cold-read budgets and batch callers.
  Future<List<ChatListEntry>> getChatPage({
    required int limit,
    required int offset,
  }) async {
    final query = _activeChatsListQuery()..limit(limit, offset: offset);
    final rows = await query.get();
    return rows.map(_entryFromProjection).toList(growable: false);
  }

  /// Same projection, WHERE id = ?.
  Stream<ChatListEntry?> watchChatMeta(String chatId) {
    final query = _listProjection()..where(chats.id.equals(chatId));
    return query.watchSingleOrNull().map(
      (row) => row == null ? null : _entryFromProjection(row),
    );
  }

  /// [watchChatMeta], once.
  Future<ChatListEntry?> getChatMeta(String chatId) async {
    final query = _listProjection()..where(chats.id.equals(chatId));
    final row = await query.getSingleOrNull();
    return row == null ? null : _entryFromProjection(row);
  }

  /// deleted=false, ORDER BY updatedAt DESC.
  Future<List<ChatListEntry>> getChatsInFolder(String folderId) async {
    final query = _listProjection()
      ..where(chats.folderId.equals(folderId) & chats.deleted.equals(false))
      ..orderBy([OrderingTerm.desc(chats.updatedAt)]);
    final rows = await query.get();
    return rows.map(_entryFromProjection).toList(growable: false);
  }

  /// Full row, one-shot.
  Future<ChatRow?> getChat(String chatId) {
    return (select(chats)..where((t) => t.id.equals(chatId))).getSingleOrNull();
  }

  /// Ids of the chats deleted here whose delete has not reached the server
  /// (the tombstones it still drains).
  Future<Set<String>> tombstonedChatIds() async {
    final query = selectOnly(chats)
      ..addColumns([chats.id])
      ..where(chats.deleted.equals(true));
    return {for (final row in await query.get()) row.read(chats.id)!};
  }

  /// The chat's own stored `params` (empty when it has none), or null when the
  /// chat is absent, tombstoned, or only an envelope stub: a stub's empty
  /// `rawExtra` says nothing about the chat's params, so it must not shadow a
  /// copy the caller already holds. Reads one row; never touches messages.
  Future<Map<String, dynamic>?> getChatParams(String chatId) async {
    final row = await getChat(chatId);
    if (row == null || row.deleted || !row.bodySynced) return null;
    return openWebUiChatParamsFromRawExtra(row.rawExtra);
  }

  /// NARROW envelope projection (REQ §10.2) of every non-tombstoned chat that
  /// carries a SERVER id (`id NOT LIKE 'local:%'`). Used by the §7.5 full-ID
  /// reconcile to diff ids and recover titles missed by the watermark pull.
  /// `local:` rows (never reached the server) are excluded.
  Future<List<ServerChatReconcileEntry>> allServerChatReconcileEntries() async {
    final query = selectOnly(chats)
      ..addColumns([chats.id, chats.title, chats.dirty])
      ..where(chats.deleted.equals(false) & chats.id.like('local:%').not());
    final rows = await query.get();
    return rows
        .map(
          (row) => ServerChatReconcileEntry(
            id: row.read(chats.id)!,
            title: row.read(chats.title)!,
            dirty: row.read(chats.dirty)!,
          ),
        )
        .toList(growable: false);
  }

  /// Transactional server write (fast-forward replace, RFC §7.4 line 2 — no
  /// dirty rows exist in Phase 1). Caller MUST hold ChatLocks for
  /// `rows.chat.id`; the DAO does NOT lock. Entire body runs inside ONE
  /// transaction (REQ §10.1) so the list stream emits once per chat merge.
  Future<void> upsertServerChat({
    required ChatRows rows,
    String? shareId,
    String? userId,
    Map<String, dynamic> meta = const {},
    int? listLastReadAt,
  }) {
    final chat = rows.chat;
    return transaction(() async {
      final existing = await getChat(chat.id);
      await _writeChatRows(
        rows: rows,
        shareId: shareId,
        userId: userId,
        meta: meta,
        listLastReadAt: listLastReadAt,
        existingLastReadAt: existing?.lastReadAt,
        serverUpdatedAt: chat.updatedAt,
        serverCopyAt: chat.updatedAt,
        chatDirty: false,
      );
    });
  }

  /// Three-way pull merge (CDT-RFC-001 §7.4) in ONE transaction (REQ §10.1).
  /// Caller MUST hold ChatLocks for `server.chat.id`.
  ///
  /// Reads the existing chat + message rows (and their dirty flags) and:
  ///  * no existing row → plain server insert (first sync; == fast-forward);
  ///  * existing dirty tombstone (deleted && dirty) → SKIP entirely (the
  ///    pending `deleteChat` wins; the drainer purges on confirm) so the
  ///    fast-forward never resurrects a locally-deleted chat;
  ///  * a copy older than the base (or read before a push or a turn stored
  ///    here, [readBeforeLocalWrite], which a never-synced stub honours too)
  ///    → SKIP entirely, reported as [ChatMergeWriteResult.staleRead];
  ///  * otherwise → pure [mergeChat] then write per [MergeOutcome]:
  ///    - noRemoteChange: rows untouched (only `mustPush` is reported);
  ///    - fastForward: delete+reinsert messages `dirty=false`,
  ///      `serverUpdatedAt = S.updatedAt`, `dirty=false` (today's body);
  ///    - threeWay: upsert the merged envelope `dirty=true`,
  ///      `serverUpdatedAt = base` (UNCHANGED), delete+reinsert merged messages
  ///      with `dirty` set per the merged dirty-id set.
  ///
  /// Returns the [MergeOutcome] and `mustPush`. When the merged result diverges
  /// from the server, this method also reasserts a pending `updateChat` op in
  /// the SAME transaction as the dirty row writes (REQ 4 / outbox atomicity).
  ///
  /// A turn whose response is still queued here keeps its rows where it
  /// can ([_withQueuedTurns]); one whose rows the merge drops all the same
  /// leaves the outbox, and its question's words are kept for the chat's
  /// draft ([_settleDroppedTurns]), so nothing waits behind a request no row
  /// shows.
  ///
  /// [readAt] is what [beginServerRead] gave before [server] was asked for:
  /// a chat deleted here since is not stored again, and a pin or archive made
  /// here since stays. Without it, [shareId] is stored only for a chat whose link this device
  /// has not changed, and the copy's folder only for one whose
  /// folder it has not set.
  Future<ChatMergeWriteResult> mergeServerChat({
    required ChatRows server,
    int? readAt,
    String? shareId,
    String? userId,
    Map<String, dynamic>? meta,
    int? listLastReadAt,
    int? readStateSince,
    bool refreshWhenClean = false,
    bool readBeforeLocalWrite = false,
  }) async {
    String? link;
    final result = await transaction(() async {
      final stored = await getChat(server.chat.id);
      if (stored == null && deletedAfterRead(server.chat.id, readAt)) {
        return const ChatMergeWriteResult(
          outcome: MergeOutcome.noRemoteChange,
          mustPush: false,
          deletedHere: true,
        );
      }
      link = _latestShareLink(server.chat.id, readAt, shareId);
      final queued = await _queuedTurnWords(server.chat.id);
      final merged = await _mergeServerChatRows(
        server: _envelopeKept(server, readAt, stored),
        shareId: link,
        userId: userId,
        meta: meta,
        listLastReadAt: listLastReadAt,
        readStateSince: readStateSince,
        refreshWhenClean: refreshWhenClean,
        readBeforeLocalWrite: readBeforeLocalWrite,
      );
      await _settleDroppedTurns(server.chat.id, queued);
      return merged;
    });
    if (result.stored) _noteShareLinkRead(server.chat.id, readAt, link);
    return result;
  }

  Future<ChatMergeWriteResult> _mergeServerChatRows({
    required ChatRows server,

    /// The server's `share_id`, as given. Authoritative: null is a deleted
    /// link, not an unknown one -- which is why this is only ever passed a
    /// whole server response.
    String? shareId,
    String? userId,
    Map<String, dynamic>? meta,
    int? listLastReadAt,

    /// [localReadStateClock] when the list carrying [listLastReadAt] was
    /// requested; null when the caller has no list.
    int? readStateSince,

    /// Apply the server's copy to a clean row even when its `updated_at`
    /// matches the base. For explicit single-chat pulls, made right after a
    /// change: Open WebUI's timestamps are whole seconds, and a model that
    /// answers in under one writes its placeholder and its final answer in
    /// the same second. A pull between the two stored the placeholder, and
    /// the equal timestamp then made every later pull a no-op -- the answer
    /// never arrived. Background cycles leave this off: comparing
    /// timestamps is what keeps them cheap.
    bool refreshWhenClean = false,

    /// The copy was read before a push of this chat landed
    /// ([pushVersion]), before this device stored a turn of its own
    /// ([localTurnVersion]), or before it wrote the chat's title on the
    /// server ([titleWrittenSince]): older than any of them, whatever its
    /// `updated_at` says.
    bool readBeforeLocalWrite = false,
  }) {
    return transaction(() async {
      // A message whose delete has not landed yet stays out: the server's
      // copy may still hold it, such as a held question's empty answer.
      final unsentDeletes = await _outboxDao.unsentMessageDeletes(
        server.chat.id,
      );
      final serverRows = await _withQueuedTurns(
        server.withoutMessages(unsentDeletes),
        unsentDeletes: unsentDeletes,
      );
      final serverChat = serverRows.chat;
      final existing = await getChat(serverChat.id);
      final edits = existing?.dirty == true
          ? await _outboxDao.pendingChatEdits(serverChat.id)
          : ChatUpdateEdits.none;
      // The list may predate a read or unread made here since.
      final listedReadAt =
          readStateSince != null &&
              _readStateChangedSince(serverChat.id, readStateSince)
          ? null
          : listLastReadAt;
      // Null is omitted metadata; an explicit empty map clears server tags.
      final resolvedMeta = meta ?? _decodeMeta(existing?.meta ?? '{}');

      // First sync for this id, OR a never-synced envelope stub
      // (serverUpdatedAt == null). Clean stubs can fast-forward to the full
      // server body. Dirty stubs cannot: migration can append local messages to
      // an envelope stub before the first body pull, and _writeChatRows replaces
      // all messages.
      if (existing == null || existing.serverUpdatedAt == null) {
        if (existing != null && existing.dirty && existing.deleted) {
          return const ChatMergeWriteResult(
            outcome: MergeOutcome.noRemoteChange,
            mustPush: false,
          );
        }
        // A copy read before a push or a turn stored here, as for a synced
        // chat below. Both writes here would drop a turn this device stored
        // in the stub since: its rows are clean, and the copy lacks them.
        if (existing != null && readBeforeLocalWrite) {
          return _mergeResultWithUpdateOpIfMissing(
            serverChat.id,
            ChatMergeWriteResult(
              outcome: MergeOutcome.noRemoteChange,
              mustPush: existing.dirty,
              staleRead: true,
            ),
          );
        }
        if (existing != null && existing.dirty) {
          final localMessages = await attachedDatabase.messagesDao.getForChat(
            serverChat.id,
          );
          final local = chatRowsFromDb(existing, localMessages);
          final dirtyMessageIds = changedIds(localMessages);
          final result = mergeChat(
            server: serverRows,
            local: local,
            base: serverChat.updatedAt - 1,
            chatEnvelopeDirty: true,
            dirtyMessageIds: dirtyMessageIds,
            edits: edits,
          );
          await _writeChatRows(
            rows: result.merged,
            shareId: shareId,
            userId: userId,
            meta: resolvedMeta,
            listLastReadAt: listedReadAt,
            existingLastReadAt: existing.lastReadAt,
            serverUpdatedAt: result.newServerUpdatedAt,
            serverCopyAt: serverChat.updatedAt,
            chatDirty: true,
            dirtyMessageIds: result.dirtyMessageIds,
          );
          return _mergeResultWithUpdateOpIfMissing(
            serverChat.id,
            ChatMergeWriteResult(
              outcome: result.outcome,
              mustPush: result.mustPush,
            ),
          );
        }
        await _writeChatRows(
          rows: existing == null
              ? serverRows
              : withAnswersFinishedHere(
                  serverRows,
                  chatRowsFromDb(
                    existing,
                    await attachedDatabase.messagesDao.getForChat(
                      serverChat.id,
                    ),
                  ).messages,
                ),
          shareId: shareId,
          userId: userId,
          meta: resolvedMeta,
          listLastReadAt: listedReadAt,
          existingLastReadAt: existing?.lastReadAt,
          serverUpdatedAt: serverChat.updatedAt,
          serverCopyAt: serverChat.updatedAt,
          chatDirty: false,
        );
        return const ChatMergeWriteResult(
          outcome: MergeOutcome.fastForward,
          mustPush: false,
        );
      }

      // Dirty tombstone: the pending deleteChat wins. Do not touch rows; the
      // drainer purges on server confirm (§7.5). Never clear `deleted` here.
      if (existing.deleted && existing.dirty) {
        return const ChatMergeWriteResult(
          outcome: MergeOutcome.noRemoteChange,
          mustPush: false,
        );
      }

      final base = existing.serverUpdatedAt!;

      final localMessages = await attachedDatabase.messagesDao.getForChat(
        serverChat.id,
      );
      final local = chatRowsFromDb(existing, localMessages);
      final dirtyMessageIds = changedIds(localMessages);

      // A copy older than the base: read before a push of this chat landed,
      // which moved the base on. Its rows are not news, and taking them (a
      // pull asked for by name refreshes a clean chat) would put the chat
      // back to before the push -- a message just sent, and its answer's
      // placeholder, gone until the next pull, and a queued answer's request
      // dropped for want of its placeholder. A copy read before a push that
      // landed in the same second carries the base itself, so the push is
      // counted too ([readBeforeLocalWrite]), as is an answer this device
      // stored since the copy was read. Nothing beside the rows is taken
      // either: the copy's model list is the one the push replaced, and its
      // tags and share link are no safer. The caller reads the chat again
      // for them ([ChatMergeWriteResult.staleRead]).
      if (serverChat.updatedAt < base || readBeforeLocalWrite) {
        return _mergeResultWithUpdateOpIfMissing(
          serverChat.id,
          ChatMergeWriteResult(
            outcome: MergeOutcome.noRemoteChange,
            mustPush: existing.dirty || dirtyMessageIds.isNotEmpty,
            staleRead: true,
          ),
        );
      }

      final result = mergeChat(
        server: serverRows,
        local: local,
        base: base,
        chatEnvelopeDirty: existing.dirty,
        dirtyMessageIds: dirtyMessageIds,
        edits: edits,
        textsNotChanged: textsNotChanged(local, localMessages),
      );

      // A copy as new as the one holding the text a hold waits for holds
      // that text, even dated as the base: a push of this device's left the
      // server's copy there ([holdUnreadUntilPulled]).
      final heldText = existing.heldTextAt;
      final storesHeldText =
          heldText != null && serverChat.updatedAt >= heldText;
      if ((refreshWhenClean || storesHeldText) &&
          result.outcome == MergeOutcome.noRemoteChange &&
          !existing.dirty &&
          dirtyMessageIds.isEmpty) {
        await _writeChatRows(
          rows: withAnswersFinishedHere(serverRows, local.messages),
          shareId: shareId,
          userId: userId,
          meta: resolvedMeta,
          listLastReadAt: listedReadAt,
          existingLastReadAt: existing.lastReadAt,
          serverUpdatedAt: base,
          serverCopyAt: serverChat.updatedAt,
          chatDirty: false,
        );
        return const ChatMergeWriteResult(
          outcome: MergeOutcome.fastForward,
          mustPush: false,
        );
      }

      switch (result.outcome) {
        case MergeOutcome.noRemoteChange:
          if (refreshWhenClean && !edits.models) {
            // Asked for by name, of a chat with edits of its own: the server's
            // model list, which a model change made elsewhere leaves undated,
            // replaces the one here, and nothing else does. A list picked
            // here that the server has not taken yet is in the server's copy
            // already (see `PullSync`).
            await _adoptServerModelList(existing, serverChat.rawExtra);
          }
          // Open WebUI writes a compaction's summary without moving
          // `updated_at` either: rows with edits of their own keep them, and
          // take the summary, or the next save of the chat would drop it.
          await _adoptContextSummaries(serverChat.id, {
            for (final m in serverRows.messages)
              if (m.payload['contextSummary'] case final String summary
                  when summary.isNotEmpty)
                m.id: summary,
          });
          // Rows untouched; only re-assert push below when needed. Except
          // `meta`, the share id and `last_read_at`: Open WebUI writes a
          // chat's tags, its share link and its read state to those columns
          // alone, without moving `updated_at`, so each change looks like no
          // change at all. Without this a tag, a share or a read made
          // anywhere never reached a chat that had already been pulled once.
          await _refreshEnvelopeIfChanged(
            existing,
            resolvedMeta,
            shareId,
            listLastReadAt: listedReadAt,
          );
          return _mergeResultWithUpdateOpIfMissing(
            serverChat.id,
            ChatMergeWriteResult(
              outcome: result.outcome,
              mustPush: result.mustPush,
            ),
          );
        case MergeOutcome.fastForward:
          await _writeChatRows(
            rows: result.merged,
            shareId: shareId,
            userId: userId,
            meta: resolvedMeta,
            listLastReadAt: listedReadAt,
            existingLastReadAt: existing.lastReadAt,
            serverUpdatedAt: result.newServerUpdatedAt,
            serverCopyAt: serverChat.updatedAt,
            chatDirty: false,
          );
          return _mergeResultWithUpdateOpIfMissing(
            serverChat.id,
            ChatMergeWriteResult(
              outcome: result.outcome,
              mustPush: result.mustPush,
            ),
          );
        case MergeOutcome.threeWay:
          await _writeChatRows(
            rows: result.merged,
            shareId: shareId,
            userId: userId,
            meta: resolvedMeta,
            listLastReadAt: listedReadAt,
            existingLastReadAt: existing.lastReadAt,
            serverUpdatedAt: result.newServerUpdatedAt,
            serverCopyAt: serverChat.updatedAt,
            chatDirty: true,
            dirtyMessageIds: result.dirtyMessageIds,
          );
          return _mergeResultWithUpdateOpIfMissing(
            serverChat.id,
            ChatMergeWriteResult(
              outcome: result.outcome,
              mustPush: result.mustPush,
            ),
          );
      }
    });
  }

  /// [server], the server's copy of a chat, with each turn whose response
  /// this device still has queued, running or failed that the copy lacks:
  /// its question and answer stay, so the answer keeps its Remove. Another
  /// device may have deleted the message the turn follows, and its rows with
  /// it; a clean row the copy lacks is otherwise dropped. Dirty rows are the
  /// merge's own, and a held turn's answers are meant to go. With no such
  /// turn, [server] is stored as it came.
  ///
  /// A kept question stays under its parent while the copy has it, else it
  /// follows the message the copy shows ([openWebUiShownMessageId]; a root
  /// only in an empty history). Its answer becomes current only where the
  /// turn follows that message, so nothing the server shows is hidden; any
  /// other kept turn is another version of its question, reached by the
  /// version arrows. Every message whose children changed lists them again.
  Future<ChatRows> _withQueuedTurns(
    ChatRows server, {
    required Set<String> unsentDeletes,
  }) async {
    // A messages container kept as it came (null, not a map) is written back
    // in place of the rows, which would hide a kept turn: none is kept there.
    if (!server.blobHadHistory ||
        !server.historyHadMessages ||
        server.historyExtra.containsKey('messages')) {
      return _withTurnsInFlight(server, unsentDeletes: unsentDeletes);
    }
    final chatId = server.chat.id;
    final ops =
        await (select(_outboxDao.outboxOps)..where(
              (t) =>
                  t.chatId.equals(chatId) &
                  t.kind.equals(OutboxKind.requestCompletion.name),
            ))
            .get();
    final have = {for (final m in server.messages) m.id};
    final kept = <MessageRow>[];
    for (final op in ops) {
      if (_decodeJsonObject(op.payload)['held'] == true) continue;
      for (final answerId in _requestCompletionAssistantIds(op.payload)) {
        if (have.contains(answerId) || unsentDeletes.contains(answerId)) {
          continue;
        }
        final answer = await attachedDatabase.messagesDao.getMessage(
          chatId,
          answerId,
        );
        if (answer == null || answer.dirty) continue;
        final questionId = answer.parentId;
        if (questionId != null && !have.contains(questionId)) {
          final question = await attachedDatabase.messagesDao.getMessage(
            chatId,
            questionId,
          );
          if (question == null || question.dirty) continue;
          kept.add(question);
          have.add(question.id);
        }
        kept.add(answer);
        have.add(answer.id);
      }
    }
    final row = kept.isEmpty ? null : await getChat(chatId);
    if (row == null) return server;

    final serverById = {for (final m in server.messages) m.id: m.payload};
    final shown = message_tree.openWebUiShownMessageId(
      serverById,
      server.chat.currentMessageId,
    );
    final byId = <String, MessageRowData>{
      for (final m in server.messages) m.id: m,
    };
    final order = [for (final m in server.messages) m.id];
    // What the copy shows stays current, also where it named nothing and the
    // kept turns would have changed what is recovered.
    String? current = shown;
    final parentsTouched = <String>{};
    for (final m in chatRowsFromDb(row, kept).messages) {
      // A first question kept beside a history the server holds follows
      // what it shows too: a second root is no version anywhere here.
      final parent = m.parentId != null && have.contains(m.parentId)
          ? m.parentId
          : shown;
      byId[m.id] = _withParent(m, parent);
      order.add(m.id);
      if (parent != null) parentsTouched.add(parent);
      parentsTouched.add(m.id);
      // A turn that carries on from the branch's end so far ends it: what
      // the server shows, then each kept turn that follows on (several sent
      // while the first still waited).
      final question = m.role == 'user' ? null : byId[parent];
      if (question != null &&
          (parent == current || question.parentId == current)) {
        current = m.id;
      }
    }
    for (final id in parentsTouched) {
      final message = byId[id];
      if (message == null) continue;
      // A child moved under another parent leaves; one the copy keeps no
      // row for (an entry that is no message) stays as listed.
      final listed = [
        for (final child in message_tree.rawMessageChildrenIds(message.payload))
          if (byId[child] == null || byId[child]!.parentId == id) child,
      ];
      for (final childId in order) {
        if (byId[childId]!.parentId == id && !listed.contains(childId)) {
          listed.add(childId);
        }
      }
      byId[id] = _withChildren(message, listed);
    }
    final c = server.chat;
    return ChatRows(
      chat: ChatRowData(
        id: c.id,
        title: c.title,
        folderId: c.folderId,
        pinned: c.pinned,
        archived: c.archived,
        currentMessageId: current,
        createdAt: c.createdAt,
        updatedAt: c.updatedAt,
        rawExtra: c.rawExtra,
      ),
      messages: [for (final id in order) byId[id]!],
      unmappableMessages: server.unmappableMessages,
      unmappableMessageOrder: server.unmappableMessageOrder,
      blobHadTitle: server.blobHadTitle,
      blobTitleValue: server.blobTitleValue,
      blobHadHistory: true,
      historyHadMessages: true,
      historyHadCurrentId:
          server.historyHadCurrentId || current != c.currentMessageId,
      // A current id kept as it came (not a string) would stand in for the
      // one set here.
      historyExtra: current == c.currentMessageId
          ? server.historyExtra
          : ({...server.historyExtra}..remove('currentId')),
    );
  }

  /// [server], a copy that cannot keep a turn, with the stored rows of each
  /// turn whose request is being sent, as they are: the drainer owns that
  /// request, and once it settles the next pull keeps or settles the turn.
  /// A held turn's answers and those whose delete waits stay out, as in
  /// [_withQueuedTurns].
  Future<ChatRows> _withTurnsInFlight(
    ChatRows server, {
    required Set<String> unsentDeletes,
  }) async {
    final chatId = server.chat.id;
    final ops =
        await (select(_outboxDao.outboxOps)..where(
              (t) =>
                  t.chatId.equals(chatId) &
                  t.kind.equals(OutboxKind.requestCompletion.name) &
                  t.status.equals(OutboxStatus.failed).not(),
            ))
            .get();
    final have = {for (final m in server.messages) m.id};
    final kept = <MessageRow>[];
    for (final op in ops) {
      if (_decodeJsonObject(op.payload)['held'] == true) continue;
      if (op.status == OutboxStatus.pending &&
          !requestCompletionSubmitted(op.payload)) {
        continue;
      }
      for (final answerId in _requestCompletionAssistantIds(op.payload)) {
        if (unsentDeletes.contains(answerId)) continue;
        final answer = await attachedDatabase.messagesDao.getMessage(
          chatId,
          answerId,
        );
        if (answer == null || !have.add(answer.id)) continue;
        final questionId = answer.parentId;
        final question = questionId == null
            ? null
            : await attachedDatabase.messagesDao.getMessage(chatId, questionId);
        if (question != null && have.add(question.id)) kept.add(question);
        kept.add(answer);
      }
    }
    final row = kept.isEmpty ? null : await getChat(chatId);
    if (row == null) return server;
    return ChatRows(
      chat: server.chat,
      messages: [...server.messages, ...chatRowsFromDb(row, kept).messages],
      unmappableMessages: server.unmappableMessages,
      unmappableMessageOrder: server.unmappableMessageOrder,
      blobHadTitle: server.blobHadTitle,
      blobTitleValue: server.blobTitleValue,
      blobHadHistory: server.blobHadHistory,
      historyHadMessages: server.historyHadMessages,
      historyHadCurrentId: server.historyHadCurrentId,
      historyExtra: server.historyExtra,
    );
  }

  static MessageRowData _withParent(MessageRowData m, String? parentId) =>
      m.parentId == parentId
      ? m
      : _messageRowWith(
          m,
          parentId: parentId,
          payload: {...m.payload, 'parentId': parentId},
        );

  static MessageRowData _withChildren(MessageRowData m, List<String> ids) =>
      const ListEquality<String>().equals(
            message_tree.rawMessageChildrenIds(m.payload),
            ids,
          ) &&
          m.payload['childrenIds'] is List
      ? m
      : _messageRowWith(
          m,
          parentId: m.parentId,
          payload: {...m.payload, 'childrenIds': ids},
        );

  static MessageRowData _messageRowWith(
    MessageRowData m, {
    required String? parentId,
    required Map<String, dynamic> payload,
  }) => MessageRowData(
    id: m.id,
    chatId: m.chatId,
    parentId: parentId,
    role: m.role,
    content: m.content,
    model: m.model,
    createdAt: m.createdAt,
    orderIndex: m.orderIndex,
    payload: payload,
  );

  /// Each response request of chat [chatId] queued here (not held, not
  /// being sent or accepted): its answers, and its question's words.
  Future<Map<int, ({List<String> answers, String words})>> _queuedTurnWords(
    String chatId,
  ) async {
    final ops =
        await (select(_outboxDao.outboxOps)..where(
              (t) =>
                  t.chatId.equals(chatId) &
                  t.kind.equals(OutboxKind.requestCompletion.name) &
                  t.status.equals(OutboxStatus.inFlight).not(),
            ))
            .get();
    final queued = <int, ({List<String> answers, String words})>{};
    for (final op in ops) {
      if (_decodeJsonObject(op.payload)['held'] == true) continue;
      if (op.status == OutboxStatus.pending &&
          requestCompletionSubmitted(op.payload)) {
        continue;
      }
      final answers = _requestCompletionAssistantIds(op.payload).toList();
      String? words;
      for (final answerId in answers) {
        final answer = await attachedDatabase.messagesDao.getMessage(
          chatId,
          answerId,
        );
        final questionId = answer?.parentId;
        if (questionId == null) continue;
        final question = await attachedDatabase.messagesDao.getMessage(
          chatId,
          questionId,
        );
        if (question?.role == 'user') words ??= question!.content;
      }
      // Only a request whose turn is stored here can lose it.
      if (words != null) queued[op.seq] = (answers: answers, words: words);
    }
    return queued;
  }

  /// Settles each request in [queued] none of whose answers the merge left
  /// a row for: a copy with no history to keep them in (written by another
  /// client without one). The request leaves the outbox, so later sends do
  /// not wait behind it, and its question's words are kept in storage
  /// beside the chat's draft ([ComposerDraftsDao.appendRecovered]). Nothing
  /// shows them yet.
  Future<void> _settleDroppedTurns(
    String chatId,
    Map<int, ({List<String> answers, String words})> queued,
  ) async {
    for (final MapEntry(key: seq, value: turn) in queued.entries) {
      var kept = false;
      for (final answerId in turn.answers) {
        if (await attachedDatabase.messagesDao.getMessage(chatId, answerId) !=
            null) {
          kept = true;
        }
      }
      if (kept) continue;
      // The words are kept first, apart from the draft a composer saves
      // over: a chat that can take none (deleted meanwhile) keeps its
      // request too, rather than lose both.
      if (turn.words.trim().isNotEmpty) {
        try {
          await attachedDatabase.composerDraftsDao.appendRecovered(
            chatId,
            turn.words,
          );
        } on StateError {
          continue;
        }
      }
      await (delete(
        _outboxDao.outboxOps,
      )..where((t) => t.seq.equals(seq))).go();
    }
  }

  /// Completes the envelope after create recovery remaps the local rows.
  /// Caller holds the chat lock; message/dirty/outbox state stays untouched.
  Future<void> refreshServerEnvelope(
    String chatId, {
    required Map<String, dynamic> meta,
    int? readAt,
    String? shareId,
  }) async {
    String? link;
    final stored = await transaction(() async {
      final existing = await getChat(chatId);
      if (existing == null) return false;
      link = _latestShareLink(chatId, readAt, shareId);
      await _refreshEnvelopeIfChanged(existing, meta, link);
      return true;
    });
    if (stored) _noteShareLinkRead(chatId, readAt, link);
  }

  static Map<String, dynamic> _decodeMeta(String stored) {
    try {
      final decoded = jsonDecode(stored);
      return decoded is Map<String, dynamic> ? decoded : const {};
    } on FormatException {
      return const {};
    }
  }

  /// Caller is inside [mergeServerChat]'s transaction. Writes the server's
  /// `meta` and share id over the stored ones when they differ.
  ///
  /// Omitted metadata is resolved before this method; an empty map here is
  /// authoritative. A null share id means the link was deleted.
  /// Writes the `models` of the server's envelope [serverEnvelope] into
  /// [existing]'s, leaving the rest of it as it is. An unreadable stored
  /// envelope is left alone.
  Future<void> _adoptServerModelList(
    ChatRow existing,
    Map<String, dynamic> serverEnvelope,
  ) async {
    if (!serverEnvelope.containsKey('models')) return;
    final Map<String, dynamic> local;
    try {
      local = _decodeRawExtraEnvelope(existing.rawExtra);
    } on StateError {
      return;
    }
    final Object? models = serverEnvelope['models'];
    if (const DeepCollectionEquality().equals(local['models'], models)) return;
    await (update(chats)..where((t) => t.id.equals(existing.id))).write(
      ChatsCompanion(
        rawExtra: Value(
          jsonEncode(<String, dynamic>{...local, 'models': models}),
        ),
      ),
    );
  }

  /// Puts Open WebUI's compaction [summaries] (by message id) on [chatId]'s
  /// stored rows that do not hold them, leaving everything else in each row,
  /// and whether it is dirty, as it is. Run under the chat's lock, so a save
  /// of the chat made after it carries them. Returns how many rows changed.
  Future<int> adoptContextSummaries(
    String chatId,
    Map<String, String> summaries,
  ) => transaction(() => _adoptContextSummaries(chatId, summaries));

  Future<int> _adoptContextSummaries(
    String chatId,
    Map<String, String> summaries,
  ) async {
    if (summaries.isEmpty) return 0;
    final rows = await (select(
      messages,
    )..where((t) => t.chatId.equals(chatId) & t.id.isIn(summaries.keys))).get();
    var changed = 0;
    for (final row in rows) {
      final Object? decoded;
      try {
        decoded = jsonDecode(row.payload);
      } on FormatException {
        continue;
      }
      if (decoded is! Map) continue;
      final summary = summaries[row.id]!;
      if (decoded['contextSummary'] == summary) continue;
      await (update(
        messages,
      )..where((t) => t.chatId.equals(chatId) & t.id.equals(row.id))).write(
        MessagesCompanion(
          payload: Value(
            jsonEncode(<String, dynamic>{
              for (final e in decoded.entries) e.key.toString(): e.value,
              'contextSummary': summary,
            }),
          ),
        ),
      );
      changed++;
    }
    return changed;
  }

  Future<void> _refreshEnvelopeIfChanged(
    ChatRow existing,
    Map<String, dynamic> meta,
    String? shareId, {
    int? listLastReadAt,
  }) async {
    Object? stored;
    try {
      stored = jsonDecode(existing.meta);
    } on FormatException {
      stored = null;
    }
    // Structurally, not as text: the same map encoded in a different key
    // order would otherwise rewrite the row, and wake every list watcher, on
    // every pull of every chat.
    final metaChanged = !const DeepCollectionEquality().equals(stored, meta);
    final shareChanged = shareId != existing.shareId;
    final lastReadAt = mergeServerLastReadAt(
      existing.lastReadAt,
      listLastReadAt,
    );
    final readChanged = lastReadAt != existing.lastReadAt;
    if (!metaChanged && !shareChanged && !readChanged) return;
    await (update(chats)..where((t) => t.id.equals(existing.id))).write(
      ChatsCompanion(
        meta: metaChanged ? Value(jsonEncode(meta)) : const Value.absent(),
        shareId: shareChanged ? Value(shareId) : const Value.absent(),
        lastReadAt: readChanged ? Value(lastReadAt) : const Value.absent(),
      ),
    );
  }

  /// Caller is inside [mergeServerChat]'s transaction. Reasserts an active
  /// updateChat atomically with dirty merge writes unless an update/create
  /// already covers this chat.
  Future<ChatMergeWriteResult> _mergeResultWithUpdateOpIfMissing(
    String chatId,
    ChatMergeWriteResult result,
  ) async {
    if (!result.mustPush) return result;
    final active = await _outboxDao.activeForChat(
      chatId,
      domainKind: OutboxKind.updateChat,
    );
    final hasUpdateOrCreate = active.any((op) {
      final kind = OutboxKind.fromName(op.kind);
      return kind == OutboxKind.updateChat || kind == OutboxKind.createChat;
    });
    // Nor for a change the server refused: a pull does not try that again.
    if (!hasUpdateOrCreate && !await _outboxDao.hasUnconfirmedUpdate(chatId)) {
      await _outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: chatId);
    }
    return result;
  }

  /// Shared chat-body writer. The fast-forward / first-sync callers pass
  /// `chatDirty: false` (chat row + messages all `dirty=false`); the three-way
  /// caller passes `chatDirty: true` with the surviving [dirtyMessageIds] so
  /// those message rows stay dirty. Always `deleted=false`, `bodySynced=true`,
  /// and an incremental synchronization of message rows. `serverUpdatedAt` is
  /// the caller's contract (fast-forward advances it to today's body; three-way
  /// keeps it at `base` so the push advances it). Local-only chats pass null
  /// because they have no remote merge base.
  Future<void> _writeChatRows({
    required ChatRows rows,
    required String? shareId,
    String? userId,
    required Map<String, dynamic> meta,
    required int? listLastReadAt,
    required int? existingLastReadAt,
    required int? serverUpdatedAt,

    /// The `updated_at` of the server copy [rows] come from; null for a
    /// local-only chat.
    required int? serverCopyAt,
    required bool chatDirty,
    Set<String> dirtyMessageIds = const {},
  }) async {
    final chat = rows.chat;
    final mergedLastReadAt = mergeServerLastReadAt(
      existingLastReadAt,
      listLastReadAt,
    );

    await into(chats).insertOnConflictUpdate(
      ChatsCompanion.insert(
        id: chat.id,
        title: chat.title,
        folderId: Value(chat.folderId),
        pinned: Value(chat.pinned),
        archived: Value(chat.archived),
        currentMessageId: Value(chat.currentMessageId),
        createdAt: chat.createdAt,
        updatedAt: chat.updatedAt,
        serverUpdatedAt: Value(serverUpdatedAt),
        dirty: Value(chatDirty),
        deleted: const Value(false),
        bodySynced: const Value(true),
        rawExtra: Value(jsonEncode(chat.rawExtra)),
        blobMeta: Value(jsonEncode(blobMetaJson(rows))),
        shareId: Value(shareId),
        userId: Value(userId),
        meta: Value(jsonEncode(meta)),
        lastReadAt: Value(mergedLastReadAt),
      ),
    );

    if (serverCopyAt != null) {
      // The text a hold waited for is stored now ([holdUnreadUntilPulled]).
      await customUpdate(
        'UPDATE chats SET held_text_at = NULL '
        'WHERE id = ? AND held_text_at <= ?',
        variables: [
          Variable.withString(chat.id),
          Variable.withInt(serverCopyAt),
        ],
        updates: {chats},
        updateKind: UpdateKind.update,
      );
    }

    final incoming = await attachedDatabase.messagesDao.withTextOfOrigin(rows);
    await _syncMessages(chat.id, incoming, dirtyIds: dirtyMessageIds);
  }

  Future<void> _syncMessages(
    String chatId,
    List<MessageRowData> incoming, {
    Set<String> dirtyIds = const {},
  }) async {
    final existingRows = await (select(
      messages,
    )..where((t) => t.chatId.equals(chatId))).get();
    final existingById = <String, MessageRow>{
      for (final row in existingRows) row.id: row,
    };
    final incomingIds = <String>{};
    final inserts = <MessagesCompanion>[];
    final updates =
        <
          ({
            MessageRow existing,
            MessageRowData row,
            String payload,
            bool dirty,
          })
        >[];

    for (final row in incoming) {
      incomingIds.add(row.id);
      final existing = existingById[row.id];
      // Open WebUI's copy does not have what only this device knows of the
      // message; the stored row may.
      final payload = jsonEncode(
        withStoredRecord(row.payload, existing?.payload, fromServer: true),
      );
      final dirty = dirtyIds.contains(row.id);
      if (existing == null) {
        inserts.add(_messageCompanion(row, payload: payload, dirty: dirty));
        continue;
      }
      if (!_messageRowMatches(existing, row, payload: payload, dirty: dirty)) {
        updates.add((
          existing: existing,
          row: row,
          payload: payload,
          dirty: dirty,
        ));
      }
    }

    final staleIds = existingById.keys
        .where((id) => !incomingIds.contains(id))
        .toList(growable: false);
    if (staleIds.isEmpty && inserts.isEmpty && updates.isEmpty) return;

    await batch((b) {
      for (final id in staleIds) {
        b.deleteWhere(
          messages,
          (t) => t.chatId.equals(chatId) & t.id.equals(id),
        );
      }
      if (inserts.isNotEmpty) {
        b.insertAll(messages, inserts);
      }
      for (final update in updates) {
        b.update(
          messages,
          _messageUpdateCompanion(
            update.existing,
            update.row,
            payload: update.payload,
            dirty: update.dirty,
          ),
          where: (t) => t.chatId.equals(chatId) & t.id.equals(update.row.id),
        );
      }
    });
    await attachedDatabase.syncMetaDao.dropRanOutQuestionsOfGoneAnswers();
  }

  MessagesCompanion _messageCompanion(
    MessageRowData row, {
    required String payload,
    required bool dirty,
  }) {
    return MessagesCompanion.insert(
      id: row.id,
      chatId: row.chatId,
      parentId: Value(row.parentId),
      role: row.role,
      content: row.content,
      model: Value(row.model),
      createdAt: row.createdAt,
      orderIndex: row.orderIndex,
      payload: payload,
      dirty: Value(dirty),
    );
  }

  MessagesCompanion _messageUpdateCompanion(
    MessageRow existing,
    MessageRowData row, {
    required String payload,
    required bool dirty,
  }) {
    return MessagesCompanion(
      parentId: existing.parentId == row.parentId
          ? const Value.absent()
          : Value(row.parentId),
      role: existing.role == row.role ? const Value.absent() : Value(row.role),
      content: existing.content == row.content
          ? const Value.absent()
          : Value(row.content),
      model: existing.model == row.model
          ? const Value.absent()
          : Value(row.model),
      createdAt: existing.createdAt == row.createdAt
          ? const Value.absent()
          : Value(row.createdAt),
      orderIndex: existing.orderIndex == row.orderIndex
          ? const Value.absent()
          : Value(row.orderIndex),
      payload: existing.payload == payload
          ? const Value.absent()
          : Value(payload),
      dirty: existing.dirty == dirty ? const Value.absent() : Value(dirty),
    );
  }

  bool _messageRowMatches(
    MessageRow existing,
    MessageRowData incoming, {
    required String payload,
    required bool dirty,
  }) {
    return existing.parentId == incoming.parentId &&
        existing.role == incoming.role &&
        existing.content == incoming.content &&
        existing.model == incoming.model &&
        existing.createdAt == incoming.createdAt &&
        existing.orderIndex == incoming.orderIndex &&
        existing.payload == payload &&
        existing.dirty == dirty;
  }

  /// Batch-inserts message rows for a chat (caller owns the preceding
  /// `delete(messages)` and the enclosing transaction). `dirty` is set per
  /// [dirtyIds]; when [allDirty] is true every row is dirty (local-create
  /// path). The `payload` column feeds the `chat_fts` insert trigger.
  Future<void> _insertMessages(
    List<MessageRowData> rows, {
    Set<String> dirtyIds = const {},
    bool allDirty = false,
  }) async {
    await batch((b) {
      b.insertAll(messages, [
        for (final message in rows)
          _messageCompanion(
            message,
            payload: jsonEncode(message.payload),
            dirty: allDirty || dirtyIds.contains(message.id),
          ),
      ]);
    });
  }

  /// Envelope-only stub for archived metadata (Q-03 default) and summary
  /// upserts. One tx; insert (bodySynced=false, blobMeta='{}') when absent;
  /// when present, update ONLY title/updatedAt/createdAt, provided
  /// pinned/archived/folderId, and lastReadAt by [mergeServerLastReadAt];
  /// NEVER touches messages, bodySynced, blobMeta, rawExtra.
  Future<void> upsertEnvelopeStub({
    required String id,
    required String title,
    required int createdAt,
    required int updatedAt,
    bool? pinned,
    bool? archived,
    Value<String?> folderId = const Value.absent(),
    int? lastReadAt,

    /// [localReadStateClock] when the list carrying [lastReadAt] was
    /// requested; null when [lastReadAt] is not from a list.
    int? readStateSince,

    /// [localTitleClock] when the list carrying [title] was requested.
    int? titleSince,

    /// An optimistic list entry has no authority over an existing envelope.
    bool activityOnlyIfPresent = false,
  }) {
    return transaction(() async {
      if (folderId.present) {
        folderId = Value(_foldersDao.folderToStore(folderId.value));
      }
      final existing = await getChat(id);
      if (existing == null) {
        await into(chats).insert(
          ChatsCompanion.insert(
            id: id,
            title: title,
            createdAt: createdAt,
            updatedAt: updatedAt,
            pinned: Value(pinned ?? false),
            archived: Value(archived ?? false),
            folderId: folderId,
            lastReadAt: Value(lastReadAt),
            bodySynced: const Value(false),
            blobMeta: const Value('{}'),
          ),
        );
        return;
      }
      if (activityOnlyIfPresent) return touchActivity(id, updatedAt);
      final edits = existing.dirty
          ? await _outboxDao.pendingChatEdits(id)
          : ChatUpdateEdits.none;
      final keepsTitle =
          edits.title ||
          (titleSince != null && titleWrittenSince(id, titleSince));
      await (update(chats)..where((t) => t.id.equals(id))).write(
        ChatsCompanion(
          title: keepsTitle ? const Value.absent() : Value(title),
          createdAt: Value(createdAt),
          updatedAt: existing.dirty ? const Value.absent() : Value(updatedAt),
          pinned: edits.pin || pinned == null
              ? const Value.absent()
              : Value(pinned),
          archived: edits.archive || archived == null
              ? const Value.absent()
              : Value(archived),
          folderId: edits.folder ? const Value.absent() : folderId,
          lastReadAt:
              readStateSince != null &&
                  _readStateChangedSince(id, readStateSince)
              ? const Value.absent()
              : Value(mergeServerLastReadAt(existing.lastReadAt, lastReadAt)),
        ),
      );
    });
  }

  // Activity alone must not invalidate an in-flight pin or archive read.
  Future<void> touchActivity(String chatId, int date) async {
    await (update(chats)..where(
          (t) =>
              t.id.equals(chatId) &
              t.updatedAt.isSmallerThanValue(date) &
              t.deleted.equals(false),
        ))
        .write(ChatsCompanion(updatedAt: Value(date)));
  }

  /// Partial server-confirmed envelope update; affects 0 rows when id absent.
  /// With [keepTitleWrittenHere], [title] is from a copy shown here, read at
  /// a time not known: it does not replace the title this device last
  /// wrote. Caller holds the chat lock.
  Future<int> updateEnvelope(
    String chatId, {
    Value<String> title = const Value.absent(),
    Value<String?> folderId = const Value.absent(),
    Value<bool> pinned = const Value.absent(),
    Value<bool> archived = const Value.absent(),
    Value<int> updatedAt = const Value.absent(),
    Value<String?> shareId = const Value.absent(),
    bool keepTitleWrittenHere = false,
  }) async {
    noteEnvelopeChanged(
      chatId,
      pinned: pinned.present,
      archived: archived.present,
    );
    if (shareId.present) {
      _latestShareLinks[chatId] = (
        at: beginServerRead(),
        link: shareId.value,
      );
    }
    var keptTitle = title;
    if (keepTitleWrittenHere && title.present) {
      final stored = await getChat(chatId);
      if (stored != null &&
          _replacesTitleWrittenHere(chatId, stored.title, title.value)) {
        keptTitle = const Value.absent();
      }
    }
    return (update(chats)..where((t) => t.id.equals(chatId))).write(
      ChatsCompanion(
        title: keptTitle,
        folderId: folderId,
        pinned: pinned,
        archived: archived,
        updatedAt: updatedAt,
        shareId: shareId,
      ),
    );
  }

  /// Stores a checklist event without changing body, dirty state or watermark.
  /// The caller serializes this with pulls through the chat lock.
  Future<void> updateServerTasks(
    String chatId,
    List<Map<String, dynamic>> tasks,
  ) {
    _taskEventVersions[chatId] = taskEventVersion(chatId) + 1;
    return transaction(() async {
      final existing = await getChat(chatId);
      if (existing == null) {
        _pendingTaskEvents[chatId] = jsonEncode(tasks);
        return;
      }
      final meta = Map<String, dynamic>.from(_decodeMeta(existing.meta));
      if (const DeepCollectionEquality().equals(
        meta['_conduit_tasks'],
        tasks,
      )) {
        _pendingTaskEvents.remove(chatId);
        return;
      }
      meta['_conduit_tasks'] = tasks;
      await (update(chats)..where((t) => t.id.equals(chatId))).write(
        ChatsCompanion(meta: Value(jsonEncode(meta))),
      );
      _pendingTaskEvents.remove(chatId);
    });
  }

  /// Persists a server-generated title in both the list envelope and the
  /// round-trip blob metadata without advancing the server watermark.
  ///
  /// The caller holds `ChatLocks.runExclusive(chatId)`. This is a
  /// server-origin write, so it deliberately leaves dirty/outbox state alone.
  ///
  /// [renamedHere]: a rename this device just wrote to the server, which
  /// replaces a pending local title too: it is the newer of the two.
  Future<String?> updateServerGeneratedTitle(
    String chatId,
    String title, {
    bool renamedHere = false,
  }) {
    return transaction(() async {
      final existing = await getChat(chatId);
      if (existing == null) return null;

      Map<String, dynamic> blobMeta;
      try {
        final decoded = jsonDecode(existing.blobMeta);
        blobMeta = decoded is Map
            ? Map<String, dynamic>.from(decoded)
            : <String, dynamic>{};
      } catch (_) {
        blobMeta = <String, dynamic>{};
      }
      // A local envelope rename changes `chats.title` before the reconstructed
      // blob metadata is updated. Preserve that divergence while the row is
      // dirty; a dirty row whose title still matches its blob has only local
      // body/message edits and can safely accept the generated title.
      final blobHadTitle = blobMeta['blobHadTitle'] == true;
      final hasPendingLocalTitle =
          !renamedHere &&
          existing.dirty &&
          (!blobHadTitle || blobMeta['blobTitleValue'] != existing.title);
      final persistedTitle = hasPendingLocalTitle ? existing.title : title;
      blobMeta['v'] ??= 1;
      blobMeta['blobHadTitle'] = true;
      blobMeta['blobTitleValue'] = persistedTitle;

      await (update(chats)..where((t) => t.id.equals(chatId))).write(
        ChatsCompanion(
          title: Value(persistedTitle),
          blobMeta: Value(jsonEncode(blobMeta)),
        ),
      );
      return persistedTitle;
    });
  }

  // Local mutations enqueue in the same transaction as their row writes.
  // Callers hold the chat lock. A DAO must never acquire it recursively.
  OutboxDao get _outboxDao => attachedDatabase.outboxDao;
  FoldersDao get _foldersDao => attachedDatabase.foldersDao;

  /// Inserts or replaces a complete on-device chat without creating outbox
  /// work. This is the durable write seam for direct-provider conversations
  /// that must never be synchronized to Open WebUI.
  ///
  /// The row has no remote merge base (`serverUpdatedAt = null`) and both the
  /// chat and message rows remain clean. Replacing the message set is
  /// intentional: [rows] is the complete local source of truth.
  Future<void> upsertLocalOnlyChat({
    required ChatRows rows,
    Map<String, dynamic> meta = const {},
    int? lastReadAt,
  }) {
    return transaction(() async {
      final existing = await getChat(rows.chat.id);
      await _writeChatRows(
        rows: rows,
        shareId: null,
        meta: meta,
        listLastReadAt: lastReadAt,
        existingLastReadAt: existing?.lastReadAt,
        serverUpdatedAt: null,
        serverCopyAt: null,
        chatDirty: false,
      );
    });
  }

  /// Appends or replaces local-only messages and advances the chat tip without
  /// dirtying rows or enqueuing either an update or completion operation.
  Future<void> appendLocalOnlyMessages({
    required String chatId,
    required List<MessageRowData> messages,
    String? currentMessageId,
    int? updatedAt,
  }) {
    return appendMessagesWithUpdateOp(
      chatId: chatId,
      messages: messages,
      currentMessageId: currentMessageId,
      updatedAt: updatedAt,
      enqueueUpdate: false,
      enqueueCompletion: false,
    );
  }

  /// Updates an on-device chat envelope without marking it dirty or creating an
  /// Open WebUI outbox operation.
  Future<void> updateLocalOnlyEnvelope(
    String chatId, {
    Value<String> title = const Value.absent(),
    Value<String?> folderId = const Value.absent(),
    Value<bool> pinned = const Value.absent(),
    Value<bool> archived = const Value.absent(),
    Value<int> updatedAt = const Value.absent(),
  }) async {
    await (update(chats)..where((t) => t.id.equals(chatId))).write(
      ChatsCompanion(
        title: title,
        folderId: folderId,
        pinned: pinned,
        archived: archived,
        updatedAt: updatedAt,
        dirty: const Value(false),
      ),
    );
  }

  /// Permanently removes an on-device chat. Any unexpected stale outbox rows
  /// are deleted defensively so this method cannot leave synchronizable work
  /// behind.
  Future<void> deleteLocalOnlyChat(String chatId) async {
    await transaction(() async {
      await _outboxDao.purgeFor([chatId], OutboxKind.deleteChat);
      await (delete(chats)..where((t) => t.id.equals(chatId))).go();
      await _deleteChatRemapMetadata(chatId);
    });
    _readStatesStored++;
  }

  /// A local edit adds nothing to read. Keep a read chat read through
  /// the new date, without moving the chat back if the device clock lags.
  Future<void> updateEnvelopeWithOutbox(
    String chatId, {
    Value<String> title = const Value.absent(),
    Value<String?> folderId = const Value.absent(),
    Value<bool> pinned = const Value.absent(),
    Value<bool> archived = const Value.absent(),
    Value<int> updatedAt = const Value.absent(),
    required bool enqueue,
  }) {
    noteEnvelopeChanged(
      chatId,
      pinned: pinned.present,
      archived: archived.present,
    );
    return transaction(() async {
      final row = await getChat(chatId);
      if (row == null || row.deleted) return;
      final edits = <String, dynamic>{
        // The name made up for a chat, confirmed, is chosen too.
        if (title.present &&
            (title.value != row.title || chatId.startsWith('local:')))
          'titleEdit': true,
        if (folderId.present && folderId.value != row.folderId)
          'folderEdit': true,
        if (pinned.present && pinned.value != row.pinned) 'pinEdit': true,
        if (archived.present && archived.value != row.archived)
          'archiveEdit': true,
      };
      if (edits.isEmpty) return;
      if (updatedAt.present) {
        await keepReadThroughOwnPush(chatId, updatedAt.value);
      }
      await (update(chats)..where((t) => t.id.equals(chatId))).write(
        ChatsCompanion(
          title: title,
          folderId: folderId,
          pinned: pinned,
          archived: archived,
          dirty: const Value(true),
        ),
      );
      if (updatedAt.present) {
        await customUpdate(
          'UPDATE chats SET updated_at = max(updated_at, ?) WHERE id = ?',
          variables: [
            Variable.withInt(updatedAt.value),
            Variable.withString(chatId),
          ],
          updates: {chats},
          updateKind: UpdateKind.update,
        );
      }
      if (enqueue) {
        await _outboxDao.enqueue(
          kind: OutboxKind.updateChat,
          chatId: chatId,
          payload: edits,
        );
      }
    });
  }

  /// Patches only the chat's own `params` inside its stored blob envelope
  /// ([ChatRow.rawExtra]): [set] keys are written (a null value is a real
  /// "default" override), [remove] keys are dropped so the chat inherits again.
  /// Every other `params` key, every other envelope key, the messages and the
  /// folder/current-message columns are left exactly as stored.
  ///
  /// Marks the chat `dirty` and enqueues an `updateChat` op in the same
  /// transaction, so a failed write leaves neither a partial edit nor an
  /// orphan op. A patch that changes nothing writes nothing and enqueues
  /// nothing. Returns the params now stored, or null when the chat is absent or
  /// tombstoned (nothing is written). A stored `params` that is not an object
  /// is replaced only when there is something to write. Caller holds the chat
  /// lock.
  Future<Map<String, dynamic>?> patchChatParamsWithOutbox(
    String chatId, {
    Map<String, dynamic> set = const <String, dynamic>{},
    Iterable<String> remove = const <String>[],
    required int updatedAt,
  }) {
    return transaction(() async {
      final row = await getChat(chatId);
      if (row == null || row.deleted) return null;

      final decoded = _decodeRawExtraEnvelope(row.rawExtra);
      final current = openWebUiChatParamsFrom(decoded['params']);
      final next = <String, dynamic>{...current, ...set};
      for (final key in remove) {
        next.remove(key);
      }
      final storedAsObject = decoded['params'] is Map;
      if (storedAsObject &&
          const DeepCollectionEquality().equals(current, next)) {
        return current;
      }
      if (!storedAsObject && next.isEmpty) return current;

      await (update(chats)..where((t) => t.id.equals(chatId))).write(
        ChatsCompanion(
          rawExtra: Value(
            jsonEncode(<String, dynamic>{...decoded, 'params': next}),
          ),
          updatedAt: Value(updatedAt),
          dirty: const Value(true),
        ),
      );
      // The flag is what lets a later pull keep these params over a newer
      // server copy; an unrelated dirty envelope would not carry it.
      await _outboxDao.enqueue(
        kind: OutboxKind.updateChat,
        chatId: chatId,
        payload: const <String, dynamic>{kUpdateChatParamsEditKey: true},
      );
      return next;
    });
  }

  /// Records the user's explicit choice of active branch: points the chat's
  /// `currentId` at [messageId] (the leaf the caller resolved), marks the chat
  /// `dirty` and enqueues an `updateChat` op flagged as a branch edit, in one
  /// transaction. The flag is what lets a later pull keep this leaf over a newer
  /// server one; an unrelated dirty envelope would not carry it.
  ///
  /// Only the envelope moves. No message row is written or marked dirty, every
  /// `childrenIds` list stays as stored, and the blob bookkeeping is touched
  /// only so `history.currentId` is emitted on the next push (a blob that never
  /// had one, or kept a non-string one verbatim, would otherwise drop the
  /// choice). Returns true when the choice was written, false when [messageId]
  /// already is the stored `currentId` (nothing is written or enqueued), and
  /// null when nothing can be written: the chat is absent, tombstoned, has no
  /// materialized body or history, keeps a malformed `currentId` verbatim, or
  /// has no message [messageId]. Caller holds the chat lock.
  Future<bool?> patchChatCurrentMessageWithOutbox(
    String chatId,
    String messageId, {
    required int updatedAt,
  }) {
    return transaction(() async {
      final row = await getChat(chatId);
      if (row == null || row.deleted || !row.bodySynced) return null;
      final message =
          await (select(
                messages,
              )..where((t) => t.chatId.equals(chatId) & t.id.equals(messageId)))
              .getSingleOrNull();
      if (message == null) return null;

      final blobMeta = _decodeJsonObject(row.blobMeta);
      if (blobMeta['blobHadHistory'] != true) return null;
      // A non-string `currentId` is kept verbatim in historyExtra and shadows
      // the column on every push. Replacing it would destroy bytes this edit
      // has no business touching, so such a chat cannot take the choice.
      final historyExtra = blobMeta['historyExtra'];
      if (historyExtra is Map && historyExtra.containsKey('currentId')) {
        return null;
      }
      final emitsCurrentId = blobMeta['historyHadCurrentId'] == true;
      if (row.currentMessageId == messageId && emitsCurrentId) return false;

      blobMeta['historyHadCurrentId'] = true;
      await (update(chats)..where((t) => t.id.equals(chatId))).write(
        ChatsCompanion(
          currentMessageId: Value(messageId),
          blobMeta: emitsCurrentId
              ? const Value.absent()
              : Value(jsonEncode(blobMeta)),
          updatedAt: Value(updatedAt),
          dirty: const Value(true),
        ),
      );
      await _outboxDao.enqueue(
        kind: OutboxKind.updateChat,
        chatId: chatId,
        payload: const <String, dynamic>{kUpdateChatBranchEditKey: true},
      );
      return true;
    });
  }

  /// Saves (or, with a null [merged], removes) the merged response of one
  /// assistant message: its `merged` object, exactly as Open WebUI stores it.
  ///
  /// Only that one key of that one message row changes. The answer's own
  /// content, every other answer of the turn and every unknown key stay as
  /// stored. The message row is marked dirty and the chat's `updateChat` op is
  /// queued in the same transaction, so a write that fails leaves neither a
  /// half-saved merge nor an orphan op. Returns false, writing nothing, when the
  /// chat is absent or tombstoned or the message is not an assistant message of
  /// it. Caller holds the chat lock.
  Future<bool> patchMessageMergedWithOutbox(
    String chatId,
    String messageId, {
    required Map<String, dynamic>? merged,
    required int updatedAt,
  }) {
    return transaction(() async {
      final row = await getChat(chatId);
      if (row == null || row.deleted) return false;
      final message =
          await (select(
                messages,
              )..where((t) => t.chatId.equals(chatId) & t.id.equals(messageId)))
              .getSingleOrNull();
      if (message == null || message.role != 'assistant') return false;

      final payload = _decodeJsonObject(message.payload);
      if (merged == null) {
        payload.remove('merged');
      } else {
        payload['merged'] = merged;
      }
      await (update(
        messages,
      )..where((t) => t.chatId.equals(chatId) & t.id.equals(messageId))).write(
        MessagesCompanion(
          payload: Value(jsonEncode(payload)),
          dirty: const Value(true),
        ),
      );
      await (update(chats)..where((t) => t.id.equals(chatId))).write(
        ChatsCompanion(updatedAt: Value(updatedAt), dirty: const Value(true)),
      );
      await _outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: chatId);
      return true;
    });
  }

  /// Save on an edited answer: [messageId]'s text becomes [text] in place
  /// ([withEditedAnswerText]), the old text kept as `originalContent`, as
  /// Open WebUI's editor saves it. The row and chat are marked dirty and the
  /// chat's `updateChat` op queued in the same transaction. Caller holds the
  /// chat lock.
  Future<AnswerTextSave> saveAnswerTextWithOutbox(
    String chatId,
    String messageId, {
    required String text,
    required int updatedAt,
  }) {
    return transaction(() async {
      final found = await _storedAnswer(chatId, messageId);
      if (found == null) return AnswerTextSave.unavailable;
      final payload = _decodeJsonObject(found.message.payload);
      final edited = _withoutRecoveryMarks(withEditedAnswerText(payload, text));
      if (edited == null) return AnswerTextSave.structured;
      if (edited['content'] == payload['content'] &&
          jsonEncode(edited['output']) == jsonEncode(payload['output'])) {
        return AnswerTextSave.unchanged;
      }
      final old = payload['content'];
      if (old is String) edited['originalContent'] = old;
      // What it asked is gone with what it said.
      await attachedDatabase.syncMetaDao.dropRanOutQuestion(chatId, messageId);
      await (update(
        messages,
      )..where((t) => t.chatId.equals(chatId) & t.id.equals(messageId))).write(
        MessagesCompanion(
          content: Value(_contentColumn(edited['content'])),
          payload: Value(jsonEncode(edited)),
          dirty: const Value(true),
        ),
      );
      // Never dated back by a clock behind the chat's date.
      final dated = math.max(found.chat.updatedAt, updatedAt);
      await keepReadThroughOwnPush(chatId, dated);
      await (update(chats)..where((t) => t.id.equals(chatId))).write(
        ChatsCompanion(updatedAt: Value(dated), dirty: const Value(true)),
      );
      await _outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: chatId);
      return AnswerTextSave.saved;
    });
  }

  /// [message] without the marks a push reads to keep the server's longer
  /// text over an answer stopped or cut off here: an edit is the user's
  /// text, and goes as written.
  static Map<String, dynamic>? _withoutRecoveryMarks(
    Map<String, dynamic>? message,
  ) {
    final metadata = message?['metadata'];
    if (message == null || metadata is! Map) return message;
    final rest = <String, dynamic>{
      for (final entry in metadata.entries)
        if (entry.key != kSettledHereMetadataKey &&
            entry.key != kStoppedHereMetadataKey)
          '${entry.key}': entry.value,
    };
    message.remove('metadata');
    if (rest.isNotEmpty) message['metadata'] = rest;
    return message;
  }

  /// The text an edit of stored answer [messageId] starts from
  /// ([editableAnswerText]): `found` false when there is no such stored
  /// answer; `text` null when its words are split around tool calls.
  Future<({bool found, String? text})> editableAnswerTextOf(
    String chatId,
    String messageId,
  ) async {
    final found = await _storedAnswer(chatId, messageId);
    if (found == null) return (found: false, text: null);
    return (
      found: true,
      text: editableAnswerText(_decodeJsonObject(found.message.payload)),
    );
  }

  /// Save as Copy on an edited answer: another answer to the same question
  /// with [text], under [copyId], made the chat's current message; the
  /// original stays as it was. Queued as a branch edit, so a pull keeps the
  /// copy current. Caller holds the chat lock.
  Future<AnswerTextSave> insertAnswerCopyWithOutbox(
    String chatId,
    String messageId, {
    required String copyId,
    required String text,
    required int updatedAt,
  }) {
    return transaction(() async {
      final found = await _storedAnswer(chatId, messageId);
      if (found == null || !_takesNewCurrent(found.chat)) {
        return AnswerTextSave.unavailable;
      }
      final original = found.message;
      final parentId = original.parentId;
      if (await _messageRow(chatId, copyId) != null) {
        return AnswerTextSave.unavailable;
      }
      final payload = _decodeJsonObject(original.payload)
        ..remove('files')
        ..remove('annotation')
        ..remove('feedbackId')
        ..remove('originalContent');
      final edited = _withoutRecoveryMarks(withEditedAnswerText(payload, text));
      if (edited == null) return AnswerTextSave.structured;
      edited
        ..['id'] = copyId
        ..['parentId'] = parentId
        ..['childrenIds'] = <String>[]
        ..['timestamp'] = updatedAt;
      await into(messages).insert(
        MessagesCompanion.insert(
          id: copyId,
          chatId: chatId,
          parentId: Value(parentId),
          role: 'assistant',
          content: _contentColumn(edited['content']),
          model: Value(original.model),
          createdAt: updatedAt,
          orderIndex: await _nextOrderIndex(chatId),
          payload: jsonEncode(edited),
          dirty: const Value(true),
        ),
      );
      if (parentId != null) await _appendChild(chatId, parentId, copyId);
      await _makeCurrentAfterInsert(chatId, found.chat, copyId, updatedAt);
      return AnswerTextSave.saved;
    });
  }

  /// Generate Message Pair: a question with [text] after the chat's current
  /// message and an empty answer to it by [model], made current, with no
  /// model asked. Queued as a branch edit. False, writing nothing, when the
  /// chat is absent, tombstoned or has no stored body. Caller holds the
  /// chat lock.
  Future<bool> insertMessagePairWithOutbox(
    String chatId, {
    required String questionId,
    required String answerId,
    required String text,
    required String model,
    required int updatedAt,
  }) {
    return transaction(() async {
      final chat = await getChat(chatId);
      if (chat == null || chat.deleted || !chat.bodySynced) return false;
      if (!_takesNewCurrent(chat)) return false;
      if (await _messageRow(chatId, questionId) != null ||
          await _messageRow(chatId, answerId) != null) {
        return false;
      }
      final tip = chat.currentMessageId;
      final parentId = tip != null && await _messageRow(chatId, tip) != null
          ? tip
          : null;
      final order = await _nextOrderIndex(chatId);
      await into(messages).insert(
        MessagesCompanion.insert(
          id: questionId,
          chatId: chatId,
          parentId: Value(parentId),
          role: 'user',
          content: text,
          createdAt: updatedAt,
          orderIndex: order,
          payload: jsonEncode(<String, dynamic>{
            'id': questionId,
            'parentId': parentId,
            'childrenIds': <String>[answerId],
            'role': 'user',
            'content': text,
            'models': <String>[model],
            'timestamp': updatedAt,
          }),
          dirty: const Value(true),
        ),
      );
      await into(messages).insert(
        MessagesCompanion.insert(
          id: answerId,
          chatId: chatId,
          parentId: Value(questionId),
          role: 'assistant',
          content: '',
          model: Value(model),
          createdAt: updatedAt,
          orderIndex: order + 1,
          payload: jsonEncode(<String, dynamic>{
            'id': answerId,
            'parentId': questionId,
            'childrenIds': <String>[],
            'role': 'assistant',
            'content': '',
            'model': model,
            'modelIdx': 0,
            'timestamp': updatedAt,
            'done': true,
          }),
          dirty: const Value(true),
        ),
      );
      if (parentId != null) await _appendChild(chatId, parentId, questionId);
      await _makeCurrentAfterInsert(chatId, chat, answerId, updatedAt);
      return true;
    });
  }

  /// [messageId] of [chatId] when it is an assistant message of a stored,
  /// live chat, with the chat.
  Future<({ChatRow chat, MessageRow message})?> _storedAnswer(
    String chatId,
    String messageId,
  ) async {
    final chat = await getChat(chatId);
    if (chat == null || chat.deleted || !chat.bodySynced) return null;
    final message = await _messageRow(chatId, messageId);
    if (message == null || message.role != 'assistant') return null;
    return (chat: chat, message: message);
  }

  Future<MessageRow?> _messageRow(String chatId, String messageId) =>
      (select(messages)
            ..where((t) => t.chatId.equals(chatId) & t.id.equals(messageId)))
          .getSingleOrNull();

  Future<int> _nextOrderIndex(String chatId) async {
    final maxExpr = messages.orderIndex.max();
    final query = selectOnly(messages)
      ..addColumns([maxExpr])
      ..where(messages.chatId.equals(chatId));
    return ((await query.getSingle()).read(maxExpr) ?? -1) + 1;
  }

  /// Adds [childId] to [parentId]'s stored `childrenIds`. No change to send: the
  /// server lists a message's replies by their parent.
  Future<void> _appendChild(
    String chatId,
    String parentId,
    String childId,
  ) async {
    final parent = await _messageRow(chatId, parentId);
    if (parent == null) return;
    final payload = _decodeJsonObject(parent.payload);
    final children = payload['childrenIds'];
    payload['childrenIds'] = <Object?>[
      if (children is List) ...children.where((id) => id != childId),
      childId,
    ];
    await (update(
      messages,
    )..where((t) => t.chatId.equals(chatId) & t.id.equals(parentId))).write(
      MessagesCompanion(payload: Value(jsonEncode(payload))),
    );
  }

  /// Whether chat [chatId]'s stored copy has a history its message rows are
  /// kept in. One without (another client's, written with only the
  /// top-level `messages` list) is read from that list, this device's rows
  /// after it, until a push gives the server that history.
  Future<bool> storedCopyHasHistory(String chatId) async {
    final chat = await getChat(chatId);
    if (chat == null) return false;
    final blobMeta = _decodeJsonObject(chat.blobMeta);
    final extra = blobMeta['historyExtra'];
    return blobMeta['blobHadHistory'] == true &&
        blobMeta['historyHadMessages'] == true &&
        !(extra is Map && extra.containsKey('messages'));
  }

  /// Whether [chat]'s stored history can take a message made current here:
  /// it has a history, and no `currentId` or `messages` kept verbatim
  /// (malformed), which would shadow the rows on every push.
  bool _takesNewCurrent(ChatRow chat) {
    final blobMeta = _decodeJsonObject(chat.blobMeta);
    if (blobMeta['blobHadHistory'] != true) return false;
    final extra = blobMeta['historyExtra'];
    return !(extra is Map &&
        (extra.containsKey('currentId') || extra.containsKey('messages')));
  }

  /// Points [chatId]'s current message at [messageId], just written, and
  /// queues the chat as a branch edit, so a pull keeps it current.
  Future<void> _makeCurrentAfterInsert(
    String chatId,
    ChatRow chat,
    String messageId,
    int updatedAt,
  ) async {
    final blobMeta = _decodeJsonObject(chat.blobMeta);
    // A history without these keys yet gets them: the new rows and the
    // choice are emitted only where the blob says it had them.
    final complete =
        blobMeta['historyHadCurrentId'] == true &&
        blobMeta['historyHadMessages'] == true;
    blobMeta['historyHadCurrentId'] = true;
    blobMeta['historyHadMessages'] = true;
    // Never dated back by a clock behind the chat's date.
    final dated = math.max(chat.updatedAt, updatedAt);
    await keepReadThroughOwnPush(chatId, dated);
    await (update(chats)..where((t) => t.id.equals(chatId))).write(
      ChatsCompanion(
        currentMessageId: Value(messageId),
        blobMeta: complete ? const Value.absent() : Value(jsonEncode(blobMeta)),
        updatedAt: Value(dated),
        dirty: const Value(true),
      ),
    );
    await _outboxDao.enqueue(
      kind: OutboxKind.updateChat,
      chatId: chatId,
      payload: const <String, dynamic>{kUpdateChatBranchEditKey: true},
    );
  }

  static String _contentColumn(Object? content) =>
      content is String ? content : jsonEncode(content);

  /// Merges a realtime call's [voice] record into one message's `meta`, as
  /// Open WebUI stores it, keeping the message's other `meta` keys and the
  /// rest of the row as stored.
  ///
  /// With [enqueueUpdate] the row is marked dirty and the chat's `updateChat`
  /// op is queued in the same transaction; a chat kept only on the device
  /// passes false. Returns false, writing nothing, when the chat is absent or
  /// tombstoned or has no such message. Caller holds the chat lock.
  Future<bool> patchMessageVoice(
    String chatId,
    String messageId, {
    required Map<String, dynamic> voice,
    required int updatedAt,
    required bool enqueueUpdate,
  }) {
    return transaction(() async {
      final row = await getChat(chatId);
      if (row == null || row.deleted) return false;
      final message =
          await (select(
                messages,
              )..where((t) => t.chatId.equals(chatId) & t.id.equals(messageId)))
              .getSingleOrNull();
      if (message == null) return false;

      final payload = _decodeJsonObject(message.payload);
      final meta = payload['meta'];
      payload['meta'] = <String, dynamic>{
        if (meta is Map) ...Map<String, dynamic>.from(meta),
        'voice': voice,
      };
      await (update(
        messages,
      )..where((t) => t.chatId.equals(chatId) & t.id.equals(messageId))).write(
        MessagesCompanion(
          payload: Value(jsonEncode(payload)),
          dirty: Value(enqueueUpdate || message.dirty),
        ),
      );
      if (enqueueUpdate) {
        await (update(chats)..where((t) => t.id.equals(chatId))).write(
          ChatsCompanion(updatedAt: Value(updatedAt), dirty: const Value(true)),
        );
        await _outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: chatId);
      }
      return true;
    });
  }

  static Map<String, dynamic> _decodeJsonObject(String raw) {
    if (raw.isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return <String, dynamic>{
          for (final entry in decoded.entries)
            entry.key.toString(): entry.value,
        };
      }
    } on FormatException {
      // Falls through: the same lenient reading chatRowsFromDb applies.
    }
    return <String, dynamic>{};
  }

  /// The stored envelope as a map. An unreadable (non-object) envelope is never
  /// rewritten: replacing it would destroy bytes this edit has no business
  /// touching, so the edit fails and the transaction rolls back.
  Map<String, dynamic> _decodeRawExtraEnvelope(String raw) {
    if (raw.isEmpty) return <String, dynamic>{};
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      throw StateError('The stored chat envelope is unreadable.');
    }
    if (decoded is! Map) {
      throw StateError('The stored chat envelope is unreadable.');
    }
    return <String, dynamic>{
      for (final entry in decoded.entries) entry.key.toString(): entry.value,
    };
  }

  /// Local delete: tombstones the chat (`deleted=true, dirty=true`) and
  /// enqueues a `deleteChat` op in one transaction. Rows are normally NOT
  /// hard-deleted here (tombstone discipline §7.5); the drainer's
  /// `pushDeleteChat` purges after the server confirms. The exception is a
  /// pure-local create/delete pair that coalesces to no outbox survivor.
  /// Caller holds the chat lock.
  Future<void> tombstoneWithOutbox(String chatId) {
    return transaction(() async {
      await (update(chats)..where((t) => t.id.equals(chatId))).write(
        const ChatsCompanion(deleted: Value(true), dirty: Value(true)),
      );
      final deleteSeq = await _outboxDao.enqueue(
        kind: OutboxKind.deleteChat,
        chatId: chatId,
      );
      if (deleteSeq == -1) {
        // createChat + deleteChat coalesced away: the chat never reached the
        // server, so no tombstone should remain for reconcile/drain to find.
        await (delete(chats)..where((t) => t.id.equals(chatId))).go();
        await _deleteChatRemapMetadata(chatId);
      }
    });
  }

  /// Pure-local drop of a `local:` chat whose create never reached the server
  /// (W2): hard-deletes the chat row (FK cascades messages) AND deletes every
  /// pending outbox op for it, in one transaction — no `deleteChat` op (the
  /// chat never existed server-side). Caller holds the chat lock.
  Future<void> dropLocalChat(String localId) async {
    await transaction(() async {
      await _outboxDao.purgeFor([localId], OutboxKind.deleteChat);
      await (delete(chats)..where((t) => t.id.equals(localId))).go();
      await _deleteChatRemapMetadata(localId);
    });
    _readStatesStored++;
  }

  /// §7.5 reconcile purge of a CONFIRMED server-side delete: hard-deletes the
  /// chat row (FK cascades messages) AND drops every pending outbox op for it
  /// (mirrors [dropLocalChat]'s op cleanup) in one transaction. Caller holds
  /// the chat lock. Unlike [dropLocalChat] this is for a SERVER-keyed chat the
  /// reconcile proved gone (404/401), so any pending op for it is moot.
  Future<void> purgeReconciledChat(String chatId) {
    noteEnvelopeChanged(chatId, deleted: true);
    return transaction(() async {
      await _outboxDao.purgeFor([chatId], OutboxKind.deleteChat);
      await (delete(chats)..where((t) => t.id.equals(chatId))).go();
      await _deleteChatRemapMetadata(chatId);
    });
  }

  // ---- Account-wide server actions ----
  //
  // The server's bulk routes (archive all, unarchive all, delete all shared
  // links, delete all chats) act on every chat the signed-in account owns. They
  // reach a stored row when it has a server id and is not another user's chat
  // (one reached through a shared folder carries that user's `user_id`). A row
  // without a `user_id` came from the account's own lists. A `local:` chat has
  // never been sent, so no server action can touch it.
  //
  // The caller holds the account-wide barrier (`ChatLocks.runBarrier`), so no
  // per-chat write is in flight while these read or change many rows.

  static const String _serverWideReach =
      "id NOT LIKE 'local:%' AND (user_id IS NULL OR user_id = ?)";

  static const int _bulkBatchSize = 400;

  /// Counts what an action for [accountId] would reach and what it would
  /// discard. Reads one snapshot.
  Future<ServerChatBulkScope> serverWideScope(String accountId) =>
      readServerWideBulkScope(
        this,
        accountId,
        reachSql: _serverWideReach,
        batchSize: _bulkBatchSize,
      );

  /// After the server archived (or unarchived) every chat of [accountId]: sets
  /// the flag on each reached row. Dirty rows take it too, so a queued edit
  /// pushed later does not toggle the chat back. Returns the rows changed.
  Future<int> applyServerWideArchive(
    String accountId, {
    required bool archived,
  }) {
    return customUpdate(
      'UPDATE chats SET archived = ? WHERE $_serverWideReach AND archived != ?',
      variables: [
        Variable.withBool(archived),
        Variable.withString(accountId),
        Variable.withBool(archived),
      ],
      updates: {chats},
      updateKind: UpdateKind.update,
    );
  }

  /// After the server removed every share link of [accountId]: clears the
  /// stored `share_id` of each reached row. Returns the rows changed.
  Future<int> clearServerWideShareLinks(String accountId) {
    // The latest known of each, so an older read landing after one that found
    // a link made elsewhere since does not undo it.
    final at = beginServerRead();
    _latestShareLinks.updateAll((_, _) => (at: at, link: null));
    return customUpdate(
      'UPDATE chats SET share_id = NULL '
      'WHERE share_id IS NOT NULL AND $_serverWideReach',
      variables: [Variable.withString(accountId)],
      updates: {chats},
      updateKind: UpdateKind.update,
    );
  }

  /// After the server deleted every chat of [accountId]: hard-deletes each
  /// reached row (FK cascades messages), every operation queued for it and its
  /// remap bookkeeping, in one transaction. `local:` chats and other users'
  /// chats stay. Returns the ids deleted.
  Future<List<String>> purgeServerWideChats(String accountId) {
    return transaction(() async {
      final rows = await customSelect(
        'SELECT id FROM chats WHERE $_serverWideReach',
        variables: [Variable.withString(accountId)],
        readsFrom: {chats},
      ).get();
      final ids = [for (final row in rows) row.read<String>('id')];
      for (var start = 0; start < ids.length; start += _bulkBatchSize) {
        final batch = ids.sublist(
          start,
          math.min(start + _bulkBatchSize, ids.length),
        );
        await _outboxDao.purgeFor(batch, OutboxKind.deleteChat);
        await (delete(chats)..where((t) => t.id.isIn(batch))).go();
      }
      for (final id in ids) {
        await attachedDatabase.composerDraftsDao.deleteChatDraft(id);
      }
      await attachedDatabase.syncMetaDao.deleteChatRemapTargetsInvolving(ids);
      await attachedDatabase.syncMetaDao.dropRanOutQuestionsOfGoneAnswers();
      return ids;
    });
  }

  /// Offline compose (W3.b): inserts the `local:` chat row + its message rows
  /// (all `dirty=true`) and enqueues a `createChat` op carrying [contentHash],
  /// then — when an assistant placeholder is present — a `requestCompletion`
  /// op (seq AFTER the create, so the drainer creates+remaps before running
  /// the completion against the server id, §B2.4) — all in one transaction.
  /// Caller holds `ChatLocks(chat.id)`.
  Future<void> insertLocalChatWithCreateOp({
    required ChatRowData chat,
    required List<MessageRowData> messages,
    required ChatRows blobRows,
    required String contentHash,
    RequestCompletionPayload? completion,
  }) {
    return transaction(() async {
      // A newly-created entity owns this local id as a fresh generation. Drop
      // any historical source mapping before inserting it so an old A->B
      // relation cannot redirect work for a deliberately reused local id.
      await attachedDatabase.syncMetaDao.deleteChatRemapTarget(chat.id);
      await into(chats).insert(
        ChatsCompanion.insert(
          id: chat.id,
          title: chat.title,
          folderId: Value(chat.folderId),
          pinned: Value(chat.pinned),
          archived: Value(chat.archived),
          currentMessageId: Value(chat.currentMessageId),
          createdAt: chat.createdAt,
          updatedAt: chat.updatedAt,
          serverUpdatedAt: const Value(null),
          dirty: const Value(true),
          deleted: const Value(false),
          bodySynced: const Value(true),
          rawExtra: Value(jsonEncode(chat.rawExtra)),
          blobMeta: Value(jsonEncode(blobMetaJson(blobRows))),
        ),
      );
      await _insertMessages(messages, allDirty: true);
      await _outboxDao.enqueue(
        kind: OutboxKind.createChat,
        chatId: chat.id,
        contentHash: contentHash,
      );
      if (chat.folderId != null) {
        await _outboxDao.enqueue(
          kind: OutboxKind.updateChat,
          chatId: chat.id,
          payload: const {'folderEdit': true},
        );
      }
      if (completion != null) {
        await _outboxDao.enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: chat.id,
          payload: completion.toJson(),
        );
      }
    });
  }

  /// Stores [models] as chat [chatId]'s model list, the envelope key the blob
  /// mapper keeps verbatim, so the chat reopens on them and a later full push
  /// carries them. No push is queued: the caller saves the list itself.
  /// A chat whose body is not synced yet, or is gone, is left as it is.
  ///
  /// [confirmed] says the server has taken [models]; until a list is, a pull
  /// keeps it over the server's (see [hasUnconfirmedModelList]).
  ///
  /// Caller holds the chat lock: two writes of one chat's list that overlap
  /// could leave a confirmed list marked as unconfirmed.
  Future<void> setChatModels(
    String chatId,
    List<String> models, {
    bool confirmed = false,
  }) async {
    // Before anything is awaited: a fetch that starts from here on reads the
    // server after the pick, and one that started before does not.
    _noteModelListWrite(chatId);
    if (confirmed) _unconfirmedModelLists.remove(chatId);
    final stored = await transaction(() async {
      final row = await getChat(chatId);
      if (row == null || row.deleted || !row.bodySynced) return false;
      await (update(chats)..where((t) => t.id.equals(chatId))).write(
        ChatsCompanion(
          rawExtra: Value(
            jsonEncode(<String, dynamic>{
              ..._decodeRawExtraEnvelope(row.rawExtra),
              'models': models,
            }),
          ),
        ),
      );
      return true;
    });
    // Held over the server's only once stored: a list never written has
    // nothing to hold.
    if (stored && !confirmed) _unconfirmedModelLists.add(chatId);
  }

  /// A turn, its model choice and any update and completion ops commit
  /// together under the caller's chat lock.
  ///
  /// New message rows take `orderIndex = max(order_index)+1` for the chat,
  /// counting up across the batch; existing rows keep their orderIndex.
  Future<void> appendMessagesWithUpdateOp({
    required String chatId,
    required List<MessageRowData> messages,
    String? currentMessageId,
    int? updatedAt,
    bool enqueueUpdate = true,
    required bool enqueueCompletion,
    RequestCompletionPayload? completion,
    List<String>? chatModels,
  }) async {
    // Append hot-path instrumentation (CDT-RFC-001 §10 Budget 2): the §10 hot
    // path must stay ≤10ms even with the chat_fts INSERT trigger live. Numeric-
    // only data (no message content) so nothing untrusted is logged.
    final sw = Stopwatch()..start();
    var wroteModels = false;
    await transaction(() async {
      final maxExpr = this.messages.orderIndex.max();
      final maxQuery = selectOnly(this.messages)
        ..addColumns([maxExpr])
        ..where(this.messages.chatId.equals(chatId));
      final maxRow = await maxQuery.getSingle();
      var nextOrder = (maxRow.read(maxExpr) ?? -1) + 1;

      for (final message in messages) {
        final existing =
            await (select(this.messages)..where(
                  (t) => t.chatId.equals(chatId) & t.id.equals(message.id),
                ))
                .getSingleOrNull();
        final orderIndex = existing?.orderIndex ?? nextOrder++;
        await into(this.messages).insertOnConflictUpdate(
          MessagesCompanion.insert(
            id: message.id,
            chatId: chatId,
            parentId: Value(message.parentId),
            role: message.role,
            content: message.content,
            model: Value(message.model),
            createdAt: message.createdAt,
            orderIndex: orderIndex,
            payload: jsonEncode(
              withGoneFieldsNamed(
                withStoredContextSummary(
                  withStoredRecord(
                    withStoredMessageMeta(message.payload, existing?.payload),
                    existing?.payload,
                  ),
                  existing?.payload,
                ),
                existing?.payload,
              ),
            ),
            dirty: Value(enqueueUpdate),
          ),
        );
      }

      Value<String> rawExtra = const Value.absent();
      if (chatModels != null) {
        // A copy read before this turn holds the list from before it.
        _noteModelListWrite(chatId);
        final row = await getChat(chatId);
        if (row != null && !row.deleted && row.bodySynced) {
          final envelope = _decodeRawExtraEnvelope(row.rawExtra);
          wroteModels = !const DeepCollectionEquality().equals(
            envelope['models'],
            chatModels,
          );
          if (wroteModels) {
            envelope['models'] = chatModels;
            rawExtra = Value(jsonEncode(envelope));
          }
        }
      }

      await (update(chats)..where((t) => t.id.equals(chatId))).write(
        ChatsCompanion(
          currentMessageId: currentMessageId == null
              ? const Value.absent()
              : Value(currentMessageId),
          updatedAt: updatedAt == null
              ? const Value.absent()
              : Value(updatedAt),
          rawExtra: rawExtra,
          dirty: enqueueUpdate ? const Value(true) : const Value.absent(),
        ),
      );

      if (enqueueUpdate) {
        // An unsaved pick rides this op, which outlives the pick's retries.
        final models = wroteModels || _unconfirmedModelLists.contains(chatId);
        await _outboxDao.enqueue(
          kind: OutboxKind.updateChat,
          chatId: chatId,
          payload: {if (models) 'modelsEdit': true},
        );
      }

      if (enqueueCompletion && completion != null) {
        await _outboxDao.enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: chatId,
          payload: await _outboxDao.marked(chatId, completion.toJson()),
        );
      }
    });
    // A turn's list is held over the server's, as a pick's is, until a copy
    // the server sends carries it: its update op may not have landed yet.
    if (wroteModels) _unconfirmedModelLists.add(chatId);
    sw.stop();
    DebugLogger.log(
      'append-ms',
      scope: 'perf/append',
      data: {'ms': sw.elapsedMilliseconds, 'count': messages.length},
    );
  }

  /// Stop-streaming abort (W14): deletes PENDING `requestCompletion` ops for
  /// [chatId] so a turn the user stopped is not re-driven by the next drain.
  /// It also removes the matching empty assistant placeholder before the
  /// co-enqueued `updateChat` drains, so the update reconstructs a blob without
  /// a permanent empty assistant bubble. An `inFlight` requestCompletion, or
  /// one the server has accepted and still answers, is kept but marked
  /// stopped ([RequestCompletionPayload.stopped]): its attempt may still be
  /// preparing, may fail and come back, or may be resumed after a restart,
  /// and every attempt reads the mark and never sends. Caller holds the chat
  /// lock. Returns the number of requestCompletion ops removed. With [only], the
  /// turns of those answers are the ones stopped, and all others stay as they
  /// are. One of the [followed] stays, ended: a message sent behind it may not
  /// be stored yet.
  Future<int> cancelPendingCompletion(
    String chatId, {
    Set<String>? only,
    Set<String> followed = const {},
  }) {
    return transaction(() async {
      final live =
          await (select(_outboxDao.outboxOps)..where(
                (t) =>
                    t.chatId.equals(chatId) &
                    t.kind.equals(OutboxKind.requestCompletion.name) &
                    t.status.isIn(const [
                      OutboxStatus.inFlight,
                      OutboxStatus.pending,
                    ]),
              ))
              .get();
      final pending = <OutboxOp>[];
      for (final op in live) {
        if (only != null &&
            !_requestCompletionAssistantIds(op.payload).any(only.contains)) {
          continue;
        }
        if (op.status == OutboxStatus.pending &&
            !requestCompletionSubmitted(op.payload)) {
          pending.add(op);
          continue;
        }
        final payload = jsonDecode(op.payload);
        if (payload is! Map<String, dynamic> || payload['stopped'] == true) {
          continue;
        }
        await (update(
          _outboxDao.outboxOps,
        )..where((t) => t.seq.equals(op.seq))).write(
          OutboxOpsCompanion(
            payload: Value(jsonEncode({...payload, 'stopped': true})),
          ),
        );
      }
      if (pending.isEmpty) return 0;

      final assistantIds = <String>{};
      for (final op in pending) {
        assistantIds.addAll(_requestCompletionAssistantIds(op.payload));
      }
      final placeholders = assistantIds.isEmpty
          ? const <MessageRow>[]
          : await (select(messages)..where(
                  (t) =>
                      t.chatId.equals(chatId) &
                      t.id.isIn(assistantIds.toList()) &
                      t.role.equals('assistant') &
                      t.content.equals(''),
                ))
                .get();

      final removedOps =
          await (delete(_outboxDao.outboxOps)
                ..where((t) => t.seq.isIn([for (final op in pending) op.seq])))
              .go();

      final (:kept, :tip) = await _takeBackAnswers(
        chatId,
        placeholders,
        followed,
      );
      if (tip.present) {
        await (update(chats)..where((t) => t.id.equals(chatId))).write(
          ChatsCompanion(currentMessageId: tip),
        );
      }
      if (kept) {
        await _outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: chatId);
      }

      return removedOps;
    });
  }

  /// Records that the server took the request writing answer [messageId] of
  /// chat [chatId]: its row says so
  /// ([MessagesDao.markAssistantCompletionSubmitted]), and so does the
  /// `requestCompletion` op that sent it ([RequestCompletionPayload.submitted]),
  /// which no pull rewrites. Returns whether the row was there to mark.
  Future<bool> recordCompletionSubmitted({
    required String chatId,
    required String messageId,
  }) {
    return transaction(() async {
      final marked = await attachedDatabase.messagesDao
          .markAssistantCompletionSubmitted(
            chatId: chatId,
            messageId: messageId,
          );
      final completions =
          await (select(_outboxDao.outboxOps)..where(
                (t) =>
                    t.chatId.equals(chatId) &
                    t.kind.equals(OutboxKind.requestCompletion.name),
              ))
              .get();
      for (final op in completions) {
        if (!_requestCompletionAssistantIds(op.payload).contains(messageId)) {
          continue;
        }
        final payload = _decodeJsonObject(op.payload);
        if (payload['submitted'] == true) continue;
        await (update(
          _outboxDao.outboxOps,
        )..where((t) => t.seq.equals(op.seq))).write(
          OutboxOpsCompanion(
            payload: Value(jsonEncode({...payload, 'submitted': true})),
          ),
        );
      }
      return marked;
    });
  }

  /// Records that the server held the question [questionId] of a turn
  /// instead of answering it, before anything else of the turn's settle
  /// ([settleHeldTurn]) runs: its empty answers [assistantMessageIds] are
  /// marked held ([kCompletionHeldMetadataKey]), the `requestCompletion` op
  /// that sent them only settles from now on
  /// ([RequestCompletionPayload.held]), with the [earlierHoldIds] its settle
  /// takes for no answer either, their delete on the server waits in a
  /// `deleteMessages` op until it lands, and the question says it waits, as
  /// the server's copy does.
  ///
  /// A pull rewrites the answers' rows, so what the settle must not lose is
  /// kept in the outbox, which no pull touches: while the delete waits a pull
  /// leaves the answers out ([OutboxDao.unsentMessageDeletes]), and a retry
  /// of the turn after a settle that failed reads the op and never sends the
  /// question again. A push of the chat meanwhile leaves them out too, and
  /// keeps the question waiting. Caller holds the chat lock.
  Future<void> recordHeldTurn(
    String chatId, {
    required String? questionId,
    required Iterable<String> assistantMessageIds,
    Iterable<String> earlierHoldIds = const <String>[],
  }) {
    return transaction(() async {
      final answerIds = assistantMessageIds.toSet();
      if (answerIds.isEmpty) return;
      final earlier = [
        for (final id in earlierHoldIds)
          if (!answerIds.contains(id)) id,
      ];
      for (final id in answerIds) {
        await attachedDatabase.messagesDao.markAssistantCompletionHeld(
          chatId: chatId,
          messageId: id,
        );
      }
      final completions =
          await (select(_outboxDao.outboxOps)..where(
                (t) =>
                    t.chatId.equals(chatId) &
                    t.kind.equals(OutboxKind.requestCompletion.name),
              ))
              .get();
      for (final op in completions) {
        if (!_requestCompletionAssistantIds(op.payload)
            .any(answerIds.contains)) {
          continue;
        }
        final payload = _decodeJsonObject(op.payload);
        if (payload['held'] == true) continue;
        await (update(
          _outboxDao.outboxOps,
        )..where((t) => t.seq.equals(op.seq))).write(
          OutboxOpsCompanion(
            payload: Value(
              jsonEncode({
                ...payload,
                'held': true,
                'heldQuestionId': ?questionId,
                if (earlier.isNotEmpty) 'heldEarlierIds': earlier,
              }),
            ),
          ),
        );
      }
      final waiting = await _outboxDao.unsentMessageDeletes(chatId);
      final unrecorded = [
        for (final id in answerIds)
          if (!waiting.contains(id)) id,
      ];
      if (unrecorded.isNotEmpty) {
        await _outboxDao.enqueue(
          kind: OutboxKind.deleteMessages,
          chatId: chatId,
          payload: {kDeleteMessagesIdsKey: unrecorded},
        );
      }
      if (questionId == null) return;
      final question =
          await (select(messages)..where(
                (t) => t.chatId.equals(chatId) & t.id.equals(questionId),
              ))
              .getSingleOrNull();
      if (question == null) return;
      final payload = _decodeJsonObject(question.payload);
      final meta = payload['meta'];
      if (meta is Map && meta['status'] == 'pending') return;
      payload['meta'] = <String, dynamic>{
        if (meta is Map)
          for (final entry in meta.entries) entry.key.toString(): entry.value,
        'status': 'pending',
      };
      await (update(messages)
            ..where((t) => t.chatId.equals(chatId) & t.id.equals(questionId)))
          .write(MessagesCompanion(payload: Value(jsonEncode(payload))));
    });
  }

  /// The answers chat [chatId] stores for question [questionId], and the ids
  /// known as a hold's empty answers rather than answers: a row marked held
  /// ([kCompletionHeldMetadataKey]), a message the outbox still has to
  /// delete, or one a held turn of the question recorded. Read as one: a
  /// delete that lands meanwhile can't turn a hold into an answer.
  Future<({List<String> answers, Set<String> holds})> questionAnswers(
    String chatId,
    String questionId,
  ) => transaction(() => _questionAnswers(chatId, questionId));

  Future<({List<String> answers, Set<String> holds})> _questionAnswers(
    String chatId,
    String questionId,
  ) async {
    final rows = await attachedDatabase.messagesDao.getAnswersTo(
      chatId,
      questionId,
    );
    final holds = await _outboxDao.unsentMessageDeletes(chatId);
    final completions =
        await (select(_outboxDao.outboxOps)..where(
              (t) =>
                  t.chatId.equals(chatId) &
                  t.kind.equals(OutboxKind.requestCompletion.name),
            ))
            .get();
    for (final op in completions) {
      final payload = _decodeJsonObject(op.payload);
      if (payload['held'] != true || payload['heldQuestionId'] != questionId) {
        continue;
      }
      holds.addAll(_requestCompletionAssistantIds(op.payload));
      if (payload['heldEarlierIds'] case final List earlier) {
        holds.addAll(earlier.whereType<String>());
      }
    }
    for (final row in rows) {
      if (_decodeJsonObject(row.payload)['metadata'] case {
        kCompletionHeldMetadataKey: true,
      }) {
        holds.add(row.id);
      }
    }
    return (answers: [for (final row in rows) row.id], holds: holds);
  }

  /// Settles a turn whose question [questionId] the server holds until a reply
  /// running in its chat ends ([kMessageHeldByServerMetadataKey]): its empty
  /// answers [assistantMessageIds] go, and the question keeps the server's
  /// `meta.status: 'pending'`, so a later push of the chat keeps the hold.
  ///
  /// Their delete on the server waits in a `deleteMessages` op
  /// ([recordHeldTurn]) for those of them still there
  /// ([unsentServerDeletes]: their delete failed), retried until it lands:
  /// Open WebUI answers the question only once nothing answers it. The
  /// others leave that op.
  ///
  /// Its answers are only those and the empty ones another hold of it left:
  /// [earlierHoldIds], and any the stored chat knows as a hold's
  /// ([questionAnswers]). Those go too: their own op deletes them on the
  /// server. A question with any other child has been answered meanwhile, by
  /// an answer a pull stored: it does not wait, and keeps that answer
  /// ([HeldTurnSettle.answeredMeanwhile]). Otherwise the chat's current
  /// message moves to the question only from one of its answers, so a branch
  /// picked meanwhile stays picked.
  ///
  /// Nothing is marked for a push. The server answers the question under new
  /// ids, and a push of this copy after that would bring the held question
  /// back for it to answer twice. Caller holds the chat lock.
  Future<HeldTurnSettle> settleHeldTurn(
    String chatId, {
    required String? questionId,
    required Iterable<String> assistantMessageIds,
    Iterable<String> earlierHoldIds = const <String>[],
    Iterable<String> unsentServerDeletes = const <String>[],
  }) {
    return transaction(() async {
      final answerIds = assistantMessageIds.toList(growable: false);
      final formerAnswers = <String>{...answerIds, ...earlierHoldIds};
      if (questionId != null) {
        final stored = await _questionAnswers(chatId, questionId);
        formerAnswers.addAll(stored.answers.where(stored.holds.contains));
      }
      if (formerAnswers.isNotEmpty) {
        await (delete(messages)..where(
              (t) =>
                  t.chatId.equals(chatId) &
                  t.id.isIn(formerAnswers.toList()) &
                  t.role.equals('assistant'),
            ))
            .go();
        await _dropFromLegacyMessages(chatId, formerAnswers);
        await attachedDatabase.syncMetaDao.dropRanOutQuestionsOfGoneAnswers();
      }
      await _keepHeldDeletes(
        chatId,
        answerIds: answerIds,
        unsent: unsentServerDeletes.toSet(),
      );

      final unanswered = (answeredMeanwhile: false, removed: formerAnswers);
      if (questionId == null) return unanswered;
      final question =
          await (select(messages)..where(
                (t) => t.chatId.equals(chatId) & t.id.equals(questionId),
              ))
              .getSingleOrNull();
      if (question == null) return unanswered;
      // The newest answer the server wrote meanwhile, if a pull stored one.
      final answerMeanwhile =
          (await (selectOnly(messages)
                    ..addColumns([messages.id])
                    ..where(
                      messages.chatId.equals(chatId) &
                          messages.parentId.equals(questionId) &
                          messages.role.equals('assistant') &
                          messages.id.isNotIn(formerAnswers),
                    )
                    ..orderBy([OrderingTerm.desc(messages.createdAt)])
                    ..limit(1))
                  .getSingleOrNull())
              ?.read(messages.id);
      final answeredMeanwhile = answerMeanwhile != null;
      final moved = await attachedDatabase.messagesDao
          .moveReplies(chatId, from: formerAnswers, to: questionId);
      final payload = _decodeJsonObject(question.payload);
      final children = payload['childrenIds'];
      if (children is List) {
        payload['childrenIds'] = [
          ...children.where((child) => !formerAnswers.contains(child)),
          ...moved,
        ];
      }
      final meta = <String, dynamic>{
        if (payload['meta'] case final Map meta)
          for (final entry in meta.entries) entry.key.toString(): entry.value,
      };
      if (!answeredMeanwhile) {
        payload['meta'] = {...meta, 'status': 'pending'};
      } else if (meta['status'] == 'pending') {
        payload['meta'] = meta..remove('status');
      }
      await (update(messages)
            ..where((t) => t.chatId.equals(chatId) & t.id.equals(questionId)))
          .write(MessagesCompanion(payload: Value(jsonEncode(payload))));
      // A removed tip moves to the server's answer, else to the question.
      final chat = await getChat(chatId);
      if (chat != null && formerAnswers.contains(chat.currentMessageId)) {
        await (update(chats)..where((t) => t.id.equals(chatId))).write(
          ChatsCompanion(
            currentMessageId: Value<String?>(answerMeanwhile ?? questionId),
          ),
        );
      }
      return (answeredMeanwhile: answeredMeanwhile, removed: formerAnswers);
    });
  }

  /// Removes [ids] from the legacy top-level `messages` list chat [chatId]
  /// keeps from the server's copy: a later push sends that list as it is,
  /// once no delete is left to say they are gone. An envelope that can't be
  /// read is left as it is.
  Future<void> _dropFromLegacyMessages(String chatId, Set<String> ids) async {
    final chat = await getChat(chatId);
    if (chat == null) return;
    final envelope = _decodeJsonObject(chat.rawExtra);
    final legacy = envelope['messages'];
    final kept = ChatRows.legacyMessagesWithout(legacy, ids);
    if (identical(kept, legacy)) return;
    await (update(chats)..where((t) => t.id.equals(chatId))).write(
      ChatsCompanion(
        rawExtra: Value(jsonEncode({...envelope, 'messages': kept})),
      ),
    );
  }

  /// Leaves the server delete of each of [answerIds] waiting in a
  /// `deleteMessages` op only when it is [unsent]: a landed one leaves every
  /// op not in flight, and an unsent one no op records yet gets one.
  Future<void> _keepHeldDeletes(
    String chatId, {
    required List<String> answerIds,
    required Set<String> unsent,
  }) async {
    final landed = {
      for (final id in answerIds)
        if (!unsent.contains(id)) id,
    };
    if (landed.isNotEmpty) {
      final waiting =
          await (select(_outboxDao.outboxOps)..where(
                (t) =>
                    t.chatId.equals(chatId) &
                    t.kind.equals(OutboxKind.deleteMessages.name) &
                    t.status.equals(OutboxStatus.inFlight).not(),
              ))
              .get();
      for (final op in waiting) {
        final payload = _decodeJsonObject(op.payload);
        final ids = payload[kDeleteMessagesIdsKey];
        if (ids is! List || !ids.any(landed.contains)) continue;
        final kept = [
          for (final id in ids)
            if (!landed.contains(id)) id,
        ];
        if (kept.isEmpty) {
          await (delete(
            _outboxDao.outboxOps,
          )..where((t) => t.seq.equals(op.seq))).go();
        } else {
          await (update(
            _outboxDao.outboxOps,
          )..where((t) => t.seq.equals(op.seq))).write(
            OutboxOpsCompanion(
              payload: Value(
                jsonEncode({...payload, kDeleteMessagesIdsKey: kept}),
              ),
            ),
          );
        }
      }
    }
    final recorded = await _outboxDao.unsentMessageDeletes(chatId);
    final unrecorded = [
      for (final id in answerIds)
        if (unsent.contains(id) && !recorded.contains(id)) id,
    ];
    if (unrecorded.isNotEmpty) {
      await _outboxDao.enqueue(
        kind: OutboxKind.deleteMessages,
        chatId: chatId,
        payload: {kDeleteMessagesIdsKey: unrecorded},
      );
    }
  }

  /// Takes back [answers], whose requests will not go out, and says where the
  /// chat's tip moves if it was one. An answer that a message follows stays
  /// ([kept]), empty and ended, as Stop leaves one: what follows it would lose
  /// its parent.
  Future<({bool kept, Value<String?> tip})> _takeBackAnswers(
    String chatId,
    List<MessageRow> answers,
    Set<String> followed,
  ) async {
    final ids = [for (final row in answers) row.id];
    final after = await (select(
      messages,
    )..where((t) => t.chatId.equals(chatId) & t.parentId.isIn(ids))).get();
    final kept = {...ids.where(followed.contains), ...after.map((r) => r.parentId)};
    final gone = [
      for (final row in answers)
        if (!kept.contains(row.id)) row,
    ];
    await attachedDatabase.messagesDao.endAnswersUnsent(chatId, {
      ...kept.nonNulls,
    });
    for (final row in gone) {
      await _removeAssistantChildLink(
        chatId: chatId,
        parentId: row.parentId,
        assistantMessageId: row.id,
      );
    }
    final goneIds = {for (final row in gone) row.id};
    await (delete(
      messages,
    )..where((t) => t.chatId.equals(chatId) & t.id.isIn(goneIds))).go();
    await _dropFromLegacyMessages(chatId, goneIds);
    await attachedDatabase.syncMetaDao.dropRanOutQuestionsOfGoneAnswers();
    // Open WebUI keeps what a save leaves out, and a save may have put the
    // empty answer there. Queued ahead of the save that follows.
    if (goneIds.isNotEmpty && !chatId.startsWith('local:')) {
      await _outboxDao.enqueue(
        kind: OutboxKind.deleteMessages,
        chatId: chatId,
        payload: {
          kDeleteMessagesIdsKey: [...goneIds],
          kDeleteOnlyEmptyKey: true,
        },
      );
      // That delete moves the server's end to the question.
      await _outboxDao.enqueue(
        kind: OutboxKind.updateChat,
        chatId: chatId,
        payload: const {kUpdateChatBranchEditKey: true},
      );
    }
    final current = (await getChat(chatId))?.currentMessageId;
    final tip = gone.where((row) => row.id == current).firstOrNull;
    return (
      kept: kept.isNotEmpty,
      tip: tip == null ? const Value<String?>.absent() : Value(tip.parentId),
    );
  }

  /// Cancels one queued assistant completion from the chat UI. Unlike
  /// [cancelPendingCompletion], this is scoped to a single assistant placeholder
  /// and also removes parked `failed` ops so the failed-response affordance can
  /// be dismissed without touching other queued turns for the chat.
  Future<int> cancelQueuedCompletion(
    String chatId, {
    required String assistantMessageId,
    Set<String> followed = const {},
  }) {
    return transaction(() async {
      if (assistantMessageId.isEmpty) return 0;

      final queued =
          await (select(_outboxDao.outboxOps)..where(
                (t) =>
                    t.chatId.equals(chatId) &
                    t.kind.equals(OutboxKind.requestCompletion.name) &
                    t.status.isIn(const [
                      OutboxStatus.pending,
                      OutboxStatus.failed,
                    ]),
              ))
              .get();
      if (queued.isEmpty) return 0;

      // A comparison is one turn: dismissing any of its answers dismisses the
      // op that owns them all, and with it every sibling placeholder.
      // One the server has accepted waits only for its answer: there is
      // nothing left to take back.
      final matchingOps = [
        for (final op in queued)
          if (_requestCompletionAssistantIds(op.payload)
                  .contains(assistantMessageId) &&
              (op.status == OutboxStatus.failed ||
                  !requestCompletionSubmitted(op.payload)))
            op,
      ];
      if (matchingOps.isEmpty) return 0;
      final matchingSeqs = [for (final op in matchingOps) op.seq];
      final ownedIds = <String>{
        assistantMessageId,
        for (final op in matchingOps)
          ..._requestCompletionAssistantIds(op.payload),
      };

      final placeholders =
          await (select(messages)..where(
                (t) =>
                    t.chatId.equals(chatId) &
                    t.id.isIn(ownedIds.toList()) &
                    t.role.equals('assistant'),
              ))
              .get();

      final removedOps = await (delete(
        _outboxDao.outboxOps,
      )..where((t) => t.seq.isIn(matchingSeqs))).go();

      if (placeholders.isNotEmpty) {
        final (kept: _, :tip) = await _takeBackAnswers(
          chatId,
          placeholders,
          followed,
        );
        await (update(chats)..where((t) => t.id.equals(chatId))).write(
          ChatsCompanion(currentMessageId: tip, dirty: const Value(true)),
        );

        await _outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: chatId);
      }

      return removedOps;
    });
  }

  /// `UPDATE ... SET last_read_at = max(coalesce(last_read_at, 0), ?)` —
  /// never lowered. A read here ends [Chats.heldUnread] once the text it is
  /// held for is stored here ([Chats.heldTextAt]).
  ///
  /// An [explicit] read, the user's own Mark as Read, ends the hold at once
  /// and reads through the server's copy that holds that text, so the chat
  /// stays read when a pull stores it. [Chats.heldTextAt] stays for a sync
  /// cycle to fetch that copy.
  Future<void> setLastReadAt(
    String chatId,
    int epochSeconds, {
    bool explicit = false,
  }) async {
    _touchReadState(chatId);
    if (explicit) {
      await customUpdate(
        'UPDATE chats SET last_read_at = '
        'max(coalesce(last_read_at, 0), ?, coalesce(held_text_at, 0)), '
        'held_unread = 0 WHERE id = ?',
        variables: [
          Variable.withInt(epochSeconds),
          Variable.withString(chatId),
        ],
        updates: {chats},
        updateKind: UpdateKind.update,
      );
    } else {
      await customUpdate(
        'UPDATE chats SET last_read_at = max(coalesce(last_read_at, 0), ?), '
        'held_unread = held_unread AND held_text_at IS NOT NULL WHERE id = ?',
        variables: [
          Variable.withInt(epochSeconds),
          Variable.withString(chatId),
        ],
        updates: {chats},
        updateKind: UpdateKind.update,
      );
    }
    _readStateStored();
  }

  /// Mark All as Read's boundary, taken before the server is asked: each
  /// active chat of [ownerId]'s here, with the date it is read through
  /// (its `updated_at` now), and [localReadStateClock] now. Open WebUI's
  /// own Mark All as Read reads the same chats (`mark_chats_read_by_user_id`:
  /// not archived, the user's own), each through its own `updated_at`;
  /// another person's chat (a shared folder's) is left. Without [ownerId]
  /// (a store of one person's chats) none is left out.
  Future<AllReadBoundary> allReadBoundary({String? ownerId}) async {
    final began = _readStateClock;
    final rows = await customSelect(
      'SELECT id, updated_at, held_unread, held_text_at FROM chats '
      'WHERE deleted = 0 AND archived = 0 '
      'AND (?1 IS NULL OR user_id IS NULL OR user_id = ?1)',
      variables: [Variable<String>(ownerId)],
      readsFrom: {chats},
    ).get();
    return (
      chats: {
        for (final row in rows)
          row.read<String>('id'): (
            through: row.read<int>('updated_at'),
            heldUnread: row.read<bool>('held_unread'),
            heldTextAt: row.read<int?>('held_text_at'),
          ),
      },
      began: began,
    );
  }

  /// Reads the chats of [boundary] through their dates there, as the
  /// user's own Mark as Read reads one ([setLastReadAt] `explicit`), ending
  /// the hold it saw: news stored since stays unread, a chat whose read
  /// state changed here since the boundary was taken (a Mark as Unread, one
  /// still on its way) is left as it is, and a hold that changed since
  /// (newer text held while the server was asked) is neither ended nor read
  /// through. Each chat read counts as a read made now, so a list asked
  /// before never brings its mark back ([localReadStateClock]). Returns
  /// the ids of the chats it read, under their server ids once remapped.
  Future<Set<String>> markAllRead(AllReadBoundary boundary) async {
    final read = <String>{};
    await transaction(() async {
      for (final MapEntry(key: seenAs, value: seen) in boundary.chats.entries) {
        // A chat made here that reached the server meanwhile is read under
        // its server id (the durable remap), with that row's own guard.
        var id = seenAs;
        if (await getChat(id) == null) {
          final remapped = await attachedDatabase.syncMetaDao
              .getChatRemapTarget(id);
          if (remapped == null) continue;
          id = remapped;
        }
        if (_unreadMarksInFlight.containsKey(id) ||
            (_readStatePressedAt[id] ?? 0) > boundary.began) {
          continue;
        }
        // Not a press: a later bulk read pressed before this settled still
        // reads through its own date.
        _touchReadState(id, pressed: false);
        read.add(id);
        // `IS` compares NULL as a value: the hold as it was seen.
        const same = 'held_unread = ?3 AND held_text_at IS ?4';
        await customUpdate(
          'UPDATE chats SET last_read_at = max(coalesce(last_read_at, 0), ?1, '
          'CASE WHEN $same THEN coalesce(?4, 0) ELSE 0 END), '
          'held_unread = CASE WHEN $same THEN 0 ELSE held_unread END '
          'WHERE id = ?2',
          variables: [
            Variable.withInt(seen.through),
            Variable.withString(id),
            Variable.withBool(seen.heldUnread),
            Variable<int>(seen.heldTextAt),
          ],
          updates: {chats},
          updateKind: UpdateKind.update,
        );
      }
    });
    _readStateStored();
    return read;
  }

  /// A change of chat [chatId] made by this device dated it [at], adding
  /// nothing from elsewhere: a push that left the server's copy dated so, or
  /// an edit here. A chat that was read stays read through that date. An
  /// unread chat, one marked unread or held unread here included, is left
  /// as it is.
  Future<void> keepReadThroughOwnPush(String chatId, int at) {
    return customUpdate(
      'UPDATE chats SET last_read_at = ? '
      'WHERE id = ? AND held_unread = 0 AND last_read_at >= updated_at '
      'AND last_read_at < ?',
      variables: [
        Variable.withInt(at),
        Variable.withString(chatId),
        Variable.withInt(at),
      ],
      updates: {chats},
      updateKind: UpdateKind.update,
    );
  }

  /// Chat [chatId] holds text never shown here, from the server's copy
  /// (taken into a push, or returned by one for a pull to bring): it is
  /// held unread ([Chats.heldUnread]) until it is read here, whatever a
  /// later push of this device's own sends.
  Future<void> holdUnread(String chatId) {
    return customUpdate(
      'UPDATE chats SET held_unread = 1 WHERE id = ?',
      variables: [Variable.withString(chatId)],
      updates: {chats},
      updateKind: UpdateKind.update,
    );
  }

  /// A push of chat [chatId] from this device left the server's copy dated
  /// [serverUpdatedAt] holding text that isn't stored here, for a pull to
  /// bring: held unread ([holdUnread]), and a read here leaves the hold
  /// until a pull stores a copy that new ([Chats.heldTextAt]).
  Future<void> holdUnreadUntilPulled(String chatId, int serverUpdatedAt) {
    return customUpdate(
      'UPDATE chats SET held_unread = 1, '
      'held_text_at = max(coalesce(held_text_at, 0), ?) WHERE id = ?',
      variables: [
        Variable.withInt(serverUpdatedAt),
        Variable.withString(chatId),
      ],
      updates: {chats},
      updateKind: UpdateKind.update,
    );
  }

  /// The chats a pull reads whatever their date: those held for the server's
  /// text that none has stored here yet ([Chats.heldTextAt]), and those that
  /// lack the server's copy ([ChatServerCopy]). With the server date stored for
  /// each.
  Future<List<({String id, int serverUpdatedAt})>> chatsAwaitingRead() async {
    final rows = await customSelect(
      'SELECT id, coalesce(server_updated_at, held_text_at, updated_at) AS at '
      'FROM chats WHERE deleted = 0 AND (held_text_at IS NOT NULL OR '
      "(server_updated_at IS NULL AND body_synced = 1 AND id NOT LIKE 'local:%'))",
      readsFrom: {chats},
    ).get();
    return [
      for (final row in rows)
        (id: row.read<String>('id'), serverUpdatedAt: row.read<int>('at')),
    ];
  }

  /// The server no longer has chat [chatId]: no pull will bring the text a
  /// hold waits for.
  Future<void> forgetHeldText(String chatId) {
    return customUpdate(
      'UPDATE chats SET held_text_at = NULL '
      'WHERE id = ? AND held_text_at IS NOT NULL',
      variables: [Variable.withString(chatId)],
      updates: {chats},
      updateKind: UpdateKind.update,
    );
  }

  /// A push of chat [chatId] from this device sent text it took from the
  /// server's copy, still unseen here, which left that copy dated
  /// [serverUpdatedAt]: the chat is dated so here at once, as a pull would
  /// date it.
  Future<void> dateThroughPushOfServerText(String chatId, int serverUpdatedAt) {
    return customUpdate(
      'UPDATE chats SET updated_at = max(updated_at, ?) WHERE id = ?',
      variables: [
        Variable.withInt(serverUpdatedAt),
        Variable.withString(chatId),
      ],
      updates: {chats},
      updateKind: UpdateKind.update,
    );
  }

  /// Stores Open WebUI's explicit unread (`last_read_at = 0`) while its
  /// request is sent, and returns the value it replaced. Every call must be
  /// followed by [finishUnread]; until then no chat list overrides it.
  Future<int?> markUnread(String chatId) async {
    _unreadMarksInFlight.update(chatId, (n) => n + 1, ifAbsent: () => 1);
    _touchReadState(chatId);
    try {
      final previous = await transaction(() async {
        final existing = await getChat(chatId);
        if (existing == null) return null;
        await (update(chats)..where((t) => t.id.equals(chatId))).write(
          const ChatsCompanion(lastReadAt: Value(0)),
        );
        return existing.lastReadAt;
      });
      _readStateStored();
      return previous;
    } catch (_) {
      _endUnreadMark(chatId);
      rethrow;
    }
  }

  /// Ends [markUnread]. When the server [refused], [previous] comes back
  /// unless the chat was read again meanwhile.
  Future<void> finishUnread(
    String chatId, {
    required bool refused,
    required int? previous,
  }) async {
    try {
      if (!refused) return;
      await customUpdate(
        'UPDATE chats SET last_read_at = ? '
        'WHERE id = ? AND last_read_at = 0',
        variables: [Variable<int>(previous), Variable.withString(chatId)],
        updates: {chats},
        updateKind: UpdateKind.update,
      );
      _readStateStored();
    } finally {
      _endUnreadMark(chatId);
    }
  }

  void _endUnreadMark(String chatId) {
    final remaining = (_unreadMarksInFlight[chatId] ?? 1) - 1;
    if (remaining > 0) {
      _unreadMarksInFlight[chatId] = remaining;
    } else {
      _unreadMarksInFlight.remove(chatId);
    }
    _touchReadState(chatId, pressed: false);
  }

  /// Applies a `last_read_at` from a chat list requested at [since]
  /// ([localReadStateClock]) by [mergeServerLastReadAt]. Returns whether the
  /// row changed.
  Future<bool> applyListedLastReadAt(
    String chatId,
    int lastReadAt, {
    required int since,
  }) {
    return transaction(() async {
      final existing = await getChat(chatId);
      if (existing == null || existing.deleted) return false;
      if (_readStateChangedSince(chatId, since)) return false;
      final merged = mergeServerLastReadAt(existing.lastReadAt, lastReadAt);
      if (merged == existing.lastReadAt) return false;
      await (update(chats)..where((t) => t.id.equals(chatId))).write(
        ChatsCompanion(lastReadAt: Value(merged)),
      );
      return true;
    });
  }

  /// `last_read_at` of every non-tombstoned chat with a server id; lets a
  /// caller skip [applyListedLastReadAt] for rows a list would not change.
  Future<Map<String, int?>> serverChatLastReadAts() async {
    final query = selectOnly(chats)
      ..addColumns([chats.id, chats.lastReadAt])
      ..where(chats.deleted.equals(false) & chats.id.like('local:%').not());
    final rows = await query.get();
    return {
      for (final row in rows) row.read(chats.id)!: row.read(chats.lastReadAt),
    };
  }

  /// Row delete; FK cascades messages; one tx.
  Future<void> hardDelete(String chatId) async {
    noteEnvelopeChanged(chatId, deleted: true);
    await transaction(() async {
      await (delete(chats)..where((t) => t.id.equals(chatId))).go();
      await _deleteChatRemapMetadata(chatId);
    });
    _readStatesStored++;
  }

  Future<void> _deleteChatRemapMetadata(String chatId) async {
    await attachedDatabase.composerDraftsDao.deleteChatDraft(chatId);
    await attachedDatabase.syncMetaDao.deleteChatRemapTarget(chatId);
    await attachedDatabase.syncMetaDao.deleteChatRemapTargetsForServer(chatId);
    await attachedDatabase.syncMetaDao.dropRanOutQuestionsOfGoneAnswers();
  }

  /// Serializes [ChatRows] round-trip bookkeeping per amendment A3 (exact
  /// keys).
  static Map<String, dynamic> blobMetaJson(ChatRows rows) => <String, dynamic>{
    'v': 1,
    'blobHadTitle': rows.blobHadTitle,
    'blobTitleValue': rows.blobTitleValue,
    'blobHadHistory': rows.blobHadHistory,
    'historyHadMessages': rows.historyHadMessages,
    'historyHadCurrentId': rows.historyHadCurrentId,
    'historyExtra': rows.historyExtra,
    'unmappableMessages': rows.unmappableMessages,
    'unmappableMessageOrder': rows.unmappableMessageOrder,
  };

  /// Read-state merge for a `last_read_at` the server reported. Open WebUI's
  /// "Mark as unread" stores exactly 0 and nothing else does, so 0 is an
  /// explicit unread and wins. Any other value only moves the read time
  /// forward: a list fetched before a local read reached the server must not
  /// undo that read.
  static int? mergeServerLastReadAt(int? local, int? server) {
    if (server == 0) return 0;
    if (local == null && server == null) return null;
    return math.max(local ?? 0, server ?? 0);
  }

  /// Every assistant placeholder a `requestCompletion` op owns: its primary
  /// answer and, for a comparison, each sibling slot. A damaged comparison
  /// snapshot still yields the slots that can be read, so cancelling it never
  /// leaves those placeholders orphaned.
  static Set<String> _requestCompletionAssistantIds(String rawPayload) =>
      requestCompletionAnswerIds(rawPayload);

  Future<void> _removeAssistantChildLink({
    required String chatId,
    required String? parentId,
    required String assistantMessageId,
  }) async {
    if (parentId == null || parentId.isEmpty || assistantMessageId.isEmpty) {
      return;
    }

    final parent =
        await (select(messages)
              ..where((t) => t.chatId.equals(chatId) & t.id.equals(parentId)))
            .getSingleOrNull();
    if (parent == null) return;

    final updatedPayload = _payloadWithoutChildLink(
      parent.payload,
      assistantMessageId,
    );
    if (updatedPayload == null) return;

    await (update(
      messages,
    )..where((t) => t.chatId.equals(chatId) & t.id.equals(parentId))).write(
      MessagesCompanion(payload: Value(updatedPayload)),
    );
  }

  static String? _payloadWithoutChildLink(String rawPayload, String childId) {
    try {
      final decoded = jsonDecode(rawPayload);
      if (decoded is! Map) return null;

      final payload = Map<String, dynamic>.from(decoded);
      var changed = false;

      final topLevelChildren = _childrenIdsWithout(
        payload['childrenIds'],
        childId,
      );
      if (topLevelChildren != null) {
        payload['childrenIds'] = topLevelChildren;
        changed = true;
      }

      final metadata = payload['metadata'];
      if (metadata is Map) {
        final metadataMap = Map<String, dynamic>.from(metadata);
        final metadataChildren = _childrenIdsWithout(
          metadataMap['childrenIds'],
          childId,
        );
        if (metadataChildren != null) {
          metadataMap['childrenIds'] = metadataChildren;
          payload['metadata'] = metadataMap;
          changed = true;
        }
      }

      return changed ? jsonEncode(payload) : null;
    } catch (_) {
      return null;
    }
  }

  static List<dynamic>? _childrenIdsWithout(Object? raw, String childId) {
    if (raw is! List) return null;

    var changed = false;
    final children = <dynamic>[];
    for (final value in raw) {
      if (value == childId) {
        changed = true;
      } else {
        children.add(value);
      }
    }
    return changed ? children : null;
  }

  JoinedSelectStatement<HasResultSet, dynamic> _listProjection() {
    return selectOnly(chats)..addColumns([
      chats.id,
      chats.title,
      chats.createdAt,
      chats.updatedAt,
      chats.pinned,
      chats.archived,
      chats.folderId,
      chats.lastReadAt,
      chats.heldUnread,
      chats.heldTextAt,
      chats.shareId,
    ]);
  }

  ChatListEntry _entryFromProjection(
    TypedResult row, {
    int readStatesStored = 0,
  }) {
    return ChatListEntry(
      id: row.read(chats.id)!,
      title: row.read(chats.title)!,
      createdAt: row.read(chats.createdAt)!,
      updatedAt: row.read(chats.updatedAt)!,
      pinned: row.read(chats.pinned)!,
      archived: row.read(chats.archived)!,
      folderId: row.read(chats.folderId),
      lastReadAt: shownLastReadAt(
        row.read(chats.lastReadAt),
        row.read(chats.updatedAt)!,
        heldUnread: row.read(chats.heldUnread)!,
      ),
      heldTextUnstored:
          row.read(chats.heldUnread)! && row.read(chats.heldTextAt) != null,
      readStatesStored: readStatesStored,
      shareId: row.read(chats.shareId),
    );
  }

  ChatListEntry _entryFromCustomRow(QueryRow row, {int readStatesStored = 0}) {
    return ChatListEntry(
      id: row.read<String>('id'),
      title: row.read<String>('title'),
      createdAt: row.read<int>('created_at'),
      updatedAt: row.read<int>('updated_at'),
      pinned: row.read<bool>('pinned'),
      archived: row.read<bool>('archived'),
      folderId: row.readNullable<String>('folder_id'),
      lastReadAt: shownLastReadAt(
        row.readNullable<int>('last_read_at'),
        row.read<int>('updated_at'),
        heldUnread: row.read<bool>('held_unread'),
      ),
      heldTextUnstored:
          row.read<bool>('held_unread') &&
          row.readNullable<int>('held_text_at') != null,
      readStatesStored: readStatesStored,
      shareId: row.readNullable<String>('share_id'),
    );
  }
}
