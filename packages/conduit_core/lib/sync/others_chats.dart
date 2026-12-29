import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// Another person's chat is never stored in an account's database: its rows
/// would be pushed as the account's, and don't say what the account may do there.
/// Versions before stored some; those go wherever they are met, and nothing of
/// them is sent. The server's chat stays as it is.
///
/// One that holds a message only this device has stays: its owner can be the
/// user under an id from before. Nothing of it is sent either. One begun here
/// stays, too, as it has no owner yet.
enum OthersChat { no, dropped, kept }

extension OthersChats on AppDatabase {
  /// Whether [response], a chat, is not to be stored for account [reader]. While
  /// that isn't known, only a chat stored already is taken for the account's.
  Future<bool> keepsOut(
    ConversationLocks locks,
    Map<String, dynamic> response, {
    required String? reader,
  }) async {
    final (id, owner) = ('${response['id']}', response['user_id']);
    if (owner is! String || owner == reader) return false;
    if (reader == null) return await chatsDao.getChat(id) == null;
    await _drop(locks, id);
    return true;
  }

  /// Lets chat [id] go if it is somebody else's than account [reader]'s.
  Future<OthersChat> dropIfOthers(
    ConversationLocks locks,
    String id, {
    required String? reader,
  }) async {
    final owner = (await chatsDao.getChat(id))?.userId;
    if (reader == null || owner == null || owner == reader) {
      return OthersChat.no;
    }
    return await _drop(locks, id) ? OthersChat.dropped : OthersChat.kept;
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
