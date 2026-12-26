import 'dart:math' as math;

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/missing_chats.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:dio/dio.dart';

import 'pull_sync.dart';
import 'sync_api_client.dart';

/// Reads the bodies of the chats held as listed alone ([MissingChats]), newest
/// first and as many at a time as a pull reads.
///
/// Each is asked for once, those stored meanwhile too, while [goOn]. Several
/// failures in a row are the connection's or the server's, and end it. What is
/// left has no body yet, so the next call goes on with it. [unreadable] keeps those the server listed
/// and then did not have, for a caller to pass again: only the deletion
/// reconcile may remove them.
Future<void> readMissingChatBodies({
  required SyncApiClient client,
  required PullSync pull,
  required AppDatabase db,
  required bool Function() goOn,
  required Set<String> unreadable,
  Future<void> Function()? whenIdle,
}) async {
  final asked = <String>{};
  var waiting = const <String>[];
  var next = 0;
  var read = 0;
  var failedInARow = 0;

  Future<bool> gone(String id, Object error) async {
    final status = switch (error) {
      SyncTerminalException(:final statusCode) => statusCode,
      DioException(:final response) => response?.statusCode,
      _ => null,
    };
    // Open WebUI answers 401 for a chat it does not have, and for a session
    // that has ended: the probe tells them apart.
    if (status != 401) return false;
    try {
      return !await client.probeChatExists(id);
    } catch (_) {
      return false;
    }
  }

  Future<void> worker() async {
    while (failedInARow < kPullFetchConcurrency && next < waiting.length) {
      await whenIdle?.call();
      if (!goOn() || next >= waiting.length) return;
      final id = waiting[next++];
      try {
        final response = await pull.fetchChatRaw(id);
        if (response == null) {
          unreadable.add(id);
        } else {
          if (!goOn()) return;
          await pull.mergeChatResponseForAdapter(response);
          read++;
        }
        failedInARow = 0;
      } catch (error, stackTrace) {
        if (await gone(id, error)) {
          unreadable.add(id);
          failedInARow = 0;
          continue;
        }
        failedInARow++;
        DebugLogger.error(
          'missing-chat-unread',
          scope: 'sync/missing',
          error: error,
          stackTrace: stackTrace,
          data: {'chatId': id},
        );
      }
    }
  }

  while (failedInARow < kPullFetchConcurrency && goOn()) {
    waiting = [
      for (final id in await db.chatsDao.chatIdsWithoutBody())
        if (!unreadable.contains(id) && asked.add(id)) id,
    ];
    next = 0;
    if (waiting.isEmpty) break;
    await Future.wait([
      for (var i = 0; i < math.min(kPullFetchConcurrency, waiting.length); i++)
        worker(),
    ]);
  }
  if (asked.isEmpty) return;
  DebugLogger.log(
    'missing-chats-read',
    scope: 'sync/missing',
    data: {'asked': asked.length, 'read': read},
  );
}
