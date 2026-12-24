import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/message_delete_refusals.dart';
import 'package:conduit_core/sync/sync_engine.dart';

/// A sync engine that takes a chat's updates as sent and sends the deletes of
/// messages, each with [deleteMessage]. An error of it is the server's refusal.
class SendingEngine extends SyncEngine {
  SendingEngine(this.deleteMessage);

  final Future<void> Function(String chatId, String messageId) deleteMessage;
  final remaps = StreamController<RemapEvent>.broadcast(sync: true);
  final _taken = <int>{};
  Object? drainError;
  int drains = 0;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Stream<RemapEvent> get remapEvents => remaps.stream;

  @override
  Future<Conversation?> pullChatNow(String chatId) async => null;

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {
    drains += 1;
    final error = drainError;
    if (error != null) throw error;
    final outbox = expectedDatabase.outboxDao;
    final refusals = ref.read(messageDeleteRefusalsProvider);
    for (final op in await outbox.select(outbox.outboxOps).get()) {
      if (op.kind == OutboxKind.updateChat.name) await outbox.markDone(op.seq);
      if (op.kind != OutboxKind.deleteMessages.name) continue;
      // As a drain asked for while one runs.
      if (!_taken.add(op.seq)) continue;
      try {
        final payload = jsonDecode(op.payload) as Map;
        for (final id in payload[kDeleteMessagesIdsKey] as List) {
          await deleteMessage(op.chatId!, id as String);
        }
        await outbox.markDone(op.seq);
      } catch (_) {
        await refusals.refused(
          op.seq,
          op.chatId!,
          askedBy: (jsonDecode(op.payload) as Map)[kDeleteMessagesAskedKey],
          bringBack: () async {
            await outbox.markDone(op.seq);
            return true;
          },
        );
      }
    }
  }
}
