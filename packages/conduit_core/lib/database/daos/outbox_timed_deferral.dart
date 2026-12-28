import 'dart:convert';
import 'dart:math' show min;

import 'package:conduit_core/database/app_database.dart';
import 'package:drift/drift.dart';

import 'outbox_dao.dart';
import 'outbox_tailscale_release.dart';

/// The last error of an op put off for a time of its own
/// (`TimedOutboxDeferral`). The outbox has no column for why an op waits, and
/// this one is to be drained again as it comes due, after a restart too.
const String kTimedDeferral = 'deferred for a time';

/// Begins the last error of an op put off until something else is over, another
/// reply in its chat say. However it fared before, it is not one to be tried
/// again at a time of its own.
const String kUntimedDeferral = 'deferred: ';

/// Whether [op] was tried or put off before, and not for a time of its own.
bool isTriedAgain(OutboxOp op) =>
    op.lastError != null && op.lastError != kTimedDeferral;

/// How long a note is left alone before what was written in an open editor is
/// sent, and how long it waits at most while somebody writes on. Open WebUI
/// keeps a version of the note for each save.
const int kNoteRestSeconds = 5;
const int kNoteLongestWaitSeconds = 30;

/// When the update began to wait, in the payload of a `noteUpdate` op. A later
/// edit is merged into the op and leaves it. It is there until the note or the
/// app is left: while it is, the note is open in an editor.
const String _waitsSinceKey = 'waits_since';

extension OutboxTimedDeferral on OutboxDao {
  /// Puts the update of note [noteId] that was just queued off until the note
  /// has rested. One that was tried before keeps its own time. Runs in the
  /// transaction that queued it.
  ///
  /// The last of them, which has the edit: a push that was cut short leaves an
  /// earlier one behind.
  Future<void> letNoteRest(
    String noteId, {
    required int nowEpochSeconds,
  }) async {
    final op =
        await (select(outboxOps)..where(
              (t) =>
                  t.chatId.equals(noteId) &
                  t.kind.equals(OutboxKind.noteUpdate.name) &
                  t.status.equals(OutboxStatus.pending) &
                  t.attempts.equals(0) &
                  (t.lastError.isNull() | t.lastError.equals(kTimedDeferral)),
            )
              ..orderBy([(t) => OrderingTerm.desc(t.seq)])
              ..limit(1))
            .getSingleOrNull();
    if (op == null) return;
    final payload = jsonDecode(op.payload) as Map<String, dynamic>;
    final since = switch (payload[_waitsSinceKey]) {
      final int since when since <= nowEpochSeconds => since,
      _ => nowEpochSeconds,
    };
    final due = min(
      nowEpochSeconds + kNoteRestSeconds,
      since + kNoteLongestWaitSeconds,
    );
    await (update(outboxOps)..where((t) => t.seq.equals(op.seq))).write(
      OutboxOpsCompanion(
        payload: Value(jsonEncode({...payload, _waitsSinceKey: since})),
        lastError: const Value(kTimedDeferral),
        nextAttemptAt: Value(due),
      ),
    );
    await _putCopiesOff(noteId, due);
  }

  /// Puts the new conflict copies of note [noteId] off for the longest wait if
  /// the edit they come from was made in an editor that is still open: written
  /// on in, it uses them again (`NotesDao.keepInConflictCopy`). Runs in the
  /// transaction that made them.
  Future<void> letNewCopiesRest(
    String noteId, {
    required int nowEpochSeconds,
  }) async {
    final ops = await activeForChat(noteId, domainKind: OutboxKind.noteUpdate);
    if (!ops.any(
      (op) => (jsonDecode(op.payload) as Map).containsKey(_waitsSinceKey),
    )) {
      return;
    }
    await _putCopiesOff(noteId, nowEpochSeconds + kNoteLongestWaitSeconds);
  }

  /// Until [due], or until they were to go before. Not one tried before.
  Future<void> _putCopiesOff(String noteId, int due) {
    final notes = attachedDatabase.notes;
    final copies = selectOnly(notes)
      ..addColumns([notes.id])
      ..where(notes.conflictOf.equals(noteId) & notes.id.like('local:%'));
    return (update(outboxOps)..where(
          (t) =>
              t.chatId.isInQuery(copies) &
              t.kind.equals(OutboxKind.noteCreate.name) &
              t.status.equals(OutboxStatus.pending) &
              t.attempts.equals(0) &
              (t.lastError.isNull() |
                  t.lastError.equals(kTimedDeferral) &
                      t.nextAttemptAt.isBiggerThanValue(due)),
        ))
        .write(
          OutboxOpsCompanion(
            lastError: const Value(kTimedDeferral),
            nextAttemptAt: Value(due),
          ),
        );
  }

