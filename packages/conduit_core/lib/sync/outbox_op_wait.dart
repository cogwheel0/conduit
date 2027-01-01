import 'dart:async';

import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart'
    show decodeOutboxPayload;
import 'package:drift/drift.dart';

extension OutboxOpWait on OutboxDao {
  /// Completes once [op], as it was read, is done, has failed or was tried
  /// once more, or once [orUntil] completes.
  Future<void> untilTried(OutboxOp op, {required Future<void> orUntil}) async {
    final tried = Completer<void>();
    void end([Object? _]) {
      if (!tried.isCompleted) tried.complete();
    }

    final watch = watchOpBySeq(op.seq).listen(
      (now) {
        // Not its next-attempt time: a re-arm (the connection back, a
        // manual retry) moves that without trying anything.
        if (now == null ||
            now.status == OutboxStatus.failed ||
            now.attempts != op.attempts) {
          end();
        }
      },
      onError: end,
      onDone: end,
    );
    try {
      await Future.any<void>([orUntil, tried.future]);
    } finally {
      unawaited(watch.cancel().catchError((Object _) {}));
    }
  }

  /// The newest change of what folder [folderId] tells its chats (its prompt, models or
  /// knowledge) that is being sent or is due. Null for none, and for one put off: when
  /// that goes out again is not known.
  Future<OutboxOp?> dueFolderData(String folderId) async {
    final ops =
        await (select(outboxOps)
              ..where(
                (op) =>
                    op.kind.equals(OutboxKind.folderUpsert.name) &
                    op.chatId.equals(folderId) &
                    op.status.isIn([
                      OutboxStatus.pending,
                      OutboxStatus.inFlight,
                    ]),
              )
              ..orderBy([(op) => OrderingTerm.desc(op.seq)]))
            .get();
    final seconds =
        clock.now().millisecondsSinceEpoch ~/ Duration.millisecondsPerSecond;
    for (final op in ops) {
      if (decodeOutboxPayload(op.payload)['data'] is! Map) continue;
      final due =
          op.status == OutboxStatus.inFlight ||
          (op.nextAttemptAt ?? 0) <= seconds;
      return due ? op : null;
    }
    return null;
  }

  /// Has parked op [seq] sent again, as if it had not been tried.
  Future<void> sendAgain(int seq) =>
      (update(outboxOps)..where((t) => t.seq.equals(seq))).write(
        const OutboxOpsCompanion(
          status: Value(OutboxStatus.pending),
          attempts: Value(0),
          nextAttemptAt: Value(null),
        ),
      );
}
