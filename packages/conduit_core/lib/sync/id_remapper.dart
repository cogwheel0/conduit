import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../database/app_database.dart';
import '../database/daos/outbox_completion_answers.dart';
import '../database/daos/outbox_dao.dart';
import '../database/daos/outbox_sent_creates.dart';
import '../database/mappers/chat_blob_mapper.dart';
import '../database/mappers/conversation_assembler.dart';

import 'package:conduit_core/database/daos/app_cache_dao.dart'
    show kChatConnectionKeyPrefix;
import 'package:conduit_core/utils/debug_logger.dart';

const _outboxStatusesRewrittenOnChatRemap = <String>[
  'pending',
  'inFlight',
  'failed',
];

/// A completed local->server id rewrite (CDT-RFC-001 §7.3).
///
/// Emitted synchronously on [IdRemapper.remapEvents] AFTER the rewrite
/// transaction commits, so a route/active-chat consumer can swap `local:<uuid>`
/// for [toId] before post-commit DB-watch emissions surface the old id.
class RemapEvent {
  const RemapEvent({
    required this.fromId,
    required this.toId,
    required this.entityKind,
  });

  /// The pre-remap local id (`local:<uuid>`).
  final String fromId;

  /// The server-minted id the local rows were rewritten to.
  final String toId;

  /// `'chat'`, `'folder'`, or `'note'`.
  final String entityKind;

  @override
  String toString() => 'RemapEvent($entityKind: $fromId -> $toId)';
}

/// Durable outcome of a chat id remap attempt.
///
/// A missing source is deliberately distinct from an idempotent replay. Only
/// an existing, identical remap record plus a live destination proves that a
/// prior transaction committed; absence by itself must never synthesize an
/// ownership relation or redirect queued work.
enum ChatRemapResult { rewritten, alreadyCommitted, sourceMissing }

/// Fingerprint of a chat's content as this device has it: sha256 hex of the
/// canonical JSON of `ChatBlobMapper.rowsToBlob`, map keys sorted recursively,
/// without the top-level `timestamp` and `id`, which a creation or its remap
/// rewrites. Waiting ops of earlier versions hold it, so it must not change.
/// A server's copy has fields of the server's own and never gives the same.
String createChatContentHash(ChatRows rows) {
  final stable = Map<String, dynamic>.of(ChatBlobMapper.rowsToBlob(rows))
    ..remove('timestamp')
    ..remove('id');
  return _hash(stable);
}

/// Fingerprint of a message as its creation sends it, without its place: one
/// more reply, or an earlier message deleted, does not change what it says.
String sentMessageHash(Map<String, dynamic> payload) => _hash(
  {...payload}
    ..remove('childrenIds')
    ..remove('parentId'),
);

/// What Open WebUI marks a clone or a fork of a chat with: the chat's id.
const kCloneOfKey = 'originalChatId';

String _hash(Object? value) =>
    sha256.convert(utf8.encode(_canonicalJson(value))).toString();

/// Deterministic JSON: object keys sorted ascending, recursively.
String _canonicalJson(Object? value) {
  final buffer = StringBuffer();
  _writeCanonical(value, buffer);
  return buffer.toString();
}

void _writeCanonical(Object? value, StringBuffer out) {
  if (value is Map) {
    final keys = value.keys.map((k) => k.toString()).toList()..sort();
    out.write('{');
    var first = true;
    for (final key in keys) {
      if (!first) out.write(',');
      first = false;
      out.write(jsonEncode(key));
      out.write(':');
      _writeCanonical(value[key], out);
    }
    out.write('}');
  } else if (value is List) {
    out.write('[');
    for (var i = 0; i < value.length; i++) {
      if (i > 0) out.write(',');
      _writeCanonical(value[i], out);
    }
    out.write(']');
  } else {
    // Scalars (String/num/bool/null) encode deterministically already.
    out.write(jsonEncode(value));
  }
}

