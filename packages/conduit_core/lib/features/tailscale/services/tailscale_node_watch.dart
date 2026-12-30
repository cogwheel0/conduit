import 'dart:async';
import 'dart:io';

import 'package:clock/clock.dart';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';

/// Whether [error] says that nothing listens there: macOS and iOS, Linux and
/// Android, Windows. Not a timeout, nor this app being out of sockets.
bool nothingListens(Object? error) =>
    error is SocketException &&
    const {61, 111, 10061}.contains(error.osError?.errorCode);

/// Whether something listens on this device's [port].
Future<bool> loopbackPortAnswers(int port) async {
  try {
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      port,
      timeout: const Duration(seconds: 2),
    );
    socket.destroy();
    return true;
  } catch (error) {
    return !nothingListens(error);
  }
}

extension TailscaleNodeProxy on TailscaleStatus {
  /// Whether [route], a proxy rule's answer, goes through this node, and not
  /// through another proxy, as the system can set.
  bool carries(String route) =>
      proxyPort != 0 &&
      route.startsWith('PROXY') &&
      route.endsWith('127.0.0.1:$proxyPort');
}

/// Finds out that the node's proxy is gone though the node says it is
/// connected, and has the node started anew. iOS takes a suspended app's
/// listening sockets away, and nothing tells the node
/// (https://github.com/tailscale/tailscale/issues/21353).
///
/// One look and one start at a time. Between two starts there is a pause that
/// grows, and after the last of them a node that can't come up is left alone
/// until the app comes to the front again.
final class TailscaleNodeWatch {
  TailscaleNodeWatch({
    required int? Function() port,
    required bool Function() failed,
    required Future<bool> Function(int port) answers,
    required Future<void> Function() restart,
    required void Function() rebind,
  }) : _port = port,
       _failed = failed,
       _answers = answers,
       _restart = restart,
       _rebind = rebind;

  /// The proxy's port while the node says it is ready, else null.
  final int? Function() _port;

  /// Whether the node stopped on an error.
  final bool Function() _failed;
  final Future<bool> Function(int port) _answers;

  /// Says at once that the node is starting, and completes once it was started.
  final Future<void> Function() _restart;

  /// Has the node make its connections anew, which returns at once.
  final void Function() _rebind;

  /// How long the app is away before the node's connections are not to be
  /// trusted.
  static const _longAway = Duration(seconds: 30);

  /// How long after the last start the next may come, by how many there were.
  static const pauses = [
    Duration.zero,
    Duration(seconds: 10),
    Duration(seconds: 30),
    Duration(minutes: 2),
  ];

  /// How long a look that found the port holds.
  static const _fresh = Duration(seconds: 2);

  /// Since when the app isn't in front.
  DateTime? _leftAt;

  int _starts = 0;
  DateTime? _startedAt;
  DateTime? _seenAt;

  /// Whether the node's last start was this one's: only then is a node that
  /// stopped on an error its to start again.
  bool _ours = false;
  Future<void>? _looking;
  Timer? _later;
  bool _closed = false;

  /// The app went to the background.
  void leftFront() => _leftAt ??= clock.now();

  /// The app came to the front.
  ///
  /// After a while away the node's connections may be dead with its proxy still
  /// there, and nothing says so: they are made anew in any case. No request
  /// waits for that. One sent before gets through as soon as it is done.
  void cameToFront() {
    final left = _leftAt;
    _leftAt = null;
    if (left != null &&
        clock.now().difference(left) >= _longAway &&
        _port() != null) {
      _rebind();
    }
    if (_starts > 1) _starts = 1;
    _seenAt = null;
    // The pause it was set for is over.
    _later?.cancel();
    _later = null;
    unawaited(look());
  }

  /// Before a request goes to the proxy: the tap that brings the app back can
  /// be told before the app is said to be in front. Completes once the port
  /// answered, or a new node is starting, which the request then waits for.
  Future<void> beforeRequest() async {
    final seen = _seenAt;
    if (_port() == null ||
        seen != null && clock.now().difference(seen) < _fresh) {
      return;
    }
    await look();
  }

  /// [task] connects to the proxy on [port].
  void follow(ConnectionTask<Socket> task, int port) {
    task.socket.then(
      (_) {},
      onError: (Object error) {
        if (nothingListens(error)) refused(port);
      },
    );
  }

  /// Nothing listened on [port] as a request came to it.
  void refused(int port) {
    if (port != _port()) return;
    _seenAt = null;
    unawaited(look());
  }

  /// The node was started or stopped for another reason.
  void startedElsewhere() {
    _ours = false;
    _later?.cancel();
    _later = null;
  }

  Future<void> look() => _looking ??= _look().whenComplete(() {
    _looking = null;
  });

  Future<void> _look() async {
    if (_closed) return;
    if (_port() case final port?) {
      if (await _answers(port)) {
        _seenAt = clock.now();
        _starts = 0;
        _ours = false;
        return;
      }
      if (_closed || port != _port()) return;
    } else if (!(_ours && _failed())) {
      return;
    }
    if (_starts == pauses.length) return;
    final last = _startedAt;
    if (last != null) {
      final wait = pauses[_starts] - clock.now().difference(last);
      if (wait > Duration.zero) return _lookAfter(wait);
    }
    _later?.cancel();
    _later = null;
    _starts++;
    _startedAt = clock.now();
    _seenAt = null;
    _ours = true;
    // Not waited for: a request waits for the node itself, no longer than it
    // may.
    _restart().ignore();
  }

  /// The node says something new of itself. That it failed can come long after
  /// it was started.
  void nodeChanged() {
    if (_closed || !_ours || !_failed() || _starts == pauses.length) return;
    final since = clock.now().difference(_startedAt!);
    _lookAfter(pauses[_starts] - since);
  }

  void _lookAfter(Duration wait) {
    _later ??= Timer(wait, () {
      _later = null;
      unawaited(look());
    });
  }

  void close() {
    _closed = true;
    _later?.cancel();
  }
}
