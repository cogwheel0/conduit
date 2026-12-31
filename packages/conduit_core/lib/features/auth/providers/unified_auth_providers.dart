import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_failure.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_service.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/auth/openwebui_two_step.dart';

import 'package:conduit_core/models/browser_sign_in_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/providers/demo_mode.dart' show endingDemo;
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/providers/storage_providers.dart';

/// Unified auth providers using the new auth state manager
/// These replace the old auth providers for better efficiency

/// Runs an Open WebUI authentication attempt and persists the backend choice
/// only after the attempt has been confirmed successful.
///
/// Keeping this boundary shared prevents server discovery/config persistence
/// from being mistaken for completed authentication by individual UI flows.
Future<bool> completeOpenWebUiAuthentication({
  required Future<bool> Function() authenticate,
  required Future<void> Function() persistPreference,
}) async {
  final success = await authenticate();
  if (success) {
    try {
      await persistPreference();
    } catch (error) {
      // The session is already authenticated. A best-effort routing preference
      // write must not make the sign-in UI report that authentication failed.
      DebugLogger.warning(
        'preferred-backend-persist-failed',
        scope: 'auth/backend',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }
  return success;
}

/// Imperative auth actions wrapper to avoid side-effects during provider build
class AuthActions {
  final Ref _ref;
  AuthActions(this._ref);

  AuthStateManager get _auth => _ref.read(authStateManagerProvider.notifier);

  Future<bool> _completeOpenWebUiAuth(Future<bool> Function() authenticate) =>
      completeOpenWebUiAuthentication(
        authenticate: authenticate,
        persistPreference: () async {
          // None: a switch to LibreChat put it away since.
          final accountId = await _ref
              .read(optimizedStorageServiceProvider)
              .getEffectiveActiveServerId();
          if (accountId == null) return;
          await _ref
              .read(primaryAccountSwitcherProvider)
              .openWebUiSignedIn(accountId);
        },
      );

  Future<bool> login(
    String username,
    String password, {
    bool rememberCredentials = false,
  }) {
    return _completeOpenWebUiAuth(
      () => _auth.login(
        username,
        password,
        rememberCredentials: rememberCredentials,
      ),
    );
  }

  Future<bool> loginWithApiKey(
    String apiKey, {
    bool rememberCredentials = false,
    String authType = 'token',
    ServerConfig? expectedServerConfig,
    bool Function()? canCommit,
  }) {
    return _completeOpenWebUiAuth(
      () => _auth.loginWithApiKey(
        apiKey,
        rememberCredentials: rememberCredentials,
        authType: authType,
        expectedServerConfig: expectedServerConfig,
        canCommit: canCommit,
      ),
    );
  }

  Future<bool> commitPrevalidatedProxySession({
    required ServerConfig serverConfig,
    required String token,
    required User user,
    bool Function()? canCommit,
    bool Function()? mayBegin,
  }) {
    return endingDemo(
      _ref.container,
      () => _completeOpenWebUiAuth(
        () => _auth.commitPrevalidatedProxySession(
          serverConfig: serverConfig,
          token: token,
          user: user,
          canCommit: canCommit,
          mayBegin: mayBegin,
        ),
      ),
      took: (signedIn) => signedIn,
    );
  }

  /// Finishes the web sign-in waiting with the callback a window caught
  /// ([AuthStateManager.completeOpenWebUiWebSignIn]), and makes Open WebUI
  /// the backend in use, as every other sign-in here does.
  Future<bool> completeOpenWebUiWebSignIn(String callbackUrl) =>
      _completeOpenWebUiAuth(
        () => _auth.completeOpenWebUiWebSignIn(callbackUrl),
      );

  /// Signs the active account in through the system browser with [config].
  /// See [AuthStateManager.loginWithBrowser]: false means it stopped with
  /// nothing to say; it throws [OpenWebUiTwoStepRequired] for a second step,
  /// and [BrowserSignInException] for a failure.
  Future<bool> loginWithBrowser({
    required BrowserSignInConfig config,
    bool Function()? canCommit,
  }) {
    return _completeOpenWebUiAuth(
      () => _auth.loginWithBrowser(config: config, canCommit: canCommit),
    );
  }

  /// Trades the access token of a browser sign-in refused with
  /// [BrowserSignInFailure.userNotFound] again. False when there is nothing
  /// to retry: sign in with [loginWithBrowser] again then.
  Future<bool> retryBrowserExchange({bool Function()? canCommit}) {
    return _completeOpenWebUiAuth(
      () => _auth.retryBrowserExchange(canCommit: canCommit),
    );
  }

  /// Checks [config] against the active account's server, or [server] when
  /// it is one being added: the Test button.
  Future<BrowserSignInDiagnosis> diagnoseBrowserSignIn(
    BrowserSignInConfig config, {
    ServerConfig? server,
  }) => _auth.diagnoseBrowserSignIn(config, server: server);

  /// The config of the server [account] is on, as it is now; null when it
  /// can't be read.
  Future<BackendConfig?> backendConfigOf(ServerConfig account) =>
      _auth.backendConfigOf(account);

  /// Saves, or with a null [config] removes, the browser sign-in settings of
  /// [accountId]'s server.
  Future<void> saveBrowserSignInConfig({
    required String accountId,
    BrowserSignInConfig? config,
  }) => _auth.saveBrowserSignInConfig(accountId: accountId, config: config);

  /// Calls off the browser sign-in in progress, if any, at whatever step it
  /// is: its [loginWithBrowser] returns false, as when the browser is
  /// closed.
  Future<void> cancelBrowserSignIn() => _auth.cancelBrowserSignIn();

  Future<bool> ldapLogin(
    String username,
    String password, {
    bool rememberCredentials = false,
  }) {
    return _completeOpenWebUiAuth(
      () => _auth.ldapLogin(
        username,
        password,
        rememberCredentials: rememberCredentials,
      ),
    );
  }

  /// The secret to add to an authenticator app for an `enroll` step of a
  /// sign-in that [login] or [ldapLogin] stopped with
  /// [OpenWebUiTwoStepRequired].
  Future<OpenWebUiTwoStepSetup> startTwoStepEnrollment(
    OpenWebUiTwoStepChallenge challenge,
  ) => _auth.startTwoStepEnrollment(challenge);

  Future<OpenWebUiTwoStepSession> submitTwoStepCode(
    OpenWebUiTwoStepChallenge challenge,
    String code, {
    bool recovery = false,
  }) => _auth.submitTwoStepCode(challenge, code, recovery: recovery);

  Future<OpenWebUiTwoStepChallenge> redeemTwoStepResetToken(
    OpenWebUiTwoStepChallenge challenge,
    String resetToken,
  ) => _auth.redeemTwoStepResetToken(challenge, resetToken);

  Future<bool> finishTwoStepSignIn(OpenWebUiTwoStepSession session) {
    return _completeOpenWebUiAuth(() => _auth.finishTwoStepSignIn(session));
  }

  Future<bool> silentLogin() {
    return _auth.silentLogin();
  }

  Future<void> logout() {
    return _auth.logout();
  }

  Future<void> refresh() {
    return _auth.refresh();
  }
}

final authActionsProvider = Provider<AuthActions>((ref) => AuthActions(ref));

// Legacy action providers have been replaced by `authActionsProvider`

/// Check if saved credentials exist
final hasSavedCredentialsProvider2 = FutureProvider<bool>((ref) async {
  final authManager = ref.read(authStateManagerProvider.notifier);
  return await authManager.hasSavedCredentials();
});

/// Computed providers for UI consumption
/// These automatically update when auth state changes
/// These are keepAlive since they derive from keepAlive authStateManagerProvider
/// and are used throughout the app lifecycle

final isAuthenticatedProvider2 = Provider<bool>((ref) {
  final authState = ref.watch(authStateManagerProvider);
  return authState.maybeWhen(
    data: (state) => state.isAuthenticated,
    orElse: () => false,
  );
});

final authTokenProvider3 = Provider<String?>((ref) {
  final authState = ref.watch(authStateManagerProvider);
  return authState.maybeWhen(data: (state) => state.token, orElse: () => null);
});

/// The signed-in Open WebUI session ([openWebUiSessionKey] of the token):
/// unchanged while its token is renewed. Watch this, not the token, for
/// "another session"; read the token only to send it.
///
/// A selection of [authTokenProvider3] rather than a provider of its own,
/// so what watches it alongside other auth state rebuilds once per change.
final ProviderListenable<String?> openWebUiSessionKeyProvider =
    authTokenProvider3.select(openWebUiSessionKey);

final currentUserProvider2 = Provider<User?>((ref) {
  final authState = ref.watch(authStateManagerProvider);
  return authState.maybeWhen(data: (state) => state.user, orElse: () => null);
});

final authErrorProvider3 = Provider<String?>((ref) {
  final authState = ref.watch(authStateManagerProvider);
  return authState.maybeWhen(data: (state) => state.error, orElse: () => null);
});

final isAuthLoadingProvider2 = Provider<bool>((ref) {
  final authState = ref.watch(authStateManagerProvider);
  if (authState.isLoading) return true;
  return authState.maybeWhen(
    data: (state) => state.isLoading,
    orElse: () => false,
  );
});

final authStatusProvider = Provider<AuthStatus>((ref) {
  final authState = ref.watch(authStateManagerProvider);
  return authState.maybeWhen(
    data: (state) => state.status,
    orElse: () => AuthStatus.loading,
  );
});

// Use `ref.read(authActionsProvider).refresh()` instead of refresh providers

/// Navigation helper provider - determines where user should go
final authNavigationStateProvider = Provider<AuthNavigationState>((ref) {
  final authState = ref.watch(authStateManagerProvider);
  return authState.when(
    data: (state) {
      switch (state.status) {
        case AuthStatus.initial:
        case AuthStatus.loading:
          return AuthNavigationState.loading;
        case AuthStatus.authenticated:
          return AuthNavigationState.authenticated;
        case AuthStatus.unauthenticated:
        case AuthStatus.tokenExpired:
        case AuthStatus.credentialError:
          return AuthNavigationState.needsLogin;
        case AuthStatus.error:
          return AuthNavigationState.error;
      }
    },
    loading: () => AuthNavigationState.loading,
    error: (_, stack) => AuthNavigationState.error,
  );
});

enum AuthNavigationState { loading, authenticated, needsLogin, error }
