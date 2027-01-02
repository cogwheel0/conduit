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

  /// The [failure] that `terminalListReadAgainProvider` ended with last. Another one
  /// since is of a read that it needn't make.
  TerminalListFailure? told;

  /// Another one each time the list could be read again; null before.
  Object? get cameBack => _cameBack;
  Object? _cameBack;

  /// The read that is being made now, if any.
  Future<List<TerminalServerInfo>>? get underWay => _underWay;
  Future<List<TerminalServerInfo>>? _underWay;

  Future<List<TerminalServerInfo>> follow(
    Future<List<TerminalServerInfo>> read,
  ) {
    late final Future<List<TerminalServerInfo>> followed;
    followed = _follow(read).whenComplete(() {
      if (identical(_underWay, followed)) _underWay = null;
    });
    return _underWay = followed;
  }

  Future<List<TerminalServerInfo>> _follow(
    Future<List<TerminalServerInfo>> read,
  ) async {
    try {
      final servers = await read;
      _ended(
        servers is HalfReadTerminalServers
            ? TerminalListFailure._(servers.error, servers.failure, half: true)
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
    _failure = failure;
    if ((was == null) == (failure == null)) return;
    if (failure == null) _cameBack = Object();
    _changes.add(null);
  }
}

final class TerminalListFailure {
  TerminalListFailure._(this._error, this._stackTrace, {this.half = false});

  /// Whether the other half was read: no list that has it tries again by itself.
  final bool half;
  final Object _error;
  final StackTrace _stackTrace;

  Never rethrowIt() => Error.throwWithStackTrace(_error, _stackTrace);
}
