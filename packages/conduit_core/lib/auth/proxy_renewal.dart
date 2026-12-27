import 'package:collection/collection.dart' show MapEquality;
import 'package:dio/dio.dart' show DioException;
import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart' show AsyncValue, ProviderContainer;

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show AuthFailureKind;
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
import 'package:conduit_core/services/optimized_storage_service.dart';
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

/// Open WebUI's own refusal of a session, word for word as 0.14.3 answers: its
/// access token ran out (or does not decode), or the session ended. Not
/// another person's proxy session ("User mismatch"), or a proxy's page.
bool _refusesSession(DioException error) {
  final data = error.response?.data;
  return error.response?.statusCode == 401 &&
      data is Map &&
      const {
        '401 Unauthorized',
        'Invalid token',
        'Your session has expired or the token is invalid. '
            'Please sign in again.',
      }.contains(data['detail']);
}

/// An answer from Open WebUI itself refusing a token (a JSON 401), not a
/// proxy's page.
bool _refusedByOpenWebUi(DioException error) {
  final response = error.response;
  return response?.statusCode == 401 && response?.data is Map;
}

/// The session headers of [headers] alone: what a route's captured cookies
/// are compared and saved as.
Map<String, String> _sessionHeaders(Map<String, String> headers) => {
  for (final entry in headers.entries)
    if (isCapturedSessionHeader(entry.key)) entry.key: entry.value,
};

bool _same(Map<String, String> a, Map<String, String> b) =>
    const MapEquality<String, String>().equals(a, b);

/// The route [routeId] of [accountId]'s server in [registry], if saved.
OpenWebUiEndpoint? _routeOf(
  OpenWebUiRegistry registry,
  String accountId,
  String? routeId,
) {
  final account = registry.account(accountId);
  final server = account == null ? null : registry.server(account.serverId);
  return routeId == null ? null : server?.endpoint(routeId);
}

/// Whether [token] is [userId]'s through [config]: false when Open WebUI
/// refuses it there, as it does another user's behind a proxy that signs in
/// by its header ("User mismatch").
Future<bool> _isUser(
  dynamic ref,
  ServerConfig config,
  String token,
  String userId,
) async {
  final api = ApiService(
    serverConfig: config,
    workerManager: ref.read(workerManagerProvider) as WorkerManager,
    authToken: token,
  );
  try {
    final user = await api.getCurrentUser(
      suppressAuthFailureNotification: true,
    );
    return user.id == userId;
  } on DioException catch (error) {
    if (_refusedByOpenWebUi(error)) return false;
    rethrow;
  } finally {
    api.dispose();
  }
}

/// Whether the session in use as this is called still is, when the result is:
/// what a window opened for one account brings back, however late, is never
/// used with another's.
bool Function() sessionStillInUse(ProviderContainer container) {
  ({String? account, String? token}) read() => (
    account: container.read(activeServerProvider).value?.id,
    token: container.read(authStateManagerProvider).value?.token,
  );
  final asked = read();
  return () {
    final now = read();
    return now.account == asked.account &&
        sameOpenWebUiSession(now.token, asked.token);
  };
}

/// A renewal whose captured session is not the renewed account's own user
/// (someone else signed in at the proxy's window): nothing of it is saved.
class ProxyRenewalWrongUser implements Exception {
  const ProxyRenewalWrongUser();

  @override
  String toString() => 'ProxyRenewalWrongUser';
}

/// What a renewal of a proxy session came to, when none of its steps failed.
enum ProxyRenewalOutcome {
  /// The cookies are kept on the route renewed, and its refusals forgotten.
  /// The account goes on with its session, with a new one, or, where that had
  /// ended, to Open WebUI's sign-in.
  renewed,

  /// Nothing of it is kept.
  nothingKept,

  /// Another account, or a newer sign-in, is in charge by now.
  overtaken,
}

/// Who a renewal takes to be in charge: its account, with the session it found
/// or, from its own write on, the one it left there.
final class _InCharge {
  _InCharge(this._ref, this._accountId) : token = _session(_ref);

  final dynamic _ref;
  final String _accountId;

