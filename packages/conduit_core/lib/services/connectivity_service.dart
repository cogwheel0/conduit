import 'dart:async';
import 'dart:math';

import 'package:clock/clock.dart' show clock;
import 'package:dio/dio.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart'
    show tailscaleReleasesProvider;
import 'package:conduit_core/models/server_config.dart';

import 'package:conduit_core/network/conduit_user_agent.dart';
import 'package:conduit_core/network/server_origin.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show HttpsOnlyOrigins, isCredentialSafeRedirectTarget;

import 'package:conduit_core/providers/app_providers.dart';

import 'package:conduit_core/providers/host_ports.dart';

import 'package:conduit_core/services/server_tls_http_client_factory.dart';

part 'connectivity_service.g.dart';

/// Connectivity status for the app.
/// - [online]: Server is reachable
/// - [offline]: No network or server unreachable
enum ConnectivityStatus { online, offline }

/// The status, and whether it is so because the server failed its checks
/// ([ConnectivityService.serverFailedItsChecks]).
typedef ServerStanding = ({ConnectivityStatus status, bool failedItsChecks});

/// A request a proxy turned away from [server], and the connection it was
/// sent over when known; see [ConnectivityService.routeRejections].
typedef RouteRejection = ({Uri server, ServerConfig? connection});

/// Simplified connectivity service that monitors network and server health.
///
/// Key improvements:
/// - No "checking" state to prevent UI flashing
/// - Assumes online by default (optimistic)
/// - Only shows offline when explicitly confirmed
/// - Minimal state changes during startup
class ConnectivityService {
  /// [lifecycle] defaults to [StaticAppLifecycle], meaning a host that never
  /// reports foreground/background; the service then polls as though always
  /// visible. [random] spreads the probes' times.
  ConnectivityService(
    this._dio,
    this._ref, [
    ConnectivityPort? network,
    this._ownsDio = false,
    AppLifecyclePort lifecycle = const StaticAppLifecycle(),
    Random? random,
  ]) : _network = network ?? const AlwaysOnlineConnectivityPort(),
       _random = random ?? Random() {
    _initialize(lifecycle);
  }

  StreamSubscription<AppLifecyclePhase>? _lifecycleSubscription;

  final Dio _dio;
  final Ref _ref;
  final ConnectivityPort _network;
  final bool _ownsDio;
  final Random _random;

  final _statusController = StreamController<ConnectivityStatus>.broadcast();
  final _standingController = StreamController<ServerStanding>.broadcast();
  StreamSubscription<bool>? _connectivitySubscription;
  StreamSubscription<Uri>? _transportFailureSubscription;
  StreamSubscription<Uri>? _successfulTrafficSubscription;
  ProviderSubscription<AsyncValue<bool>>? _workWaitingSubscription;
  ProviderSubscription<int>? _tailscaleReadySubscription;
  Timer? _pollTimer;
  DateTime? _pollDeadline;
  bool _pollForcesProbe = false;
  Timer? _noNetworkGraceTimer;
  DateTime? _offlineSuppressedUntil;
  bool _isAppForeground = true;

  // Start optimistically as online to prevent flash
  ConnectivityStatus _currentStatus = ConnectivityStatus.online;
  bool _hasNetworkInterface = false;
  bool _hasConfirmedNetwork = false;
  int _consecutiveFailures = 0;
  // Whether the account has work to send that waits for the server, and
  // whether the probe timer runs on the shorter rhythm that sets.
  bool _workWaits = false;
  bool _pollIsSooner = false;
  int _lastLatencyMs = -1;
  Future<void>? _healthCheckFuture;
  bool _activeHealthCheckSatisfiesForce = false;

  static const int _failuresUntilOffline = 3;
  static const Duration _healthyProbeInterval = Duration(minutes: 2);
  static const Duration _recentTrafficWindow = Duration(minutes: 1);
  // Recovery latency ceiling after a server blip. Sockets are suspended while
  // offline and only resume on a successful probe, so this bound is the
  // worst-case realtime outage once the server is back. It is a socket's own
  // ceiling between two tries, a minute, once spread.
  static const Duration _maximumFailureBackoff = Duration(seconds: 50);
  // The rhythm instead while the account has work waiting to be sent.
  static const Duration _workWaitingProbeInterval = Duration(seconds: 30);
  static const Duration _probeDeadline = Duration(seconds: 6);
  static const Duration _probeConnectTimeout = Duration(seconds: 5);

