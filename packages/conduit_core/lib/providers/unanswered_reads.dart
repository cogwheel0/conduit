import 'dart:async';

import 'package:clock/clock.dart' show clock;
import 'package:riverpod/misc.dart' show ProviderBase;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/network/unanswered.dart';
import 'package:conduit_core/services/connectivity_service.dart';

typedef _Read = ({ProviderContainer container, ProviderBase<Object?> provider});

/// A host's providers whose last read got no answer from its server.
///
/// Riverpod tries a failed read again for some 38 seconds. After that the
/// provider keeps the error, and hands it to everyone who asks: a list read
/// while the server was away stayed missing until the app was started again.
/// Each such read is made once more when that server answers anything
/// ([ConnectivityService.successfulTraffic]). A refusal is an answer, and is
/// left alone; what Tailscale refused is `TailscaleRefusedReads`'.
final class UnansweredReads extends ProviderObserver {
  /// How long a read that got no answer again, from a server that answers
  /// others, waits before it is made once more.
  static const Duration again = Duration(minutes: 5);

  /// Each read, and the address it asked; null where its error doesn't say.
  final Map<_Read, Uri?> _unanswered = {};

  /// When each was last made again, until it is answered.
  final Map<_Read, DateTime> _madeAt = {};
  ProviderContainer? _container;
  StreamSubscription<Uri>? _traffic;

  /// Reads the unanswered providers of [container] and its children again.
  void readAgainIn(ProviderContainer container) {
    _container = container;
    _traffic = ConnectivityService.successfulTraffic.listen((server) {
      if (_unanswered.isEmpty) return;
      // Not in the midst of what told of the answer: a provider's own build.
      if (_due(server).isNotEmpty) scheduleMicrotask(() => _readAgain(server));
    });
  }

  @override
  void didUpdateProvider(
    ProviderObserverContext context,
    Object? previousValue,
    Object? newValue,
  ) {
    final read = _read(context);
    if (newValue is AsyncError && !newValue.isLoading) {
      return _failed(read, newValue.error);
    }
    _unanswered.remove(read);
    if (newValue is AsyncData && !newValue.isLoading) _madeAt.remove(read);
  }

  @override
  void providerDidFail(
    ProviderObserverContext context,
    Object error,
    StackTrace stackTrace,
  ) => _failed(_read(context), error);

  @override
  void didUnmountProvider(ProviderObserverContext context) {
    _unanswered.remove(_read(context));
    _madeAt.remove(_read(context));
  }

  @override
  void didDisposeProviderContainer(ProviderContainer container) {
    _unanswered.removeWhere((read, _) => read.container == container);
    _madeAt.removeWhere((read, _) => read.container == container);
    if (!identical(container, _container)) return;
    _container = null;
    unawaited(_traffic?.cancel());
  }

  static _Read _read(ProviderObserverContext context) =>
      (container: context.container, provider: context.provider);

  void _failed(_Read read, Object error) {
    if (unansweredBy(error) case (:final asked)) {
      _unanswered[read] = asked;
    } else {
      _unanswered.remove(read);
      _madeAt.remove(read);
    }
  }

  List<_Read> _due(Uri server) {
    final now = clock.now();
    return [
      for (final MapEntry(key: read, value: asked) in _unanswered.entries)
        if (asked == null || _isAt(server, asked))
          if (_madeAt[read] case final made
              when made == null || now.difference(made) >= again)
            read,
    ];
  }

  void _readAgain(Uri server) {
    if (_container == null) return;
    for (final read in _due(server)) {
      _unanswered.remove(read);
      _madeAt[read] = clock.now();
      read.container.invalidate(read.provider);
      // Also where nobody listens: who asked was given the error, and hears
      // of the list only once it is there.
      try {
        read.container.read(read.provider);
      } on Object {
        // A provider that isn't asynchronous throws what one it reads failed
        // with. It follows that one.
      }
    }
  }
}

/// Whether [asked] is an address of [server]: another server can be at the
/// same host, under a path of its own.
bool _isAt(Uri server, Uri asked) {
  final path = server.path.replaceFirst(RegExp(r'/+$'), '');
  return ConnectivityService.originKey(asked) ==
          ConnectivityService.originKey(server) &&
      '${asked.path}/'.startsWith('$path/');
}
