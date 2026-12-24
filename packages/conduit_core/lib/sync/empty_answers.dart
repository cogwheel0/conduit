import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart';

/// What makes an answer of a message besides its text.
const answerParts = [
  'output',
  'files',
  'embeds',
  'sources',
  'code_executions',
  'followUps',
];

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
  if (raw == null) {
    // A 404, which can be a proxy's, for a moment: asked again beside the
    // queue, as a refused delete is.
    throw const SyncTerminalException(
      statusCode: 404,
      message: 'chat not found',
      mayRecover: true,
    );
  }
  if (raw case {
    'updated_at': final num updatedAt,
    'chat': {'history': {'messages': final Map<dynamic, dynamic> messages}},
  }) {
    final held = ids.where(messages.containsKey).toList();
    final empty = held.where((id) => _isEmpty(id, messages)).toList();
    if (empty.length < held.length) {
      await db.chatsDao.holdUnreadUntilPulled(chatId, updatedAt.toInt());
    }
    return empty;
  }
  return const [];
}

/// Whether nothing was written to answer [id] of [messages], nothing is being
/// written to it (`done: false`), and nothing follows it, by its own links or
/// a reply's: Open WebUI's delete of a message takes the replies to it along.
bool _isEmpty(String id, Map<dynamic, dynamic> messages) {
  final answer = messages[id];
  return answer is Map &&
      answer['done'] != false &&
      const ['content', 'error', 'childrenIds', ...answerParts].every(
        (key) => switch (answer[key]) {
          null || '' || [] => true,
          _ => false,
        },
      ) &&
      !messages.values.any((other) => other is Map && other['parentId'] == id);
}