  Stream<ConnectivityStatus> get statusStream => _statusController.stream;

  /// [standing] as it changes, which it can while the status stays offline.
  Stream<ServerStanding> get standings => _standingController.stream;
  ServerStanding get standing =>
      (status: _currentStatus, failedItsChecks: serverFailedItsChecks);
  ServerStanding _toldStanding = (
    status: ConnectivityStatus.online,
    failedItsChecks: false,
  );
  ConnectivityStatus get currentStatus => _currentStatus;
  int get lastLatencyMs => _lastLatencyMs;
  bool get isOnline => _currentStatus == ConnectivityStatus.online;

  /// Whether the server failed its checks: out of reach itself, and not only
  /// taken to be so for want of a network, without which one on this computer
  /// still answers.
  bool get serverFailedItsChecks =>
      !isOnline &&
      _hasNetworkInterface &&
      _consecutiveFailures >= _failuresUntilOffline;
  bool get isAppForeground => _isAppForeground;
  bool get isOfflineSuppressed => _isOfflineSuppressed;

  @visibleForTesting
  bool get debugHasScheduledHealthCheck => _pollTimer?.isActive ?? false;

  @visibleForTesting
  Future<void> debugCheckServerHealth() => _checkServerHealth();

  void _initialize(AppLifecyclePort lifecycle) {
    // Listen to network interface changes
    _connectivitySubscription = _network.onChanged.listen(
      _handleNetworkChange,
      onError: (_) {}, // Ignore connectivity errors
    );

    // Check initial network state immediately
    _network.hasNetworkInterface().then(_handleNetworkChange);

    _transportFailureSubscription = _transportFailures.stream.listen((uri) {
      if (_originKey(uri) != _originKey(_getServerUri())) return;
      if (!_isAppForeground || !_hasNetworkInterface) return;
      // Fixed-window coalescing: a continuing failure burst must not keep
      // pushing the probe one second into the future forever.
      _scheduleNextCheck(
        delay: const Duration(seconds: 1),
        force: true,
        retainEarlierDeadline: true,
      );
    });

    _successfulTrafficSubscription = _successfulTraffic.stream.listen((uri) {
      if (_originKey(uri) != _originKey(_getServerUri())) return;

      // A completed request is stronger evidence than an interface callback or
      // a stale health failure. Recover this exact server instance immediately
      // and return to the low-frequency healthy polling cadence.
      _cancelNoNetworkGrace();
      _hasNetworkInterface = true;
      _hasConfirmedNetwork = true;
      _consecutiveFailures = 0;
      _updateStatus(ConnectivityStatus.online);
      _scheduleNextCheck();
    });

    // Keep a low-frequency stale-connection fallback. Interface changes,
    // lifecycle resumes, and failed requests are the primary triggers.
    _scheduleNextCheck();

    _lifecycleSubscription = lifecycle.changes.listen(_onLifecyclePhase);
    _extendOfflineSuppression(const Duration(seconds: 3));

    _workWaitingSubscription = _ref.listen<AsyncValue<bool>>(
      outboxWaitsForServerProvider,
      (_, next) => _setWorkWaiting(next.value ?? false),
      fireImmediately: true,
    );

    // A check refused while inbuilt Tailscale was not ready, or the saved
    // servers unread, left the server counted as out of reach (#1860): its
    // coming back, which drains the outbox and reconnects the socket, is
    // checked for as the refusal lifts.
    _tailscaleReadySubscription = _ref.listen<int>(tailscaleReleasesProvider, (
      previous,
      next,
    ) {
      if (previous != null && next > previous) {
        unawaited(_checkAfterActive());
      }
    });
  }

  /// A check of the route as it is now: one already running may be a check
  /// Tailscale refused before it was ready, so this one runs after it ends
  /// rather than joining it.
  Future<void> _checkAfterActive() async {
    final active = _healthCheckFuture;
    if (active != null) {
      try {
        await active;
      } on Object {
        // Its failure is its own; the check below is the one that counts.
      }
    }
    if (_statusController.isClosed) return;
    await checkNow();
  }