  /// The token of that session, or null once the renewal ended it.
  String? token;

  static String? _session(dynamic ref) {
    final AsyncValue<AuthState> state = ref.read(authStateManagerProvider);
    final token = state.value?.token;
    return token == null || token.isEmpty ? null : token;
  }

  bool get sameAccount {
    final AsyncValue<ServerConfig?> server = _ref.read(activeServerProvider);
    return server.value?.id == _accountId;
  }

  bool get still =>
      sameAccount && sameOpenWebUiSession(_session(_ref), token);
}

/// Renews an expired reverse-proxy session of [activeServer] in place, with
/// what a new proxy sign-in left behind ([capture]), so the account stays
/// signed in to Conduit (issues #690, #698).
///
/// Nothing stays written until the session the renewed cookies carry is
/// shown to be the account's own: the server is asked, through those
/// cookies, who the captured session is (or, with no token captured, who
/// the kept one is), and it must be the user the account is signed in as.
/// Another user throws [ProxyRenewalWrongUser], and nothing is saved. Where
/// Open WebUI refuses the kept session itself, its access token may only have
/// run out: it is renewed through the cookies, before any of them is saved
/// ([RefusedOpenWebUiSession.renewRefusedSession]), and saved together with
/// them. A session that has ended leaves the cookies: they reach Open WebUI,
/// whose own sign-in is what the account needs next. Anything else changes
/// nothing: not the cookies, the session, or the saved sign-in.
///
/// Then the fresh cookies replace all the old ones on the route renewed
/// ([withCapturedProxyCookies]) -- the same server identity, so storage keeps
/// the account's session -- and the route resolver forgets the refusals of the
/// session just replaced. A captured session is adopted as a first-time proxy
/// sign-in is; otherwise the kept session is checked again and shown signed in only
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
/// newer sign-in) stops there, and nothing is written. It is not asked again:
/// from then on the session in place can be the renewal's own, which only the
/// renewal knows.
///
/// Throws when a step fails; the host shows its own words for that. Not once
/// something newer is in charge, where they would mean nothing: that is
/// [ProxyRenewalOutcome.overtaken], whatever became of the renewal.
///
/// [ref] is a `ProviderContainer`, or a `Ref` that outlives the renewal.
/// Never a page's `WidgetRef`: a session shown signed in part-way takes the
/// page away, and the renewal could then neither finish nor be undone.
Future<ProxyRenewalOutcome> renewProxySessionInPlace(
  dynamic ref, {
  required ServerConfig activeServer,
  required ProxyAuthCapture capture,
  bool Function()? stillWanted,
  bool Function()? canCommit,
}) async {
  final inCharge = _InCharge(ref, activeServer.id);
  try {
    final kept = await _renew(
      ref,
      inCharge: inCharge,
      activeServer: activeServer,
      capture: capture,
      stillWanted: stillWanted,
      canCommit: canCommit,
    );
    if (!kept && !inCharge.still) return ProxyRenewalOutcome.overtaken;
    return kept ? ProxyRenewalOutcome.renewed : ProxyRenewalOutcome.nothingKept;
  } on _Overtaken {
    return ProxyRenewalOutcome.overtaken;
  } catch (_) {
    if (!inCharge.still) return ProxyRenewalOutcome.overtaken;
    rethrow;
  }
}

final class _Overtaken implements Exception {
  const _Overtaken();
}

