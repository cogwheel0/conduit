import 'dart:convert';

import 'package:drift/drift.dart' show Value;

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/outbox_sent_creates.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/sync/chat_locks.dart';

import 'package:conduit_core/sync/id_remapper.dart';

import 'package:conduit_core/sync/note_sent_texts.dart';
import 'package:conduit_core/sync/sent_note_lookup.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/outbox_drainer.dart'
    show OutboxDeferralException, OutboxDrainer, RefusalUnconfirmed;

/// Note pull overlap window in server NANOSECONDS (CDT-RFC-001 D-11, R-09).
///
/// 5 seconds expressed in ns (5 * 1e9): same boundary semantics as
/// [kPullOverlapSeconds] for chats, but in the note clock unit. The unit lives
/// ENTIRELY here + in [NotePullSync] / [NoteAdapter]; the driver only does
/// `int64 updatedAt > wm - overlap` and `max`, never converting. NEVER compared
/// to the chat overlap (R-09).
const int kNotePullOverlapNs = 5 * 1000 * 1000 * 1000;

/// Server page size for `GET /api/v1/notes/?page=N` (vendored
/// `routers/notes.py:get_notes`, `limit = 60` only when `page` is present).
/// [NotePullSync] passes explicit pages so the early-stop watermark loop works
/// the same as chats and cannot silently depend on an unpaged full-list call.
const int kOpenWebUiNoteListPageSize = 60;

/// Note-pull SEAM for the generic watermark-delta driver (CDT-RFC-001 D-11,
/// R-09). The list/early-stop/worker-pool/watermark-advance spine itself lives
/// in `runPullFor` over a [NoteAdapter]; this class supplies only the FLAT-doc
/// note specifics it drives through: the raw list page ([getListPageRaw]), the
/// full fetch ([fetchRaw]), and the field-LWW merge ([mergeNoteResponse]).
///
/// All timestamp comparisons are int-vs-int NANOSECONDS; `DateTime.now()` never
/// participates. The note watermark is NEVER read against the chat watermark.
class NotePullSync {
  NotePullSync({
    required SyncApiClient client,
    required AppDatabase db,
    required NoteLocks locks,
    IdRemapper? remapper,
    void Function(bool enabled)? onFeatureEnabled,
    String? Function()? readerAccountId,
  }) : _client = client,
       _db = db,
       _locks = locks,
       // ignore: prefer_initializing_formals
       _remapper = remapper,
       _onFeatureEnabled = onFeatureEnabled,
       _readerAccountId = readerAccountId;

  final SyncApiClient _client;
  final AppDatabase _db;
  final NoteLocks _locks;

  /// The account this pull was built for, or null once the session it belonged
  /// to has ended. A response is read evidence only for the account that
  /// received it.
  final String? Function()? _readerAccountId;

  /// Used by pull-side note create crash-heal when a process crashed after the
  /// server minted a note but before the local `noteCreate` remap committed.
  final IdRemapper? _remapper;
  final void Function(bool enabled)? _onFeatureEnabled;

  /// The notes on the pages read so far.
  final Set<String> listedIds = {};

  /// Whether the server has the notes switched off, by the page read last.
  bool notesAreOff = false;

  /// Whether those pages said which notes are pinned: Open WebUI does from 0.9 on.
  bool _listsPins = false;

  /// Lock + one-transaction field-LWW merge of a full `NoteModel` map (D-11).
  /// On a merge that retained local-dirty content, enqueues a `noteUpdate`
  /// (mirrors the chat `mustPush` → updateChat enqueue). Public so the
  /// [NoteAdapter] seam can route a single raw map through it.
  Future<bool> mergeNoteResponse(Map<String, dynamic> resp) {
    final id = resp['id'] is String ? resp['id'] as String : '';
    if (id.isEmpty) {
      throw const FormatException('NoteResponse without a string id');
    }
    return _locks.runExclusive(id, () async {
      final healed = await _tryHealCreate(serverRaw: resp, serverId: id);
      if (healed) return false;

      final write = await _db.notesDao.mergeServerNote(
        serverRaw: resp,
        readerId: _readerAccountId?.call(),
        readAt: _readAt[resp],
      );
      return write.mustPush;
    });
  }