  /// A server that cannot be reached is probed sooner while the account has
  /// work waiting to be sent to it, the first time at once: it may be back
  /// already, and nothing is sent before that is known. Only a timer the
  /// rhythm set moves: polling that is stopped (no network, in the
  /// background) stays stopped, and a probe asked for sooner keeps its time.
  void _setWorkWaiting(bool waiting) {
    if (_workWaits == waiting) return;
    _workWaits = waiting;
    if (_consecutiveFailures == 0 || !(_pollTimer?.isActive ?? false)) return;
    if (waiting) {
      _scheduleNextCheck(
        delay: const Duration(seconds: 1),
        force: true,
        retainEarlierDeadline: true,
      );
    } else if (_pollIsSooner && !_pollForcesProbe) {
      _scheduleNextCheck();
    }
  }

  void _handleNetworkChange(bool hasNetwork) {
    if (_statusController.isClosed) return;
    final hadNetwork = _hasNetworkInterface;
    _hasNetworkInterface = hasNetwork;

    if (!hasNetwork) {
      if (hadNetwork || _hasConfirmedNetwork) {
        // Lost network after previously confirming it
        _cancelNoNetworkGrace();
        _updateStatus(ConnectivityStatus.offline);
        _stopPolling();
      } else {
        // During startup we often get a transient "none" result.
        // Defer emitting offline until it persists beyond the grace window.
        _noNetworkGraceTimer ??= Timer(const Duration(seconds: 2), () {
          if (!_hasNetworkInterface) {
            _updateStatus(ConnectivityStatus.offline);
            _stopPolling();
          }
        });
      }
      return;
    }

    // Network available
    _cancelNoNetworkGrace();
    if (!_hasConfirmedNetwork) {
      _hasConfirmedNetwork = true;
    }

    if (!hadNetwork) {
      // Network just came back, check server immediately
      _checkServerHealth();
    }
  }

  void _scheduleNextCheck({
    Duration? delay,
    bool force = false,
    bool retainEarlierDeadline = false,
  }) {
    if (_statusController.isClosed || !_isAppForeground) {
      _stopPolling();
      return;
    }

    final interval = delay ?? _nextStaleProbeDelay();
    final deadline = clock.now().add(interval);
    final currentDeadline = _pollDeadline;
    if (retainEarlierDeadline &&
        (_pollTimer?.isActive ?? false) &&
        currentDeadline != null &&
        !currentDeadline.isAfter(deadline)) {
      // Preserve the earlier fixed-window deadline, but never lose stronger
      // semantics from a later coalesced event. In particular, a transport
      // failure must upgrade a resume/staleness timer to a forced probe.
      _pollForcesProbe = _pollForcesProbe || force;
      return;
    }

    _stopPolling();
    _pollDeadline = deadline;
    _pollForcesProbe = force;
    _pollIsSooner = delay == null && _workWaits && _consecutiveFailures != 0;

    _pollTimer = Timer(interval, () {
      final forceProbe = _pollForcesProbe;
      _pollTimer = null;
      _pollDeadline = null;
      _pollForcesProbe = false;
      if (!_statusController.isClosed && _hasNetworkInterface) {
        unawaited(_checkServerHealth(force: forceProbe));
      }
    });
  }

  Duration _nextStaleProbeDelay() {
    if (_consecutiveFailures == 0) {
      return _withJitter(_healthyProbeInterval, fraction: 0.15);
    }
    // As a socket tries again: soon after a restart, then less and less often.
    final backoff = Duration(seconds: 1 << min(_consecutiveFailures, 6));
    final ceiling = _workWaits
        ? _workWaitingProbeInterval
        : _maximumFailureBackoff;
    return _withJitter(backoff < ceiling ? backoff : ceiling, fraction: 0.2);
  }

  Duration _withJitter(Duration duration, {required double fraction}) {
    final spread = (duration.inMilliseconds * fraction).round();
    if (spread <= 0) return duration;
    final offset = _random.nextInt(spread * 2 + 1) - spread;
    return Duration(milliseconds: max(1, duration.inMilliseconds + offset));
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _pollDeadline = null;
    _pollForcesProbe = false;
    _pollIsSooner = false;
  }

  Future<void> _checkServerHealth({bool force = false}) {
    if (_statusController.isClosed || !_hasNetworkInterface) {
      return Future<void>.value();
    }
    final activeProbe = _healthCheckFuture;
    if (activeProbe != null) {
      if (!force || _activeHealthCheckSatisfiesForce) return activeProbe;
      // A non-forced probe may be only the recent-traffic fast path. Wait for
      // that state update to settle, then start or join one real forced probe.
      return activeProbe.then((_) => _checkServerHealth(force: true));
    }

    final baseUri = _getServerUri();
    final satisfiesForce =
        force ||
        _consecutiveFailures != 0 ||
        !_hasRecentSuccessfulTraffic(baseUri);

    late final Future<void> trackedProbe;
    trackedProbe = _runServerHealthCheck(force: force).whenComplete(() {
      if (identical(_healthCheckFuture, trackedProbe)) {
        _healthCheckFuture = null;
        _activeHealthCheckSatisfiesForce = false;
      }
    });
    _activeHealthCheckSatisfiesForce = satisfiesForce;
    _healthCheckFuture = trackedProbe;
    return trackedProbe;
  }

