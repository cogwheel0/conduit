import 'dart:async';
import 'dart:io' show IOException;

import 'package:clock/clock.dart' show clock;
import 'package:dio/dio.dart';
import 'package:riverpod/misc.dart' show ProviderBase, ProviderException;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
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

  /// Each read, and the server it was for; null where its error doesn't say.
  final Map<_Read, String?> _unanswered = {};

  /// When each was last made again, until it is answered.
  final Map<_Read, DateTime> _madeAt = {};
  ProviderContainer? _container;
  StreamSubscription<Uri>? _traffic;

  /// Reads the unanswered providers of [container] and its children again.
  void readAgainIn(ProviderContainer container) {
    _container = container;
    _traffic = ConnectivityService.successfulTraffic.listen((server) {
      if (_unanswered.isEmpty) return;
      final origin = ConnectivityService.originKey(server);
      // Not in the midst of what told of the answer: a provider's own build.
      if (_due(origin).isNotEmpty) scheduleMicrotask(() => _readAgain(origin));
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
    if (_unansweredBy(error) case (:final server)) {
      _unanswered[read] = ConnectivityService.originKey(server);
    } else {
      _unanswered.remove(read);
      _madeAt.remove(read);
    }
  }

  List<_Read> _due(String? origin) {
    final now = clock.now();
    return [
      for (final MapEntry(key: read, value: server) in _unanswered.entries)
        if (server == null || server == origin)
          if (_madeAt[read] case final made
              when made == null || now.difference(made) >= again)
            read,
    ];
  }

  void _readAgain(String? origin) {
    if (_container == null) return;
    for (final read in _due(origin)) {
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

/// The server that gave [error]'s request no answer, null inside where it
/// isn't known; null for any other error. A proxy that says it can't reach
/// the server behind it answers for itself alone.
({Uri? server})? _unansweredBy(Object error) {
  if (error is ProviderException) return _unansweredBy(error.exception);
  if (tailscaleRefusalIn(error) != null) return null;
  switch (error) {
    case DioException(:final type, :final response, :final requestOptions):
      final cause = error.error;
      final unanswered = switch (type) {
        DioExceptionType.connectionError ||
        DioExceptionType.connectionTimeout ||
        DioExceptionType.sendTimeout ||
        DioExceptionType.receiveTimeout => true,
        // A connection cut off half way.
        DioExceptionType.unknown when response == null =>
          cause is IOException ||
              cause is ApiError && _unansweredBy(cause) != null,
        _ => const {502, 503, 504}.contains(response?.statusCode),
      };
      return unanswered ? (server: requestOptions.uri) : null;
    case ApiError(:final DioException originalError):
      return _unansweredBy(originalError);
    case ApiError(type: ApiErrorType.network || ApiErrorType.timeout):
      return (server: null);
    default:
      return null;
  }
}