/// Single-transaction local->server id remap (CDT-RFC-001 §7.3).
///
/// Each remap rewrites, in ONE drift transaction committed BEFORE the running
/// `createChat`/`createFolder` outbox op is marked done:
///   * the chat (or folder) row's primary key,
///   * every child `messages.chatId` (chats) / `chats.folderId` (folders),
///   * every pending|inFlight|failed outbox op's `chat_id` column (which holds the
///     folder id for folder ops),
///   * (Phase 4 seam) FTS rows `local:<uuid>` -> serverId.
///
/// Because `chats.id` is a PK and `messages.chatId` is an FK with cascade, the
/// PK cannot be updated in place while children exist. The transaction instead
/// INSERT-copies a row at the server id, repoints the children, then deletes
/// the local row (which now has no children). Callers MUST already hold the
/// chat/folder lock for BOTH the local id and the server id around the remap.
class IdRemapper {
  IdRemapper(this._db);

  final AppDatabase _db;
  // Synchronous delivery lets route consumers swap a remapped open note/chat
  // before post-commit Drift watch emissions for the old local id are handled.
  final StreamController<RemapEvent> _events =
      StreamController<RemapEvent>.broadcast(sync: true);

  /// Fires once per committed remap (Wiring C consumer).
  Stream<RemapEvent> get remapEvents => _events.stream;

  /// Releases the broadcast controller. Tests close the db; production keeps
  /// the keepAlive provider alive for the db lifetime.
  Future<void> dispose() => _events.close();

