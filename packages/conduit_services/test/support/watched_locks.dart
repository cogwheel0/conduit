import 'dart:async';

import 'package:conduit_core/sync/chat_locks.dart';

/// Chat locks that say when one is asked for.
final class WatchedLocks extends ConversationLocks {
  final Map<String, Completer<void>> _asked = <String, Completer<void>>{};

  /// Completes once [chatId]'s lock is next asked for: whoever asked has its
  /// place in the line then.
  Future<void> asked(String chatId) =>
      (_asked[chatId] ??= Completer<void>()).future;

  @override
  Future<T> runExclusive<T>(String chatId, Future<T> Function() action) {
    final run = super.runExclusive(chatId, action);
    _asked.remove(chatId)?.complete();
    return run;
  }
}