  Future<void> _runServerHealthCheck({required bool force}) async {
    final baseUri = _getServerUri();
    if (!force &&
        _consecutiveFailures == 0 &&
        _hasRecentSuccessfulTraffic(baseUri)) {
      _updateStatus(ConnectivityStatus.online);
      _scheduleNextCheck();
      return;
    }

    final isReachable = await _probeServer();
    // Closing the owned Dio during provider teardown resolves an in-flight
    // probe as a failure. Do not let that stale completion mutate state or
    // install a new backoff timer that retains the disposed service/ref.
    if (_statusController.isClosed) return;
    // The network went meanwhile. A server that answered after all has set
    // [_hasNetworkInterface] again; with none to ask, nothing says it is back.
    if (isReachable && !_hasNetworkInterface) return;

    Duration? overrideDelay;

    if (isReachable) {
      _consecutiveFailures = 0;
      _updateStatus(ConnectivityStatus.online);
    } else {
      _consecutiveFailures++;
      // Require more consecutive failures to reduce false negatives.
      if (_consecutiveFailures >= _failuresUntilOffline) {
        _updateStatus(ConnectivityStatus.offline);
      } else {
        // Confirm transient failures promptly before presenting offline UI.
        overrideDelay = _withJitter(const Duration(seconds: 3), fraction: 0.2);
      }
    }

    _scheduleNextCheck(delay: overrideDelay);
  }

  Future<bool> _probeServer() async {
    final baseUri = _getServerUri();
    if (baseUri == null) {
      // No server configured yet, assume online
      return true;
    }

    final configuredClientUri = _parseUri(_dio.options.baseUrl);
    final configuredClientOrigin = ConnectivityService._originKey(
      configuredClientUri,
    );
    final targetOrigin = ConnectivityService._originKey(baseUri);
    final hasOriginBoundHeaders = _dio.options.headers.keys.any(
      (name) => !ConduitUserAgent.isHeaderName(name),
    );
    if ((configuredClientOrigin != null &&
            configuredClientOrigin != targetOrigin) ||
        (configuredClientOrigin == null && hasOriginBoundHeaders)) {
      // This service belongs to the Dio created for one selected server. A
      // provider switch may publish the next server before disposal reaches an
      // already-scheduled probe. A credential-bearing client without a
      // provable base origin is equally unsafe: never send its headers to the
      // currently selected server by inference.
      _lastLatencyMs = -1;
      return false;
    }

    try {
      final start = DateTime.now();
      final healthUri = Uri.parse(joinServerAddress('$baseUri', '/health')!);
      final cancelToken = CancelToken();
      final deadlineTimer = Timer(_probeDeadline, () {
        if (!cancelToken.isCancelled) {
          cancelToken.cancel('Connectivity probe deadline expired');
        }
      });

      final Response<dynamic>? response;
      try {
        response =
            await _healthAnswer(
              _dio,
              '$healthUri',
              timeout: _probeConnectTimeout,
              cancelToken: cancelToken,
            ).timeout(
              _probeDeadline,
              onTimeout: () {
                if (!cancelToken.isCancelled) {
                  cancelToken.cancel('Connectivity probe deadline expired');
                }
                throw TimeoutException('Connectivity probe deadline expired');
              },
            );
      } finally {
        deadlineTimer.cancel();
      }

      final isHealthy =
          response?.statusCode == 200 &&
          // Where a redirect led to a page, it led to a proxy's sign-in.
          !(response!.requestOptions.uri != healthUri &&
              answeredWithWebPage(response.headers));

      if (isHealthy) {
        _lastLatencyMs = DateTime.now().difference(start).inMilliseconds;
        noteSuccessfulTraffic(baseUri);
      } else {
        _lastLatencyMs = -1;
      }

      return isHealthy;
    } catch (_) {
      _lastLatencyMs = -1;
      return false;
    }
  }