  /// Reads each held note again ([NotesDao.heldNotes]): the right to edit it
  /// coming back moves no date, so the list doesn't tell. Merged, the words are
  /// queued anew. An answer counts only while the note is still held here, for
  /// the account that asked: it may have gone meanwhile, or been taken away.
  /// One the server refuses that account altogether is no longer its own here,
  /// until a list has it again; the words stay. [serverAnswers] is
  /// [NotePushSync]'s.
  Future<void> readHeld({Future<bool> Function()? serverAnswers}) async {
    final reader = _readerAccountId?.call();
    if (reader == null || reader.isEmpty) return;
    final held = _db.notesDao.heldNotes(reader);
    for (final id in await held.get()) {
      try {
        final raw = await fetchRaw(id);
        if (raw == null) continue;
        await _locks.runExclusive(id, () async {
          if (_readerAccountId?.call() != reader) return;
          if (!(await held.get()).contains(id)) return;
          if (_readerAccountId?.call() != reader) return;
          await _db.notesDao.mergeServerNote(serverRaw: raw, readerId: reader);
        });
      } on Exception catch (error) {
        if (error is SyncTerminalException &&
            error.statusCode == 403 &&
            await (serverAnswers?.call() ?? Future.value(true))) {
          await _locks.runExclusive(id, () async {
            if (_readerAccountId?.call() != reader) return;
            await _db.notesDao.retireNoteReadEvidence(id, accountId: reader);
          });
        }
        DebugLogger.warning(
          'held-note-not-read',
          scope: 'sync/notes',
          data: {'noteId': id, 'errorType': error.runtimeType.toString()},
        );
      }
    }
  }

  /// Whether the stored note is the server's as of [updatedAt], in
  /// nanoseconds, with no change here still to send.
  Future<bool> holdsNoteAt(String id, int updatedAt) async {
    final local = await _db.notesDao.getNote(id);
    return local != null &&
        !local.deleted &&
        !local.dirtyTitle &&
        !local.dirtyData &&
        !local.dirtyPinned &&
        local.serverUpdatedAt == updatedAt;
  }

  /// Attempts the note-create crash-heal ([isSentNote]). Returns true when the
  /// pending local create was remapped to [serverId] and the caller must skip
  /// the normal server-row merge.
  Future<bool> _tryHealCreate({
    required Map<String, dynamic> serverRaw,
    required String serverId,
  }) async {
    final remapper = _remapper;
    if (remapper == null) return false;
    // A create only makes notes of one's own.
    if (noteOwnerId(serverRaw) != _readerAccountId?.call()) return false;

    // Asked for each note: a send can be given up while the note is read.
    OutboxOp? claimed;
    for (final create in await _db.outboxDao.waitingCreations(
      OutboxKind.noteCreate,
    )) {
      // From the drainer first, which locks the two ids the other way round.
      if (isSentNote(serverRaw, create) &&
          await _db.outboxDao.claimWaiting(
            create.seq,
            // Known by its words only, it may have been written on since.
            contentHash: sentNoteOf(create) == null ? create.contentHash : null,
          )) {
        claimed = create;
        break;
      }
    }
    if (claimed == null) return false;
    final op = claimed;

    final localId = op.chatId;
    if (localId == null) {
      await _db.outboxDao.markDeferred(
        op.seq,
        error: 'malformed note create crash-heal op',
        nextAttemptAt: op.nextAttemptAt ?? 0,
      );
      return false;
    }
    if (localId == serverId) {
      await _db.outboxDao.markDone(op.seq);
      return false;
    }

    DebugLogger.log(
      'note-create-crash-heal',
      scope: 'sync/notes',
      data: {'from': localId, 'to': serverId, 'seq': op.seq},
    );

    try {
      await _locks.runExclusive(localId, () async {
        await _adoptOwn(
          _db,
          remapper,
          create: op,
          raw: serverRaw,
          account: _readerAccountId,
        );
        // Alias the lock key so an edit/pin/delete already queued on the stale
        // local id reroutes to the server-id lock (the DAO resolves the remap
        // internally and mutates the server row) — mirrors the create-push
        // path so a queued mutation can't run on a different key than pull/push.
        _locks.remapKeyInPlace(fromId: localId, toId: serverId);
        // The server note exists, so the claimed create is satisfied. Drop it
        // after remap so the drainer cannot POST a duplicate.
        await _db.outboxDao.markDone(op.seq);
      });
    } catch (error, stackTrace) {
      DebugLogger.error(
        'note-create-crash-heal-failed',
        scope: 'sync/notes',
        error: error,
        stackTrace: stackTrace,
        data: {'from': localId, 'to': serverId, 'seq': op.seq},
      );
      await _db.outboxDao.markDeferred(
        op.seq,
        error: 'note create crash-heal failed: $error',
        nextAttemptAt: op.nextAttemptAt ?? 0,
      );
      Error.throwWithStackTrace(error, stackTrace);
    }
    return true;
  }

  /// Full server-shaped note fetch (`GET /notes/{id}`); null on 404/not-ours.
  /// Exposed for the [NoteAdapter] seam.
  Future<Map<String, dynamic>?> fetchRaw(String id) async {
    final readAt = _db.notesDao.beginServerRead();
    final raw = await _client.getNoteRaw(id);
    if (raw != null) _readAt[raw] = readAt;
    return raw;
  }

  /// When each copy was asked for.
  final _readAt = Expando<int>();

