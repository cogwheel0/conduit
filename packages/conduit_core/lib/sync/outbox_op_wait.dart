import 'dart:async';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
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
}

extension OutboxTakeBack on OutboxDao {
  /// Takes back update [seq] of a chat, unless it is on its way or carries a
  /// change made here.
  Future<void> takeBackBareUpdate(int seq) => customUpdate(
    'DELETE FROM outbox_ops WHERE seq = ? AND status <> ? '
    "AND json_remove(payload, '\$.v', '\$.$kUpdateChatBranchEditKey') = '{}' "
    'AND NOT EXISTS(SELECT 1 FROM chats WHERE id = outbox_ops.chat_id '
    'AND dirty = 1) '
    'AND NOT EXISTS(SELECT 1 FROM messages '
    'WHERE messages.chat_id = outbox_ops.chat_id AND messages.dirty = 1)',
    variables: [
      Variable.withInt(seq),
      Variable.withString(OutboxStatus.inFlight),
    ],
    updates: {outboxOps},
    updateKind: UpdateKind.delete,
  );
}
