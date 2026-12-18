import 'package:drift/drift.dart';

import '../app_database.dart';
import 'outbox_dao.dart';

extension OutboxTailscaleRelease on OutboxDao {
  /// Makes due the pending ops a Tailscale refusal put off (their last error
  /// is the refusal's text, `TailscaleRouteRefused(...)`), and no other: one
  /// waiting out a delay after another failure keeps it (#1860).
  Future<void> releaseTailscaleRefused({required int nowEpochSeconds}) {
    return (update(outboxOps)..where(
          (t) =>
              t.status.equals(OutboxStatus.pending) &
              t.lastError.like('TailscaleRouteRefused(%'),
        ))
        .write(OutboxOpsCompanion(nextAttemptAt: Value(nowEpochSeconds)));
  }
}
