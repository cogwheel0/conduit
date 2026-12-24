import 'dart:math' as math;

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_sent_creates.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:drift/drift.dart';

import 'id_remapper.dart';
import 'pull_sync.dart' show kOpenWebUiChatListPageSize;
import 'sync_api_client.dart';

/// Whether [server], a server's copy of a chat, is the one [create] made of
/// [local]: it has one of the messages that were sent, whose ids were made on
/// this device, and is no clone or fork, which keep them. An op of an earlier
/// version does not say what it sent: once tried, the messages here count. An
/// op with neither was not sent, unless the content is the very same: the chat
/// may have been exported and imported, which keeps the ids too.
bool isSentChat(ChatRows server, OutboxOp create, {ChatRows? local}) {
  if (!creationWasTried(create)) {
    return create.contentHash == createChatContentHash(server);
  }
  final ids =
      sentCreationOf(create)?.messages.keys.toSet() ??
      {for (final message in local?.messages ?? const []) message.id};
  return server.chat.rawExtra[kCloneOfKey] ==
          local?.chat.rawExtra[kCloneOfKey] &&
      server.messages.any((message) => ids.contains(message.id));
}

/// The chat here that waits to be created as [create] says, if there is one.
Future<ChatRows?> chatOfCreation(AppDatabase db, OutboxOp create) async {
  final id = create.chatId;
  final chat = id == null ? null : await db.chatsDao.getChat(id);
  return chat == null
      ? null
      : chatRowsFromDb(chat, await db.messagesDao.getForChat(chat.id));
}

/// For createChat op [seq], about to be sent as [local]: when an earlier try
/// may have reached the server, the chat it made there, if any. Otherwise null,
/// with what is about to be sent noted in the op. A failed read throws: then
/// nobody knows, and nothing may be sent.
Future<Map<String, dynamic>?> findSentChatElseNote(
  SyncApiClient client,
  AppDatabase db,
  int? seq,
  ChatRows local,
) async {
  final create = seq == null ? null : await db.outboxDao.opBySeq(seq);
  if (create == null) return null;
  if (creationWasTried(create)) {
    final found = await _find(client, db, create, local);
    if (found != null) return found;
  }
  await db.outboxDao.noteCreationSent(create.seq, (
    title: local.chat.title,
    messages: {
      for (final message in local.messages)
        message.id: sentMessageHash(message.payload),
    },
    after: await db.syncMetaDao.getPullWatermark(),
  ));
  return null;
}

Future<Map<String, dynamic>?> _find(
  SyncApiClient client,
  AppDatabase db,
  OutboxOp create,
  ChatRows local,
) async {
  final sent = sentCreationOf(create);
  final ids =
      sent?.messages.keys ?? local.messages.map((message) => message.id);
  // Every empty chat reads the same.
  if (ids.isEmpty) return null;
  var after = sent?.after ?? 0;
  // No older than the chat here, with a week of doubt between the two clocks.
  final written = local.chat.createdAt - 7 * 24 * 60 * 60;
  (Object, StackTrace)? unread;
  // Another device may have archived it since: only then a second list.
  for (final list in [client.getChatListPage, client.getArchivedChatListPage]) {
    final seen = <String>{};
    pages:
    for (var page = 1; ; page++) {
      final items = await list(page);
      final before = seen.length;
      // Only when something on the server is as new: the clocks may be further
      // apart, and a chat missed is made twice.
      if (items.any((item) => (item['updated_at'] as num? ?? 0) >= written)) {
        after = math.max(after, written);
      }
      for (final item in items) {
        final id = item['id'];
        if (id is! String || !seen.add(id)) continue;
        if (item['updated_at'] case final num at when at < after) break pages;
        if (item['created_at'] case final num at when at < after) continue;
        if (await _isAnother(db, id, ids)) continue;
        final Map<String, dynamic>? raw;
        try {
          raw = await client.getChatRaw(id);
        } catch (error, stackTrace) {
          unread ??= (error, stackTrace);
          continue;
        }
        if (raw?['chat'] case final Map chat) {
          final rows = ChatBlobMapper.blobToRows(
            chatId: id,
            blob: Map<String, dynamic>.from(chat),
            title: '',
            createdAt: 0,
            updatedAt: 0,
          );
          if (isSentChat(rows, create, local: local)) return raw;
        }
      }
      if (items.length < kOpenWebUiChatListPageSize || seen.length == before) {
        break;
      }
    }
  }
  if (unread case (final error, final stackTrace)?) {
    Error.throwWithStackTrace(error, stackTrace);
  }
  return null;
}

/// Whether chat [id] is stored here, whole, with none of the messages [ids].
Future<bool> _isAnother(AppDatabase db, String id, Iterable<String> ids) async {
  final chat = await db.chatsDao.getChat(id);
  if (chat == null || !chat.bodySynced) return false;
  final one =
      await (db.select(db.messages)
            ..where((t) => t.chatId.equals(id) & t.id.isIn(ids))
            ..limit(1))
          .getSingleOrNull();
  return one == null;
}