  /// One explicit server page of raw note maps.
  /// Exposed for the [NoteAdapter] seam.
  Future<List<Map<String, dynamic>>> getListPageRaw(int page) async {
    // The vendored endpoint applies `limit = 60` only when `?page=N` is present.
    // Pull always uses explicit pages so large note libraries are enumerated
    // with the same early-stop semantics as chat pull.
    final readAt = _db.notesDao.beginServerRead();
    final (items, featureEnabled) = await _client.getNoteListRaw(page: page);
    _onFeatureEnabled?.call(featureEnabled);
    notesAreOff = !featureEnabled;
    listedIds.addAll([
      for (final item in items)
        if (item['id'] case final String id when id.isNotEmpty) id,
    ]);
    await _recordListed(items, readAt);
    return items;
  }

  /// Takes over the pins of the notes that the pages read didn't get to. Pinning
  /// moves no date, so such a note would never be listed for it.
  Future<void> readPinsFurtherDown() async {
    final readerId = _readerAccountId?.call();
    if (!_listsPins || readerId == null || readerId.isEmpty) return;
    final held = await _db.notesDao.heldPins(readerId)
      ..removeWhere((id, _) => listedIds.contains(id));
    if (held.isEmpty) return;
    final readAt = _db.notesDao.beginServerRead();
    final Set<String> pinned;
    try {
      pinned = await _client.getPinnedNoteIds();
    } catch (error, stackTrace) {
      DebugLogger.error(
        'pinned-list-failed',
        scope: 'sync/notes',
        error: error,
        stackTrace: stackTrace,
      );
      return;
    }
    for (final MapEntry(key: id, value: wasPinned) in held.entries) {
      final isPinned = pinned.contains(id);
      if (isPinned == wasPinned) continue;
      await _locks.runExclusive(id, () async {
        if (_readerAccountId?.call() != readerId) return;
        await _db.notesDao.storeListedPin(
          id,
          isPinned: isPinned,
          readAt: readAt,
        );
      });
    }
  }

  /// The list is the server's answer to which notes this account may read, so
  /// a listed note already cached (before read evidence was recorded, say, and
  /// unchanged since) becomes visible to the account without a refetch. It
  /// has the note's pin as well, which is that account's own.
  Future<void> _recordListed(
    List<Map<String, dynamic>> items,
    int readAt,
  ) async {
    for (final item in items) {
      final id = item['id'];
      if (id is! String || id.isEmpty) continue;
      await _locks.runExclusive(id, () async {
        // The account is read inside the lock, immediately before the write.
        final readerId = _readerAccountId?.call();
        if (readerId == null || readerId.isEmpty) return;
        await _db.notesDao.storeNoteAccessProjection(id, readerId: readerId);
        if (item['is_pinned'] case final bool isPinned) {
          _listsPins = true;
          await _db.notesDao.storeListedPin(
            id,
            isPinned: isPinned,
            readAt: readAt,
          );
        }
      });
    }
  }
}

/// Per-kind note outbox push handlers (CDT-RFC-001 D-11). Each acquires the
/// NOTE lock internally so reconstruct/serialize serializes with the pull merge
/// for the same id. Constructor injection only — mirrors [PushSync].
class NotePushSync {
  NotePushSync({
    required SyncApiClient client,
    required AppDatabase db,
    required NoteLocks noteLocks,
    required IdRemapper remapper,
    String? Function()? currentAccountId,
    bool? Function()? notePagesServer,
    void Function(String? title)? onDeleteRefused,
    void Function()? onGone,
    Future<bool> Function()? serverAnswers,
  }) : _client = client,
       _db = db,
       _noteLocks = noteLocks,
       _remapper = remapper,
       _currentAccountId = currentAccountId,
       _notePagesServer = notePagesServer,
       _onDeleteRefused = onDeleteRefused,
       _onGone = onGone,
       _serverAnswers = serverAnswers;

  final SyncApiClient _client;
  final AppDatabase _db;
  final NoteLocks _noteLocks;
  final IdRemapper _remapper;

  /// The signed-in account, read when an op replays rather than when the
  /// handler was built, because the drainer outlives an account switch.
  final String? Function()? _currentAccountId;

  /// Whether the server stores notes as pages (Open WebUI 0.12.5+), null when
  /// unknown; read when an op replays, as the server can change meanwhile.
  final bool? Function()? _notePagesServer;

  /// Told that the server refused to delete a note, which a pull now brings
  /// back, with its title when the account that asked is still signed in.
  final void Function(String? title)? _onDeleteRefused;

  /// Told that a note to be changed is gone from the server.
  final void Function()? _onGone;

  /// As the drainer's ([OutboxDrainer]).
  final Future<bool> Function()? _serverAnswers;

  /// Whether [error] is the server refusing the account the note. Asked first,
  /// as the drainer never sees a refusal that is taken as an answer here.
  Future<bool> _refusesNote(SyncTerminalException error) async {
    if (error.statusCode != 403) return false;
    if (await (_serverAnswers?.call() ?? Future.value(true))) return true;
    throw const RefusalUnconfirmed();
  }

  SyncApiClient _ownedClient() =>
      _client.ownedBy(_db) ?? (throw const _NoteSessionUnavailable());

  // ---- noteCreate (§7.3 analog) ----