  Uri? _getServerUri() {
    final api = _ref.read(apiServiceProvider);
    if (api != null) {
      return _parseUri(api.baseUrl);
    }

    // The demo has no server, whoever is signed in beside it.
    if (demoIsOn(_ref.read)) return null;
    final activeServer = _ref.read(activeServerProvider);
    return activeServer.maybeWhen(
      data: (server) => server != null ? _parseUri(server.url) : null,
      orElse: () => null,
    );
  }

  Uri? _parseUri(String url) {
    return ServerTlsHttpClientFactory.parseBaseUri(url);
  }

  void _updateStatus(ConnectivityStatus newStatus) {
    if (_currentStatus != newStatus && !_statusController.isClosed) {
      _currentStatus = newStatus;
      _statusController.add(newStatus);
    } else {
      _currentStatus = newStatus;
    }

    if (newStatus == ConnectivityStatus.online) {
      _offlineSuppressedUntil = null;
    }
    if (!_standingController.isClosed && standing != _toldStanding) {
      _standingController.add(_toldStanding = standing);
    }
  }

  void _cancelNoNetworkGrace() {
    _noNetworkGraceTimer?.cancel();
    _noNetworkGraceTimer = null;
  }

  bool get _isOfflineSuppressed {
    final until = _offlineSuppressedUntil;
    // Check process-wide suppression window (set by API layer on successes)
    final globalUntil = _globalOfflineSuppressedUntil;
    if (globalUntil != null && DateTime.now().isBefore(globalUntil)) {
      return true;
    }
    if (until == null) {
      return false;
    }
    if (DateTime.now().isBefore(until)) {
      return true;
    }
    _offlineSuppressedUntil = null;
    return false;
  }

  void _extendOfflineSuppression(Duration duration) {
    final base = DateTime.now();
    final proposed = base.add(duration);
    if (_offlineSuppressedUntil == null ||
        proposed.isAfter(_offlineSuppressedUntil!)) {
      _offlineSuppressedUntil = proposed;
    }
  }

  // ===== Global suppression signaling (from API layer) =====
  static DateTime? _globalOfflineSuppressedUntil;
  static final Map<String, DateTime> _lastSuccessfulTrafficByOrigin = {};
  static final StreamController<Uri> _successfulTraffic =
      StreamController<Uri>.broadcast(sync: true);
  static final StreamController<Uri> _transportFailures =
      StreamController<Uri>.broadcast(sync: true);
  static final StreamController<RouteRejection> _routeRejections =
      StreamController<RouteRejection>.broadcast(sync: true);
  static final StreamController<Uri> _gatewayFailures =
      StreamController<Uri>.broadcast(sync: true);

