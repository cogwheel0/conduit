import 'dart:async';

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show AuthFailureKind;
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/proxy_renewal.dart' show proxySessionExpired;
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show witnessedRefusal;
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_route_resolver.dart'
    show openWebUiRouteResolverProvider;
import 'package:conduit_core/providers/server_version_warning_controller.dart';
import 'package:conduit_core/services/api_service.dart'
    show ApiService, HealthCheckResult;
import 'package:conduit_core/services/connectivity_service.dart'
    show
        ConnectivityStatus,
        connectivityServiceProvider,
        connectivityStatusProvider;
import 'package:conduit_core/utils/server_version_compat.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'account_scope.dart';
import 'servers_service.dart';
import 'tailscale_refusal_error.dart';

/// What the core's own checks say of the server in use, for `servers.status`.
///
/// A look at a server that is gone can take half a minute to fail, and the
/// core knows after a few seconds. So a window is told when that changes, and
/// what it asks then is answered from what is known, with a look behind the
/// answer: whatever the server answers it tells the core that it is back.
final class ServerReach {
  ServerReach(this._container, this._changed) {
    _online = _container.listen(connectivityStatusProvider, (_, _) {
      _looking = _found = null;
      _changed(_container.read(openWebUiRouteResolverProvider).serverId);
    });
  }

  final ProviderContainer _container;
  final void Function(String? serverId) _changed;
  late final ProviderSubscription<ConnectivityStatus> _online;

  /// The look behind an answer that is under way, and the last one that found
  /// something, since the server went.
  _LookBehind? _looking;
  _LookBehind? _found;

  void dispose() => _online.close();

  /// The state of the server [api] asks for [account], whose id is [activeId]:
  /// looked at, or at once what is known of one the core found out of reach.
  Future<ServerStatus> status(
    ApiService api,
    String activeId,
    AccountScope account,
  ) async {
    Future<ServerStatus> look() => _look(api, activeId, account);
    if (!_isGone) return look();
    final found = _found;
    final known = found != null && found.isOf(api, activeId)
        ? found.status!
        : _unreachable(activeId, null);
    if (!(_looking?.isOf(api, activeId) ?? false)) {
      final behind = _looking = _LookBehind(api, activeId);
      unawaited(_lookBehind(behind, account, look, known));
    }
    return known;
  }

  bool get _isGone =>
      _container.read(connectivityServiceProvider).serverFailedItsChecks;

  Future<void> _lookBehind(
    _LookBehind behind,
    AccountScope account,
    Future<ServerStatus> Function() look,
    ServerStatus said,
  ) async {
    try {
      final status = await look();
      // Another account, or another client of this one, is in use by now, and
      // what is gone is its server.
      if (!identical(_looking, behind) ||
          !_isGone ||
          !account.isSameAccount ||
          !identical(behind.api, _container.read(apiServiceProvider))) {
        return;
      }
      _found = behind..status = status;
      // A page in its place, say, which does not tell the core it is back.
      if (status.reachability != said.reachability) {
        _changed(_container.read(openWebUiRouteResolverProvider).serverId);
      }
    } on Object {
      // Nobody waits for this look; the next question makes another.
    } finally {
      if (identical(_looking, behind)) _looking = null;
    }
  }

  Future<ServerStatus> _look(
    ApiService api,
    String activeId,
    AccountScope account,
  ) async {
    // `verifyAndGetConfig`, not `backendConfigProvider`. That provider hands
    // back the *cached* config and refreshes in the background, so on a first
    // connection it is null simply because nothing has been fetched yet --
    // which this used to report as "not an Open WebUI server", the one answer
    // guaranteed to send the user back to re-check a URL that was correct.
    //
    // The probe returns a config, or null for every failure: a request
    // that never arrived as much as an answer that is not Open WebUI's.
    // `/health` tells those apart, because every Open WebUI serves it. A
    // server out of reach used to be reported as "not Open WebUI", which
    // sends the user to re-check an address that is fine.
    BackendConfig? config;
    try {
      config = await api.verifyAndGetConfig(withAudio: false);
    } on Object catch (error) {
      return _unreachable(activeId, error);
    }

    if (config == null) {
      // Refused before it left the device (Tailscale, or saved servers not
      // read yet), it says nothing of the server.
      final heldBack = witnessedRefusal() != null;
      final HealthCheckResult health;
      try {
        health = await api.checkHealthWithProxyDetection();
        if (health == HealthCheckResult.unreachable) {
          return _unreachable(activeId, null);
        }
        _noteProxySession(health, account, api);
        if (heldBack && health == HealthCheckResult.healthy) {
          config = await api.verifyAndGetConfig(withAudio: false);
          if (config == null && witnessedRefusal() != null) {
            return _unreachable(activeId, null);
          }
        }
      } on Object catch (error) {
        return _unreachable(activeId, error);
      }
      if (config == null) {
        return ServerStatus(
          activeServerId: activeId,
          reachability: ServerReachability.notOpenWebUi,
          errorCode: ConduitErrorCodes.connectionFailed,
          maxSupportedVersion: ServerVersionCompat.maxSupportedVersion,
          behindProxy: health == HealthCheckResult.proxyAuthRequired,
        );
      }
    }

    return ServerStatus(
      activeServerId: activeId,
      capabilities: ServersService.capabilitiesFor(config),
      reachability: ServerReachability.reachable,
      version: config.version,
      isVersionSupported: config.isVersionSupported,
      versionNotice:
          !config.isVersionSupported &&
          !_container
              .read(serverVersionWarningDismissedProvider)
              .contains(
                serverVersionWarningToken(
                  serverId: activeId,
                  version: config.version,
                ),
              ),
      maxSupportedVersion: ServerVersionCompat.maxSupportedVersion,
      takesPastedToken: ServerVersionCompat.takesPastedToken(config.version),
    );
  }

  /// The proxy in front of the server sends the signed-in [account] to its
  /// sign-in page: the core says so in place where the host has a place for
  /// it, else as a connection issue. The account keeps its session.
  ///
  /// Another account's server answering meanwhile is no word on this one's,
  /// nor is an answer to [asked] once another connection took its place.
  void _noteProxySession(
    HealthCheckResult health,
    AccountScope account,
    ApiService asked,
  ) {
    if (!account.isCurrent ||
        !identical(asked, _container.read(apiServiceProvider))) {
      return;
    }
    final server = _container.read(activeServerProvider).asData?.value;
    final auth = _container.read(authStateManagerProvider).asData?.value;
    if (auth == null ||
        !auth.isAuthenticated ||
        !proxySessionExpired(server, health)) {
      return;
    }
    _container
        .read(authStateManagerProvider.notifier)
        .onAuthIssue(AuthFailureKind.proxySessionExpired);
  }

  static ServerStatus _unreachable(String activeId, Object? error) =>
      ServerStatus(
        activeServerId: activeId,
        reachability: ServerReachability.unreachable,
        errorCode: failureCodeOf(
          error,
          other: ConduitErrorCodes.connectionFailed,
        ),
        errorArgs: failureArgsOf(error),
        maxSupportedVersion: ServerVersionCompat.maxSupportedVersion,
      );
}

/// One look behind an answer: whose server it asks, and what it found.
final class _LookBehind {
  _LookBehind(this.api, this.activeId);

  final ApiService api;
  final String activeId;
  ServerStatus? status;

  bool isOf(ApiService api, String activeId) =>
      identical(this.api, api) && this.activeId == activeId;
}
