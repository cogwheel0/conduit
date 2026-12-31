import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/chats_dao.dart';
import 'package:conduit_core/models/chat_title.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// Applies the titles Open WebUI gave on chat-list rows ([listed]).
///
/// Naming a chat doesn't advance its `updated_at`, so the watermark pull never
/// fetches it again for that: where the event that says the name was lost, only
/// the list has it. [before] is what this device held before the list was
/// requested, and [since] [ChatsDao.localTitleClock] then: a chat whose title
/// changed or was confirmed here since, or that had or has changes the server
/// doesn't, keeps its own.
///
/// [show] is told of each title taken, in the chat's lock. Returns how many
/// were.
Future<int> applyListedTitles({
  required AppDatabase db,
  required ChatLocks locks,
  required Map<String, String> listed,
  required List<ServerChatReconcileEntry> before,
  required int since,
  void Function(String id, String title)? show,
}) async {
  var taken = 0;
  for (final held in before) {
    final title = listed[held.id];
    if (title == null ||
        title == held.title ||
        held.dirty ||
        awaitsGeneratedTitle(title.trim())) {
      continue;
    }
    try {
      await locks.runInBackground(held.id, () async {
        final now = await db.chatsDao.getChat(held.id);
        if (now == null ||
            now.dirty ||
            now.title != held.title ||
            db.chatsDao.titleWrittenSince(held.id, since)) {
          return;
        }
        final stored = await db.chatsDao.updateServerGeneratedTitle(
          held.id,
          title,
        );
        if (stored == null) return;
        db.chatsDao.noteTitleListed(held.id);
        taken++;
        show?.call(held.id, stored);
      });
    } catch (error, stackTrace) {
      DebugLogger.error(
        'listed-title-failed',
        scope: 'sync/pull',
        error: error,
        stackTrace: stackTrace,
        data: {'chatId': held.id},
      );
    }
  }
  return taken;
}
