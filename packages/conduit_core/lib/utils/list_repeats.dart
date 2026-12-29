import 'dart:async';

import 'package:riverpod/riverpod.dart';

/// For the `retry` of a provider that reads a list and repeats that itself, with
/// a [ListRepeats]. Riverpod's own tries go on for some 38 seconds, and whoever
/// waits for the provider's `.future` is given no answer until then: a message
/// or a call hung on it, and so did trying again.
Duration? repeatedByListRepeats(int retryCount, Object error) => null;

/// Reads a list that could not be read again, behind the error everyone was
/// given at once: whenever and as long apart as Riverpod would by [retry], the
/// host's rule, which leaves alone what asking again can't help.
final class ListRepeats {
  Timer? _next;

  /// The newest [start]: a try still under way as it was replaced goes no
  /// further.
  int _started = 0;

  void cancel() {
    _started++;
    _next?.cancel();
  }

  /// Begins after [error], and goes on while the list is still [missing]. Each
  /// [read] is one try and gives what it failed with, which decides about the
  /// next; null where it says nothing new, as another read was newer.
  void start(
    Object error, {
    required bool Function() missing,
    required Future<Object?> Function() read,
    Duration? Function(int, Object)? retry,
  }) {
    cancel();
    final started = _started;
    bool goesOn() => started == _started && missing();
    var failure = error;
    void wait(int tries) {
      final pause = (retry ?? ProviderContainer.defaultRetry)(tries, failure);
      if (pause == null) return;
      _next = Timer(pause, () async {
        if (!goesOn()) return;
        failure = await read() ?? failure;
        if (goesOn()) wait(tries + 1);
      });
    }

    wait(0);
  }
}
