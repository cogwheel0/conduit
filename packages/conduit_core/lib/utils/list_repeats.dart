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

  void cancel() => _next?.cancel();

  /// Begins after [error]. Before and after each [read], [unread] gives what
  /// the list failed with, or null once it is there or nobody's any more.
  void start(
    Object error, {
    required Object? Function() unread,
    required Future<void> Function() read,
    Duration? Function(int, Object)? retry,
    int tries = 0,
  }) {
    cancel();
    final wait = (retry ?? ProviderContainer.defaultRetry)(tries, error);
    if (wait == null) return;
    _next = Timer(wait, () async {
      if (unread() == null) return;
      await read();
      if (unread() case final error?) {
        start(
          error,
          unread: unread,
          read: read,
          retry: retry,
          tries: tries + 1,
        );
      }
    });
  }
}
