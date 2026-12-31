import 'package:conduit_core/database/app_database.dart';
import 'package:drift/drift.dart' show BooleanExpressionOperators;

/// The stored title of chat [chatId], now and each time it changes; null for a
/// chat that isn't here, or is deleted.
Stream<String?> watchStoredChatTitle(AppDatabase db, String chatId) {
  final chats = db.chats;
  final query = db.selectOnly(chats)
    ..addColumns([chats.title])
    ..where(chats.id.equals(chatId) & chats.deleted.equals(false));
  return query
      .watchSingleOrNull()
      .map((row) => row?.read(chats.title))
      .distinct();
}
