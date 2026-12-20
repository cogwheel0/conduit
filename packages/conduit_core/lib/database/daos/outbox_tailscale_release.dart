import 'package:drift/drift.dart';

import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';

import '../app_database.dart';
import 'outbox_dao.dart';

/// The outbox has no column for why an op waits, so an op a Tailscale
/// refusal held carries this mark as its last error: the one writer is
/// [tailscaleHeldError], the readers [OutboxTailscaleRelease] and
/// [isTailscaleHeld].
const String _heldMark = 'TailscaleRouteRefused(';

/// The last error of an op [refusal] held.
String tailscaleHeldError(TailscaleRouteRefused refusal) =>
    '$_heldMark${refusal.reason.name})';

/// Whether [lastError] is an op's that a Tailscale refusal held.
bool isTailscaleHeld(String? lastError) =>
    lastError?.startsWith(_heldMark) ?? false;

extension OutboxTailscaleRelease on OutboxDao {
  /// Makes due the pending ops a Tailscale refusal put off
  /// ([tailscaleHeldError]), and no other: one waiting out a delay after
  /// another failure keeps it (#1860).
  Future<void> releaseTailscaleRefused({required int nowEpochSeconds}) {
    return (update(outboxOps)..where(
          (t) =>
              t.status.equals(OutboxStatus.pending) &
              t.lastError.like('$_heldMark%'),
        ))
        .write(OutboxOpsCompanion(nextAttemptAt: Value(nowEpochSeconds)));
  }
}
