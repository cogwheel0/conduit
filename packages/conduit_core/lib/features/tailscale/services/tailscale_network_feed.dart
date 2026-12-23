import 'dart:async';

/// Tells the Tailscale library which networks the device has while a node
/// runs, on a host whose system keeps that from the library itself.
final class TailscaleNetworkFeed {
  TailscaleNetworkFeed(this._networks, this._send);

  /// The networks as the library reads them: once when listened to, and
  /// again on each change.
  final Stream<String> _networks;
  final void Function(String networks) _send;

  StreamSubscription<String>? _subscription;
  String? _latest;

  /// Completes once the library has the first list, which a node needs to
  /// start. Fails when none comes: an event channel with nothing behind it
  /// never answers its stream.
  Future<void> open() async {
    final first = Completer<void>();
    _subscription = _networks.listen(
      (networks) {
        _latest = networks;
        try {
          _send(networks);
        } catch (error, stackTrace) {
          if (first.isCompleted) rethrow;
          first.completeError(error, stackTrace);
          return;
        }
        if (!first.isCompleted) first.complete();
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!first.isCompleted) first.completeError(error, stackTrace);
      },
    );
    try {
      await first.future.timeout(const Duration(seconds: 5));
    } catch (_) {
      close();
      rethrow;
    }
  }

  /// Sends the latest list to a node that has just started: a change while it
  /// started did not reach it.
  void resend() {
    if (_latest case final latest?) _send(latest);
  }

  void close() {
    unawaited(_subscription?.cancel());
    _subscription = null;
    _latest = null;
  }
}