  /// Pushes a new local note [localId], remaps it to the server id, clears the
  /// title/data dirty axes. Returns the server id (or null when the row was
  /// annihilated/already-remapped). Mirrors [PushSync.pushCreateChat] but flat.
  /// One that [op] tried before is looked for there first.
  Future<String?> pushNoteCreate(String localId, {OutboxOp? op}) async {
    // Re-run idempotency: a non-local id means the remap already committed and
    // the create is satisfied; never POST a second note.
    if (!localId.startsWith('local:')) {
      DebugLogger.log(
        'create-already-satisfied',
        scope: 'sync/notes',
        data: {'noteId': localId},
      );
      return localId;
    }

    final client = _ownedClient();
    return _noteLocks.runExclusive(localId, () async {
      final note = await _db.notesDao.getNote(localId);
      if (note == null || note.deleted) {
        // Annihilated, tombstoned, or already remapped.
        return null;
      }
      // A conflict copy of a note read from a 0.12.5 server carries its
      // pages; the server refuses those in a create and rebuilds them anyway.
      final data = noteDataForCreate(decodeNoteData(note.data));
      final found = op == null
          ? null
          : await findSentNote(
              client,
              _db,
              op,
              ownerId: _currentAccountId?.call(),
            );
      if (op != null && found == null) {
        final sent = sentNoteOf(op);
        final now = noteAsSent(note);
        await _db.outboxDao.noteNoteSent(op.seq, (
          tries: [...?sent?.tries, if (sent?.tries.lastOrNull != now) now],
          after: sent?.after ?? await _db.syncMetaDao.getNotesPullWatermark(),
        ));
      }
      final resp =
          found ??
          await client.createNote(
            title: note.title,
            data: data,
            // All that own-notes sync ever sends of meta/access_grants (D-11):
            // the rest round-trips through rawExtra, and the server keeps it.
            meta: {kNoteCreatedAsKey: localId},
          );
      final serverId = resp['id'];
      if (serverId is! String || serverId.isEmpty) {
        throw StateError('createNote response without a string id');
      }

      final serverCreatedAt = asNs(resp['created_at']) ?? note.createdAt;
      final serverUpdatedAt = asNs(resp['updated_at']) ?? note.updatedAt;

      // Keep the local-id lock while acquiring the server-id lock for remap.
      // Pull-side crash-heal claims a pending noteCreate before trying localId;
      // once this push worker owns the op as inFlight, crash-heal exits before
      // taking localId and cannot form an opposite-order cycle.
      await _noteLocks.runExclusive(serverId, () async {
        if (found != null) {
          await _adoptOwn(
            _db,
            _remapper,
            create: op!,
            raw: found,
            account: _currentAccountId,
          );
        } else {
          await _remapper.remapNote(
            localId: localId,
            serverId: serverId,
            serverCreatedAt: serverCreatedAt,
            serverUpdatedAt: serverUpdatedAt,
          );
          // Its pages, so that the next edit is made from their revisions.
          // Nothing was edited here since it was sent: the lock is held.
          if (resp['data'] case final Map<String, dynamic> made
              when noteDataHasPages(made)) {
            await (_db.update(_db.notes)..where((t) => t.id.equals(serverId)))
                .write(NotesCompanion(data: Value(jsonEncode(made))));
          }
        }
        _noteLocks.remapKeyInPlace(fromId: localId, toId: serverId);
      });
      return serverId;
    });
  }

  // ---- noteUpdate (patch map) ----

