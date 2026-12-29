import 'dart:convert';

import 'package:conduit_core/features/chat/utils/shown_question_text.dart';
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

/// Deletes in a stored chat. While its server id is not known the server is
/// told nothing, and may hold a copy all the same: a try to create the chat can
/// have lost its reply. Such a copy comes with the next pull, as a chat of its
/// own.
///
/// The caller holds the chat's lock, which a create holds from reading the
/// rows until the chat has its server id: no create is out meanwhile.
extension UnsentChatDeletes on ChatsDao {
  /// Deletes the messages [shown] as deleted, and what the delete of
  /// [messageIds] takes from the stored copy: a question's earlier answers are
  /// not messages of their own on screen. What followed a deleted
  /// message follows the last one kept before it. The requests for the deleted
  /// answers go too, and the chat is created as what is left.
  ///
  /// For a chat with its server id the server's delete is queued with it, ahead
  /// of the requests still to be made: Open WebUI answers from the messages it
  /// has stored.
  Future<void> deleteMessagesHere(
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
    final kept = rows.withoutMessages(removed);
    await (delete(
      messages,
    )..where((t) => t.chatId.equals(chatId) & t.id.isIn(removed))).go();
    for (final row in kept.messages) {
      await (update(
        messages,
      )..where((t) => t.chatId.equals(chatId) & t.id.equals(row.id))).write(
        MessagesCompanion(
          parentId: Value(row.parentId),
          payload: Value(jsonEncode(row.payload)),
        ),
      );
    }
    final outbox = attachedDatabase.outboxDao;
    String after(String title) => chatId.startsWith('local:')
        ? _titleAfter(title, rows.messages, removed)
        : title;
    // A name the person gave stays. The chat is created under the one it had,
    // which is a deleted question's no more than any other.
    final edits = await outbox.pendingChatEdits(chatId);
    final named = edits.flags.contains('titleEdit');
    final title = named ? chat.title : after(chat.title);
    await (update(chats)..where((t) => t.id.equals(chatId))).write(
      ChatsCompanion(
        currentMessageId: Value(
          kept.chat.currentMessageId ?? kept.messages.lastOrNull?.id,
        ),
        title: Value(title),
        blobMeta: Value(
          jsonEncode({
            ...jsonDecode(chat.blobMeta) as Map<String, dynamic>,
            'unmappableMessages': kept.unmappableMessages,
            'unmappableMessageOrder': kept.unmappableMessageOrder,
            if (rows.blobTitleValue case final String created
                when named || created == chat.title)
              'blobTitleValue': after(created),
          }),
        ),
        rawExtra: Value(jsonEncode(kept.chat.rawExtra)),
      ),
    );

    if (!chatId.startsWith('local:')) {
      await outbox.enqueue(
        kind: OutboxKind.deleteMessages,
        chatId: chatId,
        payload: {
          kDeleteMessagesIdsKey: {...messageIds, ...removed}.toList(),
        },
      );
    }
    await outbox.requeueCompletionsWithout(
      chatId,
      removed,
      parents: {
        for (final row in rows.messages) row.id: row.parentId,
        for (final MapEntry(:key, :value) in rows.unmappableMessages.entries)
          if (value case {'parentId': final String parent}) key: parent,
      },
    );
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

  /// The messages of chat [chatId] whose delete waits or has landed here. A
  /// copy from the server may still hold them: they are not stored from it, and
  /// are no news.
  Future<Set<String>> messagesDeletedHere(String chatId) async => {
    ...await attachedDatabase.outboxDao.unsentMessageDeletes(chatId),
    ...landedMessageDeletes(chatId),
  };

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
      final words = shownQuestionText(question.content).trim();
      if (removed.contains(question.id) || words.isEmpty) continue;
      return words.length <= 50 ? words : words.substring(0, 50);
    }
    return 'New Chat';
  }
}
