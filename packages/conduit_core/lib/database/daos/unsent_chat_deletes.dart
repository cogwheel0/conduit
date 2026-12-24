import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/sync/id_remapper.dart' show createChatContentHash;
import 'package:conduit_core/utils/message_tree_utils.dart'
    show deleteOpenWebUiMessageFromRawMessages;
import 'package:drift/drift.dart';

import 'chats_dao.dart';
import 'outbox_completion_answers.dart';
import 'outbox_dao.dart';

/// Deletes in a chat made here. While its server id is not known the server is
/// told nothing, and may hold a copy all the same: a try to create the chat can
/// have lost its reply. Such a copy comes with the next pull, as a chat of its
/// own.
///
/// The caller holds the chat's lock, which a create holds from reading the
/// rows until the chat has its server id: no create is out meanwhile.
extension UnsentChatDeletes on ChatsDao {
  /// Deletes the messages [shown] as deleted, and what Open WebUI's delete of
  /// [messageIds], in order, takes from the stored copy: a question's earlier
  /// answers are not messages of their own on screen. What followed a deleted
  /// message follows the last one kept before it. The requests for the deleted
  /// answers go too, and the chat is created as what is left.
  ///
  /// A chat that got its server id while the delete waited is changed the same
  /// way, and the server's delete queued with it, ahead of the requests still
  /// to be made: Open WebUI answers from the messages it has stored.
  Future<void> deleteUnsentMessages(
    String chatId,
    List<String> messageIds, {
    required Set<String> shown,
  }) => transaction(() async {
    final chat = await getChat(chatId);
    if (chat == null) return;
    final rows = chatRowsFromDb(
      chat,
      await attachedDatabase.messagesDao.getForChat(chatId),
    );
    final tree = {
      for (final row in rows.messages) row.id: {...row.payload},
    };
    final removed = {
      ...shown,
      for (final id in messageIds)
        ...?deleteOpenWebUiMessageFromRawMessages(tree, id),
    };
    final parents = {for (final row in rows.messages) row.id: row.parentId};
    String? keptParent(String? id) {
      while (id != null && removed.contains(id)) {
        id = parents[id];
      }
      return id;
    }

    final kept = rows.withoutMessages(removed);
    final moved = {
      for (final row in kept.messages)
        if (removed.contains(row.parentId)) row.id: keptParent(row.parentId),
    };
    await (delete(
      messages,
    )..where((t) => t.chatId.equals(chatId) & t.id.isIn(removed))).go();
    for (final row in kept.messages) {
      final parentId = moved.containsKey(row.id) ? moved[row.id] : row.parentId;
      final payload = {
        ...row.payload,
        'parentId': parentId,
        'childrenIds': [
          ...?(row.payload['childrenIds'] as List?),
          for (final MapEntry(:key, :value) in moved.entries)
            if (value == row.id) key,
        ],
      };
      await (update(
        messages,
      )..where((t) => t.chatId.equals(chatId) & t.id.equals(row.id))).write(
        MessagesCompanion(
          parentId: Value(parentId),
          payload: Value(jsonEncode(payload)),
        ),
      );
    }
    final title = chatId.startsWith('local:')
        ? _titleAfter(chat.title, rows.messages, removed)
        : chat.title;
    await (update(chats)..where((t) => t.id.equals(chatId))).write(
      ChatsCompanion(
        currentMessageId: Value(
          kept.chat.currentMessageId ?? kept.messages.lastOrNull?.id,
        ),
        title: Value(title),
        blobMeta: Value(
          jsonEncode({
            ...jsonDecode(chat.blobMeta) as Map<String, dynamic>,
            if (rows.blobTitleValue == chat.title) 'blobTitleValue': title,
          }),
        ),
        rawExtra: Value(jsonEncode(kept.chat.rawExtra)),
      ),
    );

    final outbox = attachedDatabase.outboxDao;
    if (!chatId.startsWith('local:')) {
      await outbox.enqueue(
        kind: OutboxKind.deleteMessages,
        chatId: chatId,
        payload: {
          kDeleteMessagesIdsKey: {...messageIds, ...removed}.toList(),
        },
      );
    }
    await outbox.requeueCompletionsWithout(chatId, removed);
    final create =
        await (outbox.select(outbox.outboxOps)..where(
              (t) =>
                  t.chatId.equals(chatId) &
                  t.kind.equals(OutboxKind.createChat.name),
            ))
            .getSingleOrNull();
    if (create == null) return;
    final hash = createChatContentHash(
      chatRowsFromDb(
        (await getChat(chatId))!,
        await attachedDatabase.messagesDao.getForChat(chatId),
      ),
    );
    await (outbox.update(
      outbox.outboxOps,
    )..where((t) => t.seq.equals(create.seq))).write(
      OutboxOpsCompanion(
        contentHash: Value(hash),
        attempts: const Value(0),
        lastError: const Value(null),
        nextAttemptAt: const Value(null),
      ),
    );
  });

  /// The first question's words name a chat its server has not made yet. Once
  /// that question is among the [removed], the next one names it.
  static String _titleAfter(
    String title,
    List<MessageRowData> before,
    Set<String> removed,
  ) {
    final questions = before.where((message) => message.role == 'user');
    if (!removed.contains(questions.firstOrNull?.id)) return title;
    for (final question in questions) {
      final words = question.content.trim();
      if (removed.contains(question.id) || words.isEmpty) continue;
      return words.length <= 50 ? words : words.substring(0, 50);
    }
    return 'New Chat';
  }
}
