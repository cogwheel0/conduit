import 'dart:async';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/message_delete_undo.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:riverpod/riverpod.dart';

/// Told the id of a chat whose messages are back because its server does not
/// delete them.
final messageDeletesTakenBackProvider = Provider<StreamController<String>>((
  ref,
) {
  final chats = StreamController<String>.broadcast();
  ref.onDispose(chats.close);
  return chats;
});

/// [MessageDeletes] of [db], which says what it takes back while that is the
/// database in use.
MessageDeletes messageDeletesOf(
  Ref ref,
  AppDatabase db,
  PushSync push,
  ConversationLocks locks,
) => MessageDeletes(
  db: db,
  push: push,
  locks: locks,
  onTakenBack: (chatId) {
    if (!ref.mounted || !identical(ref.read(appDatabaseProvider), db)) return;
    ref.read(messageDeletesTakenBackProvider).add(chatId);
  },
);

/// Sends the deletes of messages the user asked for, and takes one back that
/// the server keeps refusing: until then the chat's later ops wait behind it.
final class MessageDeletes {
  MessageDeletes({
    required AppDatabase db,
    required PushSync push,
    required ConversationLocks locks,
    required void Function(String chatId) onTakenBack,
  }) : _db = db,
       _push = push,
       _locks = locks,
       _onTakenBack = onTakenBack;

  /// How often the server is asked before its refusal is final. One answer is
  /// not: Open WebUI 0.13.4 answers 401 when it fails to write.
  static const int _tries = 5;

  final AppDatabase _db;
  final PushSync _push;
  final ConversationLocks _locks;
  final void Function(String chatId) _onTakenBack;

  Future<void> send(OutboxOp op, String chatId, List<String> ids) async {
    final gone = <String>{};
    try {
      for (final id in ids) {
        if (gone.contains(id)) continue;
        await _push.pushDeleteMessages(chatId, [id]);
        gone.addAll(await _db.chatsDao.messageDeleteLanded(op.seq, id));
      }
    } on DioException catch (error) {
      // Of a chat the session owns: any other delete is parked.
      final status = error.response?.statusCode ?? 0;
      final refused =
          status >= 400 && status < 500 && status != 408 && status != 429;
      if (!refused || op.attempts + 1 < _tries) rethrow;
      final back = await _locks.runExclusive(
        chatId,
        () => _db.chatsDao.takeBackMessageDelete(op.seq),
      );
      if (back == null) rethrow;
      if (back) _onTakenBack(chatId);
    }
  }
}
