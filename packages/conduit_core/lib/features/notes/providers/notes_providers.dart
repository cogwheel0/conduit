import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:riverpod/riverpod.dart' show StreamProvider;
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:uuid/uuid.dart';

import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/sign_in_failure.dart' show isOpenWebUiError;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/notes_dao.dart';
import 'package:conduit_core/database/daos/outbox_timed_deferral.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart'
    show tailscaleRefusalIn;
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/held_for_account.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/host_ports.dart'
    show appLifecycleProvider;
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/note_conflict.dart' show NoteMergeKind;
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/recency_sections.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';

part 'notes_providers.g.dart';

List<Note> _sortNotes(Iterable<Note> notes) {
  final sorted = notes.toList(growable: true);
  sorted.sort((a, b) {
    final updatedCompare = b.updatedAt.compareTo(a.updatedAt);
    if (updatedCompare != 0) {
      return updatedCompare;
    }

    final createdCompare = b.createdAt.compareTo(a.createdAt);
    if (createdCompare != 0) {
      return createdCompare;
    }

    return a.id.compareTo(b.id);
  });
  return List<Note>.unmodifiable(sorted);
}

Note _noteFromRow(NoteRow row) => Note.fromJson(noteRowToServer(row));

/// Reads a note straight from the local Drift row, with no server fetch.
///
/// Use this after a sync ([SyncEngine.requestPull]) when you need the
/// reconciled local state and must NOT let a stale/behind server copy clobber
/// not-yet-pushed local content (e.g. the note editor's pull-to-refresh).
/// Returns null when the row is missing or tombstoned.
Future<Note?> readLocalNote(AppDatabase db, String id, {String? userId}) async {
  final row = userId == null || userId.isEmpty
      ? await db.notesDao.getNote(id)
      : await db.notesDao.getNoteForUser(id, userId: userId);
  if (row == null || row.deleted) return null;
  return _noteFromRow(row);
}

Note _noteFromListEntry(NoteListEntry entry) {
  final meta = entry.previewMarkdown.isEmpty
      ? null
      : <String, dynamic>{
          kNoteListPreviewMarkdownMetaKey: entry.previewMarkdown,
        };
  return Note(
    id: entry.id,
    userId: entry.userId,
    title: entry.title,
    meta: meta,
    createdAt: entry.createdAt,
    updatedAt: entry.updatedAt,
    isPinned: entry.isPinned,
    writeAccess: entry.writeAccess,
  );
}

/// What became of [raw] here; null where it could not be stored.
/// Under the note's lock: a send of it that is under way goes by the row as it was.
/// [readerId] is asked once the lock is there.
Future<NoteMergeKind?> _persistServerNoteRow(
  AppDatabase db,
  NoteLocks locks,
  Map<String, dynamic> raw, {
  required String noteId,
  required String? Function() readerId,
  int? readAt,
}) async {
  try {
    final merged = await locks.runExclusive(
      noteId,
      () => db.notesDao.mergeServerNote(
        serverRaw: raw,
        readerId: readerId(),
        readAt: readAt,
      ),
    );
    return merged.kind;
  } catch (error, stackTrace) {
    DebugLogger.error(
      'row-upsert-failed',
      scope: 'notes',
      error: error,
      stackTrace: stackTrace,
      data: {'id': noteId},
    );
    return null;
  }
}

bool _canUseCachedNoteAfterDetailError(Object error) {
  if (error is! DioException) return false;
  if (error.type == DioExceptionType.cancel) return false;

  final statusCode = error.response?.statusCode;
  if (statusCode != null) {
    return statusCode >= 500 ||
        // A proxy's, while the server behind it is stopped.
        statusCode == 404 && !isOpenWebUiError(error.response);
  }

  return error.type != DioExceptionType.badResponse;
}

/// Whether [error], from reading a note, says only that its server was not
/// reached: nobody knows then whether the note is there.
bool noteServerNotReached(Object error) {
  if (error is! DioException || error.type == DioExceptionType.cancel) {
    return false;
  }
  final status = error.response?.statusCode;
  return status == null
      ? error.type != DioExceptionType.badResponse
      // A proxy's word, while the server behind it is stopped.
      : (status == 404 || status >= 500) && !isOpenWebUiError(error.response);
}

/// Note [id] as this device has it, all of its text, for the account [userId]
/// that may read it; null for none.
Future<Note?> noteStoredHere(
  AppDatabase? db,
  String id, {
  required String? userId,
}) async {
  if (db == null || userId == null || userId.isEmpty) return null;
  final now = await db.notesDao.resolveNoteRemapTarget(id);
  final row = await db.notesDao.getNoteForUser(now, userId: userId);
  return row == null ? null : _noteFromRow(row);
}

/// Whether note [id] was deleted on this device, which its server may not know
/// yet.
Future<bool> noteDeletedHere(AppDatabase? db, String id) async =>
    (await db?.notesDao.getNote(id))?.deleted ?? false;

/// A 403 on the note detail is the server withdrawing this account's read
/// access, not a missing note, so the cached read eligibility is retired. The
/// row, any draft in it and any refused operation stay. A refusal that reached
/// a replaced session says nothing about the account that asked, so it is
/// ignored.
Future<void> _retireRefusedRead(
  Ref ref,
  Object error, {
  required AppDatabase? db,
  required ApiService api,
  required String noteId,
  required String? userId,
  required Object authEpoch,
}) async {
  if (db == null || userId == null || userId.isEmpty) return;
  if (error is! DioException || error.response?.statusCode != 403) return;
  if (!ref.mounted ||
      !_isCurrentNoteSession(ref, api: api, db: db) ||
      !identical(ref.read(openWebUiAuthSessionEpochProvider), authEpoch) ||
      ref.read(currentUserProvider2)?.id != userId) {
    return;
  }
  await ref.read(noteLocksProvider).runExclusive(noteId, () async {
    if (!ref.mounted ||
        !identical(ref.read(openWebUiAuthSessionEpochProvider), authEpoch)) {
      return;
    }
    // Nor may it be written in: words stored here that it will never get are
    // offered back then ([noteRowHoldsUnsentDraft]).
    await db.notesDao.storeNoteAccessProjection(noteId, writeAccess: false);
    await db.notesDao.retireNoteReadEvidence(noteId, accountId: userId);
  });
}

