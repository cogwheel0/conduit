import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:drift/drift.dart' show Value;

/// What a server refused of a chat.
enum ChatRefusal {
  /// A change of it, which stays on this device alone until the chat is
  /// changed again.
  changed,

  /// Its move: it is in the folder it was in.
  moved,

  /// Its delete: it is back.
  deleted,

  /// Any change: the server no longer has it.
  gone,
}

/// Tells the changes of chats that Open WebUI refused from those that wait.
///
/// It answers 401 alike for a chat that is gone, a right that is missing, an
/// account waiting for approval and a session that ended, so the refusal
/// alone says nothing: the chat is read once, and that answer decides.
class RefusedChatChanges {
  RefusedChatChanges({
    required AppDatabase db,
    required ConversationLocks locks,
    required PullSync pull,
    void Function(ChatRefusal refusal, String title)? tell,
  }) : _db = db,
       _locks = locks,
       _pull = pull,
       _tell = tell;

  final AppDatabase _db;
  final ConversationLocks _locks;
  final PullSync _pull;
  final void Function(ChatRefusal refusal, String title)? _tell;

  /// Returns once the [refused] op is done with. Rethrows [refused] for one to
  /// be set aside, and throws what the drainer tries again when nothing can
  /// be told yet.
  Future<void> settle(OutboxOp op, SyncTerminalException refused) async {
    final chatId = op.chatId!;
    final gone = await _isGone(chatId, refused);
    await _locks.runExclusive(chatId, () async {
      final chat = await _db.chatsDao.getChat(chatId);
      if (chat == null) return;
      if (op.kind == OutboxKind.deleteChat.name) {
        if (gone) return _db.chatsDao.purgeReconciledChat(chatId);
        await _undelete(chatId);
        _tell?.call(ChatRefusal.deleted, chat.title);
        return;
      }
      // Deleted here since: the delete says what becomes of it.
      if (chat.deleted) return;
      _tell?.call(gone ? ChatRefusal.gone : ChatRefusal.changed, chat.title);
      throw refused;
    });
  }

  /// Tells of a move the server refused by a 404, put back already.
  Future<void> moveRefused(String chatId) async {
    final chat = await _db.chatsDao.getChat(chatId);
    if (chat != null) _tell?.call(ChatRefusal.moved, chat.title);
  }

  Future<bool> _isGone(String chatId, SyncTerminalException refused) async {
    try {
      // Open WebUI has no 404 (null) for a chat: this is somebody else's.
      if (await _pull.fetchChatRaw(chatId) != null) return false;
    } on DioException catch (error) {
      if (saysChatIsGone(error.response)) return true;
    } on SyncTerminalException {
      // Refused as the change was.
    }
    throw _Waits(refused);
  }

  /// The delete let go of the chat's queued changes: messages the server lacks
  /// are queued again.
  Future<void> _undelete(String chatId) => _db.transaction(() async {
    final messages = await _db.messagesDao.getForChat(chatId);
    final unsent = messages.any((message) => message.dirty);
    await (_db.update(_db.chats)..where((t) => t.id.equals(chatId))).write(
      ChatsCompanion(deleted: const Value(false), dirty: Value(unsent)),
    );
    if (!unsent) return;
    await _db.outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: chatId);
  });
}

/// The server refused a change, and nothing tells yet what that means: it is
/// tried again after the usual pause.
final class _Waits implements Exception {
  const _Waits(this.refused);

  final SyncTerminalException refused;

  @override
  String toString() => 'Waits, refused: $refused';
}
