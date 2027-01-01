import 'dart:async';
import 'dart:convert';
import 'dart:math' show min;

import 'package:clock/clock.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../features/notes/utils/note_page_data.dart';
import '../../sync/note_conflict.dart';
import '../../sync/note_sent_texts.dart';
import '../app_database.dart';
import '../mappers/note_mapper.dart';
import '../tables/notes.dart';
import 'outbox_dao.dart';
import 'outbox_sent_creates.dart';
import 'outbox_timed_deferral.dart';
import 'sync_meta_dao.dart';

part 'notes_dao.g.dart';
part 'note_reads.dart';

/// Suffix appended to a conflict-copy note's title (D-11). Kept here as a
/// constant rather than l10n so the PURE merge logic + tests stay
/// localization-free; the UI can re-derive/badge from `isConflictCopy`.
const String kNoteConflictCopySuffix = ' (conflict copy)';

/// Exactly the fields the notes-list UI uses (REQ §10.2 parity): metadata plus
/// a bounded markdown preview. The full `data` blob can be large and is not
/// materialized into Dart for list rows.
class NoteListEntry {
  const NoteListEntry({
    required this.id,
    required this.userId,
    required this.title,
    required this.previewMarkdown,
    required this.createdAt,
    required this.updatedAt,
    required this.isPinned,
    required this.isConflictCopy,
    required this.writeAccess,
  });

  final String id;
  final String userId;
  final String title;
  final String previewMarkdown;

  /// NANOSECONDS.
  final int createdAt;
  final int updatedAt;
  final bool isPinned;
  final bool isConflictCopy;

  /// What the server last said of the right to edit it; null before it did.
  final bool? writeAccess;
}

/// Result of [NotesDao.mergeServerNote]: `mustPush` tells the pull path whether
/// to enqueue a `noteUpdate` (mirrors `ChatMergeWriteResult`).
class NoteMergeWriteResult {
  const NoteMergeWriteResult({required this.kind, required this.mustPush});

  final NoteMergeKind kind;
  final bool mustPush;
}

