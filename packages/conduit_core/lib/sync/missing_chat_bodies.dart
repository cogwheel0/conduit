import 'dart:math' as math;

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/missing_chats.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:dio/dio.dart';

import 'pull_sync.dart';
import 'sync_api_client.dart';

/// How many chats or notes one call may find unreadable before it leaves the
/// rest to the next.
const int kMostUnreadable = 5 * kPullFetchConcurrency;

/// The listed chats a read brought no body for, while the app runs. Each is
/// asked for once more by the next call, and after that no more than once an
/// hour: a 404 can be a proxy's, for a moment, and Open WebUI answers as for a
/// chat it does not have when it could not load one.
class UnreadBodies {
  UnreadBodies({int Function()? elapsedMs}) : _elapsedMs = elapsedMs ?? _clock();

  static int Function() _clock() {
    final stopwatch = Stopwatch()..start();
    return () => stopwatch.elapsedMilliseconds;
  }

  static const again = Duration(hours: 1);

  final int Function() _elapsedMs;
  final Map<String, ({int answers, int atMs})> _tried = {};

  /// Notes that chat [id] was asked for in vain. Only what the server
  /// [answered] counts towards [waits].
  void failed(String id, {required bool answered}) {
    _tried[id] = (
      answers: (_tried[id]?.answers ?? 0) + (answered ? 1 : 0),
      atMs: _elapsedMs(),
    );
  }

  void read(String id) => _tried.remove(id);

  bool tried(String id) => _tried.containsKey(id);

  bool waits(String id) {
    final tried = _tried[id];
    return tried != null &&
        tried.answers > 1 &&
        _elapsedMs() - tried.atMs < again.inMilliseconds;
  }
}

/// Whether [error] says that nothing can be read now, whatever is asked for.
/// Other answers are about the one chat or note, or can be: Open WebUI has a
/// 403 for an account that may read none, and a proxy may refuse a single one.
bool isFailureOfAll(Object error) {
  final status = switch (error) {
    SyncTerminalException(:final statusCode) => statusCode,
    DioException(:final response) => response?.statusCode ?? 0,
    _ => null,
  };
  return const {0, 401, 408, 429, 502, 503, 504}.contains(status);
}

/// Reads the bodies of the chats held as listed alone ([MissingChats]), newest
/// first and as many at a time as a pull reads. Those tried before come last,
/// so that they hold up none.
///
/// Each is asked for once, those stored meanwhile too, while [goOn]. Several
/// failures in a row end it, unless they are the chats' own: then the server
/// still answers for its list. [kMostUnreadable] of the chats' own end it as
/// well, those the server does not have included, in a row or not. What is left
/// has no body yet, so the next call goes on with it. [unread] is for a caller
/// to pass again: only the deletion reconcile may remove a chat.
Future<void> readMissingChatBodies({
  required SyncApiClient client,
  required PullSync pull,
  required AppDatabase db,
  required bool Function() goOn,
  required UnreadBodies unread,
  Future<void> Function()? whenIdle,
}) async {
  final asked = <String>{};
  var waiting = const <String>[];
  var next = 0;
  var read = 0;
  var unreadable = 0;
  var failedInARow = 0;
  var allFailed = false;
  void answered() {
    failedInARow = 0;
    allFailed = false;
  }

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
    while (failedInARow < kPullFetchConcurrency &&
        unreadable < kMostUnreadable &&
        next < waiting.length) {
      await whenIdle?.call();
      if (!goOn() || next >= waiting.length) return;
      final id = waiting[next++];
      asked.add(id);
      try {
        final response = await pull.fetchChatRaw(id);
        if (response == null) {
          unread.failed(id, answered: true);
          unreadable++;
        } else {
          if (!goOn()) return;
          await pull.mergeChatResponseForAdapter(response);
          unread.read(id);
          read++;
        }
        answered();
      } catch (error, stackTrace) {
        if (await gone(id, error)) {
          unread.failed(id, answered: true);
          unreadable++;
          answered();
          continue;
        }
        final ofAll = isFailureOfAll(error);
        unread.failed(id, answered: !ofAll);
        failedInARow++;
        if (ofAll) {
          allFailed = true;
        } else {
          unreadable++;
        }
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

  Future<bool> stillAnswers() async {
    if (allFailed) return false;
    try {
      await client.getChatListPage(1);
      return true;
    } catch (_) {
      return false;
    }
  }

  while (goOn() && unreadable < kMostUnreadable) {
    if (failedInARow >= kPullFetchConcurrency) {
      if (!await stillAnswers()) break;
      answered();
    }
    final due = [
      for (final id in await db.chatsDao.chatIdsWithoutBody())
        if (!asked.contains(id) && !unread.waits(id)) id,
    ];
    waiting = [
      ...due.where((id) => !unread.tried(id)),
      ...due.where(unread.tried),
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
