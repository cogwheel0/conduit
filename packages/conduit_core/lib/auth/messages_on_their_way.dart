import 'dart:async';

import 'package:riverpod/riverpod.dart';

/// The messages being sent. A session found over meanwhile ends once they are:
/// a message stored by then waits for the next sign-in, and one whose chat
/// closed under it would be refused.
final messagesOnTheirWayProvider = Provider<MessagesOnTheirWay>(
  (_) => MessagesOnTheirWay(),
);

final class MessagesOnTheirWay {
  MessagesOnTheirWay({Future<void> Function(Duration)? pause})
    : _pause = pause ?? Future<void>.delayed;

  /// How long a session's end waits for them.
  static const Duration limit = Duration(seconds: 5);

  final Future<void> Function(Duration) _pause;
  final Set<Object> _going = {};
  Completer<void>? _none;
  Future<void>? _wait;

  /// Counts [send]'s message until it ends.
  Future<T> during<T>(Future<T> Function() send) async {
    final message = Object();
    _going.add(message);
    try {
      return await send();
    } finally {
      if (_going.remove(message) && _going.isEmpty) {
        _none?.complete();
        _none = null;
      }
    }
  }

  /// Completes once none is left, or [limit] is over: those still going are
  /// waited for no more then. Null when there is nothing to wait for.
  Future<void>? get sent {
    if (_going.isEmpty) return null;
    return _wait ??= () async {
      await Future.any([
        (_none ??= Completer<void>()).future,
        _pause(limit),
      ]);
      _going.clear();
      _none = null;
      _wait = null;
    }();
  }
}
