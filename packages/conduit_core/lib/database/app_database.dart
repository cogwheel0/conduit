import 'dart:convert';

import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:drift/drift.dart';

import 'daos/app_cache_dao.dart';
import 'daos/attachment_queue_dao.dart';
import 'daos/chats_dao.dart';
import 'daos/composer_drafts_dao.dart';
import 'daos/composer_items_dao.dart';
import 'daos/composer_recordings_dao.dart';
import 'daos/folders_dao.dart';
import 'daos/messages_dao.dart';
import 'daos/notes_dao.dart';
import 'daos/outbox_dao.dart';
import 'daos/search_dao.dart';
import 'daos/sync_meta_dao.dart';
import '../sync/server_print.dart' show messagePrint;
import '../utils/looped_chats.dart';
import 'fts/fts_ddl.dart';
import 'lasting_watches.dart';
import 'tables/app_cache.dart';
import 'tables/attachment_queue.dart';
import 'tables/chats.dart';
import 'tables/composer_drafts.dart';
import 'tables/composer_items.dart';
import 'tables/composer_recordings.dart';
import 'tables/folders.dart';
import 'tables/messages.dart';
import 'tables/notes.dart';
import 'tables/outbox.dart';
import 'tables/sync_meta.dart';

export 'lasting_watches.dart';

part 'app_database.g.dart';

/// Conduit's per-server local database (CDT-RFC-001).
///
/// Current schema version 12 includes sync metadata, chats, messages, folders,
/// outbox operations, notes, the shared chat/note FTS substrate, and (v6) the
/// per-server app cache + attachment upload queue. Version 7 adds the bounded
/// chat-list window index used by active and archived drawer pagination.
/// Version 8 adds crash-safe native-share dedupe receipts to attachment rows.
/// Version 11 adds local-only composer drafts, outside the sync/outbox data.
/// Version 12 adds recoverable PCM recording chunks owned by those drafts.
/// Version 18 adds what those drafts hold beside their words.
/// Version 19 changes no table: it puts back questions stored in a loop.
///
/// One database file exists per [ServerConfig]; lifecycle (open/close/delete
/// on server switch or removal) is owned by [DatabaseManager].
@DriftDatabase(
  tables: [
    SyncMeta,
    Chats,
    ComposerDrafts,
    ComposerItems,
    ComposerRecordings,
    ComposerRecordingChunks,
    Messages,
    Folders,
    OutboxOps,
    Notes,
    AppCache,
    AttachmentQueue,
  ],
  daos: [
    ChatsDao,
    ComposerDraftsDao,
    ComposerItemsDao,
    ComposerRecordingsDao,
    MessagesDao,
    FoldersDao,
    SyncMetaDao,
    OutboxDao,
    SearchDao,
    NotesDao,
    AppCacheDao,
    AttachmentQueueDao,
  ],
)
class AppDatabase extends _$AppDatabase with LastingWatches {
  AppDatabase(super.e);

  Future<void>? _pendingComposerWrites;
  Future<void>? _draftCloseFuture;

  /// Includes queued input edits in account-switch/logout database draining.
  Future<T> trackComposerDraftWrite<T>(Future<T> Function() operation) {
    if (_draftCloseFuture != null) {
      return Future<T>.error(StateError('The draft database is closing'));
    }
    final write = Future<T>.sync(operation);
    final observed = write.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    final before = _pendingComposerWrites;
    final pending = _pendingComposerWrites = before == null
        ? observed
        : Future.wait<void>([before, observed]).then((_) {});
    pending.then((_) {
      if (identical(_pendingComposerWrites, pending)) {
        _pendingComposerWrites = null;
      }
    });
    return write;
  }

  /// Whether its account is being left, or was: nothing more is stored here.
  bool get isClosing => _draftCloseFuture != null;

  @override
  Future<void> close() {
    final pending = _pendingComposerWrites;
    return _draftCloseFuture ??= pending == null
        ? super.close()
        : _closeAfterComposerWrites(pending);
  }

  Future<void> _closeAfterComposerWrites(Future<void> pending) async {
    await pending;
    await super.close();
  }

  /// Opens the database file for [serverId] through [opener].
  ///
  /// The opener decides where the file lives and how it is opened, because
  /// that answer differs between the Flutter app and the `conduitd` sidecar.
  /// It is also the single seam where at-rest encryption
  /// (SQLCipher) can be introduced later (CDT-RFC-001 D-08).
  factory AppDatabase.forServer(
    String serverId, {
    required DatabaseOpenerPort opener,
  }) => AppDatabase(opener.open(serverId));

