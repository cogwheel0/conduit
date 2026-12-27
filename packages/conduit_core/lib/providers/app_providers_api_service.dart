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

/// Session headers saved for the active server that [activeServerProvider] has
/// not read yet.
final savedSessionHeadersProvider =
    NotifierProvider<SavedSessionHeaders, SavedHeaders?>(
      SavedSessionHeaders.new,
    );

/// The connection [from] now has the session headers of [headers].
final class SavedHeaders {
  const SavedHeaders(this.from, this.headers);

  final ServerConfig from;
  final Map<String, String> headers;

  bool _isOf(ServerConfig server) =>
      server.id == from.id &&
      OpenWebUiEndpoint.fromConfig(
        server,
      ).sameConnection(OpenWebUiEndpoint.fromConfig(from));
}

final class SavedSessionHeaders extends Notifier<SavedHeaders?> {
  @override
  SavedHeaders? build() => null;

  /// Has every new request go out with [headers] from here on, and the server
  /// read again. Once it is, what was read counts: the save may have been
  /// rolled back.
  void saved(ServerConfig from, Map<String, String> headers) {
    final now = state = SavedHeaders(from, headers);
    ref
      ..invalidate(serverConfigsProvider)
      ..invalidate(activeServerProvider);
    void read(Object? _) {
      if (ref.mounted && identical(state, now)) state = null;
    }

    ref.read(activeServerProvider.future).then(read, onError: read);
  }
}

/// The active server as a request is to reach it: [activeServerProvider],
/// with the session headers just saved until that has read them.
final liveServerProvider = Provider<AsyncValue<ServerConfig?>>((ref) {
  final server = ref.watch(activeServerProvider);
  final saved = ref.watch(savedSessionHeadersProvider);
  final config = server.value;
  return saved == null || config == null || !saved._isOf(config)
      ? server
      : AsyncData(withSessionHeaders(config, saved.headers));
});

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
  final activeServer = ref.watch(liveServerProvider);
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
          // session, refused by Open WebUI, could not be renewed. Nothing for a
          // client replaced meanwhile: its session is not the one in use.
          if (!ref.mounted) return;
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
        onTokenRefused: apiService.sessionCheck.ask,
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

      ref.listen<String?>(apiAuthTokenMirrorProvider, (_, next) {
        // Another session's token is never this client's: it is replaced.
        if (sameOpenWebUiSession(next, apiService.authToken)) {
          apiService.updateAuthToken(next);
        }
      });
      keepOpenWebUiUserSettings(ref.container, apiService);
      apiService.onAnswersRequested = (answerIds) {
        if (!ref.mounted) return;
        ref.read(answerRequestedAtProvider.notifier).note(answerIds);
      };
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
