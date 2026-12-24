import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show KeepsCause;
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
    required Object? Function() session,
    void Function(ChatRefusal refusal, String title)? tell,
  }) : _db = db,
       _locks = locks,
       _pull = pull,
       _session = session,
       _tell = tell;

  final AppDatabase _db;
  final ConversationLocks _locks;
  final PullSync _pull;

  /// The account's session in use, null for none: what the server says to one
  /// session is nothing to the next.
  final Object? Function() _session;
  final void Function(ChatRefusal refusal, String title)? _tell;

  /// Returns once the refused update [op] is done with. Rethrows [refused] for
  /// one to be set aside until the chat is changed again, and throws what the
  /// drainer tries again when nothing can be told yet.
  Future<void> settle(OutboxOp op, SyncTerminalException refused) async {
    final chatId = op.chatId!;
    final session = _session();
    final gone = await _isGone(chatId, refused);
    await _locks.runExclusive(chatId, () async {
      if (session == null || !identical(_session(), session)) {
        throw _Waits(refused);
      }
      final chat = await _db.chatsDao.getChat(chatId);
      // Deleted here since.
      if (chat == null || chat.deleted) return;
      _tell?.call(gone ? ChatRefusal.gone : ChatRefusal.changed, chat.title);
      if (gone || refused is! ChatBodyTakenRefusal) throw refused;
      // What waits behind the update has what it needs on the server. The next
      // pull brings the pin, the archive or the folder as they are there.
      final owed = await _db.outboxDao.hasUnconfirmedUpdate(
        chatId,
        exceptSeq: op.seq,
      );
      await (_db.update(_db.chats)..where((t) => t.id.equals(chatId))).write(
        ChatsCompanion(dirty: Value(owed)),
      );
    });
  }

  /// What tells of a move refused by a 404 and put back, to the session in use
  /// now and no other ([PushSync.onMoveRefused]).
  void Function(String title) moveTeller() {
    final session = _session();
    return (title) {
      if (session == null || !identical(_session(), session)) return;
      _tell?.call(ChatRefusal.moved, title);
    };
  }

  Future<bool> _isGone(String chatId, SyncTerminalException refused) async {
    Object? cause;
    try {
      // Open WebUI has no 404 (null) for a chat: this is somebody else's.
      if (await _pull.fetchChatRaw(chatId) != null) return false;
    } on DioException catch (error) {
      if (saysChatIsGone(error.response)) return true;
      cause = error;
    } on SyncTerminalException {
      // Refused as the change was.
    }
    throw _Waits(refused, cause);
  }
}

/// The server refused a change, and nothing tells yet what that means: it is
/// tried again after the usual pause.
final class _Waits implements KeepsCause, Exception {
  const _Waits(this.refused, [this.cause]);

  final SyncTerminalException refused;

  /// Why the chat could not be read.
  @override
  final Object? cause;

  @override
  String toString() => 'Waits, refused: $refused';
}
