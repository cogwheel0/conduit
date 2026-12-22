import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import 'chats_dao.dart';
import 'outbox_completion_answers.dart';
import 'outbox_dao.dart';

/// Reads one transactional snapshot of what an account-wide server action for
/// [accountId] reaches, and builds independent opaque entries for
/// [ServerChatBulkScope.unsentWork]:
///
/// - one `op:<seq>:<digest>` per queued `createChat`, `updateChat`, or
///   `requestCompletion` op on a live reached chat, hashing its kind and
///   payload so partial completion drops only the finished op while coalesced
///   payload edits alter its entry;
/// - one `chat:<id>:<digest>` per live reached chat with unsynced local edits
///   (`dirty = 1` or a pending create/update op), hashing its material envelope
///   columns and ordered message rows so any second local edit invalidates a
///   prior confirmation even when `updated_at` and outbox `seq` do not advance.
///   A message's `dirty` mark is left out: sync clearing it is bookkeeping,
///   not an edit.
Future<ServerChatBulkScope> readServerWideBulkScope(
  ChatsDao dao,
  String accountId, {
  required String reachSql,
  required int batchSize,
}) {
  return dao.transaction(() async {
    final chatRows = await dao
        .customSelect(
          'SELECT id, title, folder_id, pinned, archived, current_message_id, '
          'created_at, updated_at, dirty, deleted, raw_extra, share_id, '
          'meta, blob_meta FROM chats WHERE $reachSql',
          variables: [Variable.withString(accountId)],
          readsFrom: {dao.chats},
        )
        .get();
    final opRows = await dao
        .customSelect(
          "SELECT seq, chat_id, kind, status, payload FROM outbox_ops "
          "WHERE kind IN ('createChat', 'updateChat', 'requestCompletion') "
          'AND chat_id IN (SELECT id FROM chats WHERE $reachSql) '
          'ORDER BY seq',
          variables: [Variable.withString(accountId)],
          readsFrom: {dao.attachedDatabase.outboxOps, dao.chats},
        )
        .get();
    final localRows = await dao
        .customSelect(
          "SELECT id FROM chats WHERE id LIKE 'local:%' AND deleted = 0 "
          'ORDER BY id',
          readsFrom: {dao.chats},
        )
        .get();

    var serverChats = 0;
    var pendingDeletes = 0;
    final liveChats = <String, QueryRow>{};
    final unsynced = <String>{};
    for (final row in chatRows) {
      final id = row.read<String>('id');
      if (row.read<bool>('deleted')) {
        pendingDeletes++;
        continue;
      }
      serverChats++;
      liveChats[id] = row;
      if (row.read<bool>('dirty')) unsynced.add(id);
    }

    final queued = <String>{};
    final running = <String>{};
    final unsentWork = <String>{};
    for (final row in opRows) {
      final id = row.read<String>('chat_id');
      if (!liveChats.containsKey(id)) continue;
      final seq = row.read<int>('seq');
      final kind = row.read<String>('kind');
      final payload = row.read<String>('payload');
      unsentWork.add('op:$seq:${_digest([id, kind, payload])}');
      if (kind == OutboxKind.requestCompletion.name) {
        queued.add(id);
        final status = row.read<String>('status');
        if (status == OutboxStatus.inFlight ||
            (status == OutboxStatus.pending &&
                requestCompletionSubmitted(payload, unstopped: true))) {
          running.add(id);
        }
      } else {
        unsynced.add(id);
      }
    }

    if (unsynced.isNotEmpty) {
      final messagesByChat = <String, List<List<Object?>>>{};
      final unsyncedIds = unsynced.toList()..sort();
      for (var offset = 0; offset < unsyncedIds.length; offset += batchSize) {
        final end = offset + batchSize < unsyncedIds.length
            ? offset + batchSize
            : unsyncedIds.length;
        final batch = unsyncedIds.sublist(offset, end);
        final placeholders = List.filled(batch.length, '?').join(', ');
        final messageRows = await dao
            .customSelect(
              'SELECT chat_id, id, parent_id, role, content, model, '
              'created_at, order_index, payload FROM messages '
              'WHERE chat_id IN ($placeholders) '
              'ORDER BY chat_id, order_index, id',
              variables: [for (final id in batch) Variable.withString(id)],
              readsFrom: {dao.messages},
            )
            .get();
        for (final row in messageRows) {
          messagesByChat.putIfAbsent(row.read<String>('chat_id'), () => []).add(
            [
              row.read<String>('id'),
              row.readNullable<String>('parent_id'),
              row.read<String>('role'),
              row.read<String>('content'),
              row.readNullable<String>('model'),
              row.read<int>('created_at'),
              row.read<int>('order_index'),
              row.read<String>('payload'),
            ],
          );
        }
      }
      for (final id in unsyncedIds) {
        final row = liveChats[id]!;
        final digest = _digest([
          id,
          row.read<String>('title'),
          row.readNullable<String>('folder_id'),
          row.read<bool>('pinned'),
          row.read<bool>('archived'),
          row.readNullable<String>('current_message_id'),
          row.read<int>('created_at'),
          row.read<int>('updated_at'),
          row.read<String>('raw_extra'),
          row.readNullable<String>('share_id'),
          row.read<String>('meta'),
          row.read<String>('blob_meta'),
          messagesByChat[id] ?? const <List<Object?>>[],
        ]);
        unsentWork.add('chat:$id:$digest');
      }
    }

    return ServerChatBulkScope(
      serverChats: serverChats,
      unsyncedEdits: unsynced.length,
      queuedResponses: queued.length,
      chatsWithUnsentWork: {...unsynced, ...queued}.length,
      runningResponses: running.length,
      pendingDeletes: pendingDeletes,
      localOnlyChatIds: [for (final row in localRows) row.read<String>('id')],
      unsentWork: unsentWork,
    );
  });
}

String _digest(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();
