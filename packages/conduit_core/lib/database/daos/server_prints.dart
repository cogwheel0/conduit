import 'dart:convert';

import 'package:drift/drift.dart';

import '../../sync/server_print.dart' show printBesideChange;
import 'messages_dao.dart';

/// What is known of the server's copy of each message
/// ([Messages.serverPrint]). Nothing shows it, so no stream is told. Each call
/// is one statement or two, however long the chat: the work is the database's.
extension ServerPrints on MessagesDao {
  /// The server has chat [chatId] with [prints], by message id: known of a
  /// message it does not have is nothing.
  ///
  /// With [rowsKept] the messages here were left as they are, though the server
  /// may have others by now: what they came from stays noted.
  Future<void> noteServerCopy(
    String chatId,
    Map<String, String> prints, {
    bool rowsKept = false,
  }) => transaction(() async {
    final copy = Variable.withString(jsonEncode(prints));
    if (!rowsKept) {
      await customUpdate(
        'UPDATE messages SET server_print = NULL WHERE chat_id = ? '
        'AND server_print IS NOT NULL '
        'AND id NOT IN (SELECT key FROM json_each(?))',
        variables: [Variable.withString(chatId), copy],
      );
    }
    await customUpdate(
      // MATERIALIZED: otherwise the list is read through for each message.
      'WITH copy AS MATERIALIZED (SELECT key, value FROM json_each(?)) '
      'UPDATE messages SET server_print = copy.value '
      'FROM copy WHERE messages.chat_id = ? '
      'AND messages.id = copy.key '
      'AND messages.server_print IS NOT copy.value'
      "${rowsKept ? ' AND messages.server_print IS NULL' : ''}",
      variables: [copy, Variable.withString(chatId)],
    );
  });

  /// As [noteServerCopy], of a copy just pulled ([printBesideChange]).
  Future<void> notePulledCopy(
    String chatId,
    Map<String, String> prints, {
    bool rowsKept = false,
  }) => transaction(() async {
    final waiting = selectOnly(messages)
      ..addColumns([messages.id, messages.serverPrint])
      ..where(messages.chatId.equals(chatId) & messages.dirty.equals(true));
    final known = {
      for (final row in await waiting.get())
        row.read(messages.id)!: row.read(messages.serverPrint),
    };
    await noteServerCopy(chatId, {
      for (final MapEntry(key: id, value: print) in prints.entries)
        id: known.containsKey(id) ? printBesideChange(print, known[id]) : print,
    }, rowsKept: rowsKept);
  });

  /// The server's copy of chat [chatId], but for the messages [but], is about to
  /// change, and whether it does may never be heard.
  Future<void> forgetServerCopy(String chatId, {Set<String> but = const {}}) =>
      customUpdate(
        'UPDATE messages SET server_print = NULL WHERE chat_id = ? '
        'AND server_print IS NOT NULL '
        'AND id NOT IN (SELECT value FROM json_each(?))',
        variables: [
          Variable.withString(chatId),
          Variable.withString(jsonEncode([...but])),
        ],
      );
}
