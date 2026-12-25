import 'dart:convert';

import 'package:drift/drift.dart';

import 'messages_dao.dart';

/// What is known of the server's copy of each message
/// ([Messages.serverPrint]). Nothing shows it, so no stream is told. Each call
/// is one statement or two, however long the chat: the work is the database's.
extension ServerPrints on MessagesDao {
  /// The server has chat [chatId] with [prints], by message id: known of a
  /// message it does not have is nothing.
  Future<void> noteServerCopy(String chatId, Map<String, String> prints) =>
      transaction(() async {
        final copy = Variable.withString(jsonEncode(prints));
        await customUpdate(
          'UPDATE messages SET server_print = NULL WHERE chat_id = ? '
          'AND server_print IS NOT NULL '
          'AND id NOT IN (SELECT key FROM json_each(?))',
          variables: [Variable.withString(chatId), copy],
        );
        await customUpdate(
          'UPDATE messages SET server_print = copy.value '
          'FROM json_each(?) AS copy WHERE messages.chat_id = ? '
          'AND messages.id = copy.key '
          'AND messages.server_print IS NOT copy.value',
          variables: [copy, Variable.withString(chatId)],
        );
      });

  /// The server's copy of the messages [ids] is about to change, and whether
  /// it does may never be heard.
  Future<void> forgetServerCopy(String chatId, List<String> ids) async {
    if (ids.isEmpty) return;
    await customUpdate(
      'UPDATE messages SET server_print = NULL WHERE chat_id = ? '
      'AND id IN (SELECT value FROM json_each(?))',
      variables: [
        Variable.withString(chatId),
        Variable.withString(jsonEncode(ids)),
      ],
    );
  }
}