bool _isCurrentDatabase(Ref ref, AppDatabase? db) {
  final currentDb = ref.read(appDatabaseProvider);
  return db == null ? currentDb == null : identical(currentDb, db);
}

bool _isCurrentNoteSession(
  Ref ref, {
  required Object? api,
  required AppDatabase? db,
}) {
  return identical(ref.read(apiServiceProvider), api) &&
      _isCurrentDatabase(ref, db);
}

// ---- durable note mutations (CDT-RFC-001 §7 write path) -------------------
//
// When a Drift database is active, note mutations write the row AND the outbox
// op in ONE transaction via the `*WithOutbox` DAO methods under
// `noteLocks.runExclusive(id)`, then kick the drainer so an online edit pushes
// immediately. Offline, the op waits durably in the outbox so the edit is never
// lost — the UI updates from the reactive `watchNotes` stream regardless. These
// mirror the chat durable-send write path (`durableSend`) and take a loosely
// typed `ref` so both the keep-alive providers (`Ref`) and the note editor
// (`WidgetRef`) can drive them. Callers without a database keep the legacy
// API-first path (reviewer mode / no active server).

/// The session a durable note mutation runs under: its API, the auth snapshot
/// that pins each of its requests to that account, the database, the auth
/// epoch and the account id.
///
/// A mutation awaits (remap lookup, permission read, note lock) before it
/// writes, and the provider scope can rebuild for another account in between
/// while the same [ApiService] and database stay alive. Capture the owner
/// synchronously, before the mutation's first await, send every request with
/// [authSnapshot], and check [isCurrent] after each await and again inside the
/// note lock, immediately before the write.
final class NoteMutationOwner {
  const NoteMutationOwner({
    required this.api,
    required this.authSnapshot,
    required this.db,
    required this.authEpoch,
    required this.accountId,
  });

  /// Captures the active session. [ref] is a `Ref`, `WidgetRef` or
  /// `ProviderContainer`.
  factory NoteMutationOwner.capture(dynamic ref) {
    final ApiService? api = ref.read(apiServiceProvider) as ApiService?;
    return NoteMutationOwner(
      api: api,
      authSnapshot: api?.captureAuthSnapshot(),
      db: ref.read(appDatabaseProvider) as AppDatabase?,
      authEpoch: ref.read(openWebUiAuthSessionEpochProvider) as Object,
      accountId: ref.read(currentUserProvider2)?.id as String?,
    );
  }

  final ApiService? api;
  final ApiAuthSnapshot? authSnapshot;
  final AppDatabase? db;
  final Object authEpoch;
  final String? accountId;

  /// Whether this is still the active session, account included.
  bool isCurrent(dynamic ref) {
    if (!(ref.read(isAuthenticatedProvider2) as bool)) return false;
    return identical(ref.read(apiServiceProvider), api) &&
        identical(ref.read(openWebUiAuthSessionEpochProvider), authEpoch) &&
        identical(ref.read(appDatabaseProvider), db) &&
        (ref.read(currentUserProvider2)?.id as String?) == accountId;
  }
}

/// PROVISIONAL local nanosecond stamp for list ordering; the server overwrites
/// `updated_at` on push (see [NotesDao.updateNoteWithOutbox]).
int _localNoteNowNs() => DateTime.now().microsecondsSinceEpoch * 1000;

