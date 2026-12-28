import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/app_cache_dao.dart'
    show kChatConnectionKeyPrefix;
import 'package:conduit_core/features/chat/providers/chat_connection_notes.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:test/test.dart' show pumpEventQueue;

/// Checks that this device noted [profile] as the connection [chatId]
/// answered on with [modelId]: kept here only, and nothing sent names it.
Future<void> checkConnectionNote(
  AppDatabase db,
  String chatId,
  String modelId,
  DirectConnectionProfile profile,
) async {
  await pumpEventQueue();
  final note = ChatConnectionNote.decode(
    (await db.appCacheDao.getValue('$kChatConnectionKeyPrefix$chatId'))!,
  )!;
  check(note.modelId).equals(modelId);
  check(note.profileId).equals(profile.id);
  check(note.address).equals(ChatConnectionNote.hashAddress(profile.baseUrl));
}