  /// Rewrites chat [localId] to [serverId] in one transaction (§7.3).
  ///
  /// The rows here stay as they are, with their links, branch and title, and a
  /// copy of the chat that a pull stored meanwhile gives way to them. What
  /// other devices did is the next read's to merge, so the chat has no merge
  /// base (`serverUpdatedAt`) unless [isReply]: the server's own answer to the
  /// creation, at [serverUpdatedAt], with no copy stored since. Otherwise the
  /// chat was found, and what changed here since it was sent is kept as still
  /// to send: the messages that say something else now, and the deletes.
  Future<ChatRemapResult> remapChat({
    required String localId,
    required String serverId,
    required int serverCreatedAt,
    required int serverUpdatedAt,
    bool isReply = true,
  }) async {
    if (localId == serverId) {
      // Idempotent no-op: a prior crash-heal already adopted the server id.
      return ChatRemapResult.alreadyCommitted;
    }
    final result = await _db.transaction<ChatRemapResult>(() async {
      final local = await _getChat(localId);
      if (local == null) {
        // A new remap writes the row rewrite and ownership proof in this same
        // transaction. Therefore absence is idempotent only when the exact
        // proof already exists and still points at a live destination. Failing
        // closed here prevents a stale create op from manufacturing A -> B or
        // redirecting unrelated queued work after an id reuse.
        final committed = await _db.syncMetaDao.getChatRemapTarget(localId);
        final server = await _getChat(serverId);
        if (committed == serverId && server != null && !server.deleted) {
          return ChatRemapResult.alreadyCommitted;
        }
        return ChatRemapResult.sourceMissing;
      }
      if (local.deleted) {
        throw StateError(
          'Cannot remap a deleted local chat: $localId -> $serverId',
        );
      }

      final create = await _db.outboxDao.liveCreateForChat(localId);
      final localMessages = await _messagesForChat(localId);
      final sent = create == null
          ? null
          : sentCreationOf(create)?.messages ??
                _sentBefore(create, local, localMessages);
      final localIds = {for (final message in localMessages) message.id};
      var unsentThere = const <MessageRow>[];
      var envelope = local;
      final serverRow = await _getChat(serverId);
      final asSent = isReply && serverRow == null;
      if (serverRow != null) {
        final serverMessages = await _messagesForChat(serverId);
        final stub =
            serverMessages.isEmpty &&
            !serverRow.bodySynced &&
            !serverRow.dirty &&
            !serverRow.deleted &&
            serverRow.currentMessageId == null &&
            !await _hasAnyOutboxForChat(serverId) &&
            await _db.syncMetaDao.getChatRemapTarget(serverId) == null &&
            !await _db.syncMetaDao.hasChatRemapTargetForServer(serverId);
        if (serverRow.deleted) {
          throw StateError(
            'Cannot remap a local chat onto a deleted destination: '
            '$localId -> $serverId',
          );
        }
        final ids = {...localIds, ...?sent?.keys};
        if (!stub &&
            (_cloneOf(serverRow) != _cloneOf(local) ||
                !serverMessages.any((message) => ids.contains(message.id)))) {
          throw StateError(
            'Chat remap destination contains a different conversation: '
            '$localId -> $serverId',
          );
        }
        // While both were shown, something may have been done in the copy. What
        // it has still to send comes along, unless the same was changed here.
        unsentThere = [
          for (final message in serverMessages)
            if (message.dirty) message,
        ];
        envelope = await _withEditsOf(
          serverRow,
          local,
          wroteThere: unsentThere.isNotEmpty,
        );
        // Replacing this row also invalidates every older source relation that
        // targeted its identity; otherwise those sources could redirect into
        // the new chat after an ABA-style server-id reuse.
        await _db.syncMetaDao.deleteChatRemapTarget(serverId);
        await _db.syncMetaDao.deleteChatRemapTargetsForServer(serverId);
        await _deleteMessagesForChat(serverId);
        await _deleteChatRow(serverId);
      }

      // (a) INSERT a row at serverId copying every column from the local row,
      // stamping server timestamps and keeping any outstanding edits dirty.
      await _insertChatCopy(
        from: envelope,
        newId: serverId,
        serverCreatedAt: serverCreatedAt,
        serverUpdatedAt: serverUpdatedAt,
        base: asSent ? serverUpdatedAt : null,
        // The server's answer to a create dates what was sent from here: a
        // chat read here has nothing new to read.
        lastReadAt: isReply && _isRead(envelope)
            ? math.max(envelope.lastReadAt!, serverUpdatedAt)
            : envelope.lastReadAt,
        dirty:
            await _db.outboxDao.hasUnconfirmedUpdate(localId) ||
            await _db.outboxDao.hasUnconfirmedUpdate(serverId),
      );
      // (b) Repoint children to the new id.
      await _rewriteMessagesChatId(localId, serverId);
      // (c) Repoint the message FTS rows to serverId. This MUST run BEFORE
      // _deleteChatRow(localId): _rewriteMessagesChatId is an UPDATE of
      // `chat_id` only, which fires NO FTS trigger (trigger #3 is AFTER UPDATE
      // OF content), so the msg FTS rows still key localId. If the local chat
      // row were deleted first, trigger #7 (`chats AFTER DELETE -> DELETE FROM
      // chat_fts WHERE chat_id = old.id`) would eat those orphaned msg rows and
      // permanently drop the content from the index.
      await _remapFtsRows(localId, serverId);
      // (d) The local row now has no children: delete it cleanly. Trigger #7
      // purges only the local title FTS row (msg rows now key serverId; the
      // serverId title row was already created by trigger #4 in step (a)).
      await _deleteChatRow(localId);
      // (e) Repoint live and parked outbox ops (the running createChat op is
      // inFlight; after remap the drainer markDone()s it — harmless).
      await _rewriteOutboxChatId(localId, serverId);
      if (!asSent) {
        final kept = await _keepUnsent(serverId, localMessages, sent);
        for (final message in unsentThere) {
          if (kept.contains(message.id)) continue;
          await _db.into(_db.messages).insertOnConflictUpdate(message);
        }
        // An update queued before edits were named means the whole chat. For
        // one that had no server id it means its messages: nothing else could
        // be changed in it then.
        await (_db.update(_db.outboxOps)..where(
              (t) =>
                  t.chatId.equals(serverId) &
                  t.kind.equals(OutboxKind.updateChat.name) &
                  t.payload.equals('{}'),
            ))
            .write(const OutboxOpsCompanion(payload: Value('{"v":2}')));
      }
      // (f) Record durable proof of this exact local->server relation in the
      // SAME transaction as the row/outbox rewrite. Recovery must never infer
      // ownership from a globally colliding message id.
      await _db.composerDraftsDao.remapDraft('chat', localId, serverId);
      await _db.appCacheDao.moveKey(
        '$kChatConnectionKeyPrefix$localId',
        '$kChatConnectionKeyPrefix$serverId',
      );
      await _db.syncMetaDao.setChatRemapTarget(localId, serverId);
      await _db.syncMetaDao.remapRanOutQuestions(localId, serverId);
      return ChatRemapResult.rewritten;
    });

    if (result != ChatRemapResult.rewritten) return result;
    DebugLogger.log(
      'remap-chat',
      scope: 'sync/remap',
      data: {'from': localId, 'to': serverId},
    );
    _events.add(
      RemapEvent(fromId: localId, toId: serverId, entityKind: 'chat'),
    );
    return result;
  }

