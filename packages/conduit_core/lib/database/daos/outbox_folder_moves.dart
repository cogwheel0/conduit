import 'package:drift/drift.dart';

import 'outbox_dao.dart';

extension OutboxFolderMoves on OutboxDao {
  /// The chats whose move to another folder the server has still to take: one
  /// waiting, under way or given up on. Their folder is the one stored here.
  Future<Set<String>> chatsBeingMoved() async {
    final updates = await (select(
      outboxOps,
    )..where((t) => t.kind.equals(OutboxKind.updateChat.name))).get();
    return {
      for (final op in updates)
        if (ChatUpdateEdits.decode(op.payload).folder) ?op.chatId,
    };
  }

  /// [chatsBeingMoved] after each change of the outbox from now on.
  Stream<Set<String>> chatsBeingMovedChanges() => attachedDatabase
      .tableUpdates(TableUpdateQuery.onTable(outboxOps))
      .asyncMap((_) => chatsBeingMoved());
}
