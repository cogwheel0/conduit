import 'dart:async';
import 'dart:io';

import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:dio/dio.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'hermes_backend_service.dart' show HermesDesktopGatewayStartingException;
import 'hermes_desktop_api_service.dart' show HermesDesktopHttpException;
import 'hermes_desktop_transport.dart' show HermesDesktopRpcException;

/// How long a turn waits before each new try to reach the server that goes on
/// writing its answer.
const List<Duration> kHermesReachDelays = [
  Duration(seconds: 1),
  Duration(seconds: 2),
  Duration(seconds: 4),
  Duration(seconds: 8),
  Duration(seconds: 15),
  Duration(seconds: 30),
  Duration(seconds: 30),
];

/// Whether [error] says only that Hermes could not be reached, and nothing of
/// its answer. Not a refusal, nor a certificate that isn't trusted.
bool hermesOutOfReach(Object? error) => switch (error) {
  DioException(type: DioExceptionType.cancel || DioExceptionType.badCertificate) =>
    false,
  DioException(:final response?) => _notThere(response.statusCode),
  DioException(type: DioExceptionType.unknown, :final error) =>
    hermesOutOfReach(error),
  DioException() => true,
  HermesDesktopHttpException(:final status) => _notThere(status),
  HermesDesktopRpcException(
    :final timedOut,
    :final disconnected,
    :final notReady,
  ) =>
    timedOut || disconnected || notReady,
  WebSocketChannelException(:final inner) =>
    inner == null || hermesOutOfReach(inner),
  WebSocketException(:final httpStatusCode) => _notThere(httpStatusCode),
  TlsException() => false,
  HermesDesktopGatewayStartingException() ||
  IOException() ||
  TimeoutException() => true,
  _ => false,
};

/// What stands before Hermes answers for it.
bool _notThere(int? status) => const {502, 503, 504}.contains(status);

/// The waits of one turn between its tries to reach Hermes again.
///
/// They end at once, and start afresh, as the app comes to the front: the
/// network is often back a moment after it only. That is heard from the first
/// wait until Hermes is [back], also while a try is out. In the background they
/// never end the turn. A phone lets an app go there without a network.
final class HermesReachWait {
  HermesReachWait({this.lifecycle, this.tell, this.delays = kHermesReachDelays});

  final AppLifecyclePort? lifecycle;

  /// Told as Hermes gets out of reach, and as it is back.
  final void Function(bool reached)? tell;
  final List<Duration> delays;

  int _tries = 0;
  bool _reached = true;
  StreamSubscription<AppLifecyclePhase>? _front;
  void Function()? _endWait;

  void _say(bool reached) {
    if (reached == _reached) return;
    _reached = reached;
    tell?.call(reached);
  }

  /// Hermes is heard: the next try is now.
  void heard() => _endWait?.call();

  /// Hermes answered.
  void back() {
    close();
    _say(true);
  }

  /// The turn is over, or its last try.
  void close() {
    _tries = 0;
    unawaited(_front?.cancel());
    _front = null;
  }

  /// Waits after a try that did not reach it. False once there were enough, with
  /// the app in front. [until] ends a wait early.
  Future<bool> again({Future<void>? until}) async {
    _say(false);
    final away = lifecycle?.current?.isBackground ?? false;
    if (_tries >= delays.length && !away) return false;
    _front ??= lifecycle?.changes.listen((phase) {
      if (phase != AppLifecyclePhase.resumed) return;
      _tries = 0;
      _endWait?.call();
    });
    final over = Completer<void>();
    void end() {
      if (!over.isCompleted) over.complete();
    }

    _endWait = end;
    final timer = _tries < delays.length ? Timer(delays[_tries++], end) : null;
    unawaited(until?.whenComplete(end));
    await over.future;
    timer?.cancel();
    return true;
  }
}