  /// Marks what of [messages], now chat [chatId]'s, says something else than
  /// was [sent], and has the server delete what was sent and is gone here.
  /// With nothing known of what was sent, all of it is still to send. Answers
  /// with the messages known to be changed or deleted here.
  Future<Set<String>> _keepUnsent(
    String chatId,
    List<MessageRow> messages,
    Map<String, String>? sent,
  ) async {
    final clean = {
      for (final message in messages)
        if (sent?[message.id] ==
            sentMessageHash(jsonDecode(message.payload) as Map<String, dynamic>))
          message.id,
    };
    for (final message in messages) {
      final dirty = !clean.contains(message.id);
      if (message.dirty == dirty) continue;
      await (_db.update(_db.messages)..where(
            (t) => t.chatId.equals(chatId) & t.id.equals(message.id),
          ))
          .write(MessagesCompanion(dirty: Value(dirty)));
    }
    if (clean.length < messages.length) {
      await (_db.update(_db.chats)..where((t) => t.id.equals(chatId))).write(
        const ChatsCompanion(dirty: Value(true)),
      );
    }
    final here = {for (final message in messages) message.id};
    final gone = {...?sent?.keys}..removeAll(here);
    final changed = sent == null ? const <String>{} : here.difference(clean);
    if (gone.isEmpty) return changed;
    await _db.outboxDao.enqueue(
      kind: OutboxKind.deleteMessages,
      chatId: chatId,
      payload: {kDeleteMessagesIdsKey: gone.toList()},
    );
    // Behind the delete: Open WebUI answers from the messages it has stored.
    await _db.outboxDao.requeueCompletionsWithout(chatId, gone);
    return {...changed, ...gone};
  }

  /// What [create], an op of an earlier version, sent: its fingerprint says
  /// so while the chat is still as it was. Null when it no longer is.
  static Map<String, String>? _sentBefore(
    OutboxOp create,
    ChatRow chat,
    List<MessageRow> messages,
  ) {
    final rows = chatRowsFromDb(chat, messages);
    if (create.contentHash != createChatContentHash(rows)) return null;
    return {
      for (final message in rows.messages)
        message.id: sentMessageHash(message.payload),
    };
  }

  /// [local] with what was edited in [copy], another row of the same chat, and
  /// not here. The copy's end counts as edited when it [wroteThere] as well.
  Future<ChatRow> _withEditsOf(
    ChatRow copy,
    ChatRow local, {
    required bool wroteThere,
  }) async {
    final there = (await _db.outboxDao.pendingChatEdits(copy.id)).flags;
    final here = (await _db.outboxDao.pendingChatEdits(local.id)).flags;
    bool only(String flag) => there.contains(flag) && !here.contains(flag);
    final extra = jsonDecode(local.rawExtra) as Map<String, dynamic>;
    final extraThere = jsonDecode(copy.rawExtra) as Map<String, dynamic>;
    for (final (flag, key) in [
      (kUpdateChatParamsEditKey, 'params'),
      ('modelsEdit', 'models'),
    ]) {
      if (!only(flag)) continue;
      extra.remove(key);
      if (extraThere.containsKey(key)) extra[key] = extraThere[key];
    }
    final end =
        only(kUpdateChatBranchEditKey) ||
        wroteThere && !here.contains(kUpdateChatBranchEditKey);
    return local.copyWith(
      title: only('titleEdit') ? copy.title : null,
      folderId: only('folderEdit')
          ? Value(copy.folderId)
          : const Value.absent(),
      pinned: only('pinEdit') ? copy.pinned : null,
      archived: only('archiveEdit') ? copy.archived : null,
      currentMessageId: end
          ? Value(copy.currentMessageId)
          : const Value.absent(),
      rawExtra: jsonEncode(extra),
    );
  }

  static Object? _cloneOf(ChatRow chat) =>
      (jsonDecode(chat.rawExtra) as Map)[kCloneOfKey];

