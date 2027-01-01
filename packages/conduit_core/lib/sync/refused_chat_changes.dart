import 'package:conduit_core/auth/sign_in_failure.dart' show mayBeProxyAnswer;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_kept_deletes.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show KeepsCause;
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/chat_update_edits.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:drift/drift.dart' show Value;

/// A read before a change was sent said that the chat is gone.
const chatIsGone = SyncTerminalException(
  statusCode: 401,
  message: 'the chat is gone',
);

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

/// Told what was refused of a chat, and its title. [settingsOf] is the chat's id
/// where its own settings weren't taken: a place, a name or a delete refused alone
/// says nothing of them.
typedef ChatRefusalTeller =
    void Function(ChatRefusal refusal, String? settingsOf, String title);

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
    Future<bool> Function()? serverAnswers,
    ChatRefusalTeller? tell,
  }) : _db = db,
       _locks = locks,
       _pull = pull,
       _session = session,
       _serverAnswers = serverAnswers,
       _tell = tell;

  final AppDatabase _db;
  final ConversationLocks _locks;
  final PullSync _pull;

  /// The account's session in use, null for none: what the server says to one
  /// session is nothing to the next.
  final Object? Function() _session;
  final ChatRefusalTeller? _tell;

  /// As the drainer's ([OutboxDrainer]).
  final Future<bool> Function()? _serverAnswers;

  /// Returns once the refused update [op] is done with. Rethrows [refused] for
  /// one to be set aside until the chat is changed again, and throws what the
  /// drainer tries again when nothing can be told yet.
  Future<void> settle(OutboxOp op, SyncTerminalException refused) async {
    await _confirm(refused);
    final session = _session();
    final chats = _db.chatsDao;
    final (envelopes, titles) = (
      chats.localEnvelopeClock,
      chats.localTitleClock,
    );
    final server = await _serverCopy(op.chatId!, refused);
    await _settle(
      op,
      refused,
      server,
      session,
      changedSince: () =>
          chats.envelopeChangedSince(op.chatId!, envelopes) ||
          chats.titleWrittenSince(op.chatId!, titles),
    );
  }

  /// Returns once the refused delete [op] is done with: the chat is back, with
  /// all that waited in it, or it was gone already. Throws what the drainer
  /// tries again when nothing can be told yet.
  Future<void> settleDelete(OutboxOp op, SyncTerminalException refused) async {
    await _confirm(refused);
    final session = _session();
    final chatId = op.chatId!;
    final server = await _serverCopy(chatId, refused);
    await _locks.runExclusive(chatId, () async {
      void requireSession() {
        if (session == null || !identical(_session(), session)) {
          throw _Waits(refused);
        }
      }

      requireSession();
      final chat = await _db.chatsDao.getChat(chatId);
      requireSession();
      if (server == null || chat == null) {
        return _db.chatsDao.purgeReconciledChat(chatId);
      }
      await _db.transaction(() async {
        await _db.chatsDao.bringBack(chatId, refusedSeq: op.seq);
        // Undone: the delete waits for the session in use now.
        requireSession();
      });
      _tell?.call(ChatRefusal.deleted, null, chat.title);
    });
  }

  /// An update met by the delete of its chat, whatever became of it, is not
  /// done: it goes with the chat, or is sent once the server refused the delete.
  Future<void> requireNoDelete(String chatId) async {
    if (await _db.outboxDao.waitsForDelete(chatId)) throw const _MetByDelete();
  }

  /// Runs [read], which looks at the chat before the update [op] is sent, and
  /// tells when that finds [chatIsGone].
  Future<T> unlessGone<T>(OutboxOp op, Future<T> Function() read) async {
    final session = _session();
    try {
      return await read();
    } on SyncTerminalException catch (refused) {
      if (identical(refused, chatIsGone)) {
        await _confirm(refused);
        await _settle(op, refused, null, session);
      }
      rethrow;
    }
  }

  /// Before anything is told or put back: a proxy may have refused it.
  Future<void> _confirm(SyncTerminalException refused) async {
    if (mayBeProxyAnswer(refused.statusCode) &&
        !await (_serverAnswers?.call() ?? Future.value(true))) {
      throw const RefusalUnconfirmed();
    }
  }

  /// [read] is the chat as the server has it, null when it is gone, as
  /// [session] was told. It is read again when the chat was [changedSince] here:
  /// it may tell of the chat before that.
  Future<void> _settle(
    OutboxOp op,
    SyncTerminalException refused,
    Map<String, dynamic>? read,
    Object? session, {
    bool Function()? changedSince,
  }) async {
    final chatId = op.chatId!;
    await _locks.runExclusive(chatId, () async {
      void requireSession() {
        if (session == null || !identical(_session(), session)) {
          throw _Waits(refused);
        }
      }

      final chat = await _db.chatsDao.getChat(chatId);
      requireSession();
      // Deleted here since, or let go with the change by the full pass, which
      // told of it.
      if (chat == null || chat.deleted) return;
      final server = read != null && (changedSince?.call() ?? false)
          ? await _serverCopy(chatId, refused)
          : read;
      requireSession();
      if (server == null || refused is! ChatBodyTakenRefusal) {
        _tell?.call(
          server == null ? ChatRefusal.gone : ChatRefusal.changed,
          server == null || ChatUpdateEdits.decode(op.payload).params
              ? chatId
              : null,
          chat.title,
        );
        _db.outboxDao.noteRefusalTold(op.seq);
        throw refused;
      }
      // What waits behind the update has what it needs on the server. The pin,
      // the archive and the folder are as they are there: no pull may look at
      // the chat again, as its date can be the one stored here.
      await _db.transaction(() async {
        final owed = await _db.outboxDao.owesServer(
          chatId,
          exceptSeq: op.seq,
        );
        await (_db.update(_db.chats)..where((t) => t.id.equals(chatId))).write(
          ChatsCompanion(dirty: Value(owed)),
        );
        await _db.chatsDao.applyServerPinAndArchive(
          chatId,
          pinned: server['pinned'] == true,
          archived: server['archived'] == true,
          folderId: Value(server['folder_id'] as String?),
          settledSeq: op.seq,
        );
        if (ChatUpdateEdits.decode(op.payload).title) {
          await _putTitleBack(op, chat.title, server['title']);
        }
        // Undone: the update waits for the session in use now.
        requireSession();
      });
      if (!identical(_session(), session)) return;
      _tell?.call(ChatRefusal.changed, null, chat.title);
    });
  }

  /// The title [shown] goes back to the [server]'s, unless the chat was renamed
  /// again since.
  Future<void> _putTitleBack(OutboxOp op, String shown, Object? server) async {
    if (server is! String || server == shown) return;
    final later = await _db.outboxDao.pendingChatEdits(
      op.chatId!,
      exceptSeq: op.seq,
    );
    if (later.title) return;
    await _db.chatsDao.updateServerGeneratedTitle(
      op.chatId!,
      server,
      renamedHere: true,
    );
  }

  /// What tells of a move refused by a 404 and put back, to the session in use
  /// now and no other ([PushSync.onMoveRefused]).
  void Function(String title) moveTeller() {
    final session = _session();
    return (title) {
      if (session == null || !identical(_session(), session)) return;
      _tell?.call(ChatRefusal.moved, null, title);
    };
  }

  /// The chat as the server has it now; null when it says that it is gone.
  Future<Map<String, dynamic>?> _serverCopy(
    String chatId,
    SyncTerminalException refused,
  ) async {
    Object? cause;
    try {
      // Open WebUI has no 404 (null) for a chat: this is somebody else's.
      if (await _pull.fetchChatRaw(chatId) case final copy?) return copy;
    } on DioException catch (error) {
      if (saysChatIsGone(error.response)) return null;
      cause = error;
    } on SyncTerminalException {
      // Refused as the change was.
    }
    throw _Waits(refused, cause);
  }
}

final class _MetByDelete implements OutboxDeferralException {
  const _MetByDelete();

  @override
  String toString() => 'the chat is to be deleted';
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