  /// Pushes the patch carried by the op (`title` always; `data` when dirty) and
  /// clears the corresponding dirty axes for the captured state. The whole
  /// reconstruct → POST → clear runs under one lock span (no mid-flight echo).
  ///
  /// `data` carries only what Conduit edits, the content, and goes to the
  /// page it was edited on by `page_id`, which servers before 0.12.5 ignore.
  /// A paged note sends each page edited here ([kNoteDirtyPagesKey]) in turn,
  /// and never its pages, which 0.12.5 refuses. A note in the older shape
  /// sends its content to the main page, with its file list for a server
  /// before 0.12.5; a 0.12.5 server refuses the list, so there the files are
  /// written into the content as links instead, as the server itself moves
  /// them. When the server version is unknown the list goes first, and the
  /// links follow if the server refuses it. Once a 0.12.5 server answers, the
  /// row takes the server's paged data, so the next edit goes out in that
  /// shape. A note with several pages whose combined view was edited as a
  /// whole, as builds before page-aware edits did, has that edit kept as a
  /// conflict copy.
  ///
  /// A content edit goes out only after a look at the server's note: one
  /// changed since the edit was made is merged first, as a pull merges it, and
  /// only what that leaves to send is sent.
  Future<void> pushNoteUpdate(String noteId, Map<String, dynamic> patch) async {
    final client = _ownedClient();
    final accountId = _currentAccountId?.call();
    await _noteLocks.runExclusive(noteId, () async {
      var note = await _db.notesDao.getNote(noteId);
      if (note == null || note.deleted) {
        // A noteDelete op will handle a tombstoned/absent note.
        return;
      }
      final (:may, :read, :there) = await _lookBeforeEdit(
        client,
        note,
        accountId,
      );
      if (!may) {
        // The draft stays in the row, dirty. Parking is the same outcome the
        // server's own 403 produces, reached without sending the edit.
        throw SyncTerminalException(
          statusCode: 403,
          message: 'updateNote $noteId is read-only for this account',
        );
      }
      await _db.notesDao.forgetRefusedUpdates(noteId);
      // The op's payload was the coalesced patch, but §3.iii: rebuild from the
      // CURRENT row so the latest committed title/data wins even after
      // coalescing collapsed several edits. `data` is sent iff the row's data
      // axis is dirty: a merge can have settled it since the op was queued, and
      // what the row holds then is the server's own, or was.
      if (!note.dirtyTitle && !note.dirtyData) return;
      if (note.dirtyData && read && there == null) return _gone(noteId);
      if (note.dirtyData && there != null && _isNewer(there, note)) {
        await _db.notesDao.mergeServerNote(
          serverRaw: there,
          readerId: accountId,
        );
        note = await _db.notesDao.getNote(noteId);
        if (note == null || !note.dirtyTitle && !note.dirtyData) return;
      }
      final includeData = note.dirtyData;
      var data = decodeNoteData(note.data);
      if (includeData &&
          noteDataIsMultiPage(data) &&
          noteCombinedContentEdited(data)) {
        // A build before page-aware edits changed the combined view of every
        // page, which belongs to no page: it is kept as a note of its own, and
        // the pages edited here are sent as usual.
        data = await _db.notesDao.keepCombinedEditAsCopy(
          note,
          accountId: accountId,
        );
      }
      final saves = includeData
          ? _contentSaves(noteId, data)
          : const <_NoteContentSave>[];
      // An update always names the title: one not changed here is the one
      // there.
      final Object? titleThere = note.dirtyTitle ? null : there?['title'];
      final title = titleThere is String ? titleThere : note.title;
      Map<String, dynamic>? resp;
      if (saves.isEmpty) {
        // It leaves the text there as it is here.
        final page = noteSinglePageId(data);
        resp = await _save(
          client,
          noteId,
          {'title': title},
          text: page == null ? null : noteSentText(data, page),
          accountId: accountId,
        );
      }
      for (final save in saves) {
        // A retry after a later page failed sends the earlier ones again,
        // which leaves them as they are.
        resp = await _sendContentSave(
          client,
          noteId,
          title,
          save.on(there),
          accountId,
        );
        if (resp == null) break;
      }
      if (resp == null) return _gone(noteId);
      final serverUpdatedAt = asNs(resp['updated_at']) ?? note.updatedAt;
      final serverData = resp['data'];
      await _clearNoteDirty(
        noteId: noteId,
        clearTitle: true,
        clearData: includeData,
        serverUpdatedAt: serverUpdatedAt,
        title: title,
        // The answer holds what was just sent, as the server stores it, and
        // after a rename the text there, which may be newer than the one here:
        // the row takes the version of both. The lock keeps any local edit out
        // until the row is written.
        serverData:
            serverData is Map<String, dynamic> &&
                (!includeData || noteDataHasPages(serverData))
            ? serverData
            : null,
      );
    });
  }

  /// A 404: gone server-side. The deletion reconcile lets it go here, and keeps
  /// what was written: now, or with the next cycle.
  Future<void> _gone(String noteId) async {
    DebugLogger.warning(
      'update-404',
      scope: 'sync/notes',
      data: {'noteId': noteId},
    );
    await _db.syncMetaDao.setNotesLastFullReconcileAt(0);
    _onGone?.call();
  }

  static bool _isNewer(Map<String, dynamic> there, NoteRow note) {
    final base = note.serverUpdatedAt;
    final updatedAt = asNs(there['updated_at']);
    return base != null && updatedAt != null && updatedAt > base;
  }

  /// Sends one save. [text] is what the server's note says if it is taken
  /// ([kNoteSentTextsKey]): noted before it goes out, and forgotten when the
  /// server refuses it, as the same words there are somebody else's then.
  Future<Map<String, dynamic>?> _save(
    SyncApiClient client,
    String noteId,
    Map<String, dynamic> body, {
    required String? text,
    required String? accountId,
  }) async {
    final before = text == null
        ? null
        : await _setSentTexts(noteId, (sent) => {...sent, text});
    try {
      return await client.updateNote(noteId, body);
    } on Exception catch (error) {
      if (before != null &&
          (error is SyncRejectedException || error is SyncTerminalException)) {
        await _setSentTexts(noteId, (_) => before);
      }
      if (error is SyncTerminalException && error.statusCode == 403) {
        await _lookAfterRefusal(client, noteId, accountId);
      }
      rethrow;
    }
  }

