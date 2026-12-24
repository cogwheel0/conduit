part of 'app_providers.dart';

/// In-memory bearer mirror used when [apiServiceProvider] is rebuilt.
///
/// The API client watches transport configuration such as the incomplete-logout
/// Cookie fence and can therefore be replaced during authentication publication.
/// Keeping the current bearer in an independent process-local provider prevents
/// that replacement from reverting to an unauthenticated client. The token is
/// never persisted or logged here; secure credential storage remains owned by
/// [OptimizedStorageService].
final apiAuthTokenMirrorProvider =
    NotifierProvider<ApiAuthTokenMirror, String?>(ApiAuthTokenMirror.new);

final class ApiAuthTokenMirror extends Notifier<String?> {
  @override
  String? build() => null;

  void set(String? token) {
    if (state != token) state = token;
  }
}

// API Service provider with unified auth integration
final apiServiceProvider = Provider<ApiService?>((ref) {
  // If reviewer mode is enabled, skip creating ApiService
  final reviewerMode = ref.watch(reviewerModeProvider);
  if (reviewerMode) {
    return null;
  }
  // A token renewed for the same session reaches the live client in place
  // (below); only another session builds a new one.
  ref.watch(apiAuthTokenMirrorProvider.select(openWebUiSessionKey));
  final authToken = ref.read(apiAuthTokenMirrorProvider);
  final activeServer = ref.watch(activeServerProvider);
  final workerManager = ref.watch(workerManagerProvider);
  final liveFence = ref.watch(incompleteLogoutFenceProvider);
  final suppressCookieHeader =
      liveFence ||
      ref.read(incompleteLogoutFenceProvider.notifier).desiredSuppressed;

  return activeServer.maybeWhen(
    data: (server) {
      if (server == null) return null;

      final apiService = ApiService(
        serverConfig: server,
        workerManager: workerManager,
        authToken: authToken,
        suppressCookieCustomHeader: suppressCookieHeader,
        // The active account's client on the route in use: a proxy turning
        // it away says that route's session there has expired.
        reportsRouteRefusals: true,
      );

      // Keep callbacks in sync so interceptor can notify auth manager
      apiService.setAuthCallbacks(
        onAuthTokenInvalid: (kind) {
          // Called when auth errors occur (401/403). Shows the connection
          // issue page instead of logging out, once a browser sign-in's
          // session, refused by Open WebUI, could not be renewed.
          final authManager = ref.read(authStateManagerProvider.notifier);
          authManager.onAuthIssue(kind);
        },
        onTokenInvalidated: () async {
          // Called for token expiry - attempt silent re-login
          final authManager = ref.read(authStateManagerProvider.notifier);
          await authManager.onTokenInvalidated();
        },
        // Open WebUI 0.14.2 refused the session's token: renewed, and the
        // request sent once more with the renewal.
        renewSession: (staleToken) => ref
            .read(authStateManagerProvider.notifier)
            .renewOpenWebUiSession(staleToken),
      );

      // Set up callback for unified auth state manager
      // (legacy properties kept during transition)
      apiService.onTokenInvalidated = () async {
        final authManager = ref.read(authStateManagerProvider.notifier);
        await authManager.onTokenInvalidated();
      };

      // Keep legacy callback for backward compatibility during transition
      apiService.onAuthTokenInvalid = (kind) {
        // Show connection issue page instead of logging out
        final authManager = ref.read(authStateManagerProvider.notifier);
        authManager.onAuthIssue(kind);
      };

      _followProxyAnswers(ref, apiService);

      ref.listen<String?>(apiAuthTokenMirrorProvider, (_, next) {
        // Another session's token is never this client's: it is replaced.
        if (sameOpenWebUiSession(next, apiService.authToken)) {
          apiService.updateAuthToken(next);
        }
      });
      keepOpenWebUiUserSettings(ref.container, apiService);
      ref.onDispose(apiService.dispose);
      return apiService;
    },
    orElse: () => null,
  );
});

/// Whether server-backed Open WebUI settings are usable in the current
/// session. A retained server or API object after sign-out is not sufficient,
/// and neither is a session while another account backend owns the Chats
/// tab: Open WebUI's notes, channels, terminal, folders and settings hide
/// with it.
final openWebUiAccountAvailableProvider = Provider<bool>((ref) {
  return ref.watch(primaryAccountKindProvider) ==
          PrimaryAccountKind.openWebUi &&
      ref.watch(apiServiceProvider) != null &&
      ref.watch(isAuthenticatedProvider2);
});

// Socket.IO service provider
/// Monotonic identity for one OpenWebUI authentication session.
///
/// API and database objects are intentionally stable across logout on the same
/// server. Their identity therefore cannot distinguish user A's late async work
/// from a later user B session. Rebuilding this object on every auth-state
/// transition gives all server-bound work an ABA-safe ownership boundary.
/// A token renewed for the same session is no transition
/// ([openWebUiSessionKeyProvider]).
final openWebUiAuthSessionEpochProvider = Provider<Object>((ref) {
  ref.watch(isAuthenticatedProvider2);
  ref.watch(openWebUiSessionKeyProvider);
  ref.watch(currentUserProvider2.select((user) => user?.id));
  return Object();
});

/// How long after asking who is signed in another request's answer asks
/// again: some proxies guard a few addresses only, or let a few through.
const _proxyAskInterval = Duration(seconds: 30);

/// Keeps [proxySignInNeededProvider] by who answers [api], the client of the
/// account in use, while the account keeps a proxy's cookie: without one it
/// can be anybody's page, a hotel's say. Only the answer to who is signed in
/// counts. Any other request's that says otherwise has the app ask.
void _followProxyAnswers(Ref ref, ApiService api) {
  final account = api.serverConfig;
  if (!serverConfigHasProxyCookie(account)) return;
  DateTime? asked;
  api.onAnswered = ({required byProxy, required onSession}) {
    if (api.isDisposed) return;
    if (byProxy == (ref.read(proxySignInNeededProvider) != null)) return;
    if (onSession) {
      ref
          .read(proxySignInNeededProvider.notifier)
          .answered(account.id, byProxy: byProxy);
      return;
    }
    final now = DateTime.now();
    if (asked != null && now.difference(asked!) < _proxyAskInterval) return;
    asked = now;
    api.getCurrentUser(suppressAuthFailureNotification: true).ignore();
  };
}
