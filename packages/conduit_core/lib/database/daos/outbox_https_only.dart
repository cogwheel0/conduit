import 'package:drift/drift.dart';

import '../app_database.dart';
import 'outbox_dao.dart';

/// The last error of an op whose server sends its http address on to https
/// (`redirectsToDefaultHttps`), so that what is sent there never arrives. The outbox
/// has no column for why an op waits.
const String kHttpsOnlyError = 'ServerTakesHttpsOnly';

extension OutboxHttpsOnlyRelease on OutboxDao {
  /// Makes due the pending ops that met such a redirect, and no other: the
  /// server may be reached at another address now.
  Future<void> releaseHttpsOnly({required int nowEpochSeconds}) =>
      (update(outboxOps)..where(
            (t) =>
                t.status.equals(OutboxStatus.pending) &
                t.lastError.equals(kHttpsOnlyError),
          ))
          .write(OutboxOpsCompanion(nextAttemptAt: Value(nowEpochSeconds)));
}
