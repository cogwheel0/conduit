part of 'socket_service.dart';

// Connecting again where Socket.IO does not do it by itself.
extension _SocketReconnect on SocketService {
  Future<void> _reconnectAfterResume() async {
    // A background activity lease can legitimately keep the existing
    // transport connected while the app is paused. Resuming that transport
    // still requires consumer reconciliation, but replacing it would add a
    // needless handshake and could interrupt the leased stream.
    if (isConnected) {
      _publishPendingResumeReconciliation();
      return;
    }
    if (_resumeReconnectInFlight) return;

    _resumeReconnectInFlight = true;
    _resumeReconnectWatchdogTimer?.cancel();
    _resumeReconnectWatchdogTimer = Timer(
      _resumeReconnectWatchdogTimeout,
      _releaseResumeReconnectAttempt,
    );
    try {
      await connect(force: true);
    } catch (_) {
      // Keep the reconciliation intent. A later explicit/network-triggered
      // connection can still succeed after a transient factory/transport
      // failure and must notify consumers exactly once.
      _releaseResumeReconnectAttempt();
    }
  }

  void _releaseResumeReconnectAttempt() {
    _resumeReconnectWatchdogTimer?.cancel();
    _resumeReconnectWatchdogTimer = null;
    _resumeReconnectInFlight = false;
  }

  /// A connection that ended though this app did not end it says as much of
  /// the server as a request that failed: nothing else may be asked of it for
  /// minutes.
  void _endedWith(Object? reason) {
    if (_disposed ||
        !_mayMaintainTransport ||
        reason == 'io client disconnect') {
      return;
    }
    ConnectivityService.reportTransportFailure(
      ServerTlsHttpClientFactory.parseBaseUri(serverConfig.url),
    );
    if (reason == 'io server disconnect') _reconnectAfterServerClose();
  }

  /// Socket.IO leaves it to the client to connect again after the server ended
  /// the connection. Open WebUI does that when an administrator changes the
  /// user's role or groups, and when the sign-in it was made with has expired.
  ///
  /// At once the first time, as its web client does. A server that goes on
  /// ending connections is asked less and less often.
  void _reconnectAfterServerClose() {
    final connectedAt = _connectedAt;
    if (connectedAt != null &&
        _now().difference(connectedAt) >= _steadyConnection) {
      _serverCloses = 0;
    }
    final seconds = _serverCloses == 0
        ? 0
        : math.min(1 << math.min(_serverCloses - 1, 6), 60);
    _serverCloses++;
    _serverCloseTimer?.cancel();
    _serverCloseTimer = Timer(Duration(seconds: seconds), () {
      // Something else can have connected meanwhile, or be about to.
      if (_disposed || isConnected || _isConnecting) return;
      connectBestEffort(reason: 'server-closed');
    });
  }
}

/// How long a connection lasts for the server not to be one that ends each.
const _steadyConnection = Duration(minutes: 1);