  /// Rewrites folder [localId] to [serverId] in one transaction. Same
  /// INSERT-copy/repoint-children/delete-local shape as [remapChat]; children
  /// are the chats whose `folderId` points at the local folder.
  Future<void> remapFolder({
    required String localId,
    required String serverId,
    required int serverUpdatedAt,
  }) async {
    if (localId == serverId) return;
    var didRewriteLocal = false;
    await _db.transaction(() async {
      final local = await _getFolder(localId);
      if (local == null) {
        await _rewriteChatsFolderId(localId, serverId);
        await _rewriteFoldersParentId(localId, serverId);
        await _rewriteOutboxChatId(localId, serverId);
        return;
      }
      didRewriteLocal = true;
      final serverRow = await _getFolder(serverId);
      if (serverRow != null) {
        // A pull already created the server folder: discard the local stub,
        // repoint its chats + child folders + ops to the surviving server row.
        await _rewriteChatsFolderId(localId, serverId);
        await _rewriteFoldersParentId(localId, serverId);
        await _rewriteOutboxChatId(localId, serverId);
        await _deleteFolderRow(localId);
        return;
      }
      await _insertFolderCopy(
        from: local,
        newId: serverId,
        serverUpdatedAt: serverUpdatedAt,
      );
      await _rewriteChatsFolderId(localId, serverId);
      await _rewriteFoldersParentId(localId, serverId);
      await _deleteFolderRow(localId);
      await _rewriteOutboxChatId(localId, serverId);
    });

    if (!didRewriteLocal) return;
    DebugLogger.log(
      'remap-folder',
      scope: 'sync/remap',
      data: {'from': localId, 'to': serverId},
    );
    _events.add(
      RemapEvent(fromId: localId, toId: serverId, entityKind: 'folder'),
    );
  }

  /// Rewrites note [localId] to [serverId] in one transaction (CDT-RFC-001
  /// Phase 5, §7.3). Notes are FLAT documents — there are NO child rows to
  /// repoint (no messages, no folder backrefs), so this is the simplest remap:
  /// INSERT-copy the row at the server id stamping the server timestamps,
  /// repoint the note's FTS rows + any conflict-copy back-pointer + pending
  /// outbox ops, then delete the local row. Callers MUST hold the NOTE lock for
  /// BOTH the local and server id around the remap.
  ///
  /// R-09: [serverCreatedAt]/[serverUpdatedAt] are raw NANOSECONDS and are
  /// copied verbatim — no unit conversion anywhere on the note path.
  Future<void> remapNote({
    required String localId,
    required String serverId,
    required int serverCreatedAt,
    required int serverUpdatedAt,
  }) async => announce(
    await moveNote(
      localId: localId,
      serverId: serverId,
      serverCreatedAt: serverCreatedAt,
      serverUpdatedAt: serverUpdatedAt,
    ),
  );