  static String? _originKey(Uri? uri) {
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}:${uri.port}';
  }

  /// The scheme, host and port [uri] reaches, as failures and traffic are
  /// matched to a server here; null when it has none.
  static String? originKey(Uri? uri) => _originKey(uri);

  /// Records successful server traffic so the fallback health timer does not
  /// wake the radio merely to prove a connection that normal API work already
  /// proved. Entries are origin-scoped to avoid suppressing a newly-selected
  /// server with traffic from the previous one.
  static void noteSuccessfulTraffic(Uri? serverUri) {
    final key = _originKey(serverUri);
    if (key == null) return;
    if (!_lastSuccessfulTrafficByOrigin.containsKey(key) &&
        _lastSuccessfulTrafficByOrigin.length >= 16) {
      _lastSuccessfulTrafficByOrigin.remove(
        _lastSuccessfulTrafficByOrigin.keys.first,
      );
    }
    _lastSuccessfulTrafficByOrigin[key] = DateTime.now();
    if (!_successfulTraffic.isClosed) {
      _successfulTraffic.add(serverUri!);
    }
  }

  /// Requests that failed to reach their server, by server URI. Lets an
  /// observer react to a route going away without creating this service.
  static Stream<Uri> get transportFailures => _transportFailures.stream;

  /// Requests a server answered with success, by server URI: the first sign
  /// that it can be reached again, also after a drop too short to count as
  /// offline.
  static Stream<Uri> get successfulTraffic => _successfulTraffic.stream;

  static void reportTransportFailure(Uri? serverUri) {
    if (serverUri != null && !_transportFailures.isClosed) {
      _transportFailures.add(serverUri);
    }
  }

  /// Requests a proxy in front of their server answered for it with a
  /// gateway error, by server URI: the proxy could not reach the server,
  /// which another of its addresses may still reach. The address answered,
  /// so connectivity ignores it; the route resolver checks the server's
  /// addresses again, without holding this one back.
  static Stream<Uri> get gatewayFailures => _gatewayFailures.stream;

  static void reportGatewayFailure(Uri? serverUri) {
    if (serverUri != null && !_gatewayFailures.isClosed) {
      _gatewayFailures.add(serverUri);
    }
  }

  /// Requests a proxy in front of their server turned away, by server URI:
  /// its session there expired, and it answers with its sign-in instead of
  /// the server. The address answered, so this says nothing about whether
  /// the server can be reached and connectivity ignores it; the route
  /// resolver tries the server's other addresses.
  static Stream<RouteRejection> get routeRejections =>
      _routeRejections.stream;

  /// Reports [serverUri] refusing a request, sent as [connection] when the
  /// client knows it: routes to one server can share a URL and differ in
  /// headers or client certificate.
  static void reportRouteRejected(
    Uri? serverUri, {
    ServerConfig? connection,
  }) {
    if (serverUri != null && !_routeRejections.isClosed) {
      _routeRejections.add((server: serverUri, connection: connection));
    }
  }

  @visibleForTesting
  static bool debugHasRecentSuccessfulTraffic(Uri serverUri) {
    final key = _originKey(serverUri);
    final lastSuccess = key == null
        ? null
        : _lastSuccessfulTrafficByOrigin[key];
    return lastSuccess != null &&
        DateTime.now().difference(lastSuccess) < _recentTrafficWindow;
  }

  @visibleForTesting
  static void debugResetTrafficSignals() {
    _lastSuccessfulTrafficByOrigin.clear();
    _globalOfflineSuppressedUntil = null;
  }

  @visibleForTesting
  int get debugConsecutiveFailures => _consecutiveFailures;

  bool _hasRecentSuccessfulTraffic(Uri? serverUri) {
    final key = _originKey(serverUri);
    final lastSuccess = key == null
        ? null
        : _lastSuccessfulTrafficByOrigin[key];
    return lastSuccess != null &&
        DateTime.now().difference(lastSuccess) < _recentTrafficWindow;
  }

  /// Suppress offline transitions globally for a short window. Useful
  /// to avoid flicker after known-good API responses.
  static void suppressOfflineGlobally(Duration duration) {
    final proposed = DateTime.now().add(duration);
    if (_globalOfflineSuppressedUntil == null ||
        proposed.isAfter(_globalOfflineSuppressedUntil!)) {
      _globalOfflineSuppressedUntil = proposed;
    }
  }

  /// Manually trigger a connectivity check.
  Future<bool> checkNow() async {
    await _checkServerHealth(force: true);
    return _currentStatus == ConnectivityStatus.online;
  }

  void dispose() {
    _stopPolling();
    _connectivitySubscription?.cancel();
    _connectivitySubscription = null;
    _transportFailureSubscription?.cancel();
    _transportFailureSubscription = null;
    _successfulTrafficSubscription?.cancel();
    _successfulTrafficSubscription = null;
    _workWaitingSubscription?.close();
    _workWaitingSubscription = null;
    _tailscaleReadySubscription?.close();
    _tailscaleReadySubscription = null;
    _cancelNoNetworkGrace();
    _lifecycleSubscription?.cancel();
    _lifecycleSubscription = null;

    if (_ownsDio) {
      _dio.close(force: true);
    }

    if (!_statusController.isClosed) {
      _statusController.close();
    }
    unawaited(_standingController.close());
  }

  void _onLifecyclePhase(AppLifecyclePhase phase) {
    switch (phase) {
      case AppLifecyclePhase.resumed:
        _isAppForeground = true;
        _extendOfflineSuppression(const Duration(seconds: 4));
        // Give networking stack a short window to settle
        _scheduleNextCheck(delay: const Duration(milliseconds: 500));
      case AppLifecyclePhase.inactive:
      case AppLifecyclePhase.paused:
      case AppLifecyclePhase.hidden:
        _isAppForeground = false;
        _extendOfflineSuppression(const Duration(seconds: 6));
        _stopPolling();
      case AppLifecyclePhase.detached:
        _isAppForeground = false;
        _stopPolling();
    }
  }
}

/// Whether the account's outbox holds work waiting to be sent to its server
/// ([OutboxDao.watchWaitingToBeSent]).
final outboxWaitsForServerProvider = StreamProvider<bool>((ref) {
  final database = ref.watch(appDatabaseProvider);
  if (database == null) return Stream<bool>.value(false);
  return database.outboxDao.watchWaitingToBeSent();
});

