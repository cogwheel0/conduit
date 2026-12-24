import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart';

/// Whether the `deleteMessages` op [op] deletes only answers that are empty on
/// the server ([kDeleteOnlyEmptyKey]).
bool deletesOnlyEmpty(OutboxOp op) =>
    decodeOutboxPayload(op.payload)[kDeleteOnlyEmptyKey] == true;

/// Those of the answers [ids] that [client]'s server holds empty in chat
/// [chatId], read now. One it holds otherwise stays there, for a pull to bring.
Future<List<String>> emptyAnswersAmong(
  SyncApiClient client,
  AppDatabase db,
  String chatId,
  List<String> ids,
) async {
  final raw = await client.getChatRaw(chatId);
  if (raw case {
    'updated_at': final num updatedAt,
    'chat': {'history': {'messages': final Map<dynamic, dynamic> messages}},
  }) {
    final held = ids.where(messages.containsKey).toList();
    final empty = held.where((id) => _isEmpty(messages[id])).toList();
    if (empty.length < held.length) {
      await db.chatsDao.holdUnreadUntilPulled(chatId, updatedAt.toInt());
    }
    return empty;
  }
  return const [];
}

/// Whether nothing was written to [answer], nothing is being written to it
/// (`done: false`), and nothing follows it: Open WebUI's delete of a message
/// takes the replies to it along.
bool _isEmpty(Object? answer) =>
    answer is Map &&
    answer['done'] != false &&
    const ['content', 'output', 'files', 'error', 'childrenIds'].every(
      (key) => switch (answer[key]) {
        null || '' || [] => true,
        _ => false,
      },
    );
