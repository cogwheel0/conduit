import 'package:drift/drift.dart';

import 'outbox_dao.dart';

extension OutboxFolderMoves on OutboxDao {
  /// The chats whose move to another folder waits for the server or is under
  /// way, each with its folder as stored here. One the server refused for good
  /// is not among them: nothing tells the user, so the server's word stands.
  Future<Map<String, String?>> chatsBeingMoved() async {
    final chats = attachedDatabase.chats;
    final updates =
        await (selectOnly(outboxOps)
                .join([innerJoin(chats, chats.id.equalsExp(outboxOps.chatId))])
              ..addColumns([outboxOps.payload, chats.id, chats.folderId])
              ..where(
                outboxOps.kind.equals(OutboxKind.updateChat.name) &
                    outboxOps.status.equals(OutboxStatus.failed).not(),
              ))
            .get();
    return {
      for (final row in updates)
        if (ChatUpdateEdits.decode(row.read(outboxOps.payload)!).folder)
          row.read(chats.id)!: row.read(chats.folderId),
    };
  }

  /// [chatsBeingMoved] after each change of the outbox from now on, read once
  /// for all who listen to the stream.
  Stream<Map<String, String?>> chatsBeingMovedChanges() => attachedDatabase
      .tableUpdates(TableUpdateQuery.onTable(outboxOps))
      .asyncMap((_) => chatsBeingMoved());
}
