import 'dart:convert';
import 'dart:math' as math;

import 'package:collection/collection.dart' show DeepCollectionEquality;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:drift/drift.dart';

/// What became of a chat whose change its server refused.
enum ChatRefusal {
  /// Its title, pin, archive or settings are the server's again.
  changed,

  /// It is in the folder it was in.
  moved,

  /// It was not deleted, and is back.
  deleted,

  /// The server no longer has it, and it is gone here too.
  gone,

  /// The server no longer has it. It stays here for a message never sent.
  goneKept,
}

/// Settles the changes of chats that Open WebUI refused.
///
/// It answers 401 alike for a chat that is gone, a right that is missing, an
/// account waiting for approval and a session that ended, so the refusal
/// alone says nothing: the chat is read once, and that answer decides.
class RefusedChatChanges {
  RefusedChatChanges({
    required AppDatabase db,
    required ConversationLocks locks,
    required PullSync pull,
    void Function(String chatId)? onPurged,
    void Function(ChatRefusal refusal, String title)? tell,
  }) : _db = db,
       _locks = locks,
       _pull = pull,
       _onPurged = onPurged,
       _tell = tell;

  final AppDatabase _db;
  final ConversationLocks _locks;
  final PullSync _pull;
  final void Function(String chatId)? _onPurged;
  final void Function(ChatRefusal refusal, String title)? _tell;

  /// Chats just put back whose messages are still to be sent: the refusal of
  /// that push says nothing new.
  final Set<String> _putBack = <String>{};

  static const _kept = 'the chat is gone and holds a message never sent';

  /// Returns once the [refused] change [op] is settled. Throws what the drainer
  /// tries again when nothing can be told yet, and a [SyncTerminalException]
  /// for a chat that is gone and stays here.
  Future<void> settle(OutboxOp op, SyncTerminalException refused) async {
    final chatId = op.chatId!;
    if (_putBack.remove(chatId) && !_names(op)) throw _Waits(refused);
    final Map<String, dynamic>? raw;
    try {
      raw = await _pull.fetchChatRaw(chatId);
    } on DioException catch (error) {
      if (saysChatIsGone(error.response)) return _settleGone(op, refused);
      throw _Waits(refused);
    } on SyncTerminalException {
      throw _Waits(refused);
    }
    // Open WebUI has no 404 for a chat: this is somebody else's.
    if (raw == null) throw _Waits(refused);
    await _settleShown(op, raw, refused);
  }

  /// Tells of a move the server refused by a 404, put back already.
  Future<void> moveRefused(String chatId) async {
    final chat = await _db.chatsDao.getChat(chatId);
    if (chat != null) _tell?.call(ChatRefusal.moved, chat.title);
  }

  /// Has the changes that a version before this one parked tried once more.
  Future<void> requeueParked({required int nowEpochSeconds}) async {
    for (final kind in [OutboxKind.updateChat, OutboxKind.deleteChat]) {
      for (final op in await _db.outboxDao.parkedOfKind(kind)) {
        if (op.lastError?.contains(_kept) ?? false) continue;
        await _db.outboxDao.requeueParked(
          op.seq,
          nowEpochSeconds: nowEpochSeconds,
        );
      }
    }
  }

  static bool _names(OutboxOp op) {
    if (op.kind != OutboxKind.updateChat.name) return true;
    final edits = ChatUpdateEdits.decode(op.payload);
    return edits.legacy || edits.flags.isNotEmpty;
  }

  Future<void> _settleGone(OutboxOp op, SyncTerminalException refused) async {
    final chatId = op.chatId!;
    final title = await _locks.runExclusive(chatId, () async {
      final chat = await _db.chatsDao.getChat(chatId);
      if (chat == null) return null;
      if (!chat.deleted && (await _unsent(chatId)).any(_isOwn)) {
        _tell?.call(ChatRefusal.goneKept, chat.title);
        throw SyncTerminalException(
          statusCode: refused.statusCode,
          message: _kept,
        );
      }
      await _db.chatsDao.purgeReconciledChat(chatId);
      return chat.deleted ? null : chat.title;
    });
    _onPurged?.call(chatId);
    if (title != null) _tell?.call(ChatRefusal.gone, title);
  }

  Future<void> _settleShown(
    OutboxOp op,
    Map<String, dynamic> raw,
    SyncTerminalException refused,
  ) async {
    final chatId = op.chatId!;
    ChatRefusal? refusal;
    var unsent = false;
    await _pull.putBack(raw, () async {
      final chat = await _db.chatsDao.getChat(chatId);
      if (chat == null) return false;
      refusal = chat.deleted
          ? ChatRefusal.deleted
          : _difference(
              chat,
              await _db.outboxDao.pendingChatEdits(chatId),
              raw,
            );
      unsent = !chat.deleted && (await _unsent(chatId)).isNotEmpty;
      if (refusal == null && unsent) throw _Waits(refused);
      await (_db.delete(_db.outboxOps)..where(
            (t) =>
                t.chatId.equals(chatId) &
                t.kind.isIn([
                  OutboxKind.updateChat.name,
                  OutboxKind.deleteChat.name,
                ]),
          ))
          .go();
      // Clean and older than the copy, so that the copy is taken whole but for
      // the messages still to be sent.
      final base = chat.serverUpdatedAt;
      final read = (raw['updated_at'] as num?)?.toInt();
      await (_db.update(_db.chats)..where((t) => t.id.equals(chatId))).write(
        ChatsCompanion(
          deleted: const Value(false),
          dirty: const Value(false),
          serverUpdatedAt: base == null
              ? const Value.absent()
              : Value(math.min(base, read ?? base) - 1),
        ),
      );
      return true;
    });
    if (unsent) _putBack.add(chatId);
    final told = refusal;
    if (told == null) return;
    final chat = await _db.chatsDao.getChat(chatId);
    if (chat != null) _tell?.call(told, chat.title);
  }

  /// How [chat] differs from the server's copy [raw] in what [edits] changed.
  static ChatRefusal? _difference(
    ChatRow chat,
    ChatUpdateEdits edits,
    Map<String, dynamic> raw,
  ) {
    final body = raw['chat'];
    final extra = jsonDecode(chat.rawExtra);
    bool differs(String key) => !const DeepCollectionEquality().equals(
      extra is Map ? extra[key] : null,
      body is Map ? body[key] : null,
    );
    if (edits.title && chat.title != raw['title'] ||
        edits.pin && chat.pinned != (raw['pinned'] == true) ||
        edits.archive && chat.archived != (raw['archived'] == true) ||
        edits.params && differs('params') ||
        edits.models && differs('models')) {
      return ChatRefusal.changed;
    }
    return edits.folder && chat.folderId != raw['folder_id']
        ? ChatRefusal.moved
        : null;
  }

  Future<List<MessageRow>> _unsent(String chatId) async => [
    for (final message in await _db.messagesDao.getForChat(chatId))
      if (message.dirty) message,
  ];

  static bool _isOwn(MessageRow message) => message.role == 'user';
}

/// The server refused a change, and nothing tells yet what that means: it is
/// tried again after the usual pause.
final class _Waits implements Exception {
  const _Waits(this.refused);

  final SyncTerminalException refused;

  @override
  String toString() => 'Waits, refused: $refused';
}