/// Sends what waits for its note to rest: the editor is left. [ref] as above.
Future<void> sendRestingNotes(dynamic ref) async {
  try {
    await (ref.read(syncEngineProvider.notifier) as SyncEngine)
        .sendRestingNotes();
  } catch (error) {
    // It goes when its time comes.
    DebugLogger.warning(
      'send-resting-failed',
      scope: 'notes',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
}

/// [row] is opened: a conflict copy that waits with its note is sent now, as
/// it is a note of its own to whoever writes in it. [ref] as above.
void sendOpenedCopy(dynamic ref, NoteRow row) {
  if (row.isConflictCopy && row.id.startsWith('local:')) {
    unawaited(sendRestingNotes(ref));
  }
}

/// Fire-and-forget drainer kick; failures are non-fatal (the op stays queued).
/// With [rests] the note's update waits for its time.
Future<void> _drainNotes(dynamic ref, {bool rests = false}) async {
  try {
    final engine = ref.read(syncEngineProvider.notifier) as SyncEngine;
    await (rests ? engine.drainOutbox() : engine.drainNow());
  } catch (error) {
    DebugLogger.warning(
      'drain-failed',
      scope: 'notes',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
}

/// Reads the just-written note back, THEN kicks the drainer. The write already
/// committed under the note lock, so reading first returns it deterministically
/// and cannot race the push+remap the drain may trigger (which deletes the
/// `local:` row). The drainer is still fire-and-forget so the UI never blocks on
/// the network. (Resolving the remap target is a no-op here since no remap can
/// have happened yet, but is kept for callers that pass a pre-existing id.)
Future<Note?> _readBackThenDrainNote(
  dynamic ref,
  AppDatabase db,
  String id,
) async {
  final resolvedId = await db.notesDao.resolveNoteRemapTarget(id);
  final row = await db.notesDao.getNote(resolvedId);
  unawaited(_drainNotes(ref));
  return row == null ? null : _noteFromRow(row);
}

/// Throws [NoteWriteDeniedException] unless the stored note may be edited by
/// the signed-in account. Runs under the note lock, immediately before the
/// write, so a pull cannot change the answer in between. A missing row passes:
/// the writers already treat that as a deleted note, which is a different
/// outcome from a refusal.
void requireNoteWriteAccess(
  NoteRow? row, {
  required String noteId,
  required String? accountId,
}) {
  if (row == null) return;
  switch (noteRowWriteAccess(row, accountId: accountId)) {
    case NoteWriteAccess.allowed:
      return;
    case NoteWriteAccess.denied:
      throw NoteWriteDeniedException(noteId);
    case NoteWriteAccess.unknown:
      throw NoteWriteDeniedException(noteId, unverified: true);
  }
}

/// Reads the authoritative note detail for a stored note whose access is not
/// known yet, so the write that follows is judged on what the server says
/// rather than on a guess from the creator id. Offline, or on any failure, the
/// note stays unknown and the write is refused as unverified.
///
/// The read is sent with [owner]'s auth snapshot, so it is cancelled rather
/// than made as an account the user has since switched to, and the answer is
/// stored only if [owner] is still current once the note lock is held.
Future<void> _refreshUnknownNoteAccess(
  dynamic ref,
  AppDatabase db,
  String noteId,
  NoteMutationOwner owner,
) async {
  final api = owner.api;
  final accountId = owner.accountId;
  if (api == null || !owner.isCurrent(ref)) return;
  final row = await db.notesDao.getNote(noteId);
  if (row == null ||
      noteRowWriteAccess(row, accountId: accountId) !=
          NoteWriteAccess.unknown ||
      !owner.isCurrent(ref)) {
    return;
  }
  Object? writeAccess;
  Object? accessGrants;
  var refused = false;
  try {
    final detail = await api.getNoteRaw(
      noteId,
      authSnapshot: owner.authSnapshot,
    );
    if (detail == null) return;
    writeAccess = detail['write_access'];
    accessGrants = detail['access_grants'];
  } on SyncTerminalException catch (error) {
    // 403 on the detail read is a revoked grant; 401 is an expired session,
    // which says nothing about this note.
    if (error.statusCode != 403) return;
    writeAccess = false;
    refused = true;
  } catch (_) {
    return;
  }
  await (ref.read(noteLocksProvider) as NoteLocks).runExclusive(
    noteId,
    () async {
      // The answer belongs to the account that asked.
      if (!owner.isCurrent(ref)) return;
      await db.notesDao.storeNoteAccessProjection(
        noteId,
        writeAccess: writeAccess,
        accessGrants: accessGrants,
        readerId: refused ? null : accountId,
      );
      if (refused && accountId != null && accountId.isNotEmpty) {
        await db.notesDao.retireNoteReadEvidence(noteId, accountId: accountId);
      }
    },
  );
}

/// Durable note title/data edit. Returns the note as this write left it, or
/// `null` if the row no longer exists (e.g. concurrently deleted) or
/// the session changed before the write, in which case nothing was written.
///
/// Throws [NoteWriteDeniedException] when the account may not edit the note;
/// the row and any draft already in it are left as they were.
///
/// [seen] is what an open editor shows of the note: a text stored since is
/// kept in a conflict copy, and a new title stays unless the editor's was
/// changed too. What an open editor saves is stored at once and sent when
/// the note has rested ([SyncEngine.sendRestingNotes]), but for an app that is
/// not on screen.
///
/// [onCopy] is told the note's conflict copy as of this write: one a sync makes
/// right after it can hold the very text written here.
///
/// [owner] is the session the caller opened the note under; without one the
/// session active at the call is used. Either way it is held for the whole
/// mutation, so a replacement account never supplies the permission read or
/// receives the write.
Future<Note?> durableUpdateNote(
  dynamic ref,
  AppDatabase db, {
  required String id,
  String? title,
  Map<String, dynamic>? data,
  Map<String, dynamic> Function(Map<String, dynamic> existing)? dataFrom,
  String? pageId,
  NoteSeen? seen,
  void Function(({String? id, int? fill, int newest}) copy)? onCopy,
  NoteMutationOwner? owner,
}) async {
  final session = owner ?? NoteMutationOwner.capture(ref);
  // Resolve a stale `local:` id to the server id BEFORE locking so the lock,
  // write, and read-back all key on the row the DAO actually mutates.
  final resolvedId = await db.notesDao.resolveNoteRemapTarget(id);
  if (!session.isCurrent(ref)) return null;
  await _refreshUnknownNoteAccess(ref, db, resolvedId, session);
  if (!session.isCurrent(ref)) return null;

  // Asked as the edit is stored, not before: the app can leave the screen
  // while the save waits for the note, and has then sent what rested.
  bool onScreen() =>
      switch ((ref.read(appLifecycleProvider) as AppLifecyclePort).current) {
        AppLifecyclePhase.hidden ||
        AppLifecyclePhase.paused ||
        AppLifecyclePhase.detached => false,
        _ => true,
      };
  var rests = false;
  final noteLocks = ref.read(noteLocksProvider);
  NoteRow? written;
  // Read, compared and written in one transaction: a conflict copy is also
  // written under the lock of its original, not its own, and a text that is
  // replaced is kept or the write fails as a whole.
  Future<void> write() => db.transaction(() async {
    if (!session.isCurrent(ref)) return;
    requireNoteWriteAccess(
      await db.notesDao.getNote(resolvedId),
      noteId: resolvedId,
      accountId: session.accountId,
    );
    // Merge a partial `data` patch onto the existing note data so an update that
    // only carries `content` doesn't silently drop `versions`/`files` (the patch
    // becomes the note's whole data, locally and on the next server push). The
    // patch's sub-objects (content, and files when provided) override; everything
    // else (versions, etc.) is preserved. The read+merge runs INSIDE the lock so
    // a concurrent pull/merge (which takes the same note lock) can't change the
    // row between the read and the write and invalidate the merge baseline.
    // Editors name the title and the text with every save: what is stored
    // already is no edit, and must not go over a change made elsewhere.
    final existingRow = await db.notesDao.getNote(resolvedId);
    Map<String, dynamic>? mergedData;
    ({Map<String, dynamic> text, Map<String, dynamic> beside})? kept;
    if (data != null || dataFrom != null) {
      final existing = existingRow == null
          ? const <String, dynamic>{}
          : decodeNoteData(existingRow.data);
      // [dataFrom] reads the row as it is now, inside the lock, so a change
      // made since the caller last looked (a recording attached meanwhile)
      // is part of what the patch is built from. On a paged note (Open WebUI
      // 0.12.5+) the content goes to page [pageId], or the only page; a note
      // with several pages refuses content that names none.
      final patch = <String, dynamic>{...?data, ...?dataFrom?.call(existing)};
      if (patch.isNotEmpty) {
        mergedData = applyNoteContentEdit(existing, patch, pageId: pageId);
      }
      // A sync put another text under the open editor: it is kept, as the
      // editor's takes its place.
      if (mergedData != null && existingRow != null && seen != null) {
        final page = notePageIdIn(existing, pageId);
        final stored = notePageMarkdown(existing, page);
        if (seen.isNews(stored) &&
            stored != notePageMarkdown(mergedData, page)) {
          Map<String, dynamic> textOf(Map<String, dynamic> data) =>
              noteDataIsMultiPage(data)
              ? {'content': notePageContent(data, page)}
              : noteDataForConflictCopy(data);
          kept = (text: textOf(existing), beside: textOf(mergedData));
        }
      }
    }

    // The awaits above can span an account switch: look once more, with no
    // await between this check and the write.
    if (!session.isCurrent(ref)) return;
    rests = seen != null && onScreen();
    written = existingRow;
    Future<void> tellCopy() async =>
        onCopy?.call(await db.notesDao.conflictCopyOf(resolvedId));
    final renamed =
        title != null && title != existingRow?.title && title != seen?.title;
    if (!renamed && mergedData == null) return tellCopy();
    if (kept case (:final text, :final beside)?) {
      await db.notesDao.keepInConflictCopy(
        existingRow!,
        text,
        beside: beside,
        accountId: session.accountId,
      );
    }
    await db.notesDao.updateNoteWithOutbox(
      resolvedId,
      title: renamed ? Value(title) : const Value<String>.absent(),
      data: mergedData == null
          ? const Value<String>.absent()
          : Value(jsonEncode(mergedData)),
      localUpdatedAtNs: _localNoteNowNs(),
      enqueue: true,
    );
    final now = (ref.read(syncClockProvider) as SyncClock).nowEpochSeconds();
    if (rests) {
      await db.outboxDao.letNoteRest(resolvedId, nowEpochSeconds: now);
    } else if (seen != null) {
      await db.outboxDao.endNoteRests(nowEpochSeconds: now);
    }
    written = await db.notesDao.getNote(resolvedId);
    await tellCopy();
  });
  await noteLocks.runExclusive(resolvedId, write);
  final row = written;
  if (row == null) return null;
  unawaited(_drainNotes(ref, rests: rests));
  return _noteFromRow(row);
}

/// Durable pin toggle. Returns the stored note (from the just-written row) or
/// `null` if the row no longer exists or the session changed before the write.
/// A pin is the account's own preference, so it is not gated on write access,
/// but it is still written only for the account that asked.
Future<Note?> durablePinNote(
  dynamic ref,
  AppDatabase db, {
  required String id,
  required bool desiredPinned,
}) async {
  final session = NoteMutationOwner.capture(ref);
  final resolvedId = await db.notesDao.resolveNoteRemapTarget(id);
  if (!session.isCurrent(ref)) return null;
  final noteLocks = ref.read(noteLocksProvider);
  var written = false;
  await noteLocks.runExclusive(resolvedId, () async {
    if (!session.isCurrent(ref)) return;
    written = true;
    await db.notesDao.pinNoteWithOutbox(
      resolvedId,
      desiredPinned: desiredPinned,
    );
  });
  if (!written) return null;
  return _readBackThenDrainNote(ref, db, resolvedId);
}

/// Durable delete (tombstone + `noteDelete` op). The endpoint accepts the
/// owner, an admin or a write recipient, so it asks the same question as an
/// edit; a read-only note is never tombstoned locally. Returns false, with the
/// row untouched, when the session changed before the tombstone was written.
Future<bool> durableDeleteNote(
  dynamic ref,
  AppDatabase db, {
  required String id,
  NoteMutationOwner? owner,
}) async {
  final session = owner ?? NoteMutationOwner.capture(ref);
  final resolvedId = await db.notesDao.resolveNoteRemapTarget(id);
  if (!session.isCurrent(ref)) return false;
  await _refreshUnknownNoteAccess(ref, db, resolvedId, session);
  if (!session.isCurrent(ref)) return false;
  final noteLocks = ref.read(noteLocksProvider);
  var written = false;
  await noteLocks.runExclusive(resolvedId, () async {
    if (!session.isCurrent(ref)) return;
    requireNoteWriteAccess(
      await db.notesDao.getNote(resolvedId),
      noteId: resolvedId,
      accountId: session.accountId,
    );
    if (!session.isCurrent(ref)) return;
    written = true;
    await db.notesDao.tombstoneWithOutbox(
      resolvedId,
      askedBy: session.accountId,
    );
  });
  if (!written) return false;
  // Should the server refuse, it is not opened as it was before.
  ref.invalidate(noteByIdProvider(resolvedId));
  unawaited(_drainNotes(ref));
  return true;
}

/// Durable offline create: inserts a `local:<uuid>` row + `noteCreate` op. The
/// `rawExtra.user_id` is stamped so the row matches the owner predicate used by
/// [NotesDao.watchNotes]/[NotesDao.getNoteForUser]. Returns the stored note.
Future<Note?> durableCreateNote(
  dynamic ref,
  AppDatabase db, {
  required String? userId,
  required String title,
  required Map<String, dynamic> data,
}) async {
  final localId = 'local:${const Uuid().v4()}';
  final nowNs = _localNoteNowNs();
  final rawExtra = (userId == null || userId.isEmpty)
      ? '{}'
      : jsonEncode(<String, dynamic>{'user_id': userId});
  final companion = NotesCompanion.insert(
    id: localId,
    title: title,
    data: Value(jsonEncode(data)),
    createdAt: nowNs,
    updatedAt: nowNs,
    rawExtra: Value(rawExtra),
  );
  final noteLocks = ref.read(noteLocksProvider);
  await noteLocks.runExclusive(localId, () async {
    await db.notesDao.insertLocalNoteWithCreateOp(note: companion);
  });
  return _readBackThenDrainNote(ref, db, localId);
}

/// Provider for the list of all notes with user information.
@Riverpod(keepAlive: true)
class NotesList extends _$NotesList with HeldForAccount<List<Note>> {
  StreamSubscription<List<NoteListEntry>>? _notesSubscription;

  @override
  Future<List<Note>> build() async {
    startForAccount();
    _registerDispose();

    if (!ref.watch(isAuthenticatedProvider2)) {
      await _cancelLocalWatch();
      return const <Note>[];
    }

    final db = ref.watch(appDatabaseProvider);
    if (db != null) {
      final userId = ref.watch(currentUserProvider2)?.id;
      if (userId == null || userId.isEmpty) {
        await _cancelLocalWatch();
        return const <Note>[];
      }
      return _watchLocalNotes(db, userId: userId);
    }

    return _loadFromApi();
  }

  Future<List<Note>> _loadFromApi({List<Note>? staleFallback}) async {
    final api = ref.read(apiServiceProvider);
    final db = ref.read(appDatabaseProvider);
    if (api == null) return const <Note>[];
    final (rawNotes, featureEnabled) = await api.getNotes();

    if (!ref.mounted) {
      return staleFallback ?? const <Note>[];
    }
    if (!_isCurrentNoteSession(ref, api: api, db: db)) {
      return staleFallback ?? state.value ?? const <Note>[];
    }

    ref.read(notesFeatureEnabledProvider.notifier).setEnabled(featureEnabled);

    return _sortNotes(rawNotes.map((json) => Note.fromJson(json)));
  }

  Future<List<Note>> _watchLocalNotes(
    AppDatabase db, {
    required String userId,
  }) async {
    // Always tear down any prior watch and re-subscribe: the dispose callback
    // (run before every recompute) cancels the subscription, so a fresh one is
    // required on each build.
    await _cancelLocalWatch();

    final completer = Completer<List<Note>>();
    _notesSubscription = db.notesDao
        .watchNotes(userId: userId)
        .listen(
          (entries) {
            final notes = _sortNotes(entries.map(_noteFromListEntry));
            if (!completer.isCompleted) {
              completer.complete(notes);
              return;
            }
            if (ref.mounted) {
              state = AsyncValue.data(notes);
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            DebugLogger.error(
              'watch-failed',
              scope: 'notes',
              error: error,
              stackTrace: stackTrace,
            );
            if (!completer.isCompleted) {
              completer.complete(const <Note>[]);
            } else if (ref.mounted) {
              state = AsyncValue.error(error, stackTrace);
            }
          },
        );

    return completer.future;
  }

  void _registerDispose() {
    // Registered on every build. Riverpod runs (and clears) onDispose
    // callbacks before each recompute, so this keeps exactly one live
    // cleanup tied to the current build and ensures the Drift watch
    // subscription is cancelled on every recompute and on final disposal.
    ref.onDispose(() {
      unawaited(_notesSubscription?.cancel());
      _notesSubscription = null;
    });
  }

  Future<void> _cancelLocalWatch() async {
    await _notesSubscription?.cancel();
    _notesSubscription = null;
  }

  /// A list that failed: with no row changed, its watch says nothing more. One
  /// that still can't be read stays failed, as a new watch would begin empty.
  Future<void> _readAnew() async {
    final db = ref.read(appDatabaseProvider);
    final userId = ref.read(currentUserProvider2)?.id;
    if (db == null || userId == null) return;
    try {
      await db.notesDao.watchNotes(userId: userId).first;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'read-anew-failed',
        scope: 'notes',
        error: error,
        stackTrace: stackTrace,
      );
      return;
    }
    if (!ref.mounted) return;
    ref.invalidateSelf();
    await future;
  }

  /// Refresh the notes list from the server.
  Future<void> refresh() async {
    if (ref.read(appDatabaseProvider) != null) {
      try {
        final syncEngine = ref.read(syncEngineProvider.notifier);
        await syncEngine.requestPull(reason: 'notes-refresh');
        await syncEngine.reconcileNow();
      } catch (error, stackTrace) {
        DebugLogger.error(
          'refresh-failed',
          scope: 'notes',
          error: error,
          stackTrace: stackTrace,
        );
      }
      if (ref.mounted && state.hasError && !state.isLoading) await _readAnew();
      return;
    }

    final previousNotes = state.value;
    final isTheirs = stillHeldForNow();
    state = const AsyncValue<List<Note>>.loading();
    final result = await AsyncValue.guard(
      () => _loadFromApi(staleFallback: previousNotes),
    );
    if (isTheirs()) state = result;
  }

  /// Add a newly created note to the list.
  void addNote(Note note, {AppDatabase? sourceDb}) {
    final current = state.value ?? [];
    state = AsyncValue.data(_sortNotes([note, ...current]));
    _persistServerNote(note, sourceDb: sourceDb);
  }

  /// Update an existing note in the list.
  void updateNote(Note updatedNote, {AppDatabase? sourceDb}) {
    final current = state.value ?? [];
    final updated = current.map((n) {
      return n.id == updatedNote.id ? updatedNote : n;
    }).toList();
    state = AsyncValue.data(_sortNotes(updated));
    _persistServerNote(updatedNote, sourceDb: sourceDb);
  }

  /// Remove a note from the list.
  void removeNote(String noteId, {AppDatabase? sourceDb}) {
    final current = state.value ?? [];
    final updated = current.where((n) => n.id != noteId).toList();
    state = AsyncValue.data(_sortNotes(updated));
    final db = sourceDb;
    if (db == null) return;
    if (!_isCurrentDatabase(ref, db)) return;
    unawaited(
      db.notesDao.purgeReconciledNote(noteId).catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        DebugLogger.error(
          'row-delete-failed',
          scope: 'notes',
          error: error,
          stackTrace: stackTrace,
          data: {'id': noteId},
        );
      }),
    );
  }

  void _persistServerNote(Note note, {AppDatabase? sourceDb}) {
    final db = sourceDb;
    if (db == null) return;
    if (!_isCurrentDatabase(ref, db)) return;
    // A note's pages (Open WebUI 0.12.5+) are left out of its JSON, which
    // goes to the server in saves; the stored row keeps them, so the note is
    // edited page by page.
    final raw = note.toJson();
    final rawData = raw['data'];
    final stored = note.data.hasPages && rawData is Map
        ? <String, dynamic>{
            ...raw,
            'data': <String, dynamic>{
              ...Map<String, dynamic>.from(rawData),
              'pages': [for (final page in note.data.pages) page.toJson()],
            },
          }
        : raw;
    final readerId = ref.read(currentUserProvider2)?.id;
    unawaited(
      _persistServerNoteRow(
        db,
        ref.read(noteLocksProvider),
        stored,
        noteId: note.id,
        readerId: () => readerId,
      ),
    );
  }
}

// While Riverpod retries, the note counts as loading, so only a dropped
// connection is tried again, twice and soon: an answer stands, and a timeout
// has kept the reader waiting already. Each opening asks anew.
Duration? _retryDroppedNoteLoad(int retryCount, Object error) =>
    retryCount < 2 &&
        error is DioException &&
        error.response == null &&
        (error.type == DioExceptionType.connectionError ||
            error.type == DioExceptionType.unknown) &&
        tailscaleRefusalIn(error) == null
    ? Duration(milliseconds: 200 * (retryCount + 1))
    : null;

/// The notes that hold words the server refused ([NotesDao.heldNotes]).
final heldNotesProvider = StreamProvider<List<String>>((ref) {
  final db = ref.watch(appDatabaseProvider);
  final account = ref.watch(currentUserProvider2)?.id;
  return db == null || account == null
      ? Stream.value(const [])
      : db.notesDao.heldNotes(account).watch();
});

/// Provider for a single note by ID.
@Riverpod(keepAlive: true, retry: _retryDroppedNoteLoad)
Future<Note?> noteById(Ref ref, String asked) async {
  if (!ref.watch(isAuthenticatedProvider2)) {
    return null;
  }

  // Read every provider dependency up-front, before the first await. Calling
  // ref.watch after an await is a Riverpod anti-pattern (the dependency may not
  // be registered and can throw on newer SDK versions).
  final db = ref.watch(appDatabaseProvider);
  final userId = ref.watch(currentUserProvider2)?.id;
  final api = ref.watch(apiServiceProvider);
  final isOnline = ref.watch(isOnlineProvider);
  final authEpoch = ref.read(openWebUiAuthSessionEpochProvider);

  // One made here may have the server's id by now.
  final id = await db?.notesDao.resolveNoteRemapTarget(asked) ?? asked;
  if (!ref.mounted) return null;
  Note? cachedNote;
  if (db != null) {
    final row = userId == null || userId.isEmpty
        ? null
        : await db.notesDao.getNoteForUser(id, userId: userId);
    if (row != null && !row.deleted) {
      cachedNote = _noteFromRow(row);
      if (ref.mounted) sendOpenedCopy(ref, row);
    }
  }
  // A note made here is the stored one: no server knows that id.
  if (id.startsWith('local:')) return cachedNote;

  if (api == null) return cachedNote;
  if (!isOnline) return cachedNote;

  try {
    final readAt = db?.notesDao.beginServerRead();
    final json = await api.getNoteById(id);
    if (!ref.mounted) return null;
    if (!_isCurrentNoteSession(ref, api: api, db: db)) {
      return null;
    }
    final note = Note.fromJson(json);
    if (db == null) return note;

    bool isOpeningAccount() =>
        ref.mounted &&
        _isCurrentNoteSession(ref, api: api, db: db) &&
        identical(ref.read(openWebUiAuthSessionEpochProvider), authEpoch) &&
        ref.read(currentUserProvider2)?.id == userId;

    // The server just answered this account, which is the evidence that it may
    // read the note; a response for a replaced session is not.
    final merged = await _persistServerNoteRow(
      db,
      ref.read(noteLocksProvider),
      json,
      noteId: id,
      readerId: () => isOpeningAccount() ? userId : null,
      readAt: readAt,
    );
    if (!isOpeningAccount()) return null;
    // Deleted here since it was asked for.
    if (merged == NoteMergeKind.skipDirtyTombstone) return null;
    if (userId == null || userId.isEmpty) return note;

    // The merge keeps a draft that is still waiting to sync, so the stored row,
    // not the older server copy, is what the note currently says. Its access
    // projection is the one the server just sent.
    final stored = await db.notesDao.getNoteForUser(id, userId: userId);
    if (!isOpeningAccount()) return null;
    // Not stored is not deleted: writing it can have failed.
    if (stored == null) return merged == null ? note : null;
    if (stored.deleted) return null;
    // The merge may have queued a refused edit anew, the right being back.
    if (note.writeAccess == true && (stored.dirtyTitle || stored.dirtyData)) {
      unawaited(_drainNotes(ref, rests: true));
    }
    return _noteFromRow(stored);
  } catch (error) {
    await _retireRefusedRead(
      ref,
      error,
      db: db,
      api: api,
      noteId: id,
      userId: userId,
      authEpoch: authEpoch,
    );
    if (cachedNote != null &&
        ref.mounted &&
        error is DioException &&
        error.response?.statusCode == 404 &&
        isOpenWebUiError(error.response)) {
      unawaited(
        ref.read(syncEngineProvider.notifier).letGoneNotesGo(found: id),
      );
    }
    if (cachedNote != null && _canUseCachedNoteAfterDetailError(error)) {
      // `cachedNote` was read before the await; if the session switched during
      // the failed detail fetch, don't leak a note from the previous account
      // into the new session.
      if (!ref.mounted || !_isCurrentNoteSession(ref, api: api, db: db)) {
        return null;
      }
      DebugLogger.warning(
        'detail-refresh-failed-using-cache',
        scope: 'notes',
        data: {'id': id, 'errorType': error.runtimeType.toString()},
      );
      return cachedNote;
    }
    rethrow;
  }
}

/// Helper to group notes by time range.
enum TimeRange {
  today,
  yesterday,
  previousSevenDays,
  previousThirtyDays,
  older,
}

/// Determine which time range a timestamp belongs to, on the same calendar
/// days as the chat list's [recencySectionFor] sections; every month older
/// than 30 days is [TimeRange.older].
TimeRange getTimeRangeForTimestamp(DateTime timestamp, {DateTime? now}) =>
    switch (recencySectionFor(timestamp, now: now ?? DateTime.now()).kind) {
      RecencySectionKind.today => TimeRange.today,
      RecencySectionKind.yesterday => TimeRange.yesterday,
      RecencySectionKind.previous7Days => TimeRange.previousSevenDays,
      RecencySectionKind.previous30Days => TimeRange.previousThirtyDays,
      RecencySectionKind.month => TimeRange.older,
    };

/// Provider that returns notes grouped by time range.
@Riverpod(keepAlive: true)
Map<TimeRange, List<Note>> notesGroupedByTime(Ref ref) {
  final notesAsync = ref.watch(notesListProvider);
  final notes = notesAsync.value ?? [];

  final grouped = <TimeRange, List<Note>>{};

  for (final note in notes) {
    final range = getTimeRangeForTimestamp(note.updatedDateTime);
    grouped.putIfAbsent(range, () => []).add(note);
  }

  return grouped;
}

/// Provider for notes filtered by search query.
List<Note> filterNotesByQuery(List<Note> notes, String query) {
  if (query.isEmpty) return notes;

  final lowerQuery = query.toLowerCase();
  return notes.where((note) {
    final titleMatch = note.title.toLowerCase().contains(lowerQuery);
    final contentMatch = note.listPreviewMarkdown.toLowerCase().contains(
      lowerQuery,
    );
    return titleMatch || contentMatch;
  }).toList();
}

Future<List<Note>> _searchCachedNotes(
  AppDatabase db,
  String query, {
  required String userId,
}) async {
  try {
    final rows = await db.notesDao.searchNotesByQuery(query, userId: userId);
    return _sortNotes(rows.map(_noteFromRow));
  } catch (error, stackTrace) {
    DebugLogger.error(
      'search-failed',
      scope: 'notes',
      error: error,
      stackTrace: stackTrace,
    );
    return const <Note>[];
  }
}

/// Provider for notes filtered by search query.
@Riverpod(keepAlive: true)
Future<List<Note>> filteredNotes(Ref ref, String query) async {
  final trimmedQuery = query.trim();
  if (trimmedQuery.isEmpty) {
    return ref.watch(notesListProvider.future);
  }

  final db = ref.watch(appDatabaseProvider);
  final notesAsync = ref.watch(notesListProvider);
  if (db != null) {
    final userId = ref.watch(currentUserProvider2)?.id;
    if (userId != null && userId.isNotEmpty) {
      final cachedMatches = await _searchCachedNotes(
        db,
        trimmedQuery,
        userId: userId,
      );
      if (cachedMatches.isNotEmpty) {
        return cachedMatches;
      }
    }
  }

  if (notesAsync.hasValue) {
    return filterNotesByQuery(notesAsync.requireValue, trimmedQuery);
  }

  final notes = await ref.watch(notesListProvider.future);
  return filterNotesByQuery(notes, trimmedQuery);
}

/// Provider for creating a new note.
@Riverpod(keepAlive: true)
class NoteCreator extends _$NoteCreator {
  @override
  AsyncValue<Note?> build() => const AsyncValue.data(null);

  /// Create a new note and return it.
  Future<Note?> createNote({
    required String title,
    String? markdownContent,
    String? htmlContent,
  }) async {
    state = const AsyncValue.loading();

    final api = ref.read(apiServiceProvider);
    final db = ref.read(appDatabaseProvider);

    final data = <String, dynamic>{
      'content': <String, dynamic>{
        'json': null,
        'html': htmlContent ?? '',
        'md': markdownContent ?? '',
      },
      'versions': <dynamic>[],
      'files': null,
    };

    // Offline with a durable backend: create a local note + `noteCreate` op so
    // the edit survives until connectivity returns. Online (or reviewer mode
    // without a database) keeps the API-first path so the editor opens on the
    // server id with no local→server remap underneath it.
    if (db != null && !ref.read(isOnlineProvider)) {
      try {
        final userId = ref.read(currentUserProvider2)?.id;
        final note = await durableCreateNote(
          ref,
          db,
          userId: userId,
          title: title,
          data: data,
        );
        if (!ref.mounted) return null;
        // The session may have switched during the durable await; don't publish
        // a note from the previous database into the new session.
        if (!_isCurrentNoteSession(ref, api: api, db: db)) {
          state = const AsyncValue.data(null);
          return null;
        }
        state = AsyncValue.data(note);
        return note;
      } catch (e, st) {
        if (!ref.mounted) return null;
        state = AsyncValue.error(e, st);
        return null;
      }
    }

    if (api == null) {
      if (!ref.mounted) return null;
      state = AsyncValue.error(
        Exception('API service not available'),
        StackTrace.current,
      );
      return null;
    }

    try {
      final json = await api.createNote(
        title: title,
        data: data,
        accessControl: <String, dynamic>{},
      );

      if (!ref.mounted) return null;
      if (!_isCurrentNoteSession(ref, api: api, db: db)) {
        state = const AsyncValue.data(null);
        return null;
      }

      final note = Note.fromJson(json);

      // Add to the notes list
      ref.read(notesListProvider.notifier).addNote(note, sourceDb: db);

      state = AsyncValue.data(note);
      return note;
    } catch (e, st) {
      if (!ref.mounted) return null;
      state = AsyncValue.error(e, st);
      return null;
    }
  }
}

/// Provider for updating an existing note.
@Riverpod(keepAlive: true)
class NoteUpdater extends _$NoteUpdater {
  @override
  AsyncValue<Note?> build() => const AsyncValue.data(null);

  /// Update a note with new content.
  Future<Note?> updateNote(
    String id, {
    String? title,
    String? markdownContent,
    String? htmlContent,
    Object? jsonContent,
  }) async {
    state = const AsyncValue.loading();

    final api = ref.read(apiServiceProvider);
    final db = ref.read(appDatabaseProvider);

    // A content-only patch: the durable path (durableUpdateNote) merges this
    // onto the note's existing data, so `versions`/`files` are preserved rather
    // than dropped. (The reviewer/no-db API path below has no local data to
    // merge from; reviewer mode is ephemeral and carries no attachments.)
    Map<String, dynamic>? data;
    if (markdownContent != null || htmlContent != null || jsonContent != null) {
      data = <String, dynamic>{
        'content': <String, dynamic>{
          'json': jsonContent,
          'html': htmlContent ?? '',
          'md': markdownContent ?? '',
        },
      };
    }

    // Durable backend: write the row + `noteUpdate` op transactionally so an
    // offline edit is never lost; the list updates from the watch stream.
    if (db != null) {
      try {
        final note = await durableUpdateNote(
          ref,
          db,
          id: id,
          title: title,
          data: data,
        );
        if (!ref.mounted) return null;
        // The session may have switched during the durable await; don't publish
        // a note from the previous database into the new session.
        if (!_isCurrentNoteSession(ref, api: api, db: db)) {
          state = const AsyncValue.data(null);
          return null;
        }
        state = AsyncValue.data(note);
        return note;
      } catch (e, st) {
        if (!ref.mounted) return null;
        state = AsyncValue.error(e, st);
        return null;
      }
    }

    if (api == null) {
      if (!ref.mounted) return null;
      state = AsyncValue.error(
        Exception('API service not available'),
        StackTrace.current,
      );
      return null;
    }

    try {
      final json = await api.updateNote(id, title: title, data: data);

      if (!ref.mounted) return null;
      if (!_isCurrentNoteSession(ref, api: api, db: db)) {
        state = const AsyncValue.data(null);
        return null;
      }

      final note = Note.fromJson(json);

      // Update in the notes list
      ref.read(notesListProvider.notifier).updateNote(note, sourceDb: db);

      state = AsyncValue.data(note);
      return note;
    } catch (e, st) {
      if (!ref.mounted) return null;
      state = AsyncValue.error(e, st);
      return null;
    }
  }
}

/// Provider for toggling a note's pinned state.
@Riverpod(keepAlive: true)
class NotePinToggler extends _$NotePinToggler {
  @override
  AsyncValue<Note?> build() => const AsyncValue.data(null);

  Future<Note?> togglePin(Note note) async {
    state = const AsyncValue.loading();

    final api = ref.read(apiServiceProvider);
    final db = ref.read(appDatabaseProvider);

    // Durable backend: write the pin axis + `notePin` op transactionally so an
    // offline toggle is never lost; the list updates from the watch stream.
    if (db != null) {
      try {
        final updatedNote = await durablePinNote(
          ref,
          db,
          id: note.id,
          desiredPinned: !note.isPinned,
        );
        if (!ref.mounted) return null;
        // The session may have switched during the durable await; don't publish
        // a note from the previous database into the new session.
        if (!_isCurrentNoteSession(ref, api: api, db: db)) {
          state = const AsyncValue.data(null);
          return null;
        }
        if (updatedNote != null) {
          final activeNote = ref.read(activeNoteProvider);
          if (activeNote?.id == updatedNote.id) {
            ref.read(activeNoteProvider.notifier).set(updatedNote);
          }
        }
        state = AsyncValue.data(updatedNote);
        return updatedNote;
      } catch (e, st) {
        if (!ref.mounted) return null;
        state = AsyncValue.error(e, st);
        return null;
      }
    }

    if (api == null) {
      if (!ref.mounted) return null;
      state = AsyncValue.error(
        Exception('API service not available'),
        StackTrace.current,
      );
      return null;
    }

    try {
      final json = await api.toggleNotePinned(note.id);
      if (!ref.mounted) return null;
      if (!_isCurrentNoteSession(ref, api: api, db: db)) {
        state = const AsyncValue.data(null);
        return null;
      }

      final updatedNote = Note.fromJson(json);
      ref.read(notesListProvider.notifier).updateNote(updatedNote);
      if (db != null) {
        await db.notesDao.storeNotePinMirror(
          updatedNote.id,
          isPinned: updatedNote.isPinned,
        );
      }

      final activeNote = ref.read(activeNoteProvider);
      if (activeNote?.id == updatedNote.id) {
        ref.read(activeNoteProvider.notifier).set(updatedNote);
      }

      ref.invalidate(noteByIdProvider(updatedNote.id));
      state = AsyncValue.data(updatedNote);
      return updatedNote;
    } catch (e, st) {
      if (!ref.mounted) return null;
      state = AsyncValue.error(e, st);
      return null;
    }
  }
}

/// Provider for deleting a note.
@Riverpod(keepAlive: true)
class NoteDeleter extends _$NoteDeleter {
  @override
  AsyncValue<bool> build() => const AsyncValue.data(false);

  /// Delete a note by ID.
  Future<bool> deleteNote(String id) async {
    state = const AsyncValue.loading();

    final api = ref.read(apiServiceProvider);
    final db = ref.read(appDatabaseProvider);

    // Durable backend: tombstone the row + enqueue a `noteDelete` op
    // transactionally so an offline delete is never lost; the list drops the
    // note from the watch stream (WHERE deleted = 0).
    if (db != null) {
      try {
        final deleted = await durableDeleteNote(ref, db, id: id);
        if (!ref.mounted) return false;
        if (!deleted) {
          state = const AsyncValue.data(false);
          return false;
        }
        // The session may have switched during the durable await; don't report
        // success into the new session (the editor caller navigates away on it).
        if (!_isCurrentNoteSession(ref, api: api, db: db)) {
          state = const AsyncValue.data(false);
          return false;
        }
        state = const AsyncValue.data(true);
        return true;
      } catch (e, st) {
        if (!ref.mounted) return false;
        state = AsyncValue.error(e, st);
        return false;
      }
    }

    if (api == null) {
      if (!ref.mounted) return false;
      state = AsyncValue.error(
        Exception('API service not available'),
        StackTrace.current,
      );
      return false;
    }

    try {
      final success = await api.deleteNote(id);

      if (!ref.mounted) return false;
      if (!_isCurrentNoteSession(ref, api: api, db: db)) {
        state = const AsyncValue.data(false);
        return false;
      }

      if (success) {
        // Remove from the notes list
        ref.read(notesListProvider.notifier).removeNote(id, sourceDb: db);
      }

      state = AsyncValue.data(success);
      return success;
    } catch (e, st) {
      if (!ref.mounted) return false;
      state = AsyncValue.error(e, st);
      return false;
    }
  }
}

/// Provider for the currently active/selected note.
@Riverpod(keepAlive: true)
class ActiveNote extends _$ActiveNote {
  @override
  Note? build() => null;

  void set(Note? note) => state = note;

  void clear() => state = null;
}
