import 'dart:math' as math;

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart' show asNs;

import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/sync/chat_locks.dart';

import 'package:conduit_core/sync/clock.dart';

import 'package:conduit_core/sync/deletion_reconcile.dart'
    show
        ReconcileReason,
        ReconcileResult,
        kReconcileMinIntervalSeconds,
        kReconcileMaxPurgeFraction,
        kReconcileMinCandidatesForValve,
        reconcileValveSample;
import 'package:conduit_core/sync/missing_chat_bodies.dart'
    show isFailureOfAll, kMostUnreadable;
import 'package:conduit_core/sync/sends_ahead.dart' show forLocked;
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart';

/// §7.5 deletion reconcile for NOTES — the flat-document analogue of
/// [DeletionReconcile]. Absence from the (single, unpaginated) note list is not
/// a delete signal on its own; a candidate is purged ONLY after [getNoteRaw]
/// confirms it is gone (null). Shares the chat reconcile's throttle interval,
/// safety valve, and session-liveness guard, but under its OWN sync_meta gate
/// key and over the note list/probe endpoints.
///
/// A listed note this device lacks, or holds an older copy of, is read and
/// stored, and one it kept from this account is shown again. Open WebUI shares a
/// note without changing its date, so one shared with this account can be older
/// than the watermark, and no pull reads it.
///
/// Reuses [ReconcileReason]/[ReconcileResult] from the chat reconcile.
class NoteDeletionReconcile {
  NoteDeletionReconcile({
    required SyncApiClient client,
    required AppDatabase db,
    required NoteLocks locks,
    required SyncClock clock,
    String? Function()? readerAccountId,
    Future<bool> Function(Set<String> noteIds)? recordingWaits,
    SyncEntityAdapter? adapter,
    required Set<String> goneOnce,
  }) : _client = client,
       _db = db,
       _locks = locks,
       _clock = clock,
       _readerAccountId = readerAccountId,
       _recordingWaits = recordingWaits,
       _adapter = adapter,
       _goneOnce = goneOnce;

  final SyncApiClient _client;
  final AppDatabase _db;
  final NoteLocks _locks;
  final SyncClock _clock;

  /// Reads and stores the notes this device lacks; without one none is.
  final SyncEntityAdapter? _adapter;

  /// The notes a 404 was the answer for since the last full list, which begins
  /// the count anew: one listed again may have changed. The caller passes the
  /// same set to each run of a session; a new one only asks once more.
  final Set<String> _goneOnce;

  /// The signed-in account this reconcile was built for, or null once that
  /// session has ended (or when it was built for no account). A refusal is
  /// read evidence only against the account that was signed in when the run
  /// began, and only while it still is.
  final String? Function()? _readerAccountId;

  /// Whether a recording made here still waits for the note that is known by
  /// these ids. It throws while that can't be told ([_waits]).
  final Future<bool> Function(Set<String> noteIds)? _recordingWaits;

  /// Null when it can't be told. Neither answer will do then: a no may lose a
  /// recording, and a yes leaves a copy, which goes to the server as a note
  /// its owner had deleted there.
  Future<bool?> _waits(String noteId) async {
    final ask = _recordingWaits;
    if (ask == null) return false;
    try {
      return await ask(await _db.syncMetaDao.noteIdsLeadingTo(noteId));
    } catch (error, stackTrace) {
      DebugLogger.error(
        'note-reconcile-recordings-unread',
        scope: 'sync/reconcile',
        error: error,
        stackTrace: stackTrace,
        data: {'noteId': noteId},
      );
      return null;
    }
  }

