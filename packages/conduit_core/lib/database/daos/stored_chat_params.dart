import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart'
    show decodeJsonMap;
import 'package:conduit_core/models/machine_id.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';

/// The stored settings of chat [chatId], now and each time they may have
/// changed: its `params`, and the terminal kept with it ([chatMachineIn]); null as
/// `ChatsDao.getChatParams` has it. Any chat's change has its row read again, so
/// the envelope is decoded only when it differs.
Stream<({Map<String, dynamic> params, String? terminal})?>
watchStoredChatSettings(AppDatabase db, String chatId) {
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
      .map((envelope) {
        if (envelope == null) return null;
        final chat = decodeJsonMap(envelope);
        return (
          params: openWebUiChatParamsFrom(chat['params']),
          terminal: chatMachineIn(chat),
        );
      });
}
