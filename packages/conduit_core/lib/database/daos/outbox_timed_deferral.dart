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
/// edit is merged into the op and leaves it.
const String _waitsSinceKey = 'waits_since';

extension OutboxTimedDeferral on OutboxDao {
  /// Puts the update of note [noteId] that was just queued off until the note
  /// has rested. One that was tried before keeps its own time. Runs in the
  /// transaction that queued it.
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
            ))
            .getSingleOrNull();
    if (op == null) return;
    final payload = jsonDecode(op.payload) as Map<String, dynamic>;
    final since = switch (payload[_waitsSinceKey]) {
      final int since when since <= nowEpochSeconds => since,
      _ => nowEpochSeconds,
    };
    await (update(outboxOps)..where((t) => t.seq.equals(op.seq))).write(
      OutboxOpsCompanion(
        payload: Value(jsonEncode({...payload, _waitsSinceKey: since})),
        lastError: const Value(kTimedDeferral),
        nextAttemptAt: Value(
          min(
            nowEpochSeconds + kNoteRestSeconds,
            since + kNoteLongestWaitSeconds,
          ),
        ),
      ),
    );
  }

  /// Makes the updates that let their notes rest due now. False when there is
  /// none.
  Future<bool> endNoteRests({required int nowEpochSeconds}) async =>
      await (update(outboxOps)..where(
            (t) =>
                t.kind.equals(OutboxKind.noteUpdate.name) &
                t.status.equals(OutboxStatus.pending) &
                t.lastError.equals(kTimedDeferral),
          ))
          .write(OutboxOpsCompanion(nextAttemptAt: Value(nowEpochSeconds))) >
      0;

  /// When the first op put off with [kTimedDeferral] is due, or null when none
  /// waits so. One put off again for another reason (offline) waits for that.
  Future<int?> earliestTimedDeferral() async {
    final due = outboxOps.nextAttemptAt.min();
    final query = selectOnly(outboxOps)
      ..addColumns([due])
      ..where(
        outboxOps.status.equals(OutboxStatus.pending) &
            outboxOps.lastError.equals(kTimedDeferral),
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