// Provider for the connectivity service
final connectivityServiceProvider = Provider<ConnectivityService>((ref) {
  final activeServer = ref.watch(activeServerProvider);

  return activeServer.maybeWhen(
    data: (server) {
      if (server == null) {
        final dio = Dio();
        final service = ConnectivityService(
          dio,
          ref,
          ref.read(connectivityPortProvider),
          true,
          ref.read(appLifecycleProvider),
        );
        ref.onDispose(service.dispose);
        return service;
      }

      final dio = createConnectivityHealthClient(
        server,
        suppressCustomCookieHeader: () {
          try {
            return ref
                .read(incompleteLogoutFenceProvider.notifier)
                .left
                .hold(server.id);
          } catch (_) {
            // A request racing provider teardown cannot safely reattach a
            // configured proxy session cookie.
            return true;
          }
        },
      );

      final service = ConnectivityService(
        dio,
        ref,
        ref.read(connectivityPortProvider),
        true,
        ref.read(appLifecycleProvider),
      );
      ref.onDispose(service.dispose);
      return service;
    },
    orElse: () {
      final dio = Dio();
      final service = ConnectivityService(
        dio,
        ref,
        ref.read(connectivityPortProvider),
        true,
        ref.read(appLifecycleProvider),
      );
      ref.onDispose(service.dispose);
      return service;
    },
  );
});

/// Builds the origin-bound health client without automatic redirects.
///
/// Server custom headers may carry proxy credentials. Following a cross-origin
/// `/health` redirect would disclose them to an untrusted host, so a probe
/// follows one itself, and only where [_healthAnswer] says.
@visibleForTesting
Dio createConnectivityHealthClient(
  ServerConfig server, {
  bool Function()? suppressCustomCookieHeader,
}) {
  final serverUri = ServerTlsHttpClientFactory.parseBaseUri(server.url);
  final customHeaderNames = server.customHeaders.keys
      .map((name) => name.toLowerCase())
      .toSet();
  final dio = Dio(
    BaseOptions(
      baseUrl: serverUri?.toString() ?? server.url,
      connectTimeout: ConnectivityService._probeConnectTimeout,
      receiveTimeout: ConnectivityService._probeConnectTimeout,
      followRedirects: false,
      maxRedirects: 0,
      validateStatus: (status) => status != null && status < 400,
      headers: ConduitUserAgent.mergeHeaders(server.customHeaders),
    ),
  );

  if (customHeaderNames.isNotEmpty || suppressCustomCookieHeader != null) {
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          // Kept where the API client keeps them: the server's own origin,
          // or an upgrade to HTTPS on its host that a probe follows.
          final target = options.uri;
          final sameServer =
              ConnectivityService._originKey(target) ==
                  ConnectivityService._originKey(serverUri) ||
              (serverUri != null &&
                  isCredentialSafeRedirectTarget(serverUri, target));
          if (!sameServer) {
            options.headers.removeWhere(
              (name, _) => customHeaderNames.contains(name.toLowerCase()),
            );
          }

          if (suppressCustomCookieHeader != null) {
            var suppressed = true;
            try {
              suppressed = suppressCustomCookieHeader();
            } catch (_) {
              // Fail closed if the live logout fence cannot be resolved.
            }
            if (suppressed) {
              options.headers.removeWhere(
                (name, _) => name.toLowerCase() == 'cookie',
              );
            }
          }
          handler.next(options);
        },
      ),
    );
  }

  ServerTlsHttpClientFactory.configureDio(
    dio,
    server,
    userAgent: ConduitUserAgent.value,
  );
  return dio;
}

const int _probeRedirectLimit = 3;
const Set<int> _probeRedirectStatusCodes = {301, 302, 303, 307, 308};

/// Whether [headers] say the answer is a web page -- a proxy's sign-in, a
/// captive portal -- where Open WebUI answers its API with JSON. Read as a
/// list: a response can repeat the header, and asking for its single value
/// then throws.
bool answeredWithWebPage(Headers headers) =>
    (headers[Headers.contentTypeHeader] ?? const <String>[]).any(
      (type) => type.toLowerCase().contains('text/html'),
    );

