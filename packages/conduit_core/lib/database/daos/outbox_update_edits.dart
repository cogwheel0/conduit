import 'dart:convert';

import 'package:drift/drift.dart';

import '../app_database.dart';
import 'outbox_dao.dart';

extension OutboxUpdateEdits on OutboxDao {
  /// The chats moved to a folder here whose server has not taken the move yet,
  /// one that failed included.
  Future<Set<String>> chatsBeingMoved() async => {
    for (final op in await (select(
      outboxOps,
    )..where((t) => t.kind.equals(OutboxKind.updateChat.name))).get())
      if (ChatUpdateEdits.decode(op.payload).folder) ?op.chatId,
  };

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
}
