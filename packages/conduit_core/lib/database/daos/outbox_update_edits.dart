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

  /// The op to run for [op]: itself, or, when the server refused earlier
  /// updates of its chat, the first of these. It takes the others and [op]
  /// along and keeps its place, as what waits behind it may need it first. So
  /// a refused update is tried again once for each newer one, whenever that
  /// came, and never by itself.
  Future<OutboxOp> withRefusedUpdates(OutboxOp op) async {
    final chatId = op.chatId;
    if (chatId == null || op.kind != OutboxKind.updateChat.name) return op;
    final refused =
        await (select(outboxOps)
              ..where(
                (t) =>
                    t.chatId.equals(chatId) &
                    t.kind.equals(op.kind) &
                    t.status.equals(OutboxStatus.failed) &
                    t.seq.isSmallerThanValue(op.seq),
              )
              ..orderBy([(t) => OrderingTerm.asc(t.seq)]))
            .get();
    if (refused.isEmpty) return op;
    final all = [...refused, op];
    final edits = ChatUpdateEdits.union(all.map((op) => op.payload));
    final first = refused.first.copyWith(
      payload: jsonEncode({
        if (!edits.legacy) 'v': 2,
        for (final flag in edits.flags) flag: true,
      }),
      status: OutboxStatus.pending,
      attempts: 0,
      nextAttemptAt: const Value(null),
      lastError: const Value(null),
    );
    await (delete(
      outboxOps,
    )..where((t) => t.seq.isIn([for (final op in all.skip(1)) op.seq]))).go();
    await update(outboxOps).replace(first);
    return first;
  }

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