/// The answer to a health check at [address]. A redirect is followed only
/// where the API client would follow it: on the same host and port, or up to
/// HTTPS on that host. Null for one anywhere else, which is never asked.
Future<Response<dynamic>?> _healthAnswer(
  Dio dio,
  String address, {
  required Duration timeout,
  required CancelToken cancelToken,
}) async {
  final options = Options(
    sendTimeout: timeout,
    receiveTimeout: timeout,
    followRedirects: false,
    validateStatus: (status) => status != null && status < 500,
  );
  var response = await dio.get<dynamic>(
    address,
    options: options,
    cancelToken: cancelToken,
  );
  for (
    var hop = 0;
    hop < _probeRedirectLimit &&
        _probeRedirectStatusCodes.contains(response.statusCode);
    hop++
  ) {
    HttpsOnlyOrigins.note(response);
    final from = response.requestOptions.uri;
    final location =
        (response.headers['location'] ?? const <String>[]).firstOrNull;
    final to = location == null ? null : Uri.tryParse(location);
    final target = to == null ? null : from.resolveUri(to);
    if (target == null || !isCredentialSafeRedirectTarget(from, target)) {
      return null;
    }
    response = await dio.getUri<dynamic>(
      target,
      options: options,
      cancelToken: cancelToken,
    );
  }
  return response;
}

/// Whether [server] answers its health check within [timeout], over exactly
/// the URL, headers and TLS settings it carries.
///
/// For choosing between the routes to one server: a route answers or it does
/// not. A redirect is followed only where the API client would follow it --
/// on the same host and port, or up to HTTPS on that host -- and counts as
/// not answering anywhere else, for the reason the health client refuses
/// redirects. A web page does not answer either: a proxy's sign-in page or a
/// captive portal answers 200 with HTML, where Open WebUI answers with JSON.
///
/// [suppressCustomCookieHeader] is the incomplete-logout fence, as for
/// [createConnectivityHealthClient]: while it holds, a captured proxy cookie
/// stays off the probe.
Future<bool> probeServerHealth(
  ServerConfig server, {
  Duration timeout = const Duration(seconds: 4),
  bool Function()? suppressCustomCookieHeader,
}) async {
  if (ServerTlsHttpClientFactory.parseBaseUri(server.url) == null) {
    return false;
  }
  final dio = createConnectivityHealthClient(
    server,
    suppressCustomCookieHeader: suppressCustomCookieHeader,
  );
  final cancelToken = CancelToken();
  try {
    // Relative to the client's base URL, so a server mounted under a path
    // (https://host/owui) is asked there and not at the host's root. One
    // deadline for the probe, its redirects included: a route checked
    // alongside others must not hold the answer up beyond it.
    final response = await _healthAnswer(
      dio,
      '/health',
      timeout: timeout,
      cancelToken: cancelToken,
    ).timeout(timeout);
    return response?.statusCode == 200 &&
        !answeredWithWebPage(response!.headers);
  } catch (_) {
    if (!cancelToken.isCancelled) cancelToken.cancel('Route probe ended');
    return false;
  } finally {
    dio.close(force: true);
  }
}

// Riverpod notifier for connectivity status
@Riverpod(keepAlive: true)
class ConnectivityStatusNotifier extends _$ConnectivityStatusNotifier {
  StreamSubscription<ConnectivityStatus>? _subscription;

  @override
  ConnectivityStatus build() {
    final service = ref.watch(connectivityServiceProvider);

    _subscription?.cancel();
    _subscription = service.statusStream.listen(
      (status) => state = status,
      onError: (_, _) {}, // Ignore errors, keep current state
    );

    ref.onDispose(() {
      _subscription?.cancel();
      _subscription = null;
    });

    // Return current status immediately (starts as online)
    return service.currentStatus;
  }
}

/// How the server in use stands ([ConnectivityService.standing]).
final serverStandingProvider =
    NotifierProvider<ServerStandingNotifier, ServerStanding>(
      ServerStandingNotifier.new,
    );

final class ServerStandingNotifier extends Notifier<ServerStanding> {
  @override
  ServerStanding build() {
    final service = ref.watch(connectivityServiceProvider);
    final changes = service.standings.listen((standing) => state = standing);
    ref.onDispose(changes.cancel);
    return service.standing;
  }
}

// Simple provider for checking if online
final isOnlineProvider = Provider<bool>((ref) {
  final reviewerMode = ref.watch(reviewerModeProvider);
  if (reviewerMode) return true;

  final status = ref.watch(connectivityStatusProvider);
  return status == ConnectivityStatus.online;
});
