import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_sent_creates.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';

import 'clock.dart';
import 'id_remapper.dart';
import 'pull_sync.dart' show kOpenWebUiChatListPageSize;
import 'sync_api_client.dart';

/// How far the server's clock may be from this device's, past the newest page.
const _clockMargin = 24 * 60 * 60;

/// Whether [server], a server's copy of a chat, is the one [create] made of
/// [local]: it has every message that was sent. An op of an earlier version
/// does not say what it sent; its fingerprint does, as far as the chat here is
/// still as it was then.
bool isSentChat(
  ChatRows server, {
  required OutboxOp create,
  required ChatRows local,
}) {
  final sent = sentCreationOf(create)?.messageIds;
  if (sent == null) {
    return createChatContentHashAsSent(server, local: local) ==
        create.contentHash;
  }
  // A clone or a fork keeps the message ids.
  return sent.isNotEmpty &&
      server.chat.rawExtra[kCloneOfKey] == local.chat.rawExtra[kCloneOfKey] &&
      {for (final message in server.messages) message.id}.containsAll(sent);
}

/// The date a chat here joins [server], the server's copy of it read at
/// [updatedAt], under. With a message in that copy which [local] does not have,
/// it is the moment before: the copy does not count as read, so the next merge
/// takes what is new in it.
int joinedAt(ChatRows server, int updatedAt, {required ChatRows local}) {
  final here = {for (final message in local.messages) message.id};
  return server.messages.every((message) => here.contains(message.id))
      ? updatedAt
      : updatedAt - 1;
}

/// A chat the server has made, as this device is to join it, and its messages.
typedef FoundChat = ({Map<String, dynamic> raw, Set<String> messageIds});

/// For createChat op [seq], about to be sent as [local]: when an earlier try
/// may have reached the server, the chat it made there, if any. Otherwise null,
/// with what is about to be sent noted in the op, so that the next try, or a
/// pull, knows it. A failed read throws: then nobody knows, and nothing may be
/// sent.
Future<FoundChat?> findSentChatElseNote(
  SyncApiClient client,
  AppDatabase db,
  int? seq,
  ChatRows local,
  SyncClock clock,
) async {
  final create = seq == null ? null : await db.outboxDao.opBySeq(seq);
  if (create == null) return null;
  if (creationWasTried(create)) {
    final found = await _find(client, db, create, local);
    if (found != null) return found;
  }
  await db.outboxDao.noteCreationSent(create.seq, (
    messageIds: {for (final message in local.messages) message.id},
    at: clock.nowEpochSeconds(),
  ));
  return null;
}

Future<FoundChat?> _find(
  SyncApiClient client,
  AppDatabase db,
  OutboxOp create,
  ChatRows local,
) async {
  // Every empty chat reads the same.
  if (local.messages.isEmpty) return null;
  final sent = sentCreationOf(create);
  final since = (sent?.at ?? local.chat.createdAt) - _clockMargin;
  final messageId = sent?.messageIds.firstOrNull ?? local.messages.first.id;
  final seen = <String>{};
  (Object, StackTrace)? unread;
  var archived = false;
  for (var page = 1; ; page++) {
    final items = archived
        ? await client.getArchivedChatListPage(page)
        : await client.getChatListPage(page);
    var goesOn = false;
    for (final item in items) {
      final id = item['id'];
      if (id is! String || !seen.add(id)) continue;
      // The newest chats are looked at whatever the clocks say.
      goesOn = switch (item['updated_at']) {
        final num updatedAt => updatedAt >= since,
        _ => false,
      };
      if (page > 1 && !goesOn) break;
      final stored = await db.chatsDao.getChat(id);
      if (stored != null &&
          stored.bodySynced &&
          await db.messagesDao.getMessage(id, messageId) == null) {
        continue;
      }
      final Map<String, dynamic>? raw;
      try {
        raw = await client.getChatRaw(id);
      } catch (error, stackTrace) {
        // One made long before can't be it, however unreadable.
        if (item['created_at'] case final num createdAt
            when createdAt < since) {
          continue;
        }
        unread ??= (error, stackTrace);
        continue;
      }
      final chat = raw?['chat'];
      if (raw == null || chat is! Map) continue;
      final rows = ChatBlobMapper.blobToRows(
        chatId: id,
        blob: Map<String, dynamic>.from(chat),
        title: '',
        createdAt: 0,
        updatedAt: 0,
      );
      if (isSentChat(rows, create: create, local: local)) {
        return (
          raw: {
            ...raw,
            if (raw['updated_at'] case final int updatedAt)
              'updated_at': joinedAt(rows, updatedAt, local: local),
          },
          messageIds: {for (final message in rows.messages) message.id},
        );
      }
    }
    if (goesOn && items.length >= kOpenWebUiChatListPageSize) continue;
    // Another device may have archived it since. Only then a second list.
    if (!archived) {
      archived = true;
      page = 0;
      continue;
    }
    if (unread case (final error, final stackTrace)?) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    return null;
  }
}
