import 'package:drift/drift.dart';

import '../lasting_watches.dart';
import 'chats_dao.dart';
import 'outbox_dao.dart';

extension ChatFolderMoves on ChatsDao {
  /// Moves chat [chatId] into [folderId] here and queues that; gives the folder
  /// stored, which is none for one deleted here since it was offered. Like the
  /// server it takes the chat out of the archive with a move into a folder:
  /// that is part of the move, not a change of its own.
  Future<String?> moveWithOutbox(String chatId, String? folderId) =>
      transaction(() async {
        final stored = attachedDatabase.foldersDao.folderToStore(folderId);
        noteFolderSetHere(chatId, stored);
        await updateEnvelopeWithOutbox(
          chatId,
          folderId: Value(stored),
          enqueue: true,
        );
        if (stored != null) {
          await updateEnvelope(chatId, archived: const Value(false));
        }
        return stored;
      });
}

extension OutboxFolderMoves on OutboxDao {
  /// The chats of which the server may have the archive another way than here,
  /// until it is told of what waits; and those it does have the other way, as
  /// it refused for good what stays here.
  Future<({Set<String> waiting, Set<String> refused})>
  archivesNotThere() async {
    final waiting = <String>{}, refused = <String>{};
    final ops = await (select(
      outboxOps,
    )..where((t) => t.kind.equals(OutboxKind.updateChat.name))).get();
    for (final op in ops) {
      final chatId = op.chatId;
      if (chatId == null) continue;
      final edits = ChatUpdateEdits.decode(op.payload);
      if (op.status == OutboxStatus.failed) {
        if (edits.archive) refused.add(chatId);
      } else if (edits.archive || edits.folder) {
        waiting.add(chatId);
      }
    }
    return (waiting: waiting, refused: refused.difference(waiting));
  }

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
  Stream<Map<String, String?>> chatsBeingMovedChanges() => lastingWatch(
    () => attachedDatabase
        .tableUpdates(TableUpdateQuery.onTable(outboxOps))
        .asyncMap((_) => chatsBeingMoved()),
  );
}
