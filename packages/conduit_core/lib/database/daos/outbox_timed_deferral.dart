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

extension OutboxTimedDeferral on OutboxDao {
  /// Makes due what waits for something here ([kUntimedDeferral]).
  Future<void> releaseUntimed({required int nowEpochSeconds}) =>
      (update(outboxOps)..where(
            (t) =>
                t.status.equals(OutboxStatus.pending) &
                t.lastError.like('$kUntimedDeferral%'),
          ))
          .write(OutboxOpsCompanion(nextAttemptAt: Value(nowEpochSeconds)));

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