  /// [remapNote] as a part of a caller's transaction, which can still take it
  /// back: what it returns is to be [announce]d once that has committed.
  Future<RemapEvent?> moveNote({
    required String localId,
    required String serverId,
    required int serverCreatedAt,
    required int serverUpdatedAt,
  }) async {
    if (localId == serverId) return null;
    var didRewriteLocal = false;
    await _db.transaction(() async {
      final local = await _getNote(localId);
      if (local == null) {
        // The local row is already gone (a prior pull merged the server note).
        // Repoint any leftover FTS rows + conflict back-pointers + pending ops.
        await _remapNoteFtsRows(localId, serverId);
        await _rewriteNoteConflictOf(localId, serverId);
        await _rewriteOutboxChatId(localId, serverId);
        await _db.syncMetaDao.setNoteRemapTarget(localId, serverId);
        return;
      }
      didRewriteLocal = true;
      final serverRow = await _getNote(serverId);
      if (serverRow != null) {
        // A pull already inserted the server note: discard the local duplicate,
        // repoint its ops + conflict back-pointers, drop its FTS rows + row.
        // That it is a conflict copy, only this device knows.
        if (local.isConflictCopy) {
          await (_db.update(
            _db.notes,
          )..where((t) => t.id.equals(serverId))).write(
            NotesCompanion(
              isConflictCopy: const Value(true),
              conflictOf: Value(local.conflictOf),
              conflictFill: Value(local.conflictFill),
            ),
          );
        }
        await _rewriteNoteConflictOf(localId, serverId);
        await _rewriteOutboxChatId(localId, serverId);
        await _deleteNoteRow(localId); // trigger #12 purges local FTS rows.
        await _db.syncMetaDao.setNoteRemapTarget(localId, serverId);
        return;
      }
      // (a) INSERT a row at serverId copying every column, stamping the server
      // (ns) timestamps + serverUpdatedAt and clearing every field-LWW dirty
      // flag (the create is now server-acknowledged). Trigger #8 indexes the
      // serverId FTS rows on insert.
      await _insertNoteCopy(
        from: local,
        newId: serverId,
        serverCreatedAt: serverCreatedAt,
        serverUpdatedAt: serverUpdatedAt,
      );
      // (b) The serverId FTS rows are created by trigger #8 above; purge the
      // stale localId FTS rows by deleting the local row last (trigger #12).
      await _rewriteNoteConflictOf(localId, serverId);
      await _deleteNoteRow(localId);
      // (c) Repoint pending|inFlight|failed outbox ops (the running noteCreate
      // op is inFlight; after remap the drainer markDone()s it).
      await _rewriteOutboxChatId(localId, serverId);
      await _db.syncMetaDao.setNoteRemapTarget(localId, serverId);
    });

    return didRewriteLocal
        ? RemapEvent(fromId: localId, toId: serverId, entityKind: 'note')
        : null;
  }

  /// Tells [remapEvents] of the note [moved], if one was.
  void announce(RemapEvent? moved) {
    if (moved == null) return;
    DebugLogger.log(
      'remap-note',
      scope: 'sync/remap',
      data: {'from': moved.fromId, 'to': moved.toId},
    );
    _events.add(moved);
  }

  // ---- note helpers ----