  /// The server refused a save of a shared note although it allowed one just
  /// before: looks whether the right to edit went in between. Not known until
  /// an answer says so ([NotesDao.heldNotes]).
  Future<void> _lookAfterRefusal(
    SyncApiClient client,
    String id,
    String? accountId,
  ) async {
    final note = await _db.notesDao.getNote(id);
    if (note == null || noteRowIsOwnedBy(note, accountId: accountId)) return;
    await _db.notesDao.forgetWriteAccess(id);
    try {
      await _lookBeforeEdit(client, note, accountId);
    } on Exception catch (error) {
      DebugLogger.warning(
        'refused-note-not-read',
        scope: 'sync/notes',
        data: {'noteId': id, 'errorType': error.runtimeType.toString()},
      );
    }
  }

  /// Returns the texts noted before.
  Future<List<String>> _setSentTexts(
    String noteId,
    Iterable<String> Function(List<String> sent) change,
  ) => _db.transaction(() async {
    final note = await _db.notesDao.getNote(noteId);
    if (note == null) return const [];
    final extra = decodeJsonMap(note.rawExtra);
    final sent = noteSentTexts(extra);
    extra[kNoteSentTextsKey] = change(sent).toList();
    await (_db.update(_db.notes)..where((t) => t.id.equals(noteId))).write(
      NotesCompanion(rawExtra: Value(jsonEncode(extra))),
    );
    return sent;
  });

  /// The content saves that send the edits stored in [data].
  List<_NoteContentSave> _contentSaves(
    String noteId,
    Map<String, dynamic> data,
  ) {
    if (noteDataHasPages(data)) {
      var pageIds = noteDirtyPageIds(data);
      // An earlier build attached recordings to the file list of a note
      // already in this shape; 0.12.5 refuses the list, so they are written
      // into the main page as links, as the server moves them.
      final Object? rawFiles = data['files'];
      final Map<String, dynamic>? linkedMain =
          rawFiles is List && rawFiles.isNotEmpty
          ? noteContentWithLinkedFiles(
              notePageContent(data, kNoteMainPageId) ??
                  noteContentWithMarkdown(null, ''),
              rawFiles,
            )
          : null;
      if (linkedMain != null && !pageIds.contains(kNoteMainPageId)) {
        pageIds = <String>[kNoteMainPageId, ...pageIds];
      }
      if (pageIds.isEmpty) {
        final single = noteSinglePageId(data);
        if (single == null) {
          // No page was edited; an edit of the combined view went to a copy.
          DebugLogger.log(
            'update-no-page-edited',
            scope: 'sync/notes',
            data: {'noteId': noteId},
          );
          return const <_NoteContentSave>[];
        }
        pageIds = <String>[single];
      }
      return <_NoteContentSave>[
        for (final pageId in pageIds)
          _NoteContentSave(
            noteContentUpdateBody(
              pageId == kNoteMainPageId && linkedMain != null
                  ? linkedMain
                  : notePageContent(data, pageId),
              pageId: pageId,
            ),
          ),
      ];
    }
    final Object? rawContent = data['content'];
    final Object? rawFiles = data['files'];
    final files = rawFiles is List ? rawFiles : null;
    // A note with no text that gained a recording has only its file list.
    if (rawContent is! Map && files == null) {
      return const <_NoteContentSave>[];
    }
    final Map<String, dynamic>? content = rawContent is Map
        ? Map<String, dynamic>.from(rawContent)
        : null;
    final pagesServer = _notePagesServer?.call();
    final linked = files == null
        ? null
        : noteContentUpdateBody(
            noteContentWithLinkedFiles(
              content ?? noteContentWithMarkdown(null, ''),
              files,
            ),
            pageId: kNoteMainPageId,
          );
    if (pagesServer == true) {
      return <_NoteContentSave>[
        _NoteContentSave(
          linked ?? noteContentUpdateBody(content, pageId: kNoteMainPageId),
        ),
      ];
    }
    return <_NoteContentSave>[
      _NoteContentSave(
        noteContentUpdateBody(content, pageId: kNoteMainPageId, files: files),
        // A server whose version is unknown may be a 0.12.5 one.
        ifRejected: pagesServer == null ? linked : null,
      ),
    ];
  }

  Future<Map<String, dynamic>?> _sendContentSave(
    SyncApiClient client,
    String noteId,
    String title,
    _NoteContentSave save,
    String? accountId,
  ) async {
    Future<Map<String, dynamic>?> send(Map<String, dynamic> body) => _save(
      client,
      noteId,
      {'title': title, ...body},
      text: noteSentText(body['data'] as Map<String, dynamic>, save.pageId),
      accountId: accountId,
    );
    try {
      return await send(save.body);
    } on SyncRejectedException catch (error) {
      final fallback = save.ifRejected;
      // A conflict is about the page, not the shape of the save.
      if (fallback == null || error.statusCode == 409) rethrow;
      DebugLogger.log(
        'update-files-moved-into-content',
        scope: 'sync/notes',
        data: {'noteId': noteId, 'status': error.statusCode},
      );
      return send(fallback);
    }
  }