  /// [foundGone] is a note that Open WebUI just answered a 404 for. Missing from
  /// the list too, it goes before anything else is asked for: somebody has it
  /// open.
  Future<ReconcileResult> run(
    ReconcileReason reason, {
    String? foundGone,
  }) async {
    final reader = _readerAccountId?.call();
    final now = _clock.nowEpochSeconds();
    if (reason == ReconcileReason.background) {
      final last = await _db.syncMetaDao.getNotesLastFullReconcileAt();
      if (now - last < kReconcileMinIntervalSeconds) {
        DebugLogger.log(
          'note-reconcile-throttled',
          scope: 'sync/reconcile',
          data: {'last': last, 'now': now},
        );
        await _readAgain(reader);
        return const ReconcileResult(ran: false);
      }
    }

    // 1. Enumerate the COMPLETE server note id set. The note list endpoint is
    //    a single unpaginated call returning (items, featureEnabled). A list
    //    failure aborts WITHOUT advancing the throttle so a transient error can
    //    never false-delete; feature-disabled is a completed no-op and advances
    //    the gate so background cycles do not keep probing servers with notes
    //    disabled.
    final Map<String, int?> listed;
    final bool featureEnabled;
    try {
      final (items, enabled) = await _client.getNoteListRaw();
      featureEnabled = enabled;
      listed = {
        for (final item in items)
          if (item['id'] case final String id when id.isNotEmpty)
            id: asNs(item['updated_at']),
      };
    } catch (error, stackTrace) {
      DebugLogger.error(
        'note-reconcile-enumerate-failed',
        scope: 'sync/reconcile',
        error: error,
        stackTrace: stackTrace,
      );
      return const ReconcileResult(ran: false);
    }
    if (!featureEnabled) {
      // Notes feature off is not a deletion of everything. Verify the broader
      // session is alive before advancing the throttle.
      try {
        await _client.getChatListPage(1);
      } catch (error, stackTrace) {
        DebugLogger.warning(
          'note-reconcile-feature-disabled-session-dead',
          scope: 'sync/reconcile',
          data: {'error': error.toString(), 'stack': stackTrace.toString()},
        );
        return const ReconcileResult(ran: false);
      }
      await _db.syncMetaDao.setNotesLastFullReconcileAt(now);
      return const ReconcileResult(ran: true);
    }

    // 2. Diff against local server-keyed, non-tombstoned notes.
    var purged = 0;
    if (foundGone != null && !listed.containsKey(foundGone)) {
      await _locks.runExclusive(foundGone, () async {
        final row = await _db.notesDao.getNote(foundGone);
        if (row == null || row.deleted) return;
        if (await _letGo(foundGone, reader) == _Left.gone) purged++;
      });
    }
    final localServerIds = await _db.notesDao.allServerNoteIds();
    final candidates = [
      for (final id in localServerIds)
        if (!listed.containsKey(id)) id,
    ];
    await _showListed(listed, reader);
    // One that could not be read is asked for with the next sync, without the
    // list.
    _goneOnce.clear();
    final unread = await _read(await _missing(listed));
    if (_readerAccountId?.call() == reader) {
      await _db.syncMetaDao.setNotesStillToRead(reader, unread);
    }
    if (candidates.isEmpty) {
      await _db.syncMetaDao.setNotesLastFullReconcileAt(now);
      return ReconcileResult(ran: true, purged: purged);
    }

    // 3. Safety valve: an implausibly-LARGE candidate set (above an absolute
    //    floor AND a large fraction) purges only after a sample of it is
    //    confirmed gone. The floor keeps a small-library note deletion off
    //    this path.
    if (candidates.length >
            math.max(
              kReconcileMinCandidatesForValve,
              localServerIds.length * kReconcileMaxPurgeFraction,
            ) &&
        !await _sampleConfirmsGone(candidates, localServerIds.length)) {
      return ReconcileResult(
        ran: true,
        candidates: candidates.length,
        purged: purged,
        aborted: true,
      );
    }

    // 4. Probe + purge under each note's lock. getNoteRaw returns null only
    //    when the note is gone (404). A 403 is the server refusing this account
    //    the note, which neither ends the session nor deletes the note: the
    //    account's cached read evidence is retired and the run carries on. Any
    //    other terminal failure (401) aborts the run with no throttle advance.
    //    The list fetch above is the single liveness/feature check for this
    //    run; unlike chats, note 404 is not ambiguous with auth failure, so
    //    per-candidate full-list checks would only add O(library * candidates)
    //    work.
    var skipped = 0;
    var sessionDead = false;
    var unknown = false;
    for (final id in candidates) {
      if (sessionDead) {
        skipped++;
        continue;
      }
      final client = await forLocked(_client);
      await _locks.runExclusive(id, () async {
        bool gone;
        try {
          gone = (await client.getNoteRaw(id)) == null;
        } on SyncTerminalException catch (error, stackTrace) {
          if (error.statusCode == 403) {
            DebugLogger.log(
              'note-reconcile-read-refused',
              scope: 'sync/reconcile',
              data: {'noteId': id},
            );
            await _retireRefusedReader(id, reader);
            skipped++;
            return;
          }
          DebugLogger.warning(
            'note-reconcile-aborted-terminal-probe',
            scope: 'sync/reconcile',
            data: {
              'noteId': id,
              'status': error.statusCode,
              'message': error.message,
            },
          );
          DebugLogger.error(
            'note-reconcile-probe-terminal',
            scope: 'sync/reconcile',
            error: error,
            stackTrace: stackTrace,
            data: {'noteId': id},
          );
          sessionDead = true;
          skipped++;
          return;
        } catch (error, stackTrace) {
          DebugLogger.error(
            'note-reconcile-probe-error',
            scope: 'sync/reconcile',
            error: error,
            stackTrace: stackTrace,
            data: {'noteId': id},
          );
          skipped++;
          return;
        }
        if (!gone) {
          skipped++;
          return;
        }
        switch (await _letGo(id, reader)) {
          case _Left.gone:
            purged++;
          case _Left.unknown:
            unknown = true;
            skipped++;
          case _Left.sessionOver:
            sessionDead = true;
            skipped++;
        }
      });
    }

    if (sessionDead) {
      return ReconcileResult(
        ran: true,
        candidates: candidates.length,
        purged: purged,
        skipped: skipped,
        aborted: true,
      );
    }

    // A note left for want of an answer is asked about with the next sync, not
    // a day later.
    if (!unknown) {
      await _db.syncMetaDao.setNotesLastFullReconcileAt(now);
    }
    return ReconcileResult(
      ran: true,
      candidates: candidates.length,
      purged: purged,
      skipped: skipped,
    );
  }

