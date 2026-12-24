import 'dart:convert';

import 'package:collection/collection.dart' show ListEquality;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/utils/message_tree_utils.dart'
    show deleteOpenWebUiMessageFromRawMessages;
import 'package:drift/drift.dart';

import 'chats_dao.dart';
import 'outbox_dao.dart';

/// Payload key of a `deleteMessages` op: what undoes it on this device.
const String _kUndoKey = 'undo';

/// What a delete changed in a chat's rows, kept in its outbox op so that it can
/// be taken back without the server: the rows it removed, the messages it hung
/// elsewhere, the lists of children it changed and the current message.
Map<String, dynamic> messageDeleteUndo({
  required List<MessageRow> before,
  required List<({String id, String? parentId})> after,
  required ({String? from, String? to}) current,
  required Set<String> unasked,
}) {
  final parents = {for (final row in after) row.id: row.parentId};
  final question = before
      .where((row) => row.id == current.from && unasked.contains(row.id))
      .firstOrNull
      ?.parentId;
  return {
    _kUndoKey: {
      'rows': [
        for (final row in before)
          if (!parents.containsKey(row.id)) row.toJson(),
      ],
      // Answers still to be asked for, whose request goes too: they do not come
      // back, as they would look as if they were being written for ever.
      'unasked': [...unasked],
      'moved': {
        for (final row in before)
          if (parents.containsKey(row.id) && parents[row.id] != row.parentId)
            row.id: {'from': row.parentId, 'to': parents[row.id]},
      },
      'children': {
        for (final row in before)
          if (parents.containsKey(row.id))
            if (_childrenOf(row.payload) case final children
                when children.any((id) => !parents.containsKey(id)))
              row.id: children,
      },
      'current': {'from': question ?? current.from, 'to': current.to},
    },
  };
}

List<String> _childrenOf(String payload) => [
  ...?((jsonDecode(payload) as Map)['childrenIds'] as List?)
      ?.whereType<String>(),
];

extension MessageDeleteUndo on ChatsDao {
  Future<(OutboxOp, Map<String, dynamic>, Map<String, dynamic>)?> _undoOf(
    int seq,
  ) async {
    final op = await attachedDatabase.outboxDao.opBySeq(seq);
    if (op == null) return null;
    final payload = jsonDecode(op.payload) as Map<String, dynamic>;
    final undo = payload[_kUndoKey];
    return undo is Map<String, dynamic> ? (op, payload, undo) : null;
  }

  /// The server deleted [messageId] of the delete op [seq], and with it, as
  /// Open WebUI does, the replies to it: they leave the op, and none of them
  /// comes back should the rest be refused. Gives them all.
  Future<Set<String>> messageDeleteLanded(int seq, String messageId) =>
      transaction(() async {
        final found = await _undoOf(seq);
        if (found == null) return {messageId};
        final (op, payload, undo) = found;
        final rows = (undo['rows'] as List).cast<Map<String, dynamic>>();
        final moved = undo['moved'] as Map<String, dynamic>;
        final tree = <String, Map<String, dynamic>>{
          for (final row in rows)
            row['id'] as String:
                jsonDecode(row['payload'] as String) as Map<String, dynamic>,
          for (final MapEntry(:key, :value) in moved.entries)
            key: {'id': key, 'parentId': (value as Map)['from']},
        };
        final gone = {
          messageId,
          ...?deleteOpenWebUiMessageFromRawMessages(tree, messageId),
        };
        await _writePayload(seq, {
          ...payload,
          kDeleteMessagesIdsKey: [
            for (final id in payload[kDeleteMessagesIdsKey] as List)
              if (!gone.contains(id)) id,
          ],
          _kUndoKey: {
            ...undo,
            'rows': [
              for (final row in rows)
                if (tree[row['id']] case final message?)
                  {
                    ...row,
                    'parentId': message['parentId'],
                    'payload': jsonEncode(message),
                  },
            ],
            'moved': {
              for (final MapEntry(:key, :value) in moved.entries)
                key: {...value as Map, 'from': tree[key]?['parentId']},
            },
          },
        });
        noteMessageDeletesLanded(op.chatId!, gone);
        return gone;
      });

