import 'package:dio/dio.dart' show DioException;
import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart' show AsyncValue;

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/auth/proxy_session.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_route_resolver.dart'
    show openWebUiRouteResolverProvider;
import 'package:conduit_core/services/api_service.dart'
    show ApiService, HealthCheckResult;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// Whether [config] carries a reverse-proxy session cookie, i.e. was set up
/// through the proxy sign-in flow and can be re-authenticated in place.
bool serverConfigHasProxyCookie(ServerConfig? config) {
  if (config == null) return false;
  return config.customHeaders.keys.any((key) => key.toLowerCase() == 'cookie');
}

/// Whether a health check's [health] means [server]'s reverse-proxy session
/// expired: the server is reached with a proxy cookie, and the proxy now
/// sends requests to its sign-in page instead of to Open WebUI.
bool proxySessionExpired(ServerConfig? server, HealthCheckResult health) =>
    health == HealthCheckResult.proxyAuthRequired &&
    serverConfigHasProxyCookie(server);

/// The route a renewed proxy session of [account] is saved to: the one its
/// projection was read from, found by the connection it carries as saving
/// it does, though the app may since have selected another.
@visibleForTesting
String? renewedProxyRouteId(
  OpenWebUiRegistry registry,
  ServerConfig account, {
  required Map<String, String> selection,
}) {
  final saved = registry.account(account.id);
  final server = saved == null ? null : registry.server(saved.serverId);
  return server
      ?.routeForConnection(account, selectedEndpointId: selection[server.id])
      .id;
}

/// An answer from Open WebUI itself refusing a token (a JSON 401), not a
/// proxy's page.
bool _refusedByOpenWebUi(DioException error) {
  final response = error.response;
  return response?.statusCode == 401 && response?.data is Map;
}

/// A renewal whose captured session is not the renewed account's own user
/// (someone else signed in at the proxy's window): nothing of it is saved.
class ProxyRenewalWrongUser implements Exception {
  const ProxyRenewalWrongUser();

  @override
  String toString() => 'ProxyRenewalWrongUser';
}