  /// Note [id], which is gone from the server, leaves this device. Caller holds
  /// the note lock.
  Future<_Left> _letGo(String id, String? reader) async {
    // Asked right before: a recording filed later is one of a note that is
    // gone.
    final waits = await _waits(id);
    if (waits == null) return _Left.unknown;
    // The session ended meanwhile: a copy would have no owner to name.
    if (_readerAccountId?.call() != reader) return _Left.sessionOver;
    await _db.notesDao.letGoneNoteGo(
      id,
      recordingWaits: waits,
      accountId: reader,
    );
    DebugLogger.log(
      'note-reconcile-purged',
      scope: 'sync/reconcile',
      data: {'noteId': id},
    );
    return _Left.gone;
  }

  /// The list is the server's answer to which notes [reader] may read, as a
  /// pull takes it: those of it held here and kept from them are shown.
  Future<void> _showListed(Map<String, int?> listed, String? reader) async {
    if (reader == null || reader.isEmpty) return;
    for (final id in await _db.notesDao.noteIdsHiddenFrom(reader)) {
      if (!listed.containsKey(id)) continue;
      await _locks.runExclusive(id, () async {
        if (_readerAccountId?.call() != reader) return;
        await _db.notesDao.storeNoteAccessProjection(id, readerId: reader);
      });
    }
  }

  /// The notes of [listed] that are not here, and not deleted here either, or
  /// that are newer than the copy held here.
  Future<List<String>> _missing(Map<String, int?> listed) async {
    final held = await _db.notesDao.heldNoteDates();
    bool older(int? here, int? there) =>
        here != null && there != null && here < there;
    return [
      for (final MapEntry(key: id, value: date) in listed.entries)
        if (!held.containsKey(id) || older(held[id], date)) id,
    ];
  }