  /// The note or the app is left: makes the updates that let their notes rest
  /// due now, and the conflict copies that wait with them. False when there is
  /// none.
  Future<bool> endNoteRests({
    required int nowEpochSeconds,
  }) => transaction(() async {
    const kinds = [OutboxKind.noteUpdate, OutboxKind.noteCreate];
    await customUpdate(
      "UPDATE outbox_ops SET payload = json_remove(payload, '\$.$_waitsSinceKey') "
      'WHERE kind = ?',
      variables: [Variable.withString(OutboxKind.noteUpdate.name)],
      updates: {outboxOps},
      updateKind: UpdateKind.update,
    );
    final due =
        await (update(outboxOps)..where(
              (t) =>
                  t.kind.isIn([for (final kind in kinds) kind.name]) &
                  t.status.equals(OutboxStatus.pending) &
                  t.lastError.equals(kTimedDeferral),
            ))
            .write(OutboxOpsCompanion(nextAttemptAt: Value(nowEpochSeconds)));
    return due > 0;
  });

  /// Makes due what waits for something here ([kUntimedDeferral]).
  Future<void> releaseUntimed({required int nowEpochSeconds}) =>
      (update(outboxOps)..where(
            (t) =>
                t.status.equals(OutboxStatus.pending) &
                t.lastError.like('$kUntimedDeferral%'),
          ))
          .write(OutboxOpsCompanion(nextAttemptAt: Value(nowEpochSeconds)));

  /// When the first op put off with [kTimedDeferral] is due, or null when none
  /// waits so. One put off again for another reason (offline) waits for that,
  /// and a note's update behind an earlier change of the note for that one's
  /// time.
  Future<int?> earliestTimedDeferral() async {
    final due = outboxOps.nextAttemptAt.min();
    final earlier = alias(outboxOps, 'earlier');
    final heldUp = existsQuery(
      selectOnly(earlier)
        ..addColumns([earlier.seq])
        ..where(
          earlier.chatId.equalsExp(outboxOps.chatId) &
              earlier.seq.isSmallerThan(outboxOps.seq) &
              earlier.kind.isIn([
                OutboxKind.noteCreate.name,
                OutboxKind.noteUpdate.name,
                OutboxKind.notePin.name,
              ]) &
              (earlier.status.equals(OutboxStatus.failed) &
                      earlier.kind.equals(OutboxKind.noteUpdate.name).not() |
                  earlier.status.equals(OutboxStatus.pending) &
                      earlier.nextAttemptAt.isBiggerThan(
                        outboxOps.nextAttemptAt,
                      )),
        ),
    );
    final query = selectOnly(outboxOps)
      ..addColumns([due])
      ..where(
        outboxOps.status.equals(OutboxStatus.pending) &
            outboxOps.lastError.equals(kTimedDeferral) &
            (outboxOps.kind.equals(OutboxKind.noteUpdate.name) & heldUp).not(),
      );
    return (await query.getSingle()).read(due);
  }

  /// When each op that has failed is due again, by its seq, of those due after
  /// [nowEpochSeconds], and each that waits as if offline: that can be for the
  /// server to answer (`RefusalUnconfirmed`), which nothing else tells.
  Future<Map<int, int>> retriesAfter(int nowEpochSeconds) async {
    final failed =
        await (select(outboxOps)..where(
              (t) =>
                  t.status.equals(OutboxStatus.pending) &
                  (t.attempts.isBiggerThanValue(0) |
                      t.lastError.equals('offline')) &
                  t.nextAttemptAt.isBiggerThanValue(nowEpochSeconds) &
                  t.lastError.isNotValue(kTimedDeferral) &
                  t.lastError.like('$kUntimedDeferral%').not(),
            ))
            .get();
    return {
      for (final op in failed)
        if (!isTailscaleHeld(op.lastError)) op.seq: op.nextAttemptAt!,
    };
  }
}