  Future<void> _writePayload(int seq, Map<String, dynamic> payload) {
    final outbox = attachedDatabase.outboxDao;
    return (outbox.update(outbox.outboxOps)..where((t) => t.seq.equals(seq)))
        .write(OutboxOpsCompanion(payload: Value(jsonEncode(payload))));
  }

  /// Takes the delete op [seq] back, which the server refuses: in one
  /// transaction its messages are in the chat again and the op is gone. What
  /// changed since stays. Whether a message came back, or null, and nothing
  /// done, for an op that cannot be taken back. Caller holds the chat lock.
  Future<bool?> takeBackMessageDelete(int seq) => transaction(() async {
    final found = await _undoOf(seq);
    if (found == null) return null;
    final (op, _, undo) = found;
    final outbox = attachedDatabase.outboxDao;
    await outbox.markDone(seq);
    final chatId = op.chatId!;
    final chat = await getChat(chatId);
    if (chat == null) return false;

    final stored = await attachedDatabase.messagesDao.getForChat(chatId);
    final rows = {for (final row in stored) row.id: row};
    final unasked = undo['unasked'] as List;
    final back = [
      for (final json in undo['rows'] as List)
        if (MessageRow.fromJson(json as Map<String, dynamic>) case final row
            when !rows.containsKey(row.id) && !unasked.contains(row.id))
          row,
    ];
    if (back.isEmpty) return false;
    for (final row in back) {
      rows[row.id] = row;
    }
    // Under another parent than ever before, which does not list them yet.
    final adopted = <String>{};
    void hang(String id, String? parentId, {bool anew = true}) {
      rows[id] = rows[id]!.copyWith(parentId: Value(parentId));
      if (anew) adopted.add(id);
    }

    for (final row in back) {
      if (row.parentId == null || rows.containsKey(row.parentId)) continue;
      // Its parent went meanwhile: the last message before it.
      hang(
        row.id,
        stored
            .where((other) => other.orderIndex < row.orderIndex)
            .lastOrNull
            ?.id,
      );
    }
    for (final MapEntry(key: id, :value) in (undo['moved'] as Map).entries) {
      final {'from': from, 'to': to} = value as Map;
      if (rows[id]?.parentId == to && rows.containsKey(from)) {
        hang(id as String, from as String?, anew: false);
      }
    }
    final {'from': from, 'to': to} = undo['current'] as Map;
    var current = chat.currentMessageId;
    if (rows.containsKey(from) && from != to) {
      if (current == to) {
        current = from as String?;
      } else {
        // Written here since, and still to be sent as the op went first: it
        // follows what the chat ended with.
        final seen = <String>{};
        var next = rows[current];
        while (next != null && next.parentId != to && seen.add(next.id)) {
          next = rows[next.parentId];
        }
        if (next != null && next.parentId == to && next.dirty) {
          hang(next.id, from as String?);
        }
      }
    }

    final listed = undo['children'] as Map;
    final returned = {for (final row in back) row.id};
    final before = {for (final row in stored) row.id: row.parentId};
    for (final row in rows.values.toList()) {
      final payload = jsonDecode(row.payload) as Map<String, dynamic>;
      final had = _childrenOf(row.payload);
      final isBack = returned.contains(row.id);
      final children = [
        for (final id in {
          ...?(listed[row.id] as List?)?.cast<String>(),
          ...had,
          for (final id in adopted)
            if (rows[id]!.parentId == row.id) id,
        })
          if (rows[id] case final child?)
            if (child.parentId == row.id) id else ...const <String>[]
          else if (!isBack && had.contains(id))
            id,
      ];
      if (!isBack &&
          before[row.id] == row.parentId &&
          const ListEquality<String>().equals(had, children)) {
        continue;
      }
      await into(messages).insertOnConflictUpdate(
        row.copyWith(
          payload: jsonEncode({
            ...payload,
            'parentId': row.parentId,
            'childrenIds': children,
          }),
        ),
      );
    }
    final unsent = back.any((row) => row.dirty);
    await (update(chats)..where((t) => t.id.equals(chatId))).write(
      ChatsCompanion(
        currentMessageId: Value(current),
        dirty: unsent ? const Value(true) : const Value.absent(),
      ),
    );
    // What was not sent before the delete is not on the server either.
    if (unsent) {
      await outbox.enqueue(kind: OutboxKind.updateChat, chatId: chatId);
    }
    return true;
  });
}