/// Whether it renewed: false, nothing of it is kept.
Future<bool> _renew(
  dynamic ref, {
  required _InCharge inCharge,
  required ServerConfig activeServer,
  required ProxyAuthCapture capture,
  required bool Function()? stillWanted,
  required bool Function()? canCommit,
}) async {
  bool mayCommit() => canCommit == null || canCommit();
  // Who the account is signed in as, read before anything is awaited.
  final AsyncValue<AuthState> state = ref.read(authStateManagerProvider);
  final kept = state.value;
  // A token that names its session says 0.14.2 or later, too.
  final sessions =
      OpenWebUiServerVersions.withSessions(activeServer.url) ||
      !OpenWebUiServerVersions.beforeSessions(activeServer.url) &&
          openWebUiSessionKey(kept?.token) != kept?.token;
  final taken = sessions ? ProxyAuthCapture(cookies: capture.cookies) : capture;
  final updatedServer = activeServer.copyWith(
    customHeaders: withCapturedProxyCookies(
      activeServer.customHeaders,
      taken.cookies,
    ),
  );
  final keptUser = kept?.user;
  final token = taken.isFullyAuthenticated ? taken.token : kept?.token;
  if (keptUser == null || token == null || token.isEmpty) {
    throw StateError('no kept session to renew');
  }
  final OptimizedStorageService storage = ref.read(
    optimizedStorageServiceProvider,
  );
  // Read before anything is awaited: a sign-out from here on revokes what
  // this renewal would keep.
  final sessionRevision = storage.sessionRevocationRevision;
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
    // session renews it. Open WebUI refusing the token through the new cookies
    // shows they reach it, not whose proxy session they carry: that is asked
    // below, as the session renews through them.
    if (taken.isFullyAuthenticated || !_refusesSession(error)) rethrow;
  } finally {
    api.dispose();
  }
  if (user != null && user.id != keptUser.id) {
    throw const ProxyRenewalWrongUser();
  }

  // Where the cookies are filed: the route the sign-in renewed, though the
  // app may have moved to another while it was open. Only that route as it
  // was, reaching [activeServer]'s origin and client identity: one moved or
  // removed already, whatever route the lookup falls back to, is not it.
  final registry = await storage.getOpenWebUiRegistryStrict();
  final renewedRoute = renewedProxyRouteId(
    registry,
    activeServer,
    selection: storage.endpointSelection,
  );
  final route = _routeOf(registry, activeServer.id, renewedRoute);
  if (route == null || !route.carries(activeServer)) return false;
  if (stillWanted != null && !stillWanted()) return false;
  final AuthStateManager authManager = ref.read(
    authStateManagerProvider.notifier,
  );
  authManager.resetRetryCounter();

  // Every write of this route's cookies is a compare-and-set against what
  // this renewal last read or wrote there: [before] (the cookies it began
  // with) for the install, [installed] for confirming and for the rollback.
  // Each also needs the route still at that id with that origin and client
  // identity, and no sign-out since [sessionRevision]. Anything else changed
  // means the cookies are not this renewal's any more: it writes nothing
  // and reports nothing renewed.
  final before = _sessionHeaders(activeServer.customHeaders);
  final installed = _sessionHeaders(updatedServer.customHeaders);
  Future<bool> swap(Map<String, String> from, Map<String, String> to) async {
    final swapped = await storage.replaceEndpointSessionHeaders(
      accountId: activeServer.id,
      route: route,
      expected: from,
      headers: to,
      sessionRevision: sessionRevision,
    );
    if (swapped) {
      final SavedSessionHeaders live = ref.read(
        savedSessionHeadersProvider.notifier,
      );
      live.saved(withSessionHeaders(activeServer, from), to);
    } else {
      ref.invalidate(serverConfigsProvider);
      ref.invalidate(activeServerProvider);
    }
    return swapped;
  }

  // Everything that waits is done. The first write is preceded by [canCommit]
  // with nothing awaited between them.
  if (!mayCommit()) throw const _Overtaken();
  RefusedSessionRenewed? again;
  var declined = false;
  if (user == null) {
    // Asked through the new cookies by clients of its own: nothing is saved
    // before it is known what became of the session.
    switch (await authManager.renewRefusedSession(
      kept!.token!,
      from: activeServer,
      through: updatedServer,
      userId: keptUser.id,
      mayBegin: mayCommit,
    )) {
      case RefusedSessionKept(
        why: RefusedSessionKeptWhy.anotherUser ||
            RefusedSessionKeptWhy.issuedAndRefused,
      ):
        throw const ProxyRenewalWrongUser();
      case RefusedSessionKept():
        if (!mayCommit()) throw const _Overtaken();
        throw StateError('the session did not renew');
      case final RefusedSessionEnded ended:
        if (!mayCommit()) throw const _Overtaken();
        if (!await swap(before, installed)) return false;
        declined = !await authManager.endRefusedSession(ended);
        if (!declined) inCharge.token = null;
      case final RefusedSessionRenewed renewed:
        // Its commit wrote the cookies, too.
        again = renewed;
        inCharge.token = renewed.token;
        ref.invalidate(serverConfigsProvider);
        ref.invalidate(activeServerProvider);
    }
  } else if (!await swap(before, installed)) {
    return false;
  }

  // Whether the account still reaches its server where this renewal wrote,
  // through cookies this renewal left there. Another route in use, or a newer
  // sign-in's cookies, is not this renewal's to report on.
  Future<bool> stillThroughThis() async {
    final registry = await storage.getOpenWebUiRegistryStrict();
    final selection = storage.endpointSelection;
    final now = registry.project(
      activeServer.id,
      selectedEndpoints: selection,
    );
    if (now == null) return false;
    // By its id too: another route can share the address and the cookies, and
    // reach the server where this one does not.
    final inUse = _routeOf(
      registry,
      now.id,
      renewedProxyRouteId(registry, now, selection: selection),
    );
    if (inUse == null ||
        inUse.id != route.id ||
        !route.sameSessionOwner(inUse)) {
      return false;
    }
    final cookies = _sessionHeaders(now.customHeaders);
    return _same(cookies, before) || _same(cookies, installed);
  }

  // Nothing of a renewal that stops here on stays: the earlier cookies go
  // back, and a session shown signed in through the new ones shows the
  // connection issue, also when the cookies could not be put back or read.
  // Its renewed token stays: the server takes no earlier one.
  Future<void> undo() async {
    var unproved = true;
    try {
      await swap(installed, before);
      unproved = await stillThroughThis();
    } catch (error) {
      // What stopped the renewal is what its caller hears.
      DebugLogger.error(
        'proxy-renewal-undo-failed',
        scope: 'auth/connection',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    final AsyncValue<AuthState> state = ref.read(authStateManagerProvider);
    if (unproved &&
        (state.value?.isAuthenticated ?? false) &&
        inCharge.still) {
      authManager.onAuthIssue(AuthFailureKind.proxySessionExpired);
    }
  }

  var renewed = false;
  try {
    // Whoever has the account by now, nothing showed the cookies to be its own.
    if (declined) throw const _Overtaken();
    if (taken.isFullyAuthenticated) {
      // The proxy's web view completed Open WebUI SSO too (before 0.14.2):
      // that session, its user shown above to be the account's, is adopted as
      // the first-time connect flow adopts one. Its commit writes the same
      // cookies again in its own transaction, guarded there by the route
      // carrying them and by newer sign-ins; [canCommit] is asked as it
      // begins.
      final AuthActions actions = ref.read(authActionsProvider);
      if (!await actions.commitPrevalidatedProxySession(
        serverConfig: updatedServer,
        token: taken.token!,
        user: user!,
        mayBegin: canCommit,
      )) {
        if (!mayCommit()) throw const _Overtaken();
        return false;
      }
      inCharge.token = taken.token;
    } else if (again case final again?) {
      // Asked once more, now that it is the account's: a proxy that lets go of
      // the session at once has not renewed it.
      if (!await _isUser(ref, updatedServer, again.token, keptUser.id)) {
        throw const ProxyRenewalWrongUser();
      }
      // Shown to be the account's: still this renewal's to report?
      if (!await swap(installed, installed)) return false;
    }
    renewed = true;
  } finally {
    if (!renewed) await undo();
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
    // after the waits above: a sign-in begun or committed meanwhile is newer,
    // and Retry's fallback (a refresh, a new attempt) would supersede it.
    if (!inCharge.still) throw const _Overtaken();
    final AsyncValue<AuthState> now = ref.read(authStateManagerProvider);
    if (now.value?.status == AuthStatus.error) {
      await authManager.retryConnectionIssue();
      // Retry can end the session itself; whose account it is, it can't.
      if (!inCharge.sameAccount) throw const _Overtaken();
    }
  } else if (!inCharge.still) {
    throw const _Overtaken();
  }
  DebugLogger.auth('Proxy session renewed in place', scope: 'auth/connection');
  return true;
}
