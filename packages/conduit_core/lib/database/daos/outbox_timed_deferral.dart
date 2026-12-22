import 'package:drift/drift.dart';

import 'outbox_dao.dart';

/// The last error of an op put off for a time of its own
/// (`TimedOutboxDeferral`). The outbox has no column for why an op waits, and
/// this one is to be drained again as it comes due, after a restart too.
const String kTimedDeferral = 'deferred for a time';

extension OutboxTimedDeferral on OutboxDao {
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
}
