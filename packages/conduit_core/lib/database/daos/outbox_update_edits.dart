import 'dart:convert';

import 'package:drift/drift.dart';

import '../app_database.dart';
import 'outbox_dao.dart';

export 'outbox_kept_deletes.dart' show OutboxKeptDeletes;

/// The last error of a refused update that runs again with a newer one
/// ([OutboxUpdateEdits.takeRefusedAlong]), until that try has ended: an answer
/// behind it still waits, which the op in flight alone does not say.
const String kRefusedRunsAgain = 'refused, runs again';

extension OutboxUpdateEdits on OutboxDao {
  /// Has the server told the title chat [chatId] has here.
  Future<void> sendTitleAgain(String chatId) => transaction(() async {
    final chats = attachedDatabase.chats;
    await (update(chats)..where((t) => t.id.equals(chatId))).write(
      const ChatsCompanion(dirty: Value(true)),
    );
    await enqueue(
      kind: OutboxKind.updateChat,
      chatId: chatId,
      payload: const {'titleEdit': true},
    );
  });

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

  /// The updates of a chat the server refused before update [op], oldest first.
  /// The first of them runs in its stead, at its own place, as what waits
  /// behind it may need it first, and takes the others and [op] along
  /// ([takeRefusedAlong]). So a refused update is tried again once for each
  /// newer one, whenever that came, and never by itself.
  Future<List<OutboxOp>> refusedUpdatesBefore(OutboxOp op) async {
    final chatId = op.chatId;
    if (chatId == null || op.kind != OutboxKind.updateChat.name) {
      return const [];
    }
    return (select(outboxOps)
          ..where(
            (t) =>
                t.chatId.equals(chatId) &
                t.kind.equals(op.kind) &
                t.status.equals(OutboxStatus.failed) &
                t.seq.isSmallerThanValue(op.seq),
          )
          ..orderBy([(t) => OrderingTerm.asc(t.seq)]))
        .get();
  }

  /// The one op that stands for [refused] and [op] from now on: [op] itself
  /// when nothing was refused before it.
  Future<OutboxOp> takeRefusedAlong(List<OutboxOp> refused, OutboxOp op) async {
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
      lastError: const Value(kRefusedRunsAgain),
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