  /// Whether a queued edit may still be sent, and the note as the server has
  /// it now ([there]), if it was [read]. A content edit always looks, and so
  /// does any edit of a note shared with the account, because the grant that
  /// allowed it when it was queued may be gone. Caller holds the note lock.
  /// A 404 reads as "may send" with nothing there.
  Future<({bool may, bool read, Map<String, dynamic>? there})> _lookBeforeEdit(
    SyncApiClient client,
    NoteRow note,
    String? accountId,
  ) async {
    if (noteRowIsOwnedBy(note, accountId: accountId)) {
      final may =
          noteRowWriteAccess(note, accountId: accountId) !=
          NoteWriteAccess.denied;
      final reads = may && note.dirtyData;
      return (
        may: may,
        read: reads,
        there: reads ? await client.getNoteRaw(note.id) : null,
      );
    }
    // A stored `false` is not final for a shared note: a grant restored since
    // must be seen, so shared notes always ask.
    final Map<String, dynamic>? detail;
    try {
      detail = await client.getNoteRaw(note.id);
    } on SyncTerminalException catch (error) {
      if (await _refusesNote(error)) {
        await _db.notesDao.storeNoteAccessProjection(
          note.id,
          writeAccess: false,
        );
        // The server refused the read as well: the account no longer sees it.
        if (accountId != null && accountId.isNotEmpty) {
          await _db.notesDao.retireNoteReadEvidence(
            note.id,
            accountId: accountId,
          );
        }
        return (may: false, read: true, there: null);
      }
      rethrow;
    }
    if (detail == null) return (may: true, read: true, there: null);
    await _db.notesDao.storeNoteAccessProjection(
      note.id,
      writeAccess: detail['write_access'],
      accessGrants: detail['access_grants'],
      readerId: accountId,
    );
    return (may: detail['write_access'] == true, read: true, there: detail);
  }

  /// [NoteAdapter.sendRefusedAgain]. Each account's database counts its ops from 1.
  Future<void> requeueRefusedCreates(
    Expando<Set<int>> askedIn,
    int nowEpochSeconds, {
    required bool notesAreOff,
  }) async {
    final asked = askedIn[_db] ??= {};
    if (notesAreOff) return asked.clear();
    for (final op in await _db.outboxDao.parkedOfKind(OutboxKind.noteCreate)) {
      if (asked.contains(op.seq)) continue;
      await _db.outboxDao.requeueParked(
        op.seq,
        nowEpochSeconds: nowEpochSeconds,
      );
      asked.add(op.seq);
    }
  }

  // ---- noteDelete (§7.5 analog) ----

  /// Confirms the server delete (404 already-gone is success), then purges the
  /// local rows. So it does when the server refuses (403), and the next pull
  /// brings the note as the server has it. A 401 propagates so the drainer
  /// holds the op (rows stay tombstoned).
  Future<void> pushNoteDelete(String noteId, {String? askedBy}) async {
    final client = _ownedClient();
    await _noteLocks.runExclusive(noteId, () async {
      try {
        await client.deleteNote(noteId);
      } on SyncTerminalException catch (error) {
        if (!await _refusesNote(error)) rethrow;
        final note = await _db.notesDao.dropRefusedDelete(noteId);
        final here =
            askedBy != null &&
            _currentAccountId?.call() == askedBy &&
            _client.ownedBy(_db) != null;
        _onDeleteRefused?.call(here ? note?.title.trim() : null);
        return;
      }
      _db.notesDao.noteDeletedHere(noteId);
      await _db.notesDao.purgeReconciledNote(noteId);
    });
  }

  /// Lets go of the notes whose delete a version before this one parked on a
  /// refusal, unless a newer delete is on its way: they come back as above.
  Future<void> dropRefusedDeletes() async {
    var dropped = false;
    try {
      for (final op in await _db.outboxDao.parkedOfKind(
        OutboxKind.noteDelete,
      )) {
        final noteId = op.chatId;
        if (noteId == null || !(op.lastError ?? '').contains('(403)')) continue;
        await _noteLocks.runExclusive(noteId, () async {
          final newer = await _db.outboxDao.activeForChat(
            noteId,
            domainKind: OutboxKind.noteDelete,
          );
          if (newer.isNotEmpty) return;
          await _db.notesDao.dropRefusedDelete(noteId);
          dropped = true;
        });
      }
    } finally {
      if (dropped) _onDeleteRefused?.call(null);
    }
  }

  // ---- notePin (dedicated axis) ----