  Future<NoteRow?> _getNote(String id) {
    return (_db.select(
      _db.notes,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
  }

  Future<void> _insertNoteCopy({
    required NoteRow from,
    required String newId,
    required int serverCreatedAt,
    required int serverUpdatedAt,
  }) async {
    await _db
        .into(_db.notes)
        .insert(
          NotesCompanion.insert(
            id: newId,
            title: from.title,
            data: Value(from.data),
            meta: Value(from.meta),
            isPinned: Value(from.isPinned),
            createdAt: serverCreatedAt,
            updatedAt: serverUpdatedAt,
            serverUpdatedAt: Value(serverUpdatedAt),
            // Create acknowledged: clear the title/data dirty axes. Keep the
            // pin axis dirty if it was — a pending pin still owes its /pin push.
            dirtyTitle: const Value(false),
            dirtyData: const Value(false),
            dirtyPinned: Value(from.dirtyPinned),
            deleted: Value(from.deleted),
            rawExtra: Value(from.rawExtra),
            isConflictCopy: Value(from.isConflictCopy),
            conflictOf: Value(from.conflictOf),
            conflictFill: Value(from.conflictFill),
          ),
        );
  }

  Future<void> _deleteNoteRow(String id) {
    return (_db.delete(_db.notes)..where((t) => t.id.equals(id))).go();
  }

  /// Repoints a conflict copy's `conflict_of` back-pointer from [fromId] to
  /// [toId] when the CANONICAL note it copied was itself remapped. (A conflict
  /// copy references its canonical by id; if that canonical was a `local:` note
  /// that just got a server id, keep the pointer valid.)
  Future<void> _rewriteNoteConflictOf(String fromId, String toId) {
    return _db.customUpdate(
      'UPDATE notes SET conflict_of = ? WHERE conflict_of = ?',
      variables: [Variable.withString(toId), Variable.withString(fromId)],
      updates: {_db.notes},
      updateKind: UpdateKind.update,
    );
  }

  /// Repoints the note FTS rows (`kind IN ('note_title','note_text')`) from
  /// [localId] to [serverId] on the standalone `chat_fts` vtable. Used on the
  /// merge-collision branches where the local row is dropped without trigger
  /// #8 re-indexing under the server id. Tolerant of a not-yet-built index.
  Future<void> _remapNoteFtsRows(String localId, String serverId) {
    return _remapFtsRowsWhere(
      localId,
      serverId,
      "kind IN ('note_title', 'note_text')",
    );
  }

  /// Repoints `chat_fts` rows matching [kindClause] from [localId] to
  /// [serverId]. Tolerant of a not-yet-built index (the vtable may not exist
  /// before the post-first-sync [AppDatabase.buildFtsIfNeeded] gate fires); in
  /// that case there are no rows to move and the backfill later indexes them
  /// under serverId, so this is a safe no-op.
  Future<void> _remapFtsRowsWhere(
    String localId,
    String serverId,
    String kindClause,
  ) async {
    final exists = await _db
        .customSelect(
          "SELECT 1 FROM sqlite_master WHERE name = 'chat_fts' LIMIT 1",
        )
        .get();
    if (exists.isEmpty) return;
    await _db.customUpdate(
      "UPDATE chat_fts SET chat_id = ? WHERE chat_id = ? AND $kindClause",
      variables: [Variable.withString(serverId), Variable.withString(localId)],
    );
  }

  // ---- chat helpers (raw SQL keeps this decoupled from the concurrent
  //      OutboxDao + avoids PK-update FK trouble) ----

  Future<ChatRow?> _getChat(String id) {
    return (_db.select(
      _db.chats,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
  }

  Future<List<MessageRow>> _messagesForChat(String chatId) {
    return (_db.select(
      _db.messages,
    )..where((t) => t.chatId.equals(chatId))).get();
  }

  static bool _isRead(ChatRow chat) =>
      !chat.heldUnread && (chat.lastReadAt ?? -1) >= chat.updatedAt;

  Future<void> _insertChatCopy({
    required ChatRow from,
    required String newId,
    required int serverCreatedAt,
    required int serverUpdatedAt,
    required int? base,
    required int? lastReadAt,
    required bool dirty,
  }) async {
    await _db
        .into(_db.chats)
        .insert(
          ChatsCompanion.insert(
            id: newId,
            title: from.title,
            folderId: Value(from.folderId),
            pinned: Value(from.pinned),
            archived: Value(from.archived),
            currentMessageId: Value(from.currentMessageId),
            createdAt: serverCreatedAt,
            updatedAt: serverUpdatedAt,
            serverUpdatedAt: Value(base),
            dirty: Value(dirty),
            deleted: Value(from.deleted),
            bodySynced: Value(from.bodySynced),
            rawExtra: Value(from.rawExtra),
            blobMeta: Value(from.blobMeta),
            shareId: Value(from.shareId),
            userId: Value(from.userId),
            meta: Value(from.meta),
            lastReadAt: Value(lastReadAt),
          ),
        );
  }

  Future<void> _rewriteMessagesChatId(String fromId, String toId) {
    return _db.customUpdate(
      'UPDATE messages SET chat_id = ? WHERE chat_id = ?',
      variables: [Variable.withString(toId), Variable.withString(fromId)],
      updates: {_db.messages},
      updateKind: UpdateKind.update,
    );
  }

  Future<void> _deleteMessagesForChat(String chatId) {
    return (_db.delete(
      _db.messages,
    )..where((t) => t.chatId.equals(chatId))).go();
  }

  Future<void> _deleteChatRow(String id) {
    return (_db.delete(_db.chats)..where((t) => t.id.equals(id))).go();
  }

  Future<bool> _hasAnyOutboxForChat(String chatId) async {
    final row =
        await (_db.select(_db.outboxOps)
              ..where((t) => t.chatId.equals(chatId))
              ..limit(1))
            .getSingleOrNull();
    return row != null;
  }

  // ---- folder helpers ----

  Future<FolderRow?> _getFolder(String id) {
    return (_db.select(
      _db.folders,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
  }

  Future<void> _insertFolderCopy({
    required FolderRow from,
    required String newId,
    required int serverUpdatedAt,
  }) async {
    await _db
        .into(_db.folders)
        .insert(
          FoldersCompanion.insert(
            id: newId,
            name: from.name,
            parentId: Value(from.parentId),
            createdAt: from.createdAt,
            updatedAt: serverUpdatedAt,
            serverUpdatedAt: Value(serverUpdatedAt),
            dirty: const Value(false),
            deleted: Value(from.deleted),
            rawExtra: Value(from.rawExtra),
          ),
        );
  }

  Future<void> _rewriteChatsFolderId(String fromId, String toId) async {
    final affected =
        await (_db.selectOnly(_db.chats)
              ..addColumns([_db.chats.id])
              ..where(
                _db.chats.folderId.equals(fromId) &
                    _db.chats.deleted.equals(false),
              ))
            .map((row) => row.read(_db.chats.id)!)
            .get();
    await (_db.update(_db.chats)..where((t) => t.folderId.equals(fromId)))
        .write(ChatsCompanion(folderId: Value(toId), dirty: const Value(true)));
    for (final id in affected) {
      await _db.outboxDao.enqueue(
        kind: OutboxKind.updateChat,
        chatId: id,
        payload: const {'folderEdit': true},
      );
    }
  }

  /// Repoints nested child folders whose `parent_id` points at the remapped
  /// folder from [fromId] to [toId]. Folders nest (`folders.parent_id` is a
  /// nullable text column with no FK), so an offline-created subfolder can hold
  /// `parent_id = local:<uuid>` of its remapped parent; without this rewrite the
  /// child row is left dangling and renders orphaned at root. Mirrors
  /// [_rewriteChatsFolderId].
  Future<void> _rewriteFoldersParentId(String fromId, String toId) {
    return _db.customUpdate(
      'UPDATE folders SET parent_id = ? WHERE parent_id = ?',
      variables: [Variable.withString(toId), Variable.withString(fromId)],
      updates: {_db.folders},
      updateKind: UpdateKind.update,
    );
  }

  Future<void> _deleteFolderRow(String id) {
    return (_db.delete(_db.folders)..where((t) => t.id.equals(id))).go();
  }

  // ---- outbox + FTS ----

  /// Repoints live and parked outbox ops from [fromId] to [toId]. Mirrors the
  /// concurrent `OutboxDao.rewriteChatId` contract but is expressed as raw SQL
  /// so the remapper does not depend on that DAO existing. The `chat_id`
  /// column holds the folder id for folder ops, so this serves both kinds.
  Future<void> _rewriteOutboxChatId(String fromId, String toId) {
    return _db.customUpdate(
      "UPDATE outbox_ops SET chat_id = ? "
      'WHERE chat_id = ? '
      "AND status IN (${_outboxStatusesRewrittenOnChatRemap.map((_) => '?').join(', ')})",
      variables: [
        Variable.withString(toId),
        Variable.withString(fromId),
        for (final status in _outboxStatusesRewrittenOnChatRemap)
          Variable.withString(status),
      ],
      updates: {_db.outboxOps},
      updateKind: UpdateKind.update,
    );
  }

  /// Repoints the message FTS rows from [localId] to [serverId] (CDT-RFC-001
  /// §7.3 + Phase 4 FTS).
  ///
  /// Why this is needed: [_rewriteMessagesChatId] is an `UPDATE messages SET
  /// chat_id = ?`. The FTS maintenance trigger on messages (#3) fires only
  /// `AFTER UPDATE OF content`, so a chat_id-only update leaves the standalone
  /// `chat_fts` message rows still keyed to `localId`. Those orphaned rows would
  /// then be eaten by trigger #7 (`chats AFTER DELETE` -> `DELETE FROM chat_fts
  /// WHERE chat_id = old.id`) when [_deleteChatRow] purges the local chat,
  /// permanently dropping the chat's message content from the index. Repoint
  /// them directly on the vtable instead.
  ///
  /// Restricted to `kind = 'msg'`: the serverId title row is (re)created by
  /// trigger #4 in [_insertChatCopy], and the stale local title row is purged by
  /// trigger #7 on [_deleteChatRow]. Repointing the title here would leave a
  /// duplicate title row at serverId.
  ///
  /// Tolerant of a not-yet-built index: when the `chat_fts` vtable does not
  /// exist (remap can run before the post-first-sync [AppDatabase.buildFtsIfNeeded]
  /// gate fires), there are no msg FTS rows to move and the backfill will later
  /// index the rows under serverId, so this is a safe no-op.
  Future<void> _remapFtsRows(String localId, String serverId) {
    return _remapFtsRowsWhere(localId, serverId, "kind = 'msg'");
  }
}
