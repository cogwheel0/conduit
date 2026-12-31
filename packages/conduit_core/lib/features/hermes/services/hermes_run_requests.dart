import 'dart:async';

import 'package:dio/dio.dart';

/// Why a turn is cancelled that the person stops, and not what ends around it, such
/// as its account or its connection.
const String kHermesTurnStopped = 'stopped';

/// The requests that ask Hermes for a run, until they are answered: only the answer
/// names the run, and with it what a Stop has to stop.
class HermesRunRequests {
  /// Each request's own token, by its turn's.
  final Map<CancelToken, CancelToken> _open = {};

  /// Runs [ask] for [turn]. A Stop leaves the request [wait] to be answered. Whatever
  /// else ends the turn cuts it at once.
  Future<T> run<T>(
    CancelToken turn,
    Future<T> Function(CancelToken request) ask, {
    required Duration wait,
  }) async {
    final request = _open[turn] = CancelToken();
    Timer? giveUp;
    unawaited(
      turn.whenCancel.then<void>((ended) {
        if (request.isCancelled) return;
        if (ended.error == kHermesTurnStopped && _open[turn] == request) {
          giveUp = Timer(wait, () => request.cancel(ended));
        } else {
          request.cancel(ended);
        }
      }),
    );
    try {
      return await ask(request);
    } finally {
      _open.remove(turn);
      giveUp?.cancel();
    }
  }

  /// Cuts [turn]'s request, also one that a Stop left to be answered.
  void cut(CancelToken turn) => _open[turn]?.cancel('cut');

  void cutAll() => _open.keys.toList().forEach(cut);
}