/// Note row accessor (CDT-RFC-001 Phase 5). Mirrors `ChatsDao` 1:1 minus the
/// message machinery (notes are flat docs).
///
/// NON-NEG 3: every LOCAL mutation writes the row + its outbox op in ONE
/// transaction; the CALLER holds the NOTE lock; the DAO never locks; it uses
/// `attachedDatabase.outboxDao` whose `enqueue` opens no transaction of its own.
@DriftAccessor(tables: [Notes])
class NotesDao extends DatabaseAccessor<AppDatabase>
    with _$NotesDaoMixin, _NoteReads, LastingWatches {
  NotesDao(super.db);

  static const Uuid _uuid = Uuid();
  static const int _listPreviewMaxChars = 1000;
  // A note is visible to the account that created it and to an account the
  // server has confirmed may read it ([kNoteReadAccountsKey]). Nothing else in
  // the database is: a row cached for another account stays hidden.
  static const String _ownerPredicate =
      '''
json_valid(raw_extra)
AND (
  CAST(json_extract(raw_extra, '\$.user_id') AS TEXT) = ?
  OR CAST(json_extract(raw_extra, '\$.user.id') AS TEXT) = ?
  OR (
    json_type(raw_extra, '\$.$kNoteReadAccountsKey') = 'array'
    AND EXISTS (
      SELECT 1
      FROM json_each(raw_extra, '\$.$kNoteReadAccountsKey')
      WHERE CAST(value AS TEXT) = ?
    )
  )
)
''';

  OutboxDao get _outboxDao => attachedDatabase.outboxDao;

  // ---- list / read ----

  /// Note [id] as it is stored, and each time a note changes; null for none.
  /// Not a query's own `watch`: that leaves a timer behind when it is left,
  /// which a widget test does not end with.
  Stream<NoteRow?> watchNote(String id) => lastingWatch(() => _watchNote(id));

  Stream<NoteRow?> _watchNote(String id) => Stream.multi((out) {
    Future<void> read() async {
      try {
        out.add(await getNote(id));
      } catch (error, stackTrace) {
        out.addError(error, stackTrace);
      }
    }

    final changes = attachedDatabase
        .tableUpdates(TableUpdateQuery.onTable(notes))
        .listen((_) => unawaited(read()));
    out.onCancel = changes.cancel;
    unawaited(read());
  });

  /// NARROW projection (REQ §10.2): returns only list fields plus a bounded
  /// markdown preview. WHERE deleted=false, ORDER BY updatedAt DESC, id ASC.
  Stream<List<NoteListEntry>> watchNotes({required String userId}) {
    final query = customSelect(
      '''
SELECT
  id,
  CAST(
    COALESCE(
      json_extract(raw_extra, '\$.user_id'),
      json_extract(raw_extra, '\$.user.id'),
      ''
    ) AS TEXT
  ) AS note_user_id,
  title,
  created_at,
  updated_at,
  is_pinned,
  is_conflict_copy,
  json_extract(raw_extra, '\$.write_access') AS write_access,
  substr(
    CASE
      WHEN json_valid(data) THEN COALESCE(json_extract(data, '\$.content.md'), '')
      ELSE ''
    END,
    1,
    $_listPreviewMaxChars
  ) AS preview_markdown
FROM notes
WHERE deleted = 0
  AND $_ownerPredicate
ORDER BY updated_at DESC, id ASC
''',
      variables: _ownerVariables(userId),
      readsFrom: {notes},
    );
    return query.watch().map(
      (rows) => rows.map(_entryFromListRow).toList(growable: false),
    );
  }

  /// Full-body note search for the notes screen. Unlike [watchNotes], this is
  /// only used after the user enters a query, so returning full rows for the
  /// bounded result set is acceptable and keeps search from being limited to
  /// the list preview.
  Future<List<NoteRow>> searchNotesByQuery(
    String query, {
    required String userId,
    int limit = 250,
  }) async {
    final trimmed = query.trim().toLowerCase();
    if (trimmed.isEmpty || limit <= 0) return const <NoteRow>[];
    final pattern = '%${_escapeLikePattern(trimmed)}%';

    final rows = await customSelect(
      '''
SELECT *
FROM notes
WHERE deleted = 0
  AND $_ownerPredicate
  AND (
    LOWER(title) LIKE ? ESCAPE '\\'
    OR (
      json_valid(data)
      AND LOWER(COALESCE(json_extract(data, '\$.content.md'), '')) LIKE ? ESCAPE '\\'
    )
  )
ORDER BY updated_at DESC, id ASC
LIMIT ?
''',
      variables: [
        ..._ownerVariables(userId),
        Variable.withString(pattern),
        Variable.withString(pattern),
        Variable.withInt(limit),
      ],
      readsFrom: {notes},
    ).get();

    return rows.map((row) => notes.map(row.data)).toList(growable: false);
  }

  /// Full row, one-shot.
  Future<NoteRow?> getNote(String id) {
    return (select(notes)..where((t) => t.id.equals(id))).getSingleOrNull();
  }

  /// Full row, one-shot, restricted to the current authenticated user.
  Future<NoteRow?> getNoteForUser(String id, {required String userId}) async {
    final row = await customSelect(
      '''
SELECT *
FROM notes
WHERE id = ?
  AND deleted = 0
  AND $_ownerPredicate
LIMIT 1
''',
      variables: [Variable.withString(id), ..._ownerVariables(userId)],
      readsFrom: {notes},
    ).getSingleOrNull();
    return row == null ? null : notes.map(row.data);
  }

  /// Resolve a possibly-stale `local:` id to the server id it was remapped to
  /// (or [id] when there is no remap / the target row is absent). Callers take
  /// the note lock on the RESOLVED id — and write/read back with it — so a UI
  /// mutation serializes on the SAME key as concurrent pull/push for the row
  /// (the `*WithOutbox` writers resolve internally too, so a lock taken on the
  /// stale id would otherwise guard a different key than the row it mutates).
  Future<String> resolveNoteRemapTarget(String id) =>
      _resolveLocalRemapTarget(id);

  /// Every note held here, by the date of the server's copy it holds; one whose
  /// delete still waits has none.
  Future<Map<String, int?>> heldNoteDates() async {
    final query = selectOnly(notes)
      ..addColumns([notes.id, notes.serverUpdatedAt, notes.deleted]);
    return {
      for (final row in await query.get())
        row.read(notes.id)!: row.read(notes.deleted)!
            ? null
            : row.read(notes.serverUpdatedAt),
    };
  }

  /// The notes [userId] may see with words written here that the server
  /// refused, unless it is known to let them be edited: then it refused them
  /// for another reason.
  Selectable<String> heldNotes(String userId) => customSelect(
    '''
SELECT id FROM notes
WHERE deleted = 0
  AND (dirty_title OR dirty_data)
  AND $_ownerPredicate
  AND json_extract(raw_extra, '\$.write_access') IS NOT 1
  AND id IN (
    SELECT chat_id FROM outbox_ops
    WHERE kind = '${OutboxKind.noteUpdate.name}'
      AND status = '${OutboxStatus.failed}'
  )
''',
    variables: _ownerVariables(userId),
    readsFrom: {notes, attachedDatabase.outboxOps},
  ).map((row) => row.read<String>('id'));

  /// The server refused an edit of note [id]: whether it may be edited is not
  /// known until the next answer that says so.
  Future<void> forgetWriteAccess(String id) => transaction(() async {
    final row = await getNote(id);
    if (row == null) return;
    final extra = decodeJsonMap(row.rawExtra)..remove('write_access');
    await (update(notes)..where((t) => t.id.equals(id))).write(
      NotesCompanion(rawExtra: Value(jsonEncode(extra))),
    );
  });

  /// Forgets the refused edits of note [id]: the next one sends their words.
  Future<void> forgetRefusedUpdates(String id) =>
      (attachedDatabase.delete(attachedDatabase.outboxOps)..where(
            (t) =>
                t.chatId.equals(id) &
                t.kind.equals(OutboxKind.noteUpdate.name) &
                t.status.equals(OutboxStatus.failed),
          ))
          .go();

  /// The notes held here that [watchNotes] keeps from [userId].
  Future<Set<String>> noteIdsHiddenFrom(String userId) async {
    final rows = await customSelect(
      '''
SELECT id FROM notes
WHERE deleted = 0
  AND id NOT IN (SELECT id FROM notes WHERE $_ownerPredicate)
''',
      variables: _ownerVariables(userId),
      readsFrom: {notes},
    ).get();
    return {for (final row in rows) row.read<String>('id')};
  }

  /// Every non-tombstoned note carrying a SERVER id (`id NOT LIKE 'local:%'`) —
  /// the §7.5 deletion reconcile diff source.
  Future<List<String>> allServerNoteIds() async {
    final query = selectOnly(notes)
      ..addColumns([notes.id])
      ..where(notes.deleted.equals(false) & notes.id.like('local:%').not());
    final rows = await query.get();
    return rows.map((row) => row.read(notes.id)!).toList(growable: false);
  }

  /// Field-LWW pull merge (D-11, non-neg 4) in ONE transaction. Caller holds
  /// the NOTE lock for `serverRaw['id']`.
  ///
  /// Resolution lives in the pure [resolveNoteMerge]; this method performs the
  /// row writes the decision dictates and (on a concurrent data edit) spawns a
  /// conflict-copy note + its `noteCreate` op in the SAME tx — NEVER silently
  /// dropping the local data.
  ///
  /// [readerId] is the account the server answered when it returned
  /// [serverRaw]. The answer is authoritative read evidence for that account,
  /// so the note is recorded as readable by it ([kNoteReadAccountsKey]) and
  /// then appears in its list, search and offline detail even though another
  /// account created it. Evidence already stored for other accounts is kept.
  ///
  /// [readAt] is when [serverRaw] was asked for ([beginServerRead]): a copy from
  /// before the server took the note's delete from here is stored no more.
  Future<NoteMergeWriteResult> mergeServerNote({
    required Map<String, dynamic> serverRaw,
    String? readerId,
    int? readAt,
  }) {
    final serverId = serverRaw['id'] as String;
    final serverUpdatedAt = asNs(serverRaw['updated_at']) ?? 0;
    return transaction(() async {
      final existing = await getNote(serverId);
      if (existing == null && deletedAfterRead(serverId, readAt)) {
        return const NoteMergeWriteResult(
          kind: NoteMergeKind.skipDirtyTombstone,
          mustPush: false,
        );
      }
      final readAccounts = <String>[
        if (existing != null)
          ...noteReadAccounts(decodeJsonMap(existing.rawExtra)),
        if (readerId != null && readerId.isNotEmpty) readerId,
      ];
      final text =
          existing != null &&
              existing.dirtyData &&
              serverUpdatedAt > (existing.serverUpdatedAt ?? serverUpdatedAt)
          ? noteTextThere(existing, serverRaw['data'])
          : NoteTextThere.changed;
      final decision = resolveNoteMerge(
        serverUpdatedAt: serverUpdatedAt,
        local: existing == null
            ? null
            : NoteMergeLocal(
                serverUpdatedAt: existing.serverUpdatedAt,
                deleted: existing.deleted,
                dirtyTitle: existing.dirtyTitle,
                // Nothing is owed where both sides say the same.
                dirtyData: existing.dirtyData && text != NoteTextThere.same,
                dirtyPinned: existing.dirtyPinned,
                textKept: text == NoteTextThere.kept,
              ),
      );

      switch (decision.kind) {
        case NoteMergeKind.skipDirtyTombstone:
        case NoteMergeKind.noRemoteChange:
          // Content rows untouched; only re-assert push below when needed. An
          // access change does not bump `updated_at`, so the projection is
          // refreshed here or a revoked write grant would stay cached.
          if (existing != null && !existing.deleted) {
            await storeNoteAccessProjection(
              serverId,
              writeAccess: serverRaw['write_access'],
              accessGrants: serverRaw['access_grants'],
              readerId: readerId,
            );
          }
          break;

        case NoteMergeKind.fastForward:
          // Plain server write; preserve the local pin mirror if present (pin
          // is reconciled out-of-band, never via this watermark merge). A
          // note seen for the first time has no mirror: it takes the
          // server's pin, or a note pinned elsewhere would arrive unpinned.
          final serverRow = serverToNoteRow(
            serverRaw,
            readAccounts: readAccounts,
          );
          await into(notes).insertOnConflictUpdate(
            serverRow.copyWith(
              isPinned: existing == null
                  ? serverRow.isPinned
                  : Value(existing.isPinned),
              dirtyPinned: existing == null
                  ? const Value.absent()
                  : Value(existing.dirtyPinned),
              isConflictCopy: existing == null
                  ? const Value.absent()
                  : Value(existing.isConflictCopy),
              conflictOf: existing == null
                  ? const Value.absent()
                  : Value(existing.conflictOf),
              conflictFill: existing == null
                  ? const Value.absent()
                  : Value(existing.conflictFill),
            ),
          );
          break;

        case NoteMergeKind.fieldLww:
          await _writeFieldLww(
            existing: existing!,
            serverRaw: serverRaw,
            serverUpdatedAt: serverUpdatedAt,
            decision: decision,
            readAccounts: readAccounts,
            readerId: readerId,
            textKept: text == NoteTextThere.kept,
          );
          break;
      }

      // A draft kept through a revoked write grant stays dirty in its row but
      // is not queued again: replay would be refused. Pulling a restored grant
      // re-asserts it.
      if (decision.mustPush && serverRaw['write_access'] != false) {
        final restored =
            serverRaw['write_access'] == true &&
            existing != null &&
            decodeJsonMap(existing.rawExtra)['write_access'] != true;
        await _enqueueUpdateIfMissing(serverId, restored: restored);
      }
      return NoteMergeWriteResult(
        kind: decision.kind,
        mustPush: decision.mustPush,
      );
    });
  }

  /// Caller is inside [mergeServerNote]'s transaction. Reasserts a pending
  /// noteUpdate atomically with dirty-flag writes when title/data still owe a
  /// push, unless a noteUpdate/noteCreate already covers this note. A refused
  /// noteUpdate does too, or each read would send it again; and so does one
  /// under way. With the right to edit just [restored] neither does: that is
  /// what the one was refused for, and the other may be yet.
  Future<void> _enqueueUpdateIfMissing(
    String noteId, {
    bool restored = false,
  }) async {
    final row = await getNote(noteId);
    if (row == null) return;
    if (!row.dirtyTitle && !row.dirtyData) return;

    final ops =
        await (attachedDatabase.select(attachedDatabase.outboxOps)..where(
              (t) =>
                  t.chatId.equals(noteId) &
                  (t.kind.equals(OutboxKind.noteCreate.name) &
                          t.status.equals(OutboxStatus.failed).not() |
                      t.kind.equals(OutboxKind.noteUpdate.name) &
                          (t.status.equals(OutboxStatus.pending) |
                              Constant(!restored))),
            ))
            .get();
    if (ops.isNotEmpty) return;

    await _outboxDao.enqueue(
      kind: OutboxKind.noteUpdate,
      chatId: noteId,
      payload: noteRowToPatch(row, includeData: row.dirtyData),
    );
  }

  /// Writes the canonical row per [decision] and (when concurrent data edit)
  /// spawns the conflict copy + its noteCreate op. Caller's transaction.
  Future<void> _writeFieldLww({
    required NoteRow existing,
    required Map<String, dynamic> serverRaw,
    required int serverUpdatedAt,
    required NoteMergeDecision decision,
    required List<String> readAccounts,
    required String? readerId,
    required bool textKept,
  }) async {
    final serverRow = serverToNoteRow(serverRaw, readAccounts: readAccounts);
    // Spawn the conflict copy BEFORE overwriting the canonical row's local
    // data, so the LOCAL data is captured intact.
    if (decision.spawnConflictCopy) {
      // An earlier build's edit of a paged note's combined view belongs to no
      // page, and the copy of the edited pages leaves it out: it is kept in
      // a copy of its own.
      final Map<String, dynamic> local = decodeJsonMap(existing.data);
      await _keepCombinedEditBesidePages(existing, local, readerId);
      await keepInConflictCopy(
        existing,
        noteDataForConflictCopy(local),
        beside: noteDataForConflictCopy(decodeJsonMap(serverRow.data.value)),
        accountId: readerId,
      );
      await _outboxDao.letNewCopiesRest(
        existing.id,
        nowEpochSeconds: clock.now().millisecondsSinceEpoch ~/ 1000,
      );
    }

    // Canonical row: title/data each follow the field-LWW decision.
    final mergedUpdatedAt = decision.advanceServerUpdatedAt
        ? serverUpdatedAt
        : existing.updatedAt;
    await (update(notes)..where((t) => t.id.equals(existing.id))).write(
      NotesCompanion(
        title: decision.takeServerTitle
            ? serverRow.title
            : Value(existing.title),
        data: decision.takeServerData
            ? serverRow.data
            : Value(
                textKept
                    ? jsonEncode(
                        noteDataWithEditsOf(
                          decodeJsonMap(existing.data),
                          decodeJsonMap(serverRow.data.value),
                        ),
                      )
                    : existing.data,
              ),
        meta: serverRow.meta,
        // Pin mirror is never touched by the title/data merge (WARNING A).
        updatedAt: Value(mergedUpdatedAt),
        serverUpdatedAt: decision.advanceServerUpdatedAt
            ? Value(serverUpdatedAt)
            : const Value.absent(),
        dirtyTitle: Value(decision.canonicalDirtyTitle),
        dirtyData: Value(decision.canonicalDirtyData),
        // rawExtra refreshes from the server (access_grants etc. round-trip).
        rawExtra: serverRow.rawExtra,
      ),
    );
  }

  /// Keeps [text] of [note], which [beside] takes the place of, in a conflict
  /// copy: in one this note has already, if all that says is in either of
  /// them, else in a new one. So a note written on in has one copy, not one
  /// for each save.
  ///
  /// Only a copy that never left this device is used again. One on the server
  /// is a note like any other: it can have readers of its own, who would get
  /// this note's text, or be deleted there, and the text with it. Runs in the
  /// caller's transaction, or its own.
  Future<void> keepInConflictCopy(
    NoteRow note,
    Map<String, dynamic> text, {
    required Map<String, dynamic> beside,
    String? accountId,
  }) {
    return transaction(() async {
      final copies =
          await (select(notes)
                ..where(
                  (t) =>
                      t.conflictOf.equals(note.id) &
                      t.id.like('local:%') &
                      t.isConflictCopy.equals(true) &
                      t.deleted.equals(false),
                )
                ..orderBy([(t) => OrderingTerm.desc(t.updatedAt)]))
              .get();
      for (final copy in copies) {
        final said = decodeJsonMap(copy.data);
        if (noteDataHasPages(said) ||
            !noteTextHolds(text, said) && !noteTextHolds(beside, said)) {
          continue;
        }
        // Its creation is still to be sent, for the first time: one that was
        // tried may be there already, the answer lost.
        final unsent = switch (await _outboxDao.activeForChat(copy.id)) {
          [final op] =>
            op.kind == OutboxKind.noteCreate.name &&
                op.status == OutboxStatus.pending &&
                op.attempts == 0 &&
                (op.lastError == null || op.lastError == kTimedDeferral) &&
                sentIn(op) == null,
          _ => false,
        };
        if (!unsent) continue;
        await (update(notes)..where((t) => t.id.equals(copy.id))).write(
          NotesCompanion(conflictFill: Value(await _nextConflictFill())),
        );
        return updateNoteWithOutbox(
          copy.id,
          data: Value(jsonEncode(text)),
          // The copy keeps its place in the list.
          localUpdatedAtNs: copy.updatedAt,
          enqueue: true,
        );
      }
      await spawnConflictCopy(note, data: text, accountId: accountId);
    });
  }

  /// The conflict copy of note [noteId] that is left and was filled last on
  /// this device, with its [Notes.conflictFill]; both null without one. The
  /// note may be asked for by the `local:` id it had. `newest` is the last fill
  /// of any copy here, also of one that is gone: a copy filled after this is
  /// higher.
  Future<({String? id, int? fill, int newest})> conflictCopyOf(
    String noteId,
  ) => transaction(() async {
    const kept =
        'SELECT value FROM sync_meta '
        "WHERE \"key\" = '${SyncMetaDao.kConflictFillKey}'";
    final row = await customSelect(
      'SELECT $_newestConflictFill AS newest, ($kept) AS kept, '
      'copy.id, copy.conflict_fill '
      'FROM (SELECT 1) LEFT JOIN ('
      'SELECT id, conflict_fill FROM notes WHERE conflict_of IN '
      '(?1, (SELECT value FROM sync_meta WHERE "key" = ?2)) '
      'AND is_conflict_copy = 1 AND deleted = 0 AND conflict_fill IS NOT NULL '
      'ORDER BY conflict_fill DESC LIMIT 1) AS copy',
      variables: [
        Variable.withString(noteId),
        Variable.withString(SyncMetaDao.noteRemapKey(noteId)),
      ],
      readsFrom: {notes, attachedDatabase.syncMeta},
    ).getSingle();
    final newest = row.read<int>('newest');
    // Copies from before the number was kept: what is told here is not given
    // again once they are deleted.
    if (newest > 0 && row.readNullable<String>('kept') == null) {
      await attachedDatabase.syncMetaDao.setValue(
        SyncMetaDao.kConflictFillKey,
        '$newest',
      );
    }
    return (
      id: row.readNullable<String>('id'),
      fill: row.readNullable<int>('conflict_fill'),
      newest: newest,
    );
  });

  /// Note [id] with its [conflictCopyOf], both of one moment.
  Future<(NoteRow?, ({String? id, int? fill, int newest}))> getNoteWithCopy(
    String id,
  ) => transaction(() async => (await getNote(id), await conflictCopyOf(id)));

  /// Counted on past the copies that are left: the last one filled can be
  /// deleted, and its number is not given again.
  static const _newestConflictFill =
      'MAX(COALESCE((SELECT MAX(conflict_fill) FROM notes), 0), '
      'COALESCE((SELECT CAST(value AS INTEGER) FROM sync_meta '
      "WHERE \"key\" = '${SyncMetaDao.kConflictFillKey}'), 0))";

  Future<int> _nextConflictFill() async {
    final row = await customSelect('SELECT $_newestConflictFill AS newest')
        .getSingle();
    final next = row.read<int>('newest') + 1;
    await attachedDatabase.syncMetaDao.setValue(
      SyncMetaDao.kConflictFillKey,
      '$next',
    );
    return next;
  }

  /// Keeps the local edit of [existing] as a note of its own: a `local:` row
  /// marked as its conflict copy, with a `noteCreate` op. A paged note's copy
  /// holds the text edited here ([noteDataForConflictCopy]) without the
  /// pages, which belong to the original. The copy is the note of [accountId],
  /// the account signed in ([_ownNoteExtra]). Runs in the caller's transaction,
  /// or its own. Returns the copy's id.
  Future<String> spawnConflictCopy(
    NoteRow existing, {
    Map<String, dynamic>? data,
    String? accountId,
  }) {
    return transaction(() async {
      final copyId = 'local:${_uuid.v4()}';
      await into(notes).insert(
        NotesCompanion.insert(
          id: copyId,
          // Local title (+ suffix) preserved on the copy.
          title: existing.title.endsWith(kNoteConflictCopySuffix)
              ? existing.title
              : existing.title + kNoteConflictCopySuffix,
          data: Value(
            jsonEncode(
              data ?? noteDataForConflictCopy(decodeJsonMap(existing.data)),
            ),
          ),
          meta: Value(existing.meta),
          isPinned: const Value(false),
          createdAt: existing.createdAt,
          updatedAt: existing.updatedAt,
          serverUpdatedAt: const Value(null),
          dirtyTitle: const Value(true),
          dirtyData: const Value(true),
          dirtyPinned: const Value(false),
          deleted: const Value(false),
          rawExtra: Value(_ownNoteExtra(existing.rawExtra, accountId)),
          isConflictCopy: const Value(true),
          conflictOf: Value(existing.id),
          conflictFill: Value(await _nextConflictFill()),
        ),
      );
      final copy = await getNote(copyId);
      await _outboxDao.enqueue(
        kind: OutboxKind.noteCreate,
        chatId: copyId,
        contentHash: noteCreateContentHashFromRow(copy!),
      );
      return copyId;
    });
  }

  /// The `rawExtra` of a copy of a note that has [rawExtra], which may be
  /// another account's: who may read or write that one says nothing of the
  /// copy, and [accountId] is its owner. While that isn't known, it stays with
  /// those who see the note.
  static String _ownNoteExtra(String rawExtra, String? accountId) {
    final extra = decodeJsonMap(rawExtra)
      ..remove('write_access')
      ..remove('access_grants')
      ..remove('access_control');
    if (accountId != null && accountId.isNotEmpty) {
      extra
        ..remove('user')
        ..remove(kNoteReadAccountsKey)
        ..['user_id'] = accountId;
    }
    return jsonEncode(extra);
  }

  /// Keeps an edit an earlier build made to the combined view of [note], a
  /// note with several pages, as a conflict copy holding that text, and puts
  /// the combined view back to what the pages hold, in one transaction: the
  /// edit belongs to no page, and a retry must not copy it again. The copy is
  /// [accountId]'s, the account signed in. Returns the note's data as now
  /// stored. Caller holds the note lock.
  Future<Map<String, dynamic>> keepCombinedEditAsCopy(
    NoteRow note, {
    String? accountId,
  }) {
    return transaction(() async {
      final data = decodeJsonMap(note.data);
      final Object? content = data['content'];
      await spawnConflictCopy(
        note,
        data: _combinedEditCopyData(data),
        accountId: accountId,
      );
      final restored = <String, dynamic>{
        ...data,
        'content': noteContentWithMarkdown(
          content is Map ? Map<String, dynamic>.from(content) : null,
          noteCombinedMarkdown(notePagesOf(data)),
        ),
      };
      await (update(notes)..where((t) => t.id.equals(note.id))).write(
        NotesCompanion(data: Value(jsonEncode(restored))),
      );
      return restored;
    });
  }

  /// A copy of its own for the combined view of [note], whose stored data is
  /// [data], where pages were edited beside it: theirs leaves it out.
  Future<void> _keepCombinedEditBesidePages(
    NoteRow note,
    Map<String, dynamic> data,
    String? accountId,
  ) async {
    if (noteDataIsMultiPage(data) &&
        noteDirtyPageIds(data).isNotEmpty &&
        noteCombinedContentEdited(data)) {
      await spawnConflictCopy(
        note,
        data: _combinedEditCopyData(data),
        accountId: accountId,
      );
    }
  }

  /// The data of a conflict copy holding the combined view of [data], a note
  /// with several pages, as an earlier build edited it.
  static Map<String, dynamic> _combinedEditCopyData(Map<String, dynamic> data) {
    final Object? content = data['content'];
    return <String, dynamic>{
      'content': content is Map
          ? Map<String, dynamic>.from(content)
          : noteContentWithMarkdown(null, ''),
    };
  }

  // ---- local-mutation *WithOutbox (row + op in one tx; caller holds lock) ----

  /// Offline/local create: inserts a `local:<uuid>` row dirty(all)=true,
  /// `serverUpdatedAt=null`, enqueues a `noteCreate` op (empty payload;
  /// title+data reconstructed from the row at push). Caller holds the note
  /// lock for `note` (the new id is on `note`).
  Future<void> insertLocalNoteWithCreateOp({required NotesCompanion note}) {
    if (!note.id.present) {
      throw ArgumentError.value(
        note.id,
        'note.id',
        'insertLocalNoteWithCreateOp requires an explicit id',
      );
    }
    final id = note.id.value;
    return transaction(() async {
      await into(notes).insert(
        note.copyWith(
          serverUpdatedAt: const Value(null),
          dirtyTitle: const Value(true),
          dirtyData: const Value(true),
          dirtyPinned: const Value(false),
          deleted: const Value(false),
        ),
      );
      final row = await getNote(id);
      await _outboxDao.enqueue(
        kind: OutboxKind.noteCreate,
        chatId: id,
        contentHash: noteCreateContentHashFromRow(row!),
      );
    });
  }

  /// Local title/data edit: writes the changed columns, sets `dirtyTitle`/
  /// `dirtyData` per which field changed, bumps `updatedAt` to a LOCAL ns stamp
  /// for list ordering (PROVISIONAL — the server overwrites it on push), and
  /// (when [enqueue]) enqueues a `noteUpdate` carrying the PATCH MAP. Caller
  /// holds the note lock.
  Future<void> updateNoteWithOutbox(
    String id, {
    Value<String> title = const Value.absent(),
    Value<String> data = const Value.absent(),
    required int localUpdatedAtNs,
    required bool enqueue,
  }) {
    return transaction(() async {
      final noteId = await _resolveLocalRemapTarget(id);
      final changed = await (update(notes)..where((t) => t.id.equals(noteId)))
          .write(
            NotesCompanion(
              title: title,
              data: data,
              updatedAt: Value(localUpdatedAtNs),
              dirtyTitle: title.present
                  ? const Value(true)
                  : const Value.absent(),
              dirtyData: data.present
                  ? const Value(true)
                  : const Value.absent(),
            ),
          );
      if (changed == 0) return;
      if (enqueue) {
        // Reconstruct the patch from the just-written row so coalescing sees
        // the latest committed state.
        final row = await getNote(noteId);
        if (row == null) return;
        final patch = noteRowToPatch(row, includeData: data.present);
        await _outboxDao.enqueue(
          kind: OutboxKind.noteUpdate,
          chatId: noteId,
          payload: patch,
        );
      }
    });
  }

  /// Local pin toggle: sets `isPinned`, `dirtyPinned=true`, enqueues a
  /// `notePin` op `{desired: bool}`. Does NOT bump `updatedAt` (the server pin
  /// does not bump it, WARNING A). Caller holds the note lock.
  Future<void> pinNoteWithOutbox(String id, {required bool desiredPinned}) {
    return transaction(() async {
      final noteId = await _resolveLocalRemapTarget(id);
      final changed = await (update(notes)..where((t) => t.id.equals(noteId)))
          .write(
            NotesCompanion(
              isPinned: Value(desiredPinned),
              dirtyPinned: const Value(true),
            ),
          );
      if (changed == 0) return;
      await _outboxDao.enqueue(
        kind: OutboxKind.notePin,
        chatId: noteId,
        payload: <String, dynamic>{'desired': desiredPinned},
      );
    });
  }

  /// Records what the server last said about who may edit the note, in
  /// `rawExtra` only: no dirty flag, outbox op or content column changes, so a
  /// draft waiting to sync is untouched. A null argument leaves that key as it
  /// is, because update responses omit the detail-only `write_access`.
  ///
  /// [readerId] is the account the server just answered with this note, which
  /// records it as readable by that account (see [mergeServerNote]).
  Future<void> storeNoteAccessProjection(
    String id, {
    Object? writeAccess,
    Object? accessGrants,
    String? readerId,
  }) async {
    final hasWriteAccess = writeAccess is bool;
    final hasGrants = accessGrants is List;
    final hasReader = readerId != null && readerId.isNotEmpty;
    if (!hasWriteAccess && !hasGrants && !hasReader) return;
    final row = await getNote(id);
    if (row == null) return;
    final extra = decodeJsonMap(row.rawExtra);
    if (hasWriteAccess) extra['write_access'] = writeAccess;
    if (hasGrants) extra['access_grants'] = accessGrants;
    if (hasReader) {
      extra[kNoteReadAccountsKey] = <String>{
        ...noteReadAccounts(extra),
        readerId,
      }.toList();
    }
    final encoded = jsonEncode(extra);
    if (encoded == row.rawExtra) return;
    await (update(notes)..where((t) => t.id.equals(id))).write(
      NotesCompanion(rawExtra: Value(encoded)),
    );
  }

  /// Retires [accountId]'s cached read eligibility after the server refused it
  /// the note (403). Only the evidence changes: the row, a draft in it, and any
  /// queued or refused operation stay, so nothing the user typed is lost and a
  /// restored grant is picked up by the next authoritative read. The creator
  /// keeps the note through the owner predicate.
  Future<void> retireNoteReadEvidence(
    String id, {
    required String accountId,
  }) async {
    final row = await getNote(id);
    if (row == null) return;
    final extra = decodeJsonMap(row.rawExtra);
    final accounts = noteReadAccounts(extra);
    if (!accounts.contains(accountId)) return;
    accounts.remove(accountId);
    if (accounts.isEmpty) {
      extra.remove(kNoteReadAccountsKey);
    } else {
      extra[kNoteReadAccountsKey] = accounts;
    }
    await (update(notes)..where((t) => t.id.equals(id))).write(
      NotesCompanion(rawExtra: Value(jsonEncode(extra))),
    );
  }

  /// The server's notes that [userId] may see here, and whether each is pinned.
  Future<Map<String, bool>> heldPins(String userId) async => {
    for (final row in await customSelect(
      '''
SELECT id, is_pinned FROM notes
WHERE deleted = 0
  AND id NOT LIKE 'local:%'
  AND $_ownerPredicate
''',
      variables: _ownerVariables(userId),
      readsFrom: {notes},
    ).get())
      row.read<String>('id'): row.read<bool>('is_pinned'),
  };

  /// The server's list, read at [readAt], has note [id] pinned or not. Pinning moves
  /// no date, so nothing else tells of a pin set elsewhere. One pressed here and
  /// still to be sent stays, and so does one sent since the list was asked for.
  /// Caller holds the note lock.
  Future<void> storeListedPin(
    String id, {
    required bool isPinned,
    required int readAt,
  }) async {
    if (pinnedAfterRead(id, readAt)) return;
    await (update(notes)..where(
          (t) =>
              t.id.equals(id) &
              t.deleted.equals(false) &
              t.dirtyPinned.equals(false) &
              t.isPinned.equals(!isPinned),
        ))
        .write(NotesCompanion(isPinned: Value(isPinned)));
  }

  /// Server-confirmed pin mirror write: stores the current per-user pin state
  /// without enqueuing an outbox op or touching title/data watermarks.
  Future<void> storeNotePinMirror(String id, {required bool isPinned}) async {
    final noteId = await _resolveLocalRemapTarget(id);
    notePinnedHere(noteId);
    await (update(notes)..where((t) => t.id.equals(noteId))).write(
      NotesCompanion(
        isPinned: Value(isPinned),
        dirtyPinned: const Value(false),
      ),
    );
  }

  /// Local delete: tombstones the note (`deleted=true`) and enqueues a
  /// `noteDelete` op. Rows are normally NOT hard-deleted here (tombstone
  /// discipline); the drainer purges on confirm. The exception is a pure-local
  /// create/delete pair that coalesces to no outbox survivor. Caller holds the
  /// note lock.
  ///
  /// [askedBy] is the account that asked for it, which a refusal is told to.
  Future<void> tombstoneWithOutbox(String id, {String? askedBy}) {
    return transaction(() async {
      final noteId = await _resolveLocalRemapTarget(id);
      final changed = await (update(notes)..where((t) => t.id.equals(noteId)))
          .write(
            const NotesCompanion(
              deleted: Value(true),
              dirtyTitle: Value(false),
              dirtyData: Value(false),
              dirtyPinned: Value(false),
            ),
          );
      if (changed == 0) return;
      final deleteSeq = await _outboxDao.enqueue(
        kind: OutboxKind.noteDelete,
        chatId: noteId,
        payload: {kNoteDeleteAskedByKey: ?askedBy},
      );
      if (deleteSeq == -1) {
        // noteCreate + noteDelete coalesced away: the note never reached the
        // server, so no tombstone should remain for reconcile/drain to find.
        await (delete(notes)..where((t) => t.id.equals(noteId))).go();
      }
    });
  }

  /// Pure-local drop of a `local:` note whose create never reached the server:
  /// delete the row + every pending outbox op for it, NO `noteDelete` op.
  /// Caller holds the note lock.
  Future<void> dropLocalNote(String localId) {
    return transaction(() async {
      await attachedDatabase.syncMetaDao.deleteNoteRemapTarget(localId);
      await _outboxDao.purgeFor([localId], OutboxKind.noteDelete);
      await (delete(notes)..where((t) => t.id.equals(localId))).go();
    });
  }

  /// Notes that went from here because they were deleted elsewhere, with every
  /// id they had, the oldest first: what a recording finished after that
  /// belongs to ([copyForRecording]). In memory only, and a note deleted here is
  /// never one of them.
  final _goneElsewhere = <({NoteRow row, Set<String> ids})>[];

  static const int goneElsewhereKept = 20;

  final _wentElsewhere = StreamController<Set<String>>.broadcast();

  /// The ids of each note that goes from here because it was deleted elsewhere,
  /// as it goes ([letGoneNoteGo]): an editor may still show it.
  Stream<Set<String>> get wentElsewhere => _wentElsewhere.stream;

  /// §7.5 reconcile purge of a CONFIRMED server-side delete: hard-delete the
  /// row + drop every pending outbox op for it. Caller holds the note lock.
  Future<void> purgeReconciledNote(String id) {
    _goneElsewhere.removeWhere((gone) => gone.ids.contains(id));
    return transaction(() async {
      await attachedDatabase.syncMetaDao.deleteNoteRemapTarget(id);
      await attachedDatabase.syncMetaDao.deleteNoteRemapTargetsForServer(id);
      await _outboxDao.purgeFor([id], OutboxKind.noteDelete);
      await (delete(notes)..where((t) => t.id.equals(id))).go();
    });
  }

  /// The note is gone from the server. A text written here that never got there
  /// stays as a conflict copy, as where it meets another text, and so does the
  /// note a recording still waits for ([recordingWaits]); the rest goes
  /// ([purgeReconciledNote]). One deleted here goes whole. Recordings that wait
  /// for the note are the copy's from then on ([noteOfRecording]). The copy is
  /// [accountId]'s, the account signed in. Caller holds the note lock.
  Future<void> letGoneNoteGo(
    String id, {
    String? accountId,
    bool recordingWaits = false,
  }) async {
    Set<String>? went;
    final gone = await transaction(() async {
      final row = await getNote(id);
      if (row == null || row.deleted) {
        await purgeReconciledNote(id);
        return null;
      }
      final ids = {
        id,
        ...await attachedDatabase.syncMetaDao.noteIdsRemappedTo(id),
      };
      went = ids;
      if (!(row.dirtyData || recordingWaits)) {
        await purgeReconciledNote(id);
        return (row: row, ids: ids);
      }
      final data = decodeJsonMap(row.data);
      await _keepCombinedEditBesidePages(row, data, accountId);
      final copy = await spawnConflictCopy(row, accountId: accountId);
      await purgeReconciledNote(id);
      await _setCopy(ids, copy);
      return null;
    });
    if (gone != null) {
      _goneElsewhere.add(gone);
      if (_goneElsewhere.length > goneElsewhereKept) _goneElsewhere.removeAt(0);
    }
    if (went case final ids?) _wentElsewhere.add(ids);
  }

  Future<void> _setCopy(Set<String> goneIds, String copy) async {
    for (final gone in goneIds) {
      await attachedDatabase.syncMetaDao.setValue(
        SyncMetaDao.noteCopyKey(gone),
        copy,
      );
    }
  }

  /// The copy a recording made in note [id] belongs to once that was deleted
  /// elsewhere: the one that is left of it, or one made now of what it was
  /// ([_goneElsewhere]). Null when nothing says that it was deleted elsewhere:
  /// one deleted here stays deleted. Caller holds the note lock, and has seen
  /// that the note isn't here.
  Future<String?> copyForRecording(String id, {String? accountId}) async {
    final last = await noteOfRecording(id);
    final row = await getNote(last);
    if (row != null) return row.deleted ? null : last;
    final gone = _goneElsewhere
        .where((gone) => gone.ids.contains(last))
        .firstOrNull;
    if (gone == null) return null;
    final copy = await transaction(() async {
      final copy = await spawnConflictCopy(gone.row, accountId: accountId);
      await _setCopy(gone.ids, copy);
      return copy;
    });
    _goneElsewhere.remove(gone);
    return copy;
  }

  /// The note a recording made in note [id] goes to: that one, by the id it has
  /// now, or the copy that is left of it ([letGoneNoteGo]), or of that copy.
  Future<String> noteOfRecording(String id) => transaction(() async {
    final passed = <String>{};
    var noteId = await _resolveLocalRemapTarget(id);
    while (passed.add(noteId) && await getNote(noteId) == null) {
      final copy = await attachedDatabase.syncMetaDao.getValue(
        SyncMetaDao.noteCopyKey(noteId),
      );
      if (copy == null) break;
      noteId = await _resolveLocalRemapTarget(copy);
    }
    return noteId;
  });

  /// What is left here of note [id], which was deleted elsewhere: the copy that
  /// holds what was written here and never got there. Null while the note is
  /// here, or when nothing is left.
  Future<NoteRow?> copyLeftOf(String id) => transaction(() async {
    if (await getNote(await _resolveLocalRemapTarget(id)) != null) return null;
    final row = await getNote(await noteOfRecording(id));
    return row == null || row.deleted ? null : row;
  });

  /// The server refused to delete the note, or the user gave up words it never
  /// got: what this device holds of it goes
  /// all the same, and the next pull looks back far enough to bring it as the
  /// server has it, if the account may still read it. A conflict copy stays as
  /// it was till then: it is the account's own note, and that it is a copy, only
  /// its row tells. Returns the row it was. Caller holds the note lock.
  Future<NoteRow?> dropRefusedDelete(String id) {
    return transaction(() async {
      final row = await getNote(id);
      if (row != null && row.isConflictCopy) {
        await _outboxDao.purgeFor([id], OutboxKind.noteDelete);
        // Put in anew: the search index dropped it as it was deleted.
        await (delete(notes)..where((t) => t.id.equals(id))).go();
        await into(notes).insert(
          row.copyWith(
            deleted: false,
            dirtyTitle: false,
            dirtyData: false,
            dirtyPinned: false,
            // Older than the server's, so that the pull takes that one, but
            // still a base: what is written here before is kept.
            serverUpdatedAt: Value(
              row.serverUpdatedAt == null ? null : row.serverUpdatedAt! - 1,
            ),
          ),
        );
      } else {
        await purgeReconciledNote(id);
      }
      final meta = attachedDatabase.syncMetaDao;
      // Always back, if by one only: a pull under way tells by that.
      final now = await meta.getNotesPullWatermark();
      await meta.setNotesPullWatermark(min(row?.serverUpdatedAt ?? 0, now) - 1);
      return row;
    });
  }

  /// Of what [row] holds unsent, only its title, if [title], and its text, if
  /// [text], as [data] has it, are still to be sent. The rest is the server's
  /// again as the next pull brings it; the note stays till then, as it is here,
  /// or titled [shownTitle]. Caller holds the note lock.
  Future<void> keepUnsentOnly(
    NoteRow row, {
    required bool title,
    required bool text,
    required Map<String, dynamic> data,
    String? shownTitle,
  }) => transaction(() async {
    final there = row.serverUpdatedAt;
    if (!title && !text) {
      await _outboxDao.purgeNoteUpdates(row.id);
    }
    await (update(notes)..where((t) => t.id.equals(row.id))).write(
      NotesCompanion(
        title: Value.absentIfNull(shownTitle),
        dirtyTitle: Value(title),
        dirtyData: Value(text),
        data: Value(jsonEncode(data)),
        serverUpdatedAt: Value(there == null ? null : there - 1),
      ),
    );
    final meta = attachedDatabase.syncMetaDao;
    final now = await meta.getNotesPullWatermark();
    await meta.setNotesPullWatermark(min(there ?? 0, now) - 1);
  });

  // ---- helpers ----

  Future<String> _resolveLocalRemapTarget(String id) async {
    if (!id.startsWith('local:')) return id;
    final target = await attachedDatabase.syncMetaDao.getNoteRemapTarget(id);
    if (target == null || target.isEmpty) return id;
    final row = await getNote(target);
    return row == null ? id : target;
  }

  NoteListEntry _entryFromListRow(QueryRow row) {
    return NoteListEntry(
      id: row.read<String>('id'),
      userId: row.read<String>('note_user_id'),
      title: row.read<String>('title'),
      previewMarkdown: row.read<String>('preview_markdown'),
      createdAt: row.read<int>('created_at'),
      updatedAt: row.read<int>('updated_at'),
      isPinned: row.read<int>('is_pinned') != 0,
      isConflictCopy: row.read<int>('is_conflict_copy') != 0,
      writeAccess: row.read<bool?>('write_access'),
    );
  }

  String _escapeLikePattern(String value) {
    return value
        .replaceAll(r'\', r'\\')
        .replaceAll('%', r'\%')
        .replaceAll('_', r'\_');
  }

  List<Variable<String>> _ownerVariables(String userId) {
    return [
      Variable.withString(userId),
      Variable.withString(userId),
      Variable.withString(userId),
    ];
  }
}

/// Decodes an outbox `noteUpdate` patch payload (used by the push handler /
/// coalescer). Tolerant of corrupt JSON.
Map<String, dynamic> decodeNotePatch(String raw) => decodeJsonMap(raw);