  /// Drives the per-user pin to [desired] via the stateless toggle endpoint.
  /// PROBES the live state first (symmetric with the chat pin/archive paths)
  /// and toggles ONLY on a real delta, so a re-run never double-flips and no
  /// transient wrong-state window exists for a concurrent client to win. Clears
  /// the pin dirty axis on success. Does NOT touch the title/data/updated_at
  /// axes.
  Future<void> pushNotePin(String noteId, {required bool desired}) async {
    final client = _ownedClient();
    await _noteLocks.runExclusive(noteId, () async {
      final raw = await client.getNoteRaw(noteId);
      if (raw == null) {
        // 404: gone server-side; nothing to pin.
        DebugLogger.warning(
          'pin-404',
          scope: 'sync/notes',
          data: {'noteId': noteId},
        );
        // Still clear the dirty axis so a dead pin op doesn't loop forever; the
        // note is gone and reconcile will purge it.
        await _clearNotePinDirty(noteId);
        return;
      }
      var livePinned = raw['is_pinned'] == true;
      if (livePinned != desired) {
        await client.togglePinNote(noteId);
        final confirmedRaw = await client.getNoteRaw(noteId);
        if (confirmedRaw == null) {
          DebugLogger.warning(
            'pin-confirm-404',
            scope: 'sync/notes',
            data: {'noteId': noteId},
          );
          // The toggle request already completed. If the follow-up read races
          // a delete or transient 404, do not park a now-stale pin op forever;
          // reconcile will purge a genuinely missing note.
          await _clearNotePinDirty(noteId);
          return;
        }
        livePinned = confirmedRaw['is_pinned'] == true;
      }
      if (livePinned != desired) {
        DebugLogger.warning(
          'pin-confirm-mismatch',
          scope: 'sync/notes',
          data: {'noteId': noteId, 'desired': desired, 'actual': livePinned},
        );
        await _storeNotePinMirror(noteId, livePinned);
        return;
      }
      await _clearNotePinDirty(noteId);
    });
  }

  // ---- helpers ----

  /// Caller holds the note lock. Stores [serverUpdatedAt] (ns) and [title] as
  /// the server has them now, and clears the requested dirty axes, in one
  /// transaction.
  Future<void> _clearNoteDirty({
    required String noteId,
    required bool clearTitle,
    required bool clearData,
    required int serverUpdatedAt,
    required String title,
    Map<String, dynamic>? serverData,
  }) {
    return _db.transaction(() async {
      final note = await _db.notesDao.getNote(noteId);
      if (note == null) return;
      final extra = decodeJsonMap(note.rawExtra)..remove(kNoteSentTextsKey);
      await (_db.update(_db.notes)..where((t) => t.id.equals(noteId))).write(
        NotesCompanion(
          title: Value(title),
          serverUpdatedAt: Value(serverUpdatedAt),
          updatedAt: Value(serverUpdatedAt),
          rawExtra: Value(jsonEncode(extra)),
          dirtyTitle: clearTitle ? const Value(false) : const Value.absent(),
          dirtyData: clearData ? const Value(false) : const Value.absent(),
          data: serverData == null
              ? const Value.absent()
              : Value(jsonEncode(serverData)),
        ),
      );
    });
  }

  Future<void> _clearNotePinDirty(String noteId) {
    _db.notesDao.notePinnedHere(noteId);
    return (_db.update(_db.notes)..where((t) => t.id.equals(noteId))).write(
      const NotesCompanion(dirtyPinned: Value(false)),
    );
  }

  Future<void> _storeNotePinMirror(String noteId, bool isPinned) {
    _db.notesDao.notePinnedHere(noteId);
    return (_db.update(_db.notes)..where((t) => t.id.equals(noteId))).write(
      NotesCompanion(
        isPinned: Value(isPinned),
        dirtyPinned: const Value(false),
      ),
    );
  }
}

/// One content save of a note: the update body, and the body to send instead
/// if the server refuses this one.
class _NoteContentSave {
  const _NoteContentSave(this.body, {this.ifRejected});

  final Map<String, dynamic> body;
  final Map<String, dynamic>? ifRejected;

  String get pageId => body['page_id'] as String;

  /// This save for the page as [there] has it: Open WebUI 0.12.5 and later
  /// refuse it (409) if the page's text was changed since, and the next try
  /// looks again.
  _NoteContentSave on(Map<String, dynamic>? there) {
    final Object? data = there?['data'];
    final revision = data is Map<String, dynamic>
        ? notePageRevision(data, pageId)
        : null;
    if (revision == null) return this;
    return _NoteContentSave(
      {...body, 'page_revision': revision},
      ifRejected: switch (ifRejected) {
        final other? => {...other, 'page_revision': revision},
        null => null,
      },
    );
  }
}

/// [adoptSentNote] for the account signed in now ([account]), which must still
/// be the one that [raw] is of.
Future<void> _adoptOwn(
  AppDatabase db,
  IdRemapper remapper, {
  required OutboxOp create,
  required Map<String, dynamic> raw,
  required String? Function()? account,
}) {
  final reader = account?.call();
  if (noteOwnerId(raw) != reader) throw const _NoteSessionUnavailable();
  return adoptSentNote(
    db,
    remapper,
    create: create,
    raw: raw,
    readerId: reader,
  );
}

final class _NoteSessionUnavailable implements OutboxDeferralException {
  const _NoteSessionUnavailable();
}
