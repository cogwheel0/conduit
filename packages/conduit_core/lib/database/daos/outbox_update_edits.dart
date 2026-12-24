import 'dart:convert';

import 'package:drift/drift.dart';

import '../app_database.dart';
import 'outbox_dao.dart';

extension OutboxUpdateEdits on OutboxDao {
  /// Adds [flags] to `updateChat` op [seq], claimed or not, so a retry of it
  /// carries them. An unversioned op already covers the envelope fields.
  Future<void> addUpdateChatEdits(int seq, Set<String> flags) {
    return transaction(() async {
      final op = await (select(
        outboxOps,
      )..where((t) => t.seq.equals(seq))).getSingleOrNull();
      if (op == null || op.kind != OutboxKind.updateChat.name) return;
      final payload = jsonDecode(op.payload) as Map<String, dynamic>;
      if (!payload.containsKey('v')) return;
      final merged = {...payload, for (final flag in flags) flag: true};
      ChatUpdateEdits.validate(merged);
      await (update(outboxOps)..where((t) => t.seq.equals(seq))).write(
        OutboxOpsCompanion(payload: Value(jsonEncode(merged))),
      );
    });
  }

  /// Has the refused changes of chat [chatId] tried again where they stand in
  /// the queue: what waits behind them may need them first. The new change
  /// asked for joins them.
  Future<void> reviveParkedUpdates(String chatId) =>
      (update(outboxOps)..where(
            (t) =>
                t.chatId.equals(chatId) &
                t.kind.equals(OutboxKind.updateChat.name) &
                t.status.equals(OutboxStatus.failed),
          ))
          .write(
            const OutboxOpsCompanion(
              status: Value(OutboxStatus.pending),
              attempts: Value(0),
              nextAttemptAt: Value(null),
              lastError: Value(null),
            ),
          );

  /// The folders whose opening or closing in the sidebar the server has not
  /// confirmed yet: a `folderUpsert` carrying `isExpanded` that is pending, in
  /// flight or parked. A pull keeps such a folder's local `is_expanded`.
  Future<Set<String>> folderIdsWithUnsentExpandedEdit() async {
    final ops = await (select(
      outboxOps,
    )..where((t) => t.kind.equals(OutboxKind.folderUpsert.name))).get();
    return {
      for (final op in ops)
        if (op.chatId case final id?)
          if (jsonDecode(op.payload) case final Map payload
              when payload.containsKey(kFolderExpandedKey))
            id,
    };
  }
}
