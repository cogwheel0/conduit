import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';

/// The stored `params` of chat [chatId], now and each time they may have
/// changed; null as `ChatsDao.getChatParams` has it. Any chat's change has
/// its row read again, so the envelope is decoded only when it differs.
Stream<Map<String, dynamic>?> watchStoredChatParams(
  AppDatabase db,
  String chatId,
) {
  final chats = db.chats;
  final query = db.selectOnly(chats)
    ..addColumns([chats.rawExtra, chats.deleted, chats.bodySynced])
    ..where(chats.id.equals(chatId));
  return query
      .watchSingleOrNull()
      .map(
        (row) =>
            row == null || row.read(chats.deleted)! || !row.read(chats.bodySynced)!
            ? null
            : row.read(chats.rawExtra),
      )
      .distinct()
      .map(
        (envelope) =>
            envelope == null ? null : openWebUiChatParamsFromRawExtra(envelope),
      );
}
