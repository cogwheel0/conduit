import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// Another person's chat is never stored in an account's database: its rows
/// would be pushed as the account's, and don't say what the account may do there.
/// Versions before stored some; those go wherever they are met, and nothing of
/// them is sent. The server's chat stays as it is.
///
/// One that holds a message only this device has stays: its owner can be the
/// user under an id from before. So does one begun here, which has no owner yet.
extension OthersChats on AppDatabase {
  /// Whether chat [id] of [owner] is not to be stored for account [reader]. While
  /// that isn't known, only a chat stored already is taken for the account's.
  Future<bool> keepsOut(
    ConversationLocks locks,
    String id, {
    required Object? owner,
    required String? reader,
  }) async {
    if (owner is! String || owner == reader) return false;
    if (reader == null) return await chatsDao.getChat(id) == null;
    await _drop(locks, id);
    return true;
  }

  /// Lets chat [id] go if it is somebody else's than account [reader]'s.
  Future<bool> dropIfOthers(
    ConversationLocks locks,
    String id, {
    required String? reader,
  }) async {
    final owner = (await chatsDao.getChat(id))?.userId;
    if (reader == null || owner == null || owner == reader) return false;
    return _drop(locks, id);
  }

  /// [dropIfOthers] for every chat here.
  Future<void> dropOthers(ConversationLocks locks, String reader) async {
    for (final id in await chatsDao.idsOwnedByOthers(reader)) {
      await dropIfOthers(locks, id, reader: reader);
    }
  }

  Future<bool> _drop(ConversationLocks locks, String id) =>
      locks.runExclusive(
        id,
        () => transaction(() async {
          if (await chatsDao.getChat(id) == null) return false;
          final messages = await messagesDao.getForChat(id);
          if (messages.any((message) => message.dirty)) return false;
          await outboxDao.purgeChat(id);
          await chatsDao.hardDelete(id);
          DebugLogger.log('others-chat-dropped', scope: 'sync/pull');
          return true;
        }),
      );
}