/// Renews an expired reverse-proxy session of [activeServer] in place, with
/// what a new proxy sign-in left behind ([capture]), so the account stays
/// signed in to Conduit (issues #690, #698).
///
/// Nothing is written until the session the renewed cookies carry is shown
/// to be the account's own: the server is asked, through those cookies, who
/// the captured session is (or, with no token captured, who the kept one
/// is), and it must be the user the account is signed in as. Another user
/// throws [ProxyRenewalWrongUser], a refusal throws, and nothing is saved.
/// One refusal does not: on 0.14.2 and later, Open WebUI refusing the kept
/// session's run-out access token, which Retry renews once the cookies are
/// saved.
///
/// Then the fresh cookies replace the old ones in the server's saved headers
/// -- the same server identity, so storage keeps the account's session --
/// and the route resolver forgets the refusals of the session just
/// replaced. A captured session is adopted as a first-time proxy sign-in
/// is; otherwise the kept session is checked again and shown signed in only
/// once the server takes it. On a server that said Open WebUI 0.14.2 or
/// later, a captured token is the window's own browser session, which this
/// app cannot renew: only the cookies are taken.
///
/// [stillWanted] is asked once everything that waits is done, before
/// anything is written: a host whose page went away stops there.
/// [canCommit] is asked right before the first write, with nothing awaited
/// between the two: before the cookies are saved, or, with a session
/// captured, as its commit begins (the cookies are saved in that commit).
/// A host whose facts changed while the renewal worked (another account, a
/// newer sign-in) stops there, and nothing is written. Throws when a step
/// fails; the host shows its own words for that.
///
/// [ref] is a `Ref`, a `WidgetRef` or a `ProviderContainer`.
Future<void> renewProxySessionInPlace(
  dynamic ref, {
  required ServerConfig activeServer,
  required ProxyAuthCapture capture,
  bool Function()? stillWanted,
  bool Function()? canCommit,
}) async {
  bool mayCommit() => canCommit == null || canCommit();
  final sessions = OpenWebUiServerVersions.withSessions(activeServer.url);
  final taken = sessions ? ProxyAuthCapture(cookies: capture.cookies) : capture;
  final updatedServer = activeServer.copyWith(
    customHeaders: mergeCapturedProxyCookiesIntoHeaders(
      headers: activeServer.customHeaders,
      capturedCookies: taken.cookies,
    ),
  );
  // Who the account is signed in as, read before anything is awaited.
  final AsyncValue<AuthState> state = ref.read(authStateManagerProvider);
  final kept = state.value;
  final keptUser = kept?.user;
  final token = taken.isFullyAuthenticated ? taken.token : kept?.token;
  if (keptUser == null || token == null || token.isEmpty) {
    throw StateError('no kept session to renew');
  }
  final api = ApiService(
    serverConfig: updatedServer,
    workerManager: ref.read(workerManagerProvider) as WorkerManager,
    authToken: token,
  );
  User? user;
  try {
    user = await api.getCurrentUser(suppressAuthFailureNotification: true);
  } on DioException catch (error) {
    // On 0.14.2 and later the access token runs out within minutes, and its
    // session renews it through the account's own client, which still has
    // the old cookies. Open WebUI refusing the token through the new ones
    // shows they reach it: they are saved, and Retry below renews the
    // session, or finds it ended.
    if (!sessions || !_refusedByOpenWebUi(error)) rethrow;
  } finally {
    api.dispose();
  }
  if (user != null && user.id != keptUser.id) {
    throw const ProxyRenewalWrongUser();
  }

  final storage = ref.read(optimizedStorageServiceProvider);
  // Where the cookies are filed; the app can have moved to another route
  // while the sign-in was open.
  final renewedRoute = renewedProxyRouteId(
    await storage.getOpenWebUiRegistryStrict() as OpenWebUiRegistry,
    activeServer,
    selection: storage.endpointSelection as Map<String, String>,
  );
  if (stillWanted != null && !stillWanted()) return;
  final AuthStateManager authManager = ref.read(
    authStateManagerProvider.notifier,
  );
  authManager.resetRetryCounter();

  // Everything that waits is done. From here, each write is preceded by
  // [canCommit] with nothing awaited between them.
  if (taken.isFullyAuthenticated) {
    // The proxy's web view completed Open WebUI SSO too: that session, its
    // user shown above to be the account's, is adopted as the first-time
    // connect flow adopts one, the renewed cookies saved with it in the
    // commit's own transaction. [canCommit] is asked as the commit begins,
    // before its first write.
    final AuthActions actions = ref.read(authActionsProvider);
    final committed = await actions.commitPrevalidatedProxySession(
      serverConfig: updatedServer,
      token: taken.token!,
      user: user!,
      mayBegin: canCommit,
    );
    if (!committed) return;
  } else {
    if (!mayCommit()) return;
    // Same server identity: the storage layer keeps the account session
    // when only custom headers change.
    // This connection's cookies alone, on the connection as stored when the
    // write runs: what was saved meanwhile, to it or to another, stays. A
    // connection the app has moved to another address since keeps its own.
    await storage.editServerConfig(
      updatedServer.id,
      (ServerConfig stored) => stored.url != activeServer.url
          ? stored
          : stored.copyWith(
              customHeaders: mergeCapturedProxyCookiesIntoHeaders(
                headers: stored.customHeaders,
                capturedCookies: taken.cookies,
              ),
            ),
    );
    ref.invalidate(serverConfigsProvider);
    ref.invalidate(activeServerProvider);
  }
  // Its refusals were of the session just replaced.
  ref
      .read(openWebUiRouteResolverProvider.notifier)
      .proxySessionRenewed(renewedRoute);
  if (!taken.isFullyAuthenticated) {
    await ref.read(activeServerProvider.future);
    // The kept session is asked about through the renewed cookies before it
    // shows signed in, as Retry asks: a refresh trusts it at once. Refused,
    // the connection issue stays. Only while that issue is still the state,
    // with the kept session, and [canCommit] still holds after the waits
    // above: a sign-in begun or committed meanwhile is newer, and Retry's
    // fallback (a refresh, a new attempt) would supersede it.
    final AsyncValue<AuthState> now = ref.read(authStateManagerProvider);
    final current = now.value;
    if (!mayCommit() ||
        current == null ||
        current.status != AuthStatus.error ||
        !sameOpenWebUiSession(current.token, kept?.token)) {
      return;
    }
    await authManager.retryConnectionIssue();
  }
  DebugLogger.auth('Proxy session renewed in place', scope: 'auth/connection');
}