  /// Asks for the notes the last full list named and nobody could read yet.
  Future<void> _readAgain(String? reader) async {
    final ids = await _db.syncMetaDao.getNotesStillToRead(reader);
    if (ids.isEmpty) return;
    final unread = await _read(ids);
    if (_readerAccountId?.call() != reader) return;
    await _db.syncMetaDao.setNotesStillToRead(reader, unread);
  }

  /// Reads and stores [ids], and returns those still to be read, the ones that
  /// failed last. A failure that is not the note's own ends it, and so do
  /// [kMostUnreadable] that are. The server's 403 is an answer. Its 404, for a
  /// note it has just listed, can be a proxy's: the second one is an answer.
  Future<List<String>> _read(List<String> ids) async {
    final adapter = _adapter;
    if (adapter == null) return const [];
    var next = 0;
    var goesOn = true;
    var unreadable = 0;
    final failed = <String>[];
    Future<void> worker() async {
      while (goesOn && unreadable < kMostUnreadable && next < ids.length) {
        final id = ids[next++];
        try {
          final raw = await adapter.fetchRaw(id);
          if (raw != null) {
            await adapter.mergeServer(raw);
          } else {
            unreadable++;
            if (_goneOnce.add(id)) failed.add(id);
          }
        } catch (error, stackTrace) {
          if (error is SyncTerminalException && error.statusCode == 403) {
            continue;
          }
          failed.add(id);
          unreadable++;
          if (isFailureOfAll(error)) goesOn = false;
          DebugLogger.error(
            'note-reconcile-missing-unread',
            scope: 'sync/reconcile',
            error: error,
            stackTrace: stackTrace,
            data: {'noteId': id},
          );
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < kAdapterPullFetchConcurrency; i++) worker(),
    ]);
    return [...ids.skip(next), ...failed];
  }

  /// Whether every probe in [reconcileValveSample] of [candidates] answers
  /// 404. A note that still exists or any probe failure, a 401 included,
  /// means no.
  ///
  /// A 403 is the server refusing this account a note it still holds, which
  /// says nothing about the others, so the next unsampled candidate is probed
  /// in its place. If the candidates run out first, every one of them was
  /// probed and none still exists or failed, so the run goes on: the loop
  /// purges only the notes it confirms gone again.
  Future<bool> _sampleConfirmsGone(List<String> candidates, int local) async {
    final sample = reconcileValveSample(candidates);
    final sampled = sample.toSet();
    var confirmed = 0;
    for (final id in [
      ...sample,
      ...candidates.where((id) => !sampled.contains(id)),
    ]) {
      if (confirmed == sample.length) break;
      Object probe;
      try {
        if (await _client.getNoteRaw(id) == null) {
          confirmed++;
          continue;
        }
        probe = 'exists';
      } on SyncTerminalException catch (error) {
        if (error.statusCode == 403) continue;
        probe = error.statusCode ?? 'terminal';
      } catch (error) {
        probe = error.runtimeType.toString();
      }
      DebugLogger.warning(
        'note-reconcile-aborted-safety-valve',
        scope: 'sync/reconcile',
        data: {
          'candidates': candidates.length,
          'local': local,
          'noteId': id,
          'probe': probe,
        },
      );
      return false;
    }
    return true;
  }

  /// Retires [reader]'s cached read evidence for note [id] after the server
  /// refused that account the note. Caller holds the note lock. Only the
  /// evidence changes (see [NotesDao.retireNoteReadEvidence]): the row, its
  /// draft, the queue and other accounts' evidence stay. The refusal speaks for
  /// [reader] only while that account is still the signed-in one: once the
  /// session has moved on, a held probe or lock wait may have been answered for
  /// the next account, so nothing is retired.
  Future<void> _retireRefusedReader(String id, String? reader) async {
    if (reader == null || reader.isEmpty) return;
    if (_readerAccountId?.call() != reader) return;
    await _db.notesDao.retireNoteReadEvidence(id, accountId: reader);
  }
}

/// What came of a note that is gone from the server: it left, whether a recording
/// waits for it can't be told, or the session ended.
enum _Left { gone, unknown, sessionOver }
