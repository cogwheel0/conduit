import 'dart:async';

import 'package:dio/dio.dart' show CancelToken, DioException;

import '../models/terminal_models.dart';

/// Whether the account's terminals could be read, by the last read of them that
/// ended, whoever asked: a chat, a page or a provider. Each of these has only its
/// own answer, and one that failed would stand there although another was given
/// the list since.
final class TerminalListStanding {
  TerminalListStanding._();

  static final _all = Expando<TerminalListStanding>('terminal-list-standing');

  /// Of [service], a `TerminalService`.
  static TerminalListStanding of(Object service) =>
      _all[service] ??= TerminalListStanding._();

  final _changes = StreamController<void>.broadcast();

  /// Tells when the list can't be read any more, and when it can again.
  Stream<void> get changes => _changes.stream;

  /// Why the list, or half of it, could not be read. Null once it was.
  TerminalListFailure? get failure => _failure;
  TerminalListFailure? _failure;

  /// Another one each time the list could be read again; null before.
  Object? get cameBack => _cameBack;
  Object? _cameBack;

  Future<List<TerminalServerInfo>> follow(
    Future<List<TerminalServerInfo>> read,
  ) async {
    try {
      final servers = await read;
      _ended(
        servers is HalfReadTerminalServers
            ? TerminalListFailure._(servers.error, servers.failure)
            : null,
      );
      return servers;
    } on DioException catch (error, stackTrace) {
      // Given up with its session, it says nothing of the list.
      if (!CancelToken.isCancel(error)) {
        _ended(TerminalListFailure._(error, stackTrace));
      }
      rethrow;
    } catch (error, stackTrace) {
      _ended(TerminalListFailure._(error, stackTrace));
      rethrow;
    }
  }

  void _ended(TerminalListFailure? failure) {
    final was = _failure;
    _failure = failure?..isNew = was?.isNew ?? true;
    if ((was == null) == (failure == null)) return;
    if (failure == null) _cameBack = Object();
    _changes.add(null);
  }
}

final class TerminalListFailure {
  TerminalListFailure._(this._error, this._stackTrace);

  final Object _error;
  final StackTrace _stackTrace;

  /// Whether nobody has begun to read the list again since it failed.
  bool isNew = true;

  Never rethrowIt() => Error.throwWithStackTrace(_error, _stackTrace);
}