  @override
  int get schemaVersion => 19;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      await _createIndexes();
      await _createFts();
      await _ensureNotesFts(backfill: false);
    },
    onUpgrade: (m, from, to) async {
      if (from < 2) {
        // Heals dev installs of the Phase 0 build whose v1 file has only
        // sync_meta.
        await m.createTable(chats);
        await m.createTable(messages);
        await m.createTable(folders);
        await m.createTable(outboxOps);
        await _createCoreIndexes();
      }
      if (from >= 2 && from < 3) {
        // Phase 2 write path: the §7.3 crash-heal fingerprint column and the
        // per-chat FIFO claim-scan index. The v1->v2 heal creates the current
        // outbox table shape, so only true v2 installs need the column add.
        await m.addColumn(outboxOps, outboxOps.contentHash);
        await customStatement(
          'CREATE INDEX IF NOT EXISTS idx_outbox_chat_seq '
          'ON outbox_ops (chat_id, seq);',
        );
      }
      if (from < 4) {
        // Phase 4 FTS5 search (CDT-RFC-001 §10). Create the vtable + triggers
        // on existing installs, then backfill IMMEDIATELY for installs already
        // past their first sync (their post-first-sync population gate already
        // fired and won't re-fire). All idempotent.
        await _createFts();
        await customStatement(kBackfillMessages);
        await customStatement(kBackfillTitles);
        await syncMetaDao.setValue(kFtsBuiltKey, '1');
      }
      if (from < 5) {
        // Phase 5 NOTES (CDT-RFC-001 Phase 5). Create the flat-doc `notes`
        // table + its indexes, THEN install the note FTS triggers (which
        // require the table to exist) and backfill the note title/text rows
        // IMMEDIATELY for installs already past their first sync (the post-
        // first-sync FTS gate won't re-fire). All idempotent.
        await m.createTable(notes);
        await _createNoteIndexes();
        await _ensureNotesFts(backfill: true);
      }
      if (from < 6) {
        // Hive removal PR-2: per-server app cache + attachment queue tables.
        await m.createTable(appCache);
        await m.createTable(attachmentQueue);
      }
      if (from < 7) {
        await _createChatListWindowIndex();
      }
      if (from < 8) {
        // An interrupted upgrade can leave either column ahead of user_version.
        if (!await _hasColumn('attachment_queue', 'durable_key')) {
          await m.addColumn(attachmentQueue, attachmentQueue.durableKey);
        }
        if (!await _hasColumn('attachment_queue', 'receipt_held')) {
          await m.addColumn(attachmentQueue, attachmentQueue.receiptHeld);
        }
        await _createAttachmentReceiptIndex();
      }
      if (from < 9) {
        await _createMessageBranchIndex();
      }
      if (from < 10) {
        // Shared folders (#710): persist the chat owner so another user's chat
        // stays read-only on a DB-first open. Guarded so a re-run of the
        // migration on an already-upgraded file stays idempotent like the
        // index steps above.
        if (!await _hasColumn('chats', 'user_id')) {
          await m.addColumn(chats, chats.userId);
        }
      }
      if (from < 11) {
        await m.createTable(composerDrafts);
      }
      if (from < 12) {
        await m.createTable(composerRecordings);
        await m.createTable(composerRecordingChunks);
      }
      if (from >= 2 && from < 13 && await _hasTable('outbox_ops')) {
        // The kind check takes `deleteMessages`. SQLite cannot change a
        // check in place: the table is rebuilt, its rows and indexes kept.
        // A pre-v2 file created the current shape above.
        await m.alterTable(TableMigration(outboxOps));
      }
      if (from < 14 && !await _hasColumn('chats', 'held_unread')) {
        await m.addColumn(chats, chats.heldUnread);
      }
      if (from < 15) {
        if (!await _hasColumn('chats', 'held_text_at')) {
          await m.addColumn(chats, chats.heldTextAt);
        }
        // A schema-14 hold doesn't say whether its text is stored here: it
        // waits for the next pull, which stores the server's copy.
        await customStatement(
          'UPDATE chats SET held_text_at = '
          'coalesce(server_updated_at, updated_at) '
          'WHERE held_unread = 1 AND held_text_at IS NULL',
        );
        await _createHeldTextIndex();
      }
      if (from < 16 && !await _hasColumn('messages', 'server_print')) {
        await m.addColumn(messages, messages.serverPrint);
      }
      if (from < 17 &&
          await _hasTable('notes') &&
          !await _hasColumn('notes', 'conflict_fill')) {
        await m.addColumn(notes, notes.conflictFill);
      }
      if (from < 18) {
        await m.createTable(composerItems);
        if (await _hasTable('attachment_queue') &&
            !await _hasColumn('attachment_queue', 'source_path')) {
          await m.addColumn(attachmentQueue, attachmentQueue.sourcePath);
        }
      }
      if (from >= 2 && from < 19) await _putQuestionsBack();
    },
    beforeOpen: (details) async {
      // Required for the messages -> chats cascade.
      await customStatement('PRAGMA foreign_keys = ON');
    },
  );

  /// Puts back the questions stored in a loop ([questionsPutBack]), as a pull
  /// does with each copy it stores. No message is marked as changed, so nothing
  /// is sent for it: it goes along with the chat's next save.
  ///
  /// The upgrade never fails for it: a chat that can't be read stays as it is.
  Future<void> _putQuestionsBack() async {
    try {
      // Stored in whole seconds: which came first, the messages say.
      final found = await customSelect(
        'SELECT DISTINCT question.chat_id AS chat_id FROM messages AS question '
        'JOIN messages AS parent ON parent.chat_id = question.chat_id '
        'AND parent.id = question.parent_id '
        "WHERE question.role = 'user' "
        'AND parent.created_at >= question.created_at',
      ).get();
      for (final chat in found) {
        try {
          await _putQuestionsBackIn(chat.read<String>('chat_id'));
        } catch (error) {
          _notPutBack(error);
        }
      }
    } catch (error) {
      _notPutBack(error);
    }
  }

  static void _notPutBack(Object error) => DebugLogger.warning(
    'questions-not-put-back',
    scope: 'db/migration',
    data: {'errorType': error.runtimeType.toString()},
  );

  Future<void> _putQuestionsBackIn(String chatId) async {
    final rows = await customSelect(
      'SELECT message.id, message.payload, chat.current_message_id '
      'FROM messages AS message JOIN chats AS chat '
      'ON chat.id = message.chat_id WHERE message.chat_id = ? '
      'ORDER BY message.order_index, message.id',
      variables: [Variable.withString(chatId)],
    ).get();
    if (rows.isEmpty) return;
    final stored = <String, dynamic>{
      for (final row in rows)
        row.read<String>('id'): jsonDecode(row.read<String>('payload')),
    };
    final putBack = questionsPutBack(
      stored,
      rows.first.readNullable<String>('current_message_id'),
    );
    if (putBack == null) return;
    String? parentOf(Map<String, dynamic> message) =>
        switch (message['parentId']) {
          final String parent => parent,
          _ => null,
        };
    final changes = [
      for (final MapEntry(key: id, value: message) in putBack.messages.entries)
        if (stored[id] case final Map<String, dynamic> from)
          [
            parentOf(message),
            jsonEncode(message),
            // A message with nothing to save is as the server gave it, also
            // where that was not noted yet.
            messagePrint(from, parentOf(from)).split('\n').first,
            chatId,
            id,
          ],
    ];
    await transaction(() async {
      await customStatement(
        'UPDATE chats SET current_message_id = ? WHERE id = ?',
        [putBack.currentId, chatId],
      );
      for (final change in changes) {
        await customStatement(
          'UPDATE messages SET parent_id = ?, payload = ?, server_print = '
          'CASE WHEN dirty = 0 THEN coalesce(server_print, ?) '
          'ELSE server_print END WHERE chat_id = ? AND id = ?',
          change,
        );
      }
    });
  }

  /// Drift's `@TableIndex` cannot express DESC/partial indexes; create them
  /// by hand (CDT-RFC-001 §10).
  Future<void> _createIndexes() async {
    await _createCoreIndexes();
    await _createNoteIndexes();
    await _createAttachmentReceiptIndex();
    await _createMessageBranchIndex();
    await _createHeldTextIndex();
  }

  Future<bool> _hasTable(String name) async {
    final rows = await customSelect(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
      variables: [Variable<String>(name)],
    ).get();
    return rows.isNotEmpty;
  }

  Future<bool> _hasColumn(String table, String name) async {
    final rows = await customSelect('PRAGMA table_info($table)').get();
    return rows.any((row) => row.read<String>('name') == name);
  }

  /// Each pull cycle looks up the chats whose held text waits for it.
  Future<void> _createHeldTextIndex() {
    return customStatement(
      'CREATE INDEX IF NOT EXISTS idx_chats_held_text '
      'ON chats (id) WHERE held_text_at IS NOT NULL;',
    );
  }

  Future<void> _createMessageBranchIndex() {
    return customStatement(
      'CREATE INDEX IF NOT EXISTS idx_messages_chat_parent_role '
      'ON messages '
      '(chat_id, parent_id, role, created_at, order_index, id);',
    );
  }

  Future<void> _createAttachmentReceiptIndex() {
    return customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS '
      'attachment_queue_durable_key_unique '
      'ON attachment_queue (durable_key);',
    );
  }

  Future<void> _createCoreIndexes() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_messages_chat_created '
      'ON messages (chat_id, created_at);',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_chats_updated_at '
      'ON chats (updated_at DESC);',
    );
    await _createChatListWindowIndex();
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_chats_dirty ON chats (dirty) '
      'WHERE dirty;',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_outbox_status '
      'ON outbox_ops (status, next_attempt_at);',
    );
    // Per-chat FIFO claim scans (`claimNextRunnable` head check, §7.2).
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_outbox_chat_seq '
      'ON outbox_ops (chat_id, seq);',
    );
  }

  /// Partitions the drawer's three disjoint list branches and satisfies each
  /// bounded active/archive ORDER BY directly from the index.
  Future<void> _createChatListWindowIndex() {
    return customStatement(
      'CREATE INDEX IF NOT EXISTS idx_chats_list_window '
      'ON chats (deleted, pinned, archived, updated_at DESC, id ASC);',
    );
  }

  /// Phase 5 NOTES indexes (CDT-RFC-001 Phase 5). DESC list ordering + a
  /// partial dirty index covering all three field-LWW dirty flags so the push
  /// scan for pending note mutations stays index-driven. Both idempotent; safe
  /// to call from onCreate ([_createIndexes]) and the `from<5` migration.
  Future<void> _createNoteIndexes() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_notes_updated_at '
      'ON notes (updated_at DESC);',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_notes_dirty ON notes (dirty_data) '
      'WHERE dirty_data OR dirty_title OR dirty_pinned;',
    );
  }

  /// Creates the FTS5 vtable + the seven maintenance triggers (CDT-RFC-001
  /// Phase 4 §A/§C). All DDL uses IF NOT EXISTS, so this is safe to call on
  /// every open and cheap. Idempotent.
  Future<void> _createFts() async {
    await customStatement(kCreateChatFts);
    for (final trigger in kChatFtsTriggers) {
      await customStatement(trigger);
    }
  }

  /// Phase 5 NOTES FTS (CDT-RFC-001 Phase 5 / uiContract §FTS). Installs the
  /// note triggers onto the single `chat_fts` vtable (kinds `note_title` /
  /// `note_text`) and — when [backfill] — seeds the existing note rows.
  ///
  /// The note triggers are `CREATE TRIGGER ... ON notes`, which hard-fails if
  /// the `notes` table does not exist yet, so this method first probes
  /// `sqlite_master` and no-ops when the table is absent (a v4-shaped install
  /// whose notes table has not yet been created). On a v5 install the table is
  /// always present by the time this runs (onCreate `createAll`, or the
  /// `from<5` migration creates it before this call). All DDL is idempotent.
  Future<void> _ensureNotesFts({required bool backfill}) async {
    if (!await _hasNotesTable()) return;
    for (final trigger in kNoteFtsTriggers) {
      await customStatement(trigger);
    }
    if (backfill) {
      await customStatement(kBackfillNoteTitles);
      await customStatement(kBackfillNoteText);
    }
  }

  /// Post-first-sync FTS population (CDT-RFC-001 Phase 4 §E): gated,
  /// idempotent, and safe to re-run on failure.
  ///
  ///  1. ensures the vtable + triggers exist (idempotent [_createFts]);
  ///  2. returns immediately if the dedicated `fts_built` flag is already set;
  ///  3. otherwise backfills message content, non-deleted chat titles, and note
  ///     title/text rows in ONE transaction, then sets the flag.
  ///
  /// The flag is dedicated (separate from `hive_cache_purged`) so a failed
  /// backfill leaves it unset and retries on the next sync cycle. This method
  /// MUST be invoked off the first-interactive-render path (the conversation
  /// list already streams from `watchChatList` before this runs — §10.6).
  Future<void> buildFtsIfNeeded() async {
    await _createFts();
    // Note triggers live on the same vtable; install them whenever the notes
    // table exists so live note writes index even before the one-time backfill.
    await _ensureNotesFts(backfill: false);
    final built = await syncMetaDao.getValue(kFtsBuiltKey);
    if (built == '1') return;
    await transaction(() async {
      await customStatement('DELETE FROM chat_fts');
      await customStatement(kBackfillMessages);
      await customStatement(kBackfillTitles);
      await _backfillNotesFtsIfPresent();
      await syncMetaDao.setValue(kFtsBuiltKey, '1');
    });
  }

  /// Backfills note title/text FTS rows when the `notes` table exists; a no-op
  /// otherwise. Used inside the one-time [buildFtsIfNeeded] gate so a v5 install
  /// seeds notes alongside chats in the same transaction.
  Future<void> _backfillNotesFtsIfPresent() async {
    if (!await _hasNotesTable()) return;
    await customStatement(kBackfillNoteTitles);
    await customStatement(kBackfillNoteText);
  }

  /// Probes `sqlite_master` for the `notes` table; the shared early-return guard
  /// for the note FTS helpers ([_ensureNotesFts], [_backfillNotesFtsIfPresent]).
  Future<bool> _hasNotesTable() async {
    final rows = await customSelect(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='notes'",
    ).get();
    return rows.isNotEmpty;
  }
}
