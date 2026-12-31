import 'package:drift/drift.dart';

import '../app_database.dart';
import 'chats_dao.dart';
import 'outbox_dao.dart';

/// A chat's delete that keeps what else waits in the chat until the server has
/// taken it: a refusal brings the chat back with all of it.
extension OutboxKeptDeletes on OutboxDao {
  /// Queues the delete of [chatId] before all else that waits for it.
  Future<void> _enqueueKeptDelete(String chatId) async {
    if (await waitsForDelete(chatId)) return;
    await into(outboxOps).insert(
      OutboxOpsCompanion.insert(
        kind: OutboxKind.deleteChat.name,
        chatId: Value(chatId),
        payload: const Value('{}'),
        status: const Value(OutboxStatus.pending),
      ),
    );
  }

  SimpleSelectStatement<$OutboxOpsTable, OutboxOp> _deleteOf(String chatId) =>
      select(outboxOps)
        ..where(
          (t) =>
              t.chatId.equals(chatId) &
              t.kind.equals(OutboxKind.deleteChat.name),
        )
        ..limit(1);

  /// Whether chat [chatId] is to be deleted: nothing else of it is sent.
  Future<bool> waitsForDelete(String chatId) async =>
      await _deleteOf(chatId).getSingleOrNull() != null;

  /// Whether chat [chatId] has a change the server may not hold, its delete
  /// too: the row keeps its mark, and no pull writes over it.
  Future<bool> owesServer(String chatId, {int? exceptSeq}) async =>
      await hasUnconfirmedUpdate(chatId, exceptSeq: exceptSeq) ||
      await waitsForDelete(chatId);

  /// Once the server has answered the delete of chat [chatId]: whether the chat
  /// is gone. False, too, when the database closes before that.
  Future<bool> deleteTaken(String chatId) async {
    try {
      await _deleteOf(
        chatId,
      ).watchSingleOrNull().firstWhere((delete) => delete == null);
      return await attachedDatabase.chatsDao.getChat(chatId) == null;
    } catch (_) {
      return false;
    }
  }

  /// Claims, as [claimNextRunnable] does, the delete of a chat, also of one in
  /// which an answer is being written: Open WebUI ends that as it deletes the
  /// chat. Null when there is none, or when anything else of the chat is under
  /// way.
  Future<OutboxOp?> claimDeletePastAnswer({
    required int nowEpochSeconds,
    bool Function(OutboxOp op)? leaves,
  }) => transaction(() async {
    final due =
        await (select(outboxOps)
              ..where(
                (t) =>
                    t.kind.equals(OutboxKind.deleteChat.name) &
                    t.status.equals(OutboxStatus.pending) &
                    (t.nextAttemptAt.isNull() |
                        t.nextAttemptAt.isSmallerOrEqualValue(nowEpochSeconds)),
              )
              ..orderBy([(t) => OrderingTerm.asc(t.seq)]))
            .get();
    for (final op in due) {
      if (op.chatId == null || leaves?.call(op) == true) continue;
      final underWay = [
        for (final other in await activeForChat(
          op.chatId!,
          domainKind: OutboxKind.deleteChat,
        ))
          if (other.status == OutboxStatus.inFlight) other.kind,
      ];
      if (underWay.any((kind) => kind != OutboxKind.requestCompletion.name)) {
        continue;
      }
      await (update(outboxOps)..where((t) => t.seq.equals(op.seq))).write(
        const OutboxOpsCompanion(status: Value(OutboxStatus.inFlight)),
      );
      return op.copyWith(status: OutboxStatus.inFlight);
    }
    return null;
  });

  /// Whether [op] is held back by the delete of its chat. Not the create of one that
  /// has its server's id already: that asks the server for nothing any more, and the
  /// delete waits for it.
  Future<bool> heldByDelete(OutboxOp op) async =>
      op.chatId != null &&
      op.kind != OutboxKind.deleteChat.name &&
      (op.kind != OutboxKind.createChat.name ||
          op.chatId!.startsWith('local:')) &&
      !(OutboxKind.fromName(op.kind)?.isFolderKind ?? true) &&
      !(OutboxKind.fromName(op.kind)?.isNoteKind ?? true) &&
      await waitsForDelete(op.chatId!);
}

extension KeptChatDeletes on ChatsDao {
  /// As [tombstoneWithOutbox], for a chat its server has: what waits to be
  /// sent of it stays, and goes with the row once the server has deleted it.
  Future<void> tombstoneKeepingRest(String chatId) => transaction(() async {
    await (update(chats)..where((t) => t.id.equals(chatId))).write(
      const ChatsCompanion(deleted: Value(true), dirty: Value(true)),
    );
    await attachedDatabase.outboxDao._enqueueKeptDelete(chatId);
    noteDeletedHere();
  });

  /// How many archived chats are deleted here that the server still counts.
  Future<int> archivedTombstones() async {
    final rows = await (select(
      chats,
    )..where((t) => t.deleted.equals(true) & t.archived.equals(true))).get();
    return rows.length;
  }

  /// The server refused to delete [chatId], as [refusedSeq] asked: it is as it
  /// was. In one write, so that no later run asks again for the delete of a chat
  /// that was said to be kept.
  Future<void> bringBack(String chatId, {required int refusedSeq}) =>
      transaction(() async {
        final outbox = attachedDatabase.outboxDao;
        await outbox.markDone(refusedSeq);
        final owed = await outbox.hasUnconfirmedUpdate(chatId);
        await (update(chats)..where((t) => t.id.equals(chatId))).write(
          ChatsCompanion(deleted: const Value(false), dirty: Value(owed)),
        );
      });
}
