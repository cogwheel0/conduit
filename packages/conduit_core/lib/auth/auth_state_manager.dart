import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:meta/meta.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

// Types are used through app_providers.dart
import 'package:conduit_core/providers/app_providers.dart';

import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show answeredWithWebPage;

import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show AuthFailureKind;
import 'package:conduit_core/auth/auth_state.dart';
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_failure.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_service.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/auth/token_validator.dart';
import 'package:conduit_core/auth/openwebui_two_step.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/models/browser_sign_in_config.dart';
import 'package:conduit_core/models/browser_sign_in_session.dart';

import 'package:conduit_core/auth/auth_cache_manager.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/utils/user_avatar_utils.dart';

import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/auth/openwebui_account_owner_marker.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart';

export 'package:conduit_core/auth/auth_state.dart';
export 'package:conduit_core/auth/browser_sign_in/browser_sign_in_service.dart'
    show BrowserSessionRevocation;

part 'auth_state_manager.g.dart';

typedef SavedCredentialAuthApiFactory = ApiService Function({
  required ServerConfig serverConfig,
  required WorkerManager workerManager,
});

const _newerAuthAttemptSettleGrace = Duration(milliseconds: 500);

/// How long the access token of a browser sign-in Open WebUI had no user
/// for is kept for a retry: identity providers issue them for minutes.
const _browserGrantRetryWindow = Duration(minutes: 5);

final class _AuthPublicationRolledBack implements Exception {
  const _AuthPublicationRolledBack(this.cause);

  final Object cause;

  @override
  String toString() => 'Authentication publication was rolled back';
}

/// A password, LDAP or browser sign-in that stopped at a second step: the
/// server it began on, and what to remember once the second step signs it
/// in.
final class _PendingTwoStepSignIn {
  const _PendingTwoStepSignIn({
    required this.serverId,
    required this.authType,
    required this.username,
    required this.password,
    required this.rememberCredentials,
  }) : browserGrant = null;

  /// A browser sign-in, whose [browserGrant] is saved for renewal once the
  /// second step signs it in.
  _PendingTwoStepSignIn.browser({
    required this.serverId,
    required BrowserSignInGrant grant,
  }) : authType = grant.refreshToken == null
           ? AuthTypes.sso
           : AuthTypes.ssoBrowser,
       username = '',
       password = '',
       rememberCredentials = true,
       browserGrant = grant;

  final String serverId;

  /// `credentials`, `ldap`, `sso_browser`, or `sso` for a browser sign-in
  /// that came without a refresh token, as the sign-in it finishes saves
  /// them.
  final String authType;
  final String username;
  final String password;
  final bool rememberCredentials;
  final BrowserSignInGrant? browserGrant;

  /// What the sign-in would have remembered with [token]. An LDAP or browser
  /// sign-in keeps the session token rather than a password, as it does
  /// without a second step.
  Map<String, String>? rememberedCredentials({
    required String serverId,
    required String token,
  }) {
    if (!rememberCredentials) return null;
    if (browserGrant != null) {
      return {
        'serverId': serverId,
        'username': 'jwt_user',
        'password': token,
        'authType': authType,
      };
    }
    return authType == 'ldap'
        ? {
            'serverId': serverId,
            'username': 'ldap:$username',
            'password': token,
            'authType': 'ldap',
          }
        : {
            'serverId': serverId,
            'username': username,
            'password': password,
            'authType': 'credentials',
          };
  }

  /// What becomes of the account's browser sign-in session once the second
  /// step signs in as [owuiUserId]: the default for a password or LDAP
  /// sign-in.
  BrowserSessionCommit? browserSession({required String owuiUserId}) {
    final grant = browserGrant;
    if (grant == null) return null;
    final session = grant.session(owuiUserId: owuiUserId);
    return session == null
        ? BrowserSessionCommit.delete
        : BrowserSessionCommit.replace(session);
  }

  @override
  String toString() => '_PendingTwoStepSignIn($authType)';
}

enum FullAppDataClearOutcome {
  cleared,
  localDataClearedSessionCleanupIncomplete,
  incomplete,
  ownershipYielded,
}

/// [credentials] with [token] in them, where a commit saves it, replaced by
/// [retained], the token the commit writes instead.
Map<String, String>? _rememberingRetained(
  Map<String, String>? credentials, {
  required String token,
  required String retained,
}) => credentials == null || retained == token
    ? credentials
    : {
        for (final MapEntry(:key, :value) in credentials.entries)
          key: value == token ? retained : value,
      };

@visibleForTesting
FullAppDataClearOutcome classifyFullAppDataClearOutcome({
  required bool completeLocalCleanup,
  required bool clearAllAppData,
  required bool durableAuthDataCleared,
}) {
  if (completeLocalCleanup) return FullAppDataClearOutcome.cleared;
  if (clearAllAppData && durableAuthDataCleared) {
    return FullAppDataClearOutcome.localDataClearedSessionCleanupIncomplete;
  }
  return FullAppDataClearOutcome.incomplete;
}

/// Testable construction seam for the short-lived client used to validate
/// saved credentials against their owning server before a silent-login commit.
@Riverpod(keepAlive: true)
SavedCredentialAuthApiFactory savedCredentialAuthApiFactory(Ref ref) =>
    ({required serverConfig, required workerManager}) {
      // Saved-credential validation deliberately uses a short-lived client,
      // but it is still created from the configured server headers. Keep the
      // incomplete-logout Cookie fence on that client too: otherwise silent
      // login can reattach a surviving reverse-proxy session while logout
      // cleanup is pending. Fail closed if provider teardown races creation.
      bool shouldSuppressCookieHeader() {
        try {
          return ref.read(incompleteLogoutFenceProvider) ||
              ref
                  .read(incompleteLogoutFenceProvider.notifier)
                  .desiredSuppressed;
        } catch (_) {
          return true;
        }
      }

      return ApiService(
        serverConfig: serverConfig,
        workerManager: workerManager,
        suppressCookieCustomHeader: shouldSuppressCookieHeader(),
        shouldSuppressCookieCustomHeader: shouldSuppressCookieHeader,
      );
    };

/// The client a sign-out's one server request goes out on when the client
/// it began with was closed: built from the captured config, it sends that
/// session's bearer and proxy cookie on that request only, whatever the
/// incomplete-sign-out marker says for every other request.
@Riverpod(keepAlive: true)
SavedCredentialAuthApiFactory signOutRequestApiFactory(Ref ref) =>
    ({required serverConfig, required workerManager}) =>
        ApiService(serverConfig: serverConfig, workerManager: workerManager);

/// Whether the bootstrap silent-login path should fall back to
/// [AuthStatus.unauthenticated] after the background login resolves.
///
/// `_bootstrapSilentLogin` and `_performSilentLoginInBackground` deliberately
/// SHARE the pre-existing auth-attempt revision — neither calls
/// `_beginAuthAttempt()` up-front. A successful background login bumps the
/// revision lazily through its `claimCommit()`. So the fallback must fire ONLY
/// when the background login committed nothing ([committed] is false) AND no
/// newer auth attempt has started since bootstrap captured
/// [capturedRevision] (i.e. [currentRevision] is unchanged), while the app
/// still sits in the bootstrap [AuthStatus.loading] state with no token.
///
/// Any of the following must SUPPRESS the fallback so a stale bootstrap task
/// can't clobber newer state:
/// - a successful commit (its `claimCommit()` bumped the revision → unequal),
/// - a newer attempt (login / logout / token-invalidation bumped the revision),
/// - a session already published (status moved off `loading`),
/// - a token already restored ([hasValidToken]).
///
/// Extracted as a pure function so the revision-sharing contract has a dedicated
/// test; the private bootstrap path is otherwise driven by an internal,
/// network-bound `ApiService` that can't be exercised in a unit test.
bool bootstrapShouldFallbackToUnauthenticated({
  required bool committed,
  required int capturedRevision,
  required int currentRevision,
  required AuthStatus status,
  required bool hasValidToken,
}) {
  return !committed &&
      currentRevision == capturedRevision &&
      status == AuthStatus.loading &&
      !hasValidToken;
}

/// Runs a delayed retry reset only while it still owns the latest generation.
@visibleForTesting
Future<void> resetAuthRetryStateWhenCurrent({
  required Future<void> delay,
  required int scheduledGeneration,
  required int Function() currentGeneration,
  required void Function() reset,
}) async {
  await delay;
  if (currentGeneration() == scheduledGeneration) reset();
}

typedef OpenWebUiCachedAccountOwnerResolution = ({
  bool retainCachedUser,
  bool ownerMismatch,
});

/// Resolves ownership only for the provisional cached-user auth fast path.
///
/// A missing marker is the expected state for installations upgrading from a
/// version that did not persist account ownership. The cached identity can be
/// shown provisionally while the token is validated, but it does not certify
/// the server-scoped database: the storage-isolation barrier performs its own
/// strict marker check and purges markerless storage before opening it.
///
/// Once a marker exists, any token or cached-user mismatch is explicit and the
/// cached identity must not be published.
@visibleForTesting
OpenWebUiCachedAccountOwnerResolution resolveOpenWebUiCachedAccountOwner({
  required OpenWebUiAccountOwnerMarker? marker,
  required String token,
  required String? cachedUserId,
}) {
  final normalizedCachedUserId = cachedUserId?.trim();
  final hasScopedCachedUser =
      normalizedCachedUserId != null && normalizedCachedUserId.isNotEmpty;
  if (marker == null) {
    return (retainCachedUser: hasScopedCachedUser, ownerMismatch: false);
  }

  final tokenMatches = openWebUiAccountOwnerMarkerMatchesToken(
    marker: marker,
    token: token,
  );
  if (!hasScopedCachedUser) {
    return (retainCachedUser: false, ownerMismatch: !tokenMatches);
  }

  final ownerMatches = openWebUiAccountOwnerMarkerMatches(
    marker: marker,
    token: token,
    userId: normalizedCachedUserId,
  );
  return (
    retainCachedUser: ownerMatches,
    ownerMismatch: !tokenMatches || !ownerMatches,
  );
}

/// Unified auth state manager - single source of truth for all auth operations
@Riverpod(keepAlive: true)
class AuthStateManager extends _$AuthStateManager {
  final AuthCacheManager _cacheManager = AuthCacheManager();
  Future<bool>? _silentLoginFuture;

  /// A password, LDAP or browser sign-in waiting for its second step, if
  /// any.
  _PendingTwoStepSignIn? _pendingTwoStep;

  /// The identity provider's grant of a browser sign-in Open WebUI refused
  /// because it had no user for it yet, for one sign-in on the web and a
  /// retry. Its access token lives only here, in memory.
  ({String accountId, BrowserSignInGrant grant, DateTime at})?
  _retryableBrowserGrant;

  /// Lets [_retryableBrowserGrant] go once it can no longer be retried
  /// ([_keepRetryableBrowserGrant]).
  Timer? _retryableBrowserGrantExpiry;

  /// Browser sign-ins begun and not yet ended ([loginWithBrowser],
  /// [retryBrowserExchange]).
  int _browserSignInsUnderWay = 0;

  /// Grants nothing keeps, revoked once no browser sign-in is under way
  /// ([_revokeAbandonedBrowserGrants]).
  final List<BrowserSignInGrant> _abandonedBrowserGrants = [];

  /// Browser sign-in revocations still out, each ended within the
  /// service's revocation time limit ([_revokeBrowserSessions]).
  final Set<Future<void>> _browserRevocations = {};

  /// Revocations asked for while a browser sign-in was under way, sent once
  /// none is ([_sendDeferredBrowserRevocations]).
  final List<BrowserSessionRevocation> _deferredBrowserRevocations = [];

  /// Whether this process has looked for browser sign-in sessions left
  /// behind by an operation interrupted part-way.
  bool _browserSessionSweepStarted = false;

  /// The session token a refusal is being answered for by renewing its
  /// browser sign-in, so a burst of refused requests renews once.
  String? _renewingRejectedToken;

  /// Set when the server refuses the token an early renewal is renewing:
  /// should that renewal not replace it, the refusal is answered after.
  bool _renewingTokenRefused = false;
  int _authAttemptRevision = 0;
  int _authAttemptSafetyEpoch = 0;
  int _sessionSafetyEpoch = 0;
  int? _transactionalSessionRevision;
  int? get _lastTransactionalSessionRevision => _transactionalSessionRevision;
  set _lastTransactionalSessionRevision(int? revision) {
    _transactionalSessionRevision = revision;
    _signalAuthChange();
  }

  /// Completed when anything a sign-out's wait for a newer sign-in reads
  /// changes ([_waitForNewerAuthAttemptToSettle]): the attempt revision, the
  /// committed session's revision, the state, or the provider's lifetime.
  Completer<void>? _authChanged;
  final List<String> _recentlyRevokedTokens = <String>[];
  int _activeLogoutOperations = 0;
  AuthState _lastSettledState = const AuthState(status: AuthStatus.initial);

  // Prevent infinite retry loops
  int _retryCount = 0;
  static const int _maxRetries = 3;
  DateTime? _lastRetryTime;
  int _retryResetGeneration = 0;

  /// Whether the connection issue shown now has had its session checked
  /// again on a route moved to ([recheckSessionAfterRouteChange]).
  bool _connectionIssueRechecked = false;

  AuthState get _current =>
      state.asData?.value ?? const AuthState(status: AuthStatus.initial);

  /// [keepTwoStep] keeps the pending second step, for the attempt that
  /// finishes it.
  int _beginAuthAttempt({bool keepTwoStep = false}) {
    // Any newer attempt, a sign-out included, ends a pending second step.
    if (!keepTwoStep) _dropPendingTwoStep();
    _authAttemptSafetyEpoch = _sessionSafetyEpoch;
    final revision = ++_authAttemptRevision;
    _signalAuthChange();
    return revision;
  }

  void _signalAuthChange() {
    final waiting = _authChanged;
    _authChanged = null;
    waiting?.complete();
  }

  void _dropPendingTwoStep() {
    final grant = _pendingTwoStep?.browserGrant;
    _pendingTwoStep = null;
    _releaseBrowserGrant(grant);
  }

  void _dropRetryableBrowserGrant() {
    final grant = _takeRetryableBrowserGrant()?.grant;
    _releaseBrowserGrant(grant);
  }

  ({String accountId, BrowserSignInGrant grant, DateTime at})?
  _takeRetryableBrowserGrant() {
    final retry = _retryableBrowserGrant;
    _retryableBrowserGrant = null;
    _retryableBrowserGrantExpiry?.cancel();
    _retryableBrowserGrantExpiry = null;
    return retry;
  }

  /// Keeps [grant] for [retryBrowserExchange] until its retry window ends,
  /// then lets it go: kept past it, it would only hold back revocations of
  /// sessions it may share a grant with ([_mayShareHeldBrowserGrant]).
  void _keepRetryableBrowserGrant({
    required String accountId,
    required BrowserSignInGrant grant,
    required DateTime at,
  }) {
    _retryableBrowserGrantExpiry?.cancel();
    _retryableBrowserGrant = (accountId: accountId, grant: grant, at: at);
    final left = _browserGrantRetryWindow - DateTime.now().difference(at);
    final expiry = Timer(left.isNegative ? Duration.zero : left, () {
      if (ref.mounted && identical(_retryableBrowserGrant?.grant, grant)) {
        _dropRetryableBrowserGrant();
      }
    });
    _retryableBrowserGrantExpiry = expiry;
    ref.onDispose(expiry.cancel);
  }

  /// Revokes [grant]'s refresh token once nothing keeps it: no session was
  /// stored from it, and neither a retry nor a second step holds it. Left
  /// as it is, it would stay live at the identity provider, with nothing on
  /// the device to end it.
  ///
  /// One whose provider user is unknown is left alone: it may be of the
  /// grant of a session still stored ([BrowserSignInSession.sharesGrantWith]),
  /// which revoking it could end.
  void _releaseBrowserGrant(BrowserSignInGrant? grant) {
    if (grant != null &&
        grant.subject != null &&
        !identical(_retryableBrowserGrant?.grant, grant) &&
        !identical(_pendingTwoStep?.browserGrant, grant)) {
      _abandonedBrowserGrants.add(grant);
    }
    // One dropped may have held others back.
    _revokeAbandonedBrowserGrants();
  }

  /// Revokes the grants nothing keeps once no browser sign-in is under way:
  /// one may be getting a grant of the same user, not stored yet, which
  /// revoking an older one can end at providers that revoke a whole grant.
  /// Asked again once what is stored was read, right before they go. One
  /// that may share its grant with one a retry or second step holds waits
  /// until that one is let go of or stored. Sends the other revocations held
  /// back for the same reasons too ([_sendDeferredBrowserRevocations]).
  void _revokeAbandonedBrowserGrants() {
    _sendDeferredBrowserRevocations();
    if (_browserSignInsUnderWay > 0 ||
        _abandonedBrowserGrants.isEmpty ||
        !ref.mounted) {
      return;
    }
    final grants = [
      for (final grant in _abandonedBrowserGrants)
        if (!_mayShareHeldBrowserGrant(grant)) grant,
    ];
    if (grants.isEmpty) return;
    _abandonedBrowserGrants.removeWhere(
      (grant) => grants.any((going) => identical(going, grant)),
    );
    final route = ref.read(apiServiceProvider)?.serverConfig;
    final sessions = <BrowserSessionRevocation>[
      for (final grant in grants)
        // Open WebUI never signed it in as anyone.
        if (grant.session(owuiUserId: '') case final session?)
          (session: session, route: route),
    ];
    late final Future<void> revoking;
    revoking =
        _revokeBrowserSessions(
          sessions,
          stillWanted: () =>
              _browserSignInsUnderWay == 0 &&
              !grants.any(_mayShareHeldBrowserGrant),
        ).then((revoked) {
          // Held back meanwhile: they wait for what held them.
          if (!revoked && ref.mounted) {
            _abandonedBrowserGrants.addAll(grants);
            _revokeAbandonedBrowserGrants();
          }
        }).whenComplete(() => _browserRevocations.remove(revoking));
    // Until its grants are queued again, if they are.
    _browserRevocations.add(revoking);
    unawaited(revoking);
  }

  /// Waits for the browser sign-in revocations still out: a provider that
  /// ends a user's whole grant would end the grant of a sign-in begun before
  /// one lands.
  Future<void> _awaitBrowserRevocations() async {
    while (_browserRevocations.isNotEmpty) {
      await Future.wait([..._browserRevocations]);
    }
  }

  /// Completes once no browser sign-in revocation is still out.
  @visibleForTesting
  Future<void> get browserRevocationsSettled => _awaitBrowserRevocations();

  /// Whether [grant] may be of the grant of one a retry or second step
  /// holds: the same client and issuer, for the same provider user or one
  /// not known.
  bool _mayShareHeldBrowserGrant(BrowserSignInGrant grant) =>
      _mayShareHeldGrantOf(
        clientId: grant.clientId,
        issuer: grant.issuer,
        subject: grant.subject,
        except: grant,
      );

  /// Whether [session] may be of the grant of one a retry or second step
  /// holds, as [_mayShareHeldBrowserGrant] tells for a grant. One whose
  /// provider user is not known may be.
  bool _mayShareHeldBrowserGrantOfSession(BrowserSignInSession session) =>
      _mayShareHeldGrantOf(
        clientId: session.clientId,
        issuer: session.issuer,
        subject: session.subject,
      );

  bool _mayShareHeldGrantOf({
    required String clientId,
    required String issuer,
    required String? subject,
    BrowserSignInGrant? except,
  }) {
    bool related(BrowserSignInGrant? held) =>
        held != null &&
        !identical(held, except) &&
        held.clientId == clientId &&
        normalizeBrowserSignInIssuer(held.issuer) ==
            normalizeBrowserSignInIssuer(issuer) &&
        (held.subject == null || subject == null || held.subject == subject);
    return related(_retryableBrowserGrant?.grant) ||
        related(_pendingTwoStep?.browserGrant);
  }

  /// True when a newer auth attempt (login / logout / token-invalidation, each
  /// of which calls [_beginAuthAttempt]) has started since [attemptRevision] was
  /// captured, or the notifier is gone. Foreground logins check this before
  /// persisting a token or publishing state so a slow attempt can't overwrite a
  /// newer one's result.
  bool _authAttemptSuperseded(int attemptRevision) =>
      !ref.mounted ||
      _authAttemptRevision != attemptRevision ||
      _authAttemptSafetyEpoch != _sessionSafetyEpoch;

  void _resolveAbortedAuthAttempt(int attemptRevision) {
    // A disposed notifier no longer owns an API provider. In particular, do
    // not touch `ref` while resolving a late validation continuation.
    if (!ref.mounted) return;
    if (_authAttemptRevision != attemptRevision) {
      _restoreApiServiceTokenToCurrent();
      return;
    }

    final current = _current;
    if (!current.isLoading && current.status != AuthStatus.loading) {
      // The owned attempt already published its terminal credential/network
      // error. Abort resolution is only the fallback for a state still stuck
      // in loading and must not erase that actionable result.
      return;
    }

    // A current attempt can abort because its server ownership changed even
    // when no newer auth attempt bumped the auth revision. Never restore the
    // loading state's old token onto the newly selected API origin; settle the
    // owned attempt explicitly and rebuild the API client tokenless.
    _set(const AuthState(status: AuthStatus.unauthenticated, isLoading: false));
    _updateApiServiceToken(null);
    ref.invalidate(apiServiceProvider);
  }

  /// `_validateIssuedToken` installs the candidate token on the shared
  /// `ApiService` interceptor before a login is checked for staleness. When a
  /// login is superseded after validation, restore the interceptor token to the
  /// authoritative current auth state so in-flight/subsequent requests don't
  /// keep using the rejected attempt's token until the next update.
  void _restoreApiServiceTokenToCurrent() {
    _updateApiServiceToken(_current.hasValidToken ? _current.token : null);
  }

  bool _canCommitAuth(bool Function()? canCommit) {
    return canCommit == null || canCommit();
  }

  bool _claimAuthCommit({
    required String operation,
    bool Function()? claimCommit,
  }) {
    // [claimCommit] is null only on the foreground silent-login path (no
    // staleness arbitration needed there); `?? true` lets that commit proceed
    // unconditionally. The background path always supplies a non-null
    // [claimCommit] that bumps the auth revision to claim the commit.
    final canCommitNow = claimCommit?.call() ?? true;
    if (!canCommitNow) {
      DebugLogger.auth('$operation ignored stale auth result');
    }
    return canCommitNow;
  }

  Future<ServerSessionOwnershipSnapshot> _captureLoginServerOwnership(
    OptimizedStorageService storage,
    ApiService api, {
    required bool requireActive,
  }) async {
    final ownership = await storage.captureServerSessionOwnership(
      validatedConfig: api.serverConfig,
      requireActive: requireActive,
    );
    if (ownership == null) {
      throw Exception(
        'Server configuration changed during authentication. Please retry.',
      );
    }
    return ownership;
  }

  Future<bool> _commitValidatedExistingServerSession({
    required OptimizedStorageService storage,
    required ServerSessionOwnershipSnapshot ownership,
    required String token,
    required User user,
    required int attemptRevision,
    Map<String, String>? rememberedCredentials,
    BrowserSessionCommit? browserSession,
    bool Function()? canCommit,
    bool invalidateServerProviders = false,
  }) async {
    final retained = _retainedSessionToken(token);
    rememberedCredentials = _rememberingRetained(
      rememberedCredentials,
      token: token,
      retained: retained,
    );
    token = retained;
    final previousState =
        _current.isLoading || _current.status == AuthStatus.loading
        ? _lastSettledState
        : _current;
    final publicationSafetyEpoch = _sessionSafetyEpoch;
    var publicationAttempted = false;
    try {
      final committed = await storage.commitExistingServerSession(
        ownership: ownership,
        token: token,
        rememberedCredentials: rememberedCredentials,
        browserSession: browserSession,
        canCommit: () =>
            !_authAttemptSuperseded(attemptRevision) &&
            _canCommitAuth(canCommit),
        onRollbackUncertain: () {
          if (!ref.mounted) return;
          _poisonUncertainServerSession(failedAttemptRevision: attemptRevision);
        },
        publish: () {
          publicationAttempted = true;
          return _publishCommittedAuthenticatedSession(
            attemptRevision: attemptRevision,
            candidateToken: token,
            stillWanted: () => _canCommitAuth(canCommit),
            publish: () {
              _setIncompleteLogoutFenceInMemory(false);
              _updateApiServiceToken(token);
              if (invalidateServerProviders) {
                ref.invalidate(activeServerProvider);
                ref.invalidate(apiServiceProvider);
              }
              if (_authAttemptSuperseded(attemptRevision)) {
                throw StateError(
                  'Authentication attempt was superseded during publication.',
                );
              }
              _lastTransactionalSessionRevision = attemptRevision;
              // Auth state is the final externally observable commit point. No
              // stale ownership metadata may be written after listeners run.
              _update(
                (current) => current.copyWith(
                  status: AuthStatus.authenticated,
                  token: token,
                  user: user,
                  isLoading: false,
                  clearError: true,
                ),
                cache: true,
              );
            },
          );
        },
      );
      // Rolled back after it was shown: what was shown before comes back.
      if (!committed && publicationAttempted) {
        _restoreRolledBackAuthPublication(
          attemptRevision: attemptRevision,
          capturedSessionSafetyEpoch: publicationSafetyEpoch,
          previousState: previousState,
        );
      }
      return committed;
    } catch (error, stackTrace) {
      if (publicationAttempted &&
          _restoreRolledBackAuthPublication(
            attemptRevision: attemptRevision,
            capturedSessionSafetyEpoch: publicationSafetyEpoch,
            previousState: previousState,
          ) &&
          error is! ServerConfigSessionRollbackException) {
        Error.throwWithStackTrace(
          _AuthPublicationRolledBack(error),
          stackTrace,
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// The token a commit of [token] writes to storage, the saved sign-in,
  /// the client and the auth state alike: the later token of its session
  /// when the auth state holds one ([latestOfSession]), so a commit of a
  /// token read before a renewal puts it back nowhere. Chosen once, as the
  /// commit begins; a newer commit meanwhile supersedes this one.
  String _retainedSessionToken(String token) =>
      latestOfSession(token, _current.token) ?? token;

  void _set(AuthState next, {bool cache = false}) {
    next = withoutEarlierSessionToken(current: _current, next: next);
    final storage = ref.read(optimizedStorageServiceProvider);
    final shouldPersistAuthenticatedUser =
        next.user != null && next.isAuthenticated;
    final shouldClearPersistedUser =
        !shouldPersistAuthenticatedUser && _shouldClearPersistedUser(next);
    final userCacheAttemptRevision = _authAttemptRevision;
    final userCacheSafetyEpoch = _sessionSafetyEpoch;
    if (!next.isLoading && next.status != AuthStatus.loading) {
      _lastSettledState = next;
    }
    if (next.status != AuthStatus.error) _connectionIssueRechecked = false;
    // Riverpod listeners run synchronously during this assignment. Any cache
    // derived from the publication must therefore be fenced after listeners
    // have had a chance to replace it or start a newer auth operation.
    state = AsyncValue.data(next);
    _signalAuthChange();
    // Publish token/user removal before starting durable cleanup. A rejected
    // bearer must stop authorizing live requests immediately even when the
    // Keychain/Drift cleanup is slow or fails.
    final stillOwnsPersistedUserClear =
        shouldClearPersistedUser &&
        ref.mounted &&
        _authAttemptRevision == userCacheAttemptRevision &&
        _sessionSafetyEpoch == userCacheSafetyEpoch &&
        !_current.hasValidToken &&
        _current.user == null;
    if (stillOwnsPersistedUserClear) {
      unawaited(
        storage.saveLocalUser(null).onError((error, stack) {
          _logAuthenticationFailure(
            'local-user-clear-failed',
            error,
            stackTrace: stack,
          );
        }),
      );
    }
    final stillOwnsAuthenticatedPublication =
        shouldPersistAuthenticatedUser &&
        _ownsUserCachePersistence(
          next,
          attemptRevision: userCacheAttemptRevision,
          safetyEpoch: userCacheSafetyEpoch,
        );
    if (cache && stillOwnsAuthenticatedPublication) {
      _cacheManager.cacheAuthState(next);
    }
    if (stillOwnsAuthenticatedPublication) {
      // Riverpod listeners run synchronously during the assignment above. They
      // may immediately start logout, rotate accounts, or replace this state.
      // Start the durable cache write only after publication, and fence it to
      // the exact auth operation/session that is still current.
      unawaited(
        _persistUserWithAvatar(
          next,
          storage,
          attemptRevision: userCacheAttemptRevision,
          safetyEpoch: userCacheSafetyEpoch,
        ),
      );
    }
  }

  bool _shouldClearPersistedUser(AuthState next) {
    if (next.hasValidToken) return false;
    return next.status == AuthStatus.unauthenticated ||
        next.status == AuthStatus.tokenExpired ||
        next.status == AuthStatus.credentialError;
  }

  void _publishTokenlessAuthRejection({
    required AuthStatus status,
    String? error,
    required bool isLoading,
  }) {
    _lastTransactionalSessionRevision = null;
    _updateApiServiceToken(null);
    _update(
      (current) => current.copyWith(
        status: status,
        error: error,
        isLoading: isLoading,
        clearToken: true,
        clearUser: true,
        clearError: error == null,
      ),
    );
  }

  Future<void> _persistUserWithAvatar(
    AuthState authState,
    OptimizedStorageService storage, {
    required int attemptRevision,
    required int safetyEpoch,
  }) async {
    try {
      if (!_ownsUserCachePersistence(
        authState,
        attemptRevision: attemptRevision,
        safetyEpoch: safetyEpoch,
      )) {
        return;
      }
      final api = ref.read(apiServiceProvider);
      final user = authState.user!;
      final resolvedAvatar = resolveUserProfileImageUrl(
        api,
        deriveUserProfileImage(user),
      );
      final userWithAvatar =
          resolvedAvatar != null && resolvedAvatar != user.profileImage
          ? user.copyWith(profileImage: resolvedAvatar)
          : user;
      // Keep this check immediately adjacent to the storage call. The storage
      // service serializes user writes with auth cleanup, so a write admitted
      // here completes before any later logout/account transition can clear or
      // replace it; a continuation that lost ownership never enters the queue.
      if (!_ownsUserCachePersistence(
        authState,
        attemptRevision: attemptRevision,
        safetyEpoch: safetyEpoch,
      )) {
        return;
      }
      await storage.saveLocalUserWithAvatar(
        userWithAvatar,
        avatarUrl: resolvedAvatar,
      );
    } catch (error) {
      _logAuthenticationFailure('local-user-persist-failed', error);
    }
  }

  bool _ownsUserCachePersistence(
    AuthState expected, {
    required int attemptRevision,
    required int safetyEpoch,
  }) {
    if (!ref.mounted ||
        _authAttemptRevision != attemptRevision ||
        _sessionSafetyEpoch != safetyEpoch) {
      return false;
    }
    final current = _current;
    return current.isAuthenticated &&
        current.token == expected.token &&
        current.user == expected.user;
  }

  void _update(
    AuthState Function(AuthState current) transform, {
    bool cache = false,
  }) {
    final next = transform(_current);
    _set(next, cache: cache);
  }

  @override
  Future<AuthState> build() async {
    ref.onDispose(_signalAuthChange);
    _revokeDroppedBrowserSessions();
    final attemptRevision = _beginAuthAttempt();
    await _initialize(attemptRevision: attemptRevision);
    _sweepOrphanBrowserSessionsOnce();
    return _current;
  }

  /// Revokes, for as long as this manager lives, the browser sign-in
  /// sessions storage drops on its own: a commit replacing an account's
  /// saved sign-in, a renewal that failed for good deleting it, a merge
  /// taking an account over. Sign-outs revoke their own.
  void _revokeDroppedBrowserSessions() {
    try {
      final storage = ref.read(optimizedStorageServiceProvider);
      final subscription = storage.droppedBrowserSessions.listen((dropped) {
        unawaited(() async {
          final routes = await _accountRoutes(storage);
          await _revokeBrowserSessions([
            for (final entry in dropped)
              (session: entry.session, route: routes[entry.accountId]),
          ]);
        }());
      });
      ref.onDispose(subscription.cancel);
    } catch (error) {
      _logAuthenticationFailure('browser-session-drop-watch-failed', error);
    }
  }

  /// Initialize auth state from storage
  Future<void> _initialize({
    required int attemptRevision,
    int? inheritedTransactionalRevision,
    String? inheritedTransactionalToken,
  }) async {
    if (_authAttemptSuperseded(attemptRevision)) return;
    _update(
      (current) =>
          current.copyWith(status: AuthStatus.loading, isLoading: true),
    );
    if (_authAttemptSuperseded(attemptRevision)) return;

    final canInheritTransactionalOwnership =
        inheritedTransactionalRevision != null &&
        inheritedTransactionalToken != null;

    void clearInheritedTransactionalOwnership() {
      if (!canInheritTransactionalOwnership ||
          _authAttemptSuperseded(attemptRevision)) {
        return;
      }
      if (_lastTransactionalSessionRevision == inheritedTransactionalRevision) {
        _lastTransactionalSessionRevision = null;
      }
    }

    bool promoteInheritedTransactionalOwnershipIfSessionStillIntact() {
      if (!canInheritTransactionalOwnership ||
          _authAttemptSuperseded(attemptRevision) ||
          _lastTransactionalSessionRevision != inheritedTransactionalRevision) {
        return false;
      }
      final current = _current;
      if (current.token != inheritedTransactionalToken ||
          !current.hasValidToken ||
          current.user == null) {
        return false;
      }
      _lastTransactionalSessionRevision = attemptRevision;
      return true;
    }

    try {
      final storage = ref.read(optimizedStorageServiceProvider);

      // A logout begins by durably fencing restoration before any remote or
      // local cleanup. If the prior process died mid-sign-out, never restore a
      // surviving bearer or saved credential. Retry the token/config scrub and
      // remain explicitly signed out if secure storage is still unavailable.
      final logoutFence = ref.read(incompleteLogoutFenceProvider.notifier);
      if (logoutFence.desiredSuppressed ||
          ref.read(incompleteLogoutFenceProvider) ||
          PreferencesStore.getBool(PreferenceKeys.incompleteLogoutFence) ==
              true) {
        clearInheritedTransactionalOwnership();
        _updateApiServiceToken(null);
        _setIncompleteLogoutFenceInMemory(true);
        final bool clearedAfterCrash;
        try {
          // Read again under the lock a sign-out holds while the marker is
          // set: one that cleared it meanwhile finished, and this refresh
          // restores as usual instead of clearing every saved sign-in.
          clearedAfterCrash = await storage.clearAuthDataIf(
            canClear: () =>
                logoutFence.desiredSuppressed ||
                PreferencesStore.getBool(
                      PreferenceKeys.incompleteLogoutFence,
                    ) ==
                    true,
          );
        } catch (error) {
          if (_authAttemptSuperseded(attemptRevision)) return;
          _logAuthenticationFailure('incomplete-logout-recovery-failed', error);
          _set(
            const AuthState(
              status: AuthStatus.unauthenticated,
              isLoading: false,
              error: 'Sign out did not finish. Please try again.',
            ),
          );
          return;
        }
        if (_authAttemptSuperseded(attemptRevision)) return;
        if (clearedAfterCrash) {
          final webViewDataCleared = await ref
              .read(cookieJarProvider)
              .completePendingClear();
          if (_authAttemptSuperseded(attemptRevision)) return;
          if (!webViewDataCleared) {
            _set(
              const AuthState(
                status: AuthStatus.unauthenticated,
                isLoading: false,
                error: 'Sign out did not finish. Please try again.',
              ),
            );
            return;
          }

          const safeState = AuthState(
            status: AuthStatus.unauthenticated,
            isLoading: false,
          );
          clearInheritedTransactionalOwnership();
          _set(safeState);
          _updateApiServiceToken(null);
          _clearIncompleteLogoutFenceAfterTokenlessCleanup();
          ref.invalidate(serverConfigsProvider);
          ref.invalidate(activeServerProvider);
          ref.invalidate(apiServiceProvider);
          return;
        }
        // A sign-out of this process cleared the marker while this waited:
        // restore as usual.
        _setIncompleteLogoutFenceInMemory(false);
      }

      // A confirmed missing token is the normal signed-out state and should
      // not pay retry delays. The strict storage read retries only actual
      // transient Keychain failures and propagates an exhausted failure.
      final token = await storage.getAuthTokenStrict();
      if (_authAttemptSuperseded(attemptRevision)) return;
      final inheritsTransactionalOwnership =
          canInheritTransactionalOwnership &&
          token == inheritedTransactionalToken &&
          _lastTransactionalSessionRevision == inheritedTransactionalRevision;
      if (!inheritsTransactionalOwnership) {
        clearInheritedTransactionalOwnership();
      }

      if (token != null && token.isNotEmpty) {
        DebugLogger.auth('Found stored token during initialization');

        // Check if stored token is an API key - force logout if so
        if (TokenValidator.isApiKey(token)) {
          DebugLogger.auth('Detected API key token, forcing logout');
          clearInheritedTransactionalOwnership();
          _publishTokenlessAuthRejection(
            status: AuthStatus.credentialError,
            error: 'apiKeyNoLongerSupported',
            isLoading: false,
          );
          final cleared = await storage.clearActiveAccountAuthDataIf(
            canClear: () => !_authAttemptSuperseded(attemptRevision),
          );
          if (!cleared || _authAttemptSuperseded(attemptRevision)) return;
          return;
        }

        // Fast path: trust token format to avoid blocking startup on network
        final formatOk = _isValidTokenFormat(token);
        if (formatOk) {
          // The client gets the token the auth state keeps.
          final kept = _retainedSessionToken(token);
          _updateApiServiceToken(kept);
          final activated = await _activateCachedTokenSession(
            storage: storage,
            token: kept,
            reason: 'stored-token-fast-path',
            attemptRevision: attemptRevision,
            inheritedTransactionalRevision: inheritsTransactionalOwnership
                ? inheritedTransactionalRevision
                : null,
          );
          if (!activated || _authAttemptSuperseded(attemptRevision)) return;
          _validateStoredTokenInBackground(
            token: kept,
            inheritedTransactionalRevision: inheritsTransactionalOwnership
                ? inheritedTransactionalRevision
                : null,
          );
          return;
        } else {
          // Token format invalid; clear and require login
          DebugLogger.auth('Token format invalid, deleting token');
          clearInheritedTransactionalOwnership();
          // An expired session from a browser sign-in renews with the
          // identity provider's refresh token instead, without a browser:
          // on a cold start, and on a switch to the account.
          final browserSignIn = await _savedBrowserSignIn(storage);
          if (_authAttemptSuperseded(attemptRevision)) return;
          if (browserSignIn != null) {
            DebugLogger.auth(
              'Expired browser sign-in session - renewing in background',
            );
            _publishTokenlessAuthRejection(
              status: AuthStatus.loading,
              isLoading: true,
            );
            await storage.deleteAuthTokenIfMatches(token);
            if (_authAttemptSuperseded(attemptRevision)) return;
            unawaited(_bootstrapSilentLogin(browserSignIn));
            return;
          }
          _publishTokenlessAuthRejection(
            status: AuthStatus.unauthenticated,
            isLoading: false,
          );
          await storage.deleteAuthTokenIfMatches(token);
          if (_authAttemptSuperseded(attemptRevision)) return;
        }
      } else {
        // A strict missing-token result rejects any inherited live session.
        // Clear the shared client and in-memory user before the slower saved
        // credential lookup/cleanup path can yield.
        clearInheritedTransactionalOwnership();
        _publishTokenlessAuthRejection(
          status: AuthStatus.loading,
          isLoading: true,
        );
        // Snapshot saved credentials once through the strict Keychain path.
        // A transient failure must not be cached as absence, and the exact
        // snapshot is passed into bootstrap so it is not re-read/raced.
        final savedCredentials = await storage.getSavedCredentialsStrict();
        if (_authAttemptSuperseded(attemptRevision)) return;
        if (savedCredentials != null) {
          DebugLogger.auth(
            'No token but credentials exist - starting background silent login',
          );
          // Stay in the loading/revalidation state (router shows the splash)
          // while the saved-credential login is in flight, rather than
          // publishing `unauthenticated` — which `authNavigationStateProvider`
          // maps to `needsLogin`, briefly bouncing a cold-starting user to the
          // sign-in page before a valid silent login completes.
          _update(
            (current) => current.copyWith(
              status: AuthStatus.loading,
              isLoading: true,
              clearToken: true,
              clearError: true,
            ),
          );
          unawaited(_bootstrapSilentLogin(savedCredentials));
          return;
        }
        // No credentials - set to unauthenticated
        DebugLogger.auth('No token or credentials found');
        _update(
          (current) => current.copyWith(
            status: AuthStatus.unauthenticated,
            isLoading: false,
            clearToken: true,
            clearError: true,
          ),
        );
      }
    } catch (e) {
      if (_authAttemptSuperseded(attemptRevision)) return;
      if (!promoteInheritedTransactionalOwnershipIfSessionStillIntact()) {
        clearInheritedTransactionalOwnership();
      }
      _logAuthenticationFailure('auth-init-failed', e);
      _update(
        (current) => current.copyWith(
          status: AuthStatus.error,
          error: 'Failed to initialize authentication',
          isLoading: false,
        ),
      );
    }
  }

  Future<bool> _activateCachedTokenSession({
    required OptimizedStorageService storage,
    required String token,
    required String reason,
    required int attemptRevision,
    int? inheritedTransactionalRevision,
  }) async {
    var cachedUser = await _readCachedUserWithAvatar(storage);
    if (_authAttemptSuperseded(attemptRevision)) return false;
    final serverId = PreferencesStore.getString(PreferenceKeys.activeServerId);
    final marker = serverId == null || serverId.isEmpty
        ? null
        : ref.read(openWebUiAccountOwnerMarkerStoreProvider).read(serverId);
    final carriedOver =
        cachedUser != null &&
        openWebUiAccountOwnerMarkerCarriesOver(
          marker: marker,
          token: token,
          userId: cachedUser.id,
          ledger: ref.read(openWebUiValidatedIdentityLedgerProvider),
        );
    // A marker written for an older token of the same user still owns this
    // database when the server has accepted the new token as that user in
    // this process: a re-login after expiry, or a sign-in merged into an
    // existing account.
    final ownerResolution = carriedOver
        ? (retainCachedUser: true, ownerMismatch: false)
        : resolveOpenWebUiCachedAccountOwner(
            marker: marker,
            token: token,
            cachedUserId: cachedUser?.id,
          );
    ref
        .read(openWebUiCachedAccountOwnerMismatchProvider.notifier)
        .set(ownerResolution.ownerMismatch);
    if (!ownerResolution.retainCachedUser) {
      cachedUser = null;
      if (ownerResolution.ownerMismatch) {
        DebugLogger.warning(
          'cached-account-owner-mismatch',
          scope: 'auth/state',
          data: {'hasServer': serverId != null, 'hasMarker': marker != null},
        );
      } else {
        DebugLogger.log(
          'cached-account-user-awaiting-validation',
          scope: 'auth/state',
        );
      }
    }
    DebugLogger.auth(
      'cached-token-session-activated',
      scope: 'auth/state',
      data: {'reason': reason, 'hasUser': cachedUser != null},
    );
    if (cachedUser == null) {
      // No cached user to scope local data by. Publishing `authenticated` here
      // would make `isAuthenticatedProvider2` true while `currentUserProvider2`
      // stays null, so user-scoped reads (e.g. notes) cancel their watch and
      // render empty for the whole session. Hold the normal startup
      // loading/revalidation state instead; background validation recovers the
      // user when reachable (and falls back to proceeding when offline).
      _update(
        (current) => current.copyWith(
          status: AuthStatus.loading,
          token: token,
          isLoading: true,
          clearError: true,
        ),
      );
      return true;
    }
    if (_authAttemptSuperseded(attemptRevision)) return false;
    if (inheritedTransactionalRevision != null &&
        _lastTransactionalSessionRevision == inheritedTransactionalRevision) {
      _lastTransactionalSessionRevision = attemptRevision;
    }
    _update(
      (current) => current.copyWith(
        status: AuthStatus.authenticated,
        token: token,
        user: cachedUser,
        isLoading: false,
        clearError: true,
      ),
      cache: true,
    );
    return true;
  }

  /// Terminal resolution for the no-cached-user bootstrap when background
  /// validation cannot recover a scoped user (offline, server unreachable, or a
  /// transient validation error). We must NOT mark the session authenticated
  /// without a user — user-scoped reads (notes) would pass the auth gate then
  /// return empty — and we must NOT hang on the loading state set by
  /// [_activateCachedTokenSession]. Fall back to a re-login state instead (the
  /// stored token is kept so a later online attempt can reuse it). No-op once a
  /// user has been recovered or the token changed.
  void _failBootstrapWithoutCachedUser(String token) {
    final current = _current;
    if (!sameOpenWebUiSession(current.token, token)) return;
    if (!current.hasValidToken) return;
    if (current.user != null || current.status != AuthStatus.loading) return;
    DebugLogger.auth(
      'bootstrap-without-cached-user-needs-relogin',
      scope: 'auth/state',
    );
    _update(
      (current) => current.copyWith(
        status: AuthStatus.unauthenticated,
        isLoading: false,
        error: 'Sign in again to load your account',
      ),
    );
  }

  void _validateStoredTokenInBackground({
    required String token,
    int? inheritedTransactionalRevision,
  }) {
    final validationRevision = _authAttemptRevision;
    final validationSafetyEpoch = _sessionSafetyEpoch;

    bool stillOwnsValidation() {
      if (!ref.mounted ||
          _authAttemptRevision != validationRevision ||
          _sessionSafetyEpoch != validationSafetyEpoch) {
        return false;
      }
      return _current.hasValidToken &&
          sameOpenWebUiSession(_current.token, token);
    }

    void clearUnpromotedInheritedOwnership() {
      if (inheritedTransactionalRevision != null &&
          _lastTransactionalSessionRevision == inheritedTransactionalRevision) {
        _lastTransactionalSessionRevision = null;
      }
    }

    unawaited(
      Future<void>(() async {
        // Cold starts behind slow tunnels (for example Cloudflare) can keep
        // the API service or the first /auths request failing transiently for
        // several seconds. Retry for roughly seven seconds in total before
        // resolving the no-cached-user bootstrap to re-login, mirroring the
        // pre-hardening 10s API-readiness wait.
        const retryDelays = <Duration>[
          Duration.zero,
          Duration(milliseconds: 200),
          Duration(milliseconds: 500),
          Duration(seconds: 1),
          Duration(seconds: 2),
          Duration(seconds: 3),
        ];
        Object? lastTransientError;

        for (var attempt = 0; attempt < retryDelays.length; attempt++) {
          final delay = retryDelays[attempt];
          if (delay > Duration.zero) await Future<void>.delayed(delay);
          if (!stillOwnsValidation()) return;

          final api = ref.read(apiServiceProvider);
          if (api == null || !sameOpenWebUiSession(api.authToken, token)) {
            lastTransientError = StateError(
              'API service unavailable for the stored auth session',
            );
            continue;
          }

          final authSnapshot = api.captureAuthSnapshot();
          try {
            final user = await api.getCurrentUser(
              suppressAuthFailureNotification: true,
              authSnapshot: authSnapshot,
            );
            if (!stillOwnsValidation()) {
              DebugLogger.auth(
                'Background auth validation ignored stale token result',
              );
              return;
            }
            _recordValidatedIdentity(token, user);

            if (inheritedTransactionalRevision != null &&
                _lastTransactionalSessionRevision ==
                    inheritedTransactionalRevision) {
              _lastTransactionalSessionRevision = validationRevision;
            }

            _update(
              (current) => current.copyWith(
                status: AuthStatus.authenticated,
                user: user,
                isLoading: false,
                clearError: true,
              ),
              cache: true,
            );

            return;
          } catch (error) {
            if (!stillOwnsValidation()) return;
            if (isConfirmedAuthFailure(error)) {
              DebugLogger.auth('Stored token rejected during background check');
              clearUnpromotedInheritedOwnership();
              await onTokenInvalidated();
              return;
            }

            lastTransientError = error;
          }
        }

        if (!stillOwnsValidation()) return;
        if (lastTransientError != null) {
          _logAuthenticationFailure(
            'background-auth-validation-deferred',
            lastTransientError,
          );
        }
        // A transient (non-auth) failure must not strand the no-cached-user
        // bootstrap on the loading state forever; resolve it to re-login.
        if (_current.user == null) {
          clearUnpromotedInheritedOwnership();
        }
        _failBootstrapWithoutCachedUser(token);
      }),
    );
  }

  Future<User?> _readCachedUserWithAvatar(OptimizedStorageService storage) =>
      storage.getLocalUserWithAvatar();

  /// Perform login with JWT token.
  ///
  /// Note: API keys (sk-...) are not supported for streaming.
  ///
  /// [authType] specifies the source of the token for credential storage:
  /// - 'token': Manual JWT entry (default)
  /// - 'sso': Token obtained via SSO/OAuth flow
  Future<bool> loginWithApiKey(
    String apiKey, {
    bool rememberCredentials = false,
    String authType = 'token',
    ServerConfig? expectedServerConfig,
    bool showLoading = true,
    bool publishErrors = true,
  }) {
    return _loginWithApiKeyInternal(
      apiKey,
      rememberCredentials: rememberCredentials,
      authType: authType,
      expectedServerConfig: expectedServerConfig,
      showLoading: showLoading,
      publishErrors: publishErrors,
    );
  }

  /// Signs the active account in through the system browser, with [config],
  /// its server's browser sign-in settings: Conduit's own sign-in at the
  /// identity provider Open WebUI uses, whose access token Open WebUI's token
  /// exchange trades for a session. The identity provider's refresh token is
  /// kept for the account, to renew the session later without the browser.
  ///
  /// Nothing is published as loading while the browser is open. [canCommit]
  /// lets the caller withdraw meanwhile, as an account addition cancelled
  /// while the browser is open does.
  ///
  /// Returns true once signed in, and false when it stopped with nothing to
  /// say: the browser was closed, another account became the active one, or
  /// [canCommit] said no. Throws [OpenWebUiTwoStepRequired] when Open WebUI
  /// asks for a second step, which [finishTwoStepSignIn] completes, and
  /// [BrowserSignInException] for any other failure.
  Future<bool> loginWithBrowser({
    required BrowserSignInConfig config,
    bool Function()? canCommit,
  }) => _underWayAsBrowserSignIn(
    () => _loginWithBrowser(config: config, canCommit: canCommit),
  );

  /// [signIn], counted as a browser sign-in under way while it runs.
  Future<bool> _underWayAsBrowserSignIn(
    Future<bool> Function() signIn,
  ) async {
    _browserSignInsUnderWay++;
    try {
      return await signIn();
    } finally {
      _browserSignInsUnderWay--;
      _revokeAbandonedBrowserGrants();
    }
  }

  Future<bool> _loginWithBrowser({
    required BrowserSignInConfig config,
    bool Function()? canCommit,
  }) async {
    final attemptRevision = _beginAuthAttempt();
    _browserSignInAttempt = attemptRevision;
    _dropRetryableBrowserGrant();
    bool mayCommit() =>
        _cancelledBrowserSignInAttempt != attemptRevision &&
        _canCommitAuth(canCommit);
    bool stopped() => _authAttemptSuperseded(attemptRevision) || !mayCommit();
    try {
      await _awaitBrowserRevocations();
      if (stopped()) return false;
      await _ensureApiServiceAvailable();
      final api = ref.read(apiServiceProvider);
      if (api == null) {
        throw const BrowserSignInException(BrowserSignInFailure.network);
      }
      final accountId = api.serverConfig.id;
      final storage = ref.read(optimizedStorageServiceProvider);
      final target = await _browserSignInTarget(storage, accountId, config);
      if (target == null || stopped()) return false;
      // Settings the server doesn't have would issue a refresh token its
      // renewal refuses: the sign-in would hold, but never renew.
      if (!browserSignInConfigsMatch(config, target.config)) {
        throw const BrowserSignInException(BrowserSignInFailure.configMismatch);
      }

      final grant = await ref
          .read(browserSignInServiceProvider)
          .authorize(
            api: api,
            config: config,
            serverId: target.serverId,
            prompt: target.prompt,
            loginHint: target.loginHint,
            stopped: stopped,
          );
      if (grant == null) return false;
      var committed = false;
      try {
        committed =
            !stopped() &&
            await _commitBrowserGrant(
              accountId: accountId,
              grant: grant,
              grantedAt: DateTime.now(),
              attemptRevision: attemptRevision,
              canCommit: mayCommit,
            );
        return committed;
      } finally {
        if (!committed) _releaseBrowserGrant(grant);
      }
    } catch (error, stackTrace) {
      return _failBrowserSignIn(
        error,
        stackTrace,
        attemptRevision: attemptRevision,
        stopped: stopped(),
      );
    }
  }

  /// The browser sign-in attempt last begun, and the one Cancel called off.
  int? _browserSignInAttempt;
  int? _cancelledBrowserSignInAttempt;

  /// Calls off the browser sign-in in progress, quietly: the browser closes
  /// if it is open and does not open if it has yet to, and nothing the
  /// attempt brings back commits. [loginWithBrowser] then returns false.
  Future<void> cancelBrowserSignIn() {
    _cancelledBrowserSignInAttempt = _browserSignInAttempt;
    return ref.read(browserSignInServiceProvider).cancel();
  }

  /// Trades the access token of the browser sign-in that Open WebUI just
  /// refused for want of a user ([BrowserSignInFailure.userNotFound]) again,
  /// once the user has signed in on the web, without the browser.
  ///
  /// Returns false, with nothing done, when there is nothing to retry: the
  /// refusal was not the active account's last sign-in, or its access token
  /// is too old by now. A sign-in through the browser again does it then.
  /// Otherwise as [loginWithBrowser].
  Future<bool> retryBrowserExchange({bool Function()? canCommit}) =>
      _underWayAsBrowserSignIn(
        () => _retryBrowserExchange(canCommit: canCommit),
      );

  Future<bool> _retryBrowserExchange({bool Function()? canCommit}) async {
    final retry = _takeRetryableBrowserGrant();
    if (retry == null) return false;
    if (DateTime.now().difference(retry.at) > _browserGrantRetryWindow) {
      _releaseBrowserGrant(retry.grant);
      return false;
    }
    final attemptRevision = _beginAuthAttempt();
    _browserSignInAttempt = attemptRevision;
    bool mayCommit() =>
        _cancelledBrowserSignInAttempt != attemptRevision &&
        _canCommitAuth(canCommit);
    bool stopped() => _authAttemptSuperseded(attemptRevision) || !mayCommit();
    try {
      var committed = false;
      try {
        return committed = await _commitBrowserGrant(
          accountId: retry.accountId,
          grant: retry.grant,
          grantedAt: retry.at,
          attemptRevision: attemptRevision,
          canCommit: mayCommit,
        );
      } finally {
        if (!committed) _releaseBrowserGrant(retry.grant);
      }
    } catch (error, stackTrace) {
      return _failBrowserSignIn(
        error,
        stackTrace,
        attemptRevision: attemptRevision,
        stopped: stopped(),
      );
    }
  }

  /// The config of the server [account] is on, as it is now, for setting
  /// up browser sign-in from the server's settings. Null when it can't be
  /// read.
  Future<BackendConfig?> backendConfigOf(ServerConfig account) async {
    final api = ref.read(savedCredentialAuthApiFactoryProvider)(
      serverConfig: account,
      workerManager: ref.read(workerManagerProvider),
    );
    try {
      return await api.verifyAndGetConfig();
    } finally {
      api.dispose();
    }
  }

  /// Checks [config] against the active account's server, for the Test
  /// button of the browser sign-in settings. Signs nobody in.
  ///
  /// [server], when given and not the active account, is checked through a
  /// client of its own instead: a server being added is not saved, nor made
  /// the active account, until its first sign-in.
  Future<BrowserSignInDiagnosis> diagnoseBrowserSignIn(
    BrowserSignInConfig config, {
    ServerConfig? server,
  }) async {
    final service = ref.read(browserSignInServiceProvider);
    if (server != null &&
        ref.read(apiServiceProvider)?.serverConfig.id != server.id) {
      final api = ref.read(savedCredentialAuthApiFactoryProvider)(
        serverConfig: server,
        workerManager: ref.read(workerManagerProvider),
      );
      try {
        return await service.diagnose(api: api, config: config);
      } finally {
        api.dispose();
      }
    }
    await _ensureApiServiceAvailable();
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      return const BrowserSignInDiagnosis(
        discoveryFailure: BrowserSignInFailure.network,
        exchangeFailure: BrowserSignInFailure.network,
      );
    }
    return service.diagnose(api: api, config: config);
  }

  /// Saves [config] as the browser sign-in settings of [accountId]'s server,
  /// shared by every account on it, or removes them when [config] is null.
  /// A change ends the browser sign-in sessions of the server's accounts,
  /// and their refresh tokens are revoked.
  Future<void> saveBrowserSignInConfig({
    required String accountId,
    BrowserSignInConfig? config,
  }) async {
    final storage = ref.read(optimizedStorageServiceProvider);
    final registry = await storage.getOpenWebUiRegistryStrict();
    final account = registry.account(accountId);
    if (account == null) {
      throw StateError('That account is no longer saved.');
    }
    final routes = await _accountRoutes(storage);
    // A renewal saving a rotated refresh token meanwhile would keep it
    // from the sessions ended here, and from their revocation.
    final release = await _holdBrowserRenewals([
      for (final onServer in registry.accountsOn(account.serverId))
        onServer.id,
    ]);
    final List<StoredBrowserSignInSession> ended;
    try {
      ended = await storage.setServerBrowserSignIn(account.serverId, config);
    } finally {
      release();
    }
    if (!ref.mounted) return;
    ref.invalidate(serverConfigsProvider);
    if (ended.isNotEmpty) {
      unawaited(
        _revokeBrowserSessions([
          for (final entry in ended)
            (session: entry.session, route: routes[entry.accountId]),
        ]),
      );
    }
  }

  /// Renews the active account's session ahead of its expiry, on app resume,
  /// when it came from a browser sign-in and expires within ten minutes or
  /// its last tenth ([browserSessionNeedsRenewal]).
  ///
  /// Runs in the background and publishes nothing until it has a new
  /// session. A failure changes nothing: the session is good for now, and a
  /// request it fails on renews it then. A session that already expired is
  /// not good for now, so it is renewed as one the server refused.
  Future<void> renewBrowserSessionIfExpiring() async {
    final current = _current;
    final token = current.token;
    if (!current.isAuthenticated ||
        token == null ||
        !browserSessionNeedsRenewal(token)) {
      return;
    }
    // Only a browser sign-in with its session renews here. Any other sign-in
    // is left for the server to judge: the device clock is no refusal. A
    // sign-in begun while that is read owns what comes next.
    final revision = _authAttemptRevision;
    if (!await _canRenewBrowserSignIn() ||
        !ref.mounted ||
        _current.token != token ||
        _authAttemptRevision != revision) {
      return;
    }
    try {
      await _renewBrowserSessionInBackground(
        token,
        rejected: browserSessionExpired(token),
      );
    } catch (error) {
      _logAuthenticationFailure('browser-session-early-renewal-failed', error);
    }
  }

  /// Who a browser sign-in for [accountId] signs in as: the registry server
  /// it is on and that server's browser sign-in settings, and what to ask the
  /// identity provider so the right identity comes back. Null when
  /// [accountId] is no longer the active account.
  ///
  /// A server with other accounts on it forces the choice of account
  /// (`select_account` for Google and Microsoft, `login` for others), so
  /// the browser's own session does not sign the new account in as one of
  /// them. An account already proved to be a user is hinted with its email.
  /// Google is asked for consent each time, the only way it issues a refresh
  /// token again.
  Future<
    ({
      String serverId,
      BrowserSignInConfig? config,
      String? prompt,
      String? loginHint,
    })?
  >
  _browserSignInTarget(
    OptimizedStorageService storage,
    String accountId,
    BrowserSignInConfig config,
  ) async {
    if (await storage.getEffectiveActiveServerId() != accountId) return null;
    final registry = await storage.getOpenWebUiRegistryStrict();
    final account = registry.account(accountId);
    if (account == null) return null;
    final forceChoice = registry
        .accountsOn(account.serverId)
        .any((other) => other.id != accountId);
    final prompt = switch (config.provider.toLowerCase()) {
      'google' => forceChoice ? 'select_account consent' : 'consent',
      'microsoft' => forceChoice ? 'select_account' : null,
      _ => forceChoice ? 'login' : null,
    };
    final loginHint = account.userId == null
        ? null
        : ref.read(openWebUiAccountSummariesProvider)[accountId]?.email;
    return (
      serverId: account.serverId,
      config: registry.server(account.serverId)?.browserSignIn,
      prompt: prompt,
      loginHint: loginHint,
    );
  }

  /// Steps 6 to 8 of a browser sign-in. The browser coming back is an app
  /// resume, which can move the account to another address, so [grant] is
  /// traded at the account's client on the address in use now, and only
  /// while [accountId] is still the active account.
  ///
  /// A move or a client rebuilt meanwhile is waited for, not taken for
  /// another account. A commit that loses only to the account moving to
  /// another address is tried once more there, with the same grant.
  Future<bool> _commitBrowserGrant({
    required String accountId,
    required BrowserSignInGrant grant,
    required DateTime grantedAt,
    required int attemptRevision,
    bool Function()? canCommit,
  }) async {
    bool stopped() =>
        _authAttemptSuperseded(attemptRevision) || !_canCommitAuth(canCommit);
    final storage = ref.read(optimizedStorageServiceProvider);
    for (var attempt = 1; ; attempt++) {
      await _ensureApiServiceAvailable();
      if (stopped()) return false;
      final api = ref.read(apiServiceProvider);
      if (api == null ||
          api.serverConfig.id != accountId ||
          await storage.getEffectiveActiveServerId() != accountId) {
        DebugLogger.auth('Browser sign-in stopped: the account changed');
        return false;
      }
      if (stopped()) return false;
      if (await _exchangeBrowserGrant(
        api: api,
        storage: storage,
        accountId: accountId,
        grant: grant,
        grantedAt: grantedAt,
        attemptRevision: attemptRevision,
        canCommit: canCommit,
      )) {
        return true;
      }
      if (stopped()) return false;
      if (attempt >= 2) {
        // The account's server changed under the sign-in again: it can be
        // tried once more on the server as it is now.
        throw const BrowserSignInException(BrowserSignInFailure.failed);
      }
      DebugLogger.auth('Browser sign-in moved with its account; trying again');
    }
  }

  /// Trades [grant] at [api] and commits the session it gets, as of the
  /// ownership taken now. Returns false when the commit lost to a change of
  /// the account's server or address, or the sign-in [stopped] meanwhile.
  Future<bool> _exchangeBrowserGrant({
    required ApiService api,
    required OptimizedStorageService storage,
    required String accountId,
    required BrowserSignInGrant grant,
    required DateTime grantedAt,
    required int attemptRevision,
    bool Function()? canCommit,
  }) async {
    bool stopped() =>
        _authAttemptSuperseded(attemptRevision) || !_canCommitAuth(canCommit);
    // None once the account moved to another address since [api] was read:
    // nothing is exchanged yet, so the grant is tried there.
    final ownership = await storage.captureServerSessionOwnership(
      validatedConfig: api.serverConfig,
      requireActive: true,
    );
    if (ownership == null || stopped()) return false;

    final BrowserSignInAnswer answer;
    try {
      answer = await ref
          .read(browserSignInServiceProvider)
          .exchange(
            api: api,
            provider: grant.provider,
            accessToken: grant.accessToken,
          );
    } on BrowserSignInException catch (error) {
      if (error.failure == BrowserSignInFailure.userNotFound && !stopped()) {
        _keepRetryableBrowserGrant(
          accountId: accountId,
          grant: grant,
          at: grantedAt,
        );
      }
      rethrow;
    }
    if (stopped()) return false;

    final String token;
    switch (answer) {
      case BrowserSignInSecondStep(:final challenge):
        _pendingTwoStep = _PendingTwoStepSignIn.browser(
          serverId: ownership.serverConfig.id,
          grant: grant,
        );
        throw OpenWebUiTwoStepRequired(challenge);
      case BrowserSignInSessionToken(token: final issued):
        token = issued;
    }
    if (!_isValidTokenFormat(token)) {
      throw const BrowserSignInException(BrowserSignInFailure.failed);
    }
    _acceptFreshlyIssuedServerToken(token, source: 'browser');
    final user = await _validateIssuedToken(api, token);
    if (stopped()) return false;

    final session = grant.session(owuiUserId: user.id);
    final committed = await _commitValidatedExistingServerSession(
      storage: storage,
      ownership: ownership,
      token: token,
      user: user,
      attemptRevision: attemptRevision,
      canCommit: canCommit,
      rememberedCredentials: {
        'serverId': ownership.serverConfig.id,
        'username': 'jwt_user',
        'password': token,
        'authType': session == null ? AuthTypes.sso : AuthTypes.ssoBrowser,
      },
      browserSession: session == null
          ? BrowserSessionCommit.delete
          : BrowserSessionCommit.replace(session),
    );
    if (!committed) return false;
    DebugLogger.auth(
      session == null
          ? 'Browser sign-in successful without a refresh token'
          : 'Browser sign-in successful',
    );
    return true;
  }

  /// Settles a browser sign-in that threw [error]: a second step is shown as
  /// a password sign-in's is, one withdrawn meanwhile ends quietly, and
  /// anything else is rethrown as a [BrowserSignInException].
  Future<bool> _failBrowserSignIn(
    Object error,
    StackTrace stackTrace, {
    required int attemptRevision,
    required bool stopped,
  }) async {
    if (error is OpenWebUiTwoStepRequired) {
      if (!stopped) {
        _settleAtTwoStep();
        Error.throwWithStackTrace(error, stackTrace);
      }
      if (!_authAttemptSuperseded(attemptRevision)) _dropPendingTwoStep();
      return false;
    }
    final failure = switch (error) {
      BrowserSignInException(:final failure) => failure,
      DioException() => browserSignInFailureForExchange(error),
      _ => BrowserSignInFailure.failed,
    };
    _logAuthenticationFailure(
      'browser-sign-in-failed',
      error,
      stackTrace: stackTrace,
    );
    if (_authAttemptSuperseded(attemptRevision)) {
      _resolveAbortedAuthAttempt(attemptRevision);
    } else {
      _restoreApiServiceTokenToCurrent();
    }
    if (stopped || failure.isSilent) return false;
    Error.throwWithStackTrace(BrowserSignInException(failure), stackTrace);
  }

  /// Makes [accountId] the active Open WebUI account.
  ///
  /// The account being left keeps its session in the vault and [accountId]
  /// takes up its own, validated exactly as a cold start would validate it, so
  /// a token the server revoked meanwhile lands in `tokenExpired` (and a
  /// silent re-login, when a sign-in is saved) rather than in a session that
  /// fails on its first request.
  ///
  /// Auth goes tokenless *before* the active id moves, so no API client is
  /// ever built for the new account's server with the old account's bearer.
  /// The storage barrier is told first, so the next account's database is
  /// judged against its own owner marker instead of being purged as an
  /// unannounced server change.
  ///
  /// Returns whether the new account is signed in. False means it needs a
  /// sign-in, the ordinary case for an account that was signed out of.
  Future<bool> switchToAccount(String accountId) async {
    final storage = ref.read(optimizedStorageServiceProvider);
    // Taken before anything is awaited: a sign-in started meanwhile owns
    // what comes next.
    final revision = _authAttemptRevision;
    final previousActiveId = await storage.getEffectiveActiveServerId();
    if (previousActiveId == accountId) {
      // Signed out, it may still have its session in the vault, left there
      // by a switch that failed part-way. Storage takes it up when asked to
      // switch to the account it is on; left there, the next switch away
      // would drop it.
      if (!_current.isAuthenticated) {
        if (!ref.mounted || _authAttemptRevision != revision) {
          return _current.isAuthenticated;
        }
        if (await storage.switchActiveServer(
          fromServerId: accountId,
          toServerId: accountId,
        )) {
          if (!ref.mounted || _authAttemptRevision != revision) {
            return _current.isAuthenticated;
          }
          _invalidateServerProviders();
          await refresh();
          return _current.isAuthenticated;
        }
      }
      // Already active -- which a single stored config is, by the storage
      // layer's own fallback, before anything has explicitly selected it. So
      // this branch is the *first* connect after the first add, not just a
      // redundant re-select, and returning without republishing would leave
      // the providers holding whatever they cached when no server existed.
      ref.invalidate(serverConfigsProvider);
      ref.invalidate(activeServerProvider);
      ref.invalidate(apiServiceProvider);
      return _current.isAuthenticated;
    }

    final attemptRevision = _enterAccountBoundary();
    final bool hasSession;
    try {
      hasSession = await storage.switchActiveServer(
        fromServerId: previousActiveId,
        toServerId: accountId,
      );
    } catch (error, stackTrace) {
      _logAuthenticationFailure(
        'account-switch-failed',
        error,
        stackTrace: stackTrace,
      );
      // Settle on whatever reached storage rather than staying in loading.
      _invalidateServerProviders();
      if (!_authAttemptSuperseded(attemptRevision)) await refresh();
      Error.throwWithStackTrace(error, stackTrace);
    }
    if (_authAttemptSuperseded(attemptRevision)) return false;
    return _settleAtAccountBoundary(
      attemptRevision: attemptRevision,
      hasSession: hasSession,
    );
  }

  /// Parks Open WebUI so another account backend can own the Chats tab.
  ///
  /// The active account's session goes into its vault and no account is left
  /// active, but nothing is signed out of or forgotten: [switchToAccount]
  /// later takes the account back up, signed in, with its database as it
  /// was. Like a switch, the storage barrier is told before the active id
  /// moves, so the account's database closes instead of being purged as an
  /// unannounced server change; then it is closed for real, since no Open
  /// WebUI account will open another while parked.
  Future<void> parkActiveAccount() async {
    final storage = ref.read(optimizedStorageServiceProvider);
    final previousActiveId = await storage.getEffectiveActiveServerId();
    final attemptRevision = _enterAccountBoundary();
    try {
      await storage.parkActiveServer(fromServerId: previousActiveId);
    } catch (error, stackTrace) {
      _logAuthenticationFailure(
        'account-park-failed',
        error,
        stackTrace: stackTrace,
      );
      // Settle on whatever reached storage rather than staying in loading.
      _invalidateServerProviders();
      if (!_authAttemptSuperseded(attemptRevision)) await refresh();
      Error.throwWithStackTrace(error, stackTrace);
    }
    if (_authAttemptSuperseded(attemptRevision)) return;
    await _settleAtAccountBoundary(
      attemptRevision: attemptRevision,
      hasSession: false,
    );
    // A command, not a dependency: through the container, as the storage
    // barrier is.
    await ref.container.read(databaseManagerProvider).closeActive();
  }

  /// Signs out of [accountId] and forgets it on this device.
  ///
  /// The server is asked to end the session first (best effort: a server
  /// that cannot be reached does not keep the account on this device). Then
  /// its tokens, saved sign-in and record go, and finally its local data.
  /// Every other account, Hermes and Direct are left alone. When it is the
  /// active account, [thenActivate] -- another saved account -- takes over;
  /// without one no Open WebUI account is left active.
  ///
  /// Returns whether an account is signed in afterwards.
  Future<bool> signOutAccount(String accountId, {String? thenActivate}) async {
    _activeLogoutOperations++;
    // Released once the account is removed, and before anything settles on
    // the account in use next.
    void Function() releaseRenewals = () {};
    try {
      final storage = ref.read(optimizedStorageServiceProvider);
      // Before anything is removed: once the account is gone, only this
      // record leads a later start back to data its purge fails to delete.
      // One that cannot be written stops the sign-out here, with the account
      // still there to sign out of again.
      await _accountStorageIsolation.recordAccountPurge(accountId);
      Future<bool> isActive() async {
        String? activeId;
        try {
          activeId = await storage.getEffectiveActiveServerId();
        } catch (error, stackTrace) {
          // Unread, it is judged by the account the app has in use.
          _logAuthenticationFailure(
            'active-account-read-failed',
            error,
            stackTrace: stackTrace,
          );
        }
        return activeId == accountId ||
            (activeId == null &&
                ref.read(activeServerProvider).asData?.value?.id == accountId);
      }

      if (_retryableBrowserGrant?.accountId == accountId) {
        _dropRetryableBrowserGrant();
      }
      // Read before storage deletes it with the account, and revoked once
      // the account is gone. No renewal runs between: one would rotate the
      // refresh token after this read, leaving the new one unrevoked.
      releaseRenewals = await _holdBrowserRenewals([accountId]);
      final browserSession = await _browserSessionForRevocation(
        storage,
        accountId,
      );

      final bool signedIn;
      var revoked = false;
      if (await isActive()) {
        final api = ref.read(apiServiceProvider);
        final token = api?.authToken;
        final snapshot = api?.captureAuthSnapshot();
        _rememberRemotelyRevokedToken(token);
        if (api != null) {
          try {
            await api.logout(authSnapshot: snapshot);
            revoked = true;
          } catch (error) {
            _logAuthenticationFailure('server-logout-failed', error);
          }
        }
      }

      // A switch can finish while the server is asked. The account is then
      // no longer the active one, and leaving it must not touch the one that
      // is: no boundary, no tokenless state for the account now in use.
      var removedInactive = false;
      if (!await isActive()) {
        if (!revoked) await _revokeVaultedSession(storage, accountId);
        // The reverse too: a switch to it can land while its vaulted session
        // is ended on the server. Storage then declines, and it is removed
        // below as the active account, behind a boundary, so auth does not
        // go on holding the token of an account that is gone.
        removedInactive = await storage.removeInactiveAccount(accountId);
      }
      if (removedInactive) {
        releaseRenewals();
        ref.invalidate(serverConfigsProvider);
        signedIn = _current.isAuthenticated;
      } else {
        final attemptRevision = _enterAccountBoundary();
        final bool hasSession;
        try {
          hasSession = await storage.removeAccount(
            accountId,
            thenActivate: thenActivate,
          );
        } catch (error, stackTrace) {
          releaseRenewals();
          _logAuthenticationFailure(
            'account-sign-out-failed',
            error,
            stackTrace: stackTrace,
          );
          // Settle on whatever reached storage rather than staying in loading.
          _invalidateServerProviders();
          if (!_authAttemptSuperseded(attemptRevision)) await refresh();
          Error.throwWithStackTrace(error, stackTrace);
        }
        releaseRenewals();
        // Storage decides "active" again under its own lock. If a switch got
        // in first, it removed an inactive account and left the live session
        // alone; settle on that session rather than publishing it signed out.
        final next = thenActivate != accountId ? thenActivate : null;
        final removedActive = await storage.getActiveServerId() == next;
        signedIn = _authAttemptSuperseded(attemptRevision)
            ? _current.isAuthenticated
            : await _settleAtAccountBoundary(
                attemptRevision: attemptRevision,
                hasSession: hasSession || !removedActive,
              );
      }

      if (browserSession != null) {
        unawaited(_revokeBrowserSessions([browserSession]));
      }
      await _purgeRemovedAccount(accountId);
      return signedIn;
    } finally {
      releaseRenewals();
      _activeLogoutOperations--;
    }
  }

  /// Leaves [accountId], the active account, whose sign-in was never
  /// finished, for [thenActivate], and forgets it on this device.
  ///
  /// It never signed in, so there is no session to end on its server. Storage
  /// checks that, under the lock a sign-in commits under, as it removes the
  /// account: one that is no longer active, or that a sign-in has reached
  /// meanwhile, is refused and keeps its session and its data.
  ///
  /// Returns whether it was left.
  Future<bool> abandonPendingAccount(
    String accountId, {
    required String thenActivate,
  }) async {
    final storage = ref.read(optimizedStorageServiceProvider);
    // As for a sign-out, recorded before the account goes; when it cannot
    // be, the account stays.
    await _accountStorageIsolation.recordAccountPurge(accountId);
    final attemptRevision = _enterAccountBoundary();
    final bool? hasSession;
    try {
      hasSession = await storage.removePendingAccount(
        accountId,
        thenActivate: thenActivate,
      );
    } catch (error, stackTrace) {
      _logAuthenticationFailure(
        'pending-account-abandon-failed',
        error,
        stackTrace: stackTrace,
      );
      // Settle on whatever reached storage rather than staying in loading.
      _invalidateServerProviders();
      if (!_authAttemptSuperseded(attemptRevision)) await refresh();
      Error.throwWithStackTrace(error, stackTrace);
    }
    if (hasSession == null) {
      // Refused: settle back on the account, and whatever session it has.
      _invalidateServerProviders();
      if (!_authAttemptSuperseded(attemptRevision)) await refresh();
      return false;
    }
    if (!_authAttemptSuperseded(attemptRevision)) {
      await _settleAtAccountBoundary(
        attemptRevision: attemptRevision,
        hasSession: hasSession,
      );
    }
    await _purgeRemovedAccount(accountId);
    return true;
  }

  /// Folds the account just signed in to into [targetAccountId], the
  /// existing account of the same user on the same server.
  ///
  /// Adding an account and signing in as someone who already has one here
  /// should land in that account, with its offline history and queued sends,
  /// not in a duplicate. The live session stays live; only the account it
  /// belongs to changes, and the session is re-validated against the target's
  /// owner marker, which the server's fresh acceptance of the token lets
  /// carry over without deleting the target's data.
  ///
  /// Does nothing, returning false, unless [expectedSourceAccountId] is still
  /// the active account: a switch since the sign-in must not hand some other
  /// account's session to the target.
  Future<bool> mergeActiveAccountInto(
    String targetAccountId, {
    required String expectedSourceAccountId,
    String? expectedToken,
  }) async {
    // Taken before anything is awaited: a sign-in started meanwhile owns
    // what comes next, and the boundary below would cancel it.
    final revision = _authAttemptRevision;
    final storage = ref.read(optimizedStorageServiceProvider);
    final sourceAccountId = await storage.getActiveServerId();
    if (sourceAccountId == null ||
        sourceAccountId != expectedSourceAccountId ||
        sourceAccountId == targetAccountId ||
        !ref.mounted ||
        _authAttemptRevision != revision) {
      return false;
    }
    // As for a sign-out, recorded before the source goes. Unrecorded, the
    // merge does not happen, and the source stays an account of its own.
    try {
      await _accountStorageIsolation.recordAccountPurge(sourceAccountId);
    } catch (error, stackTrace) {
      _logAuthenticationFailure(
        'account-merge-purge-record-failed',
        error,
        stackTrace: stackTrace,
      );
      return false;
    }
    if (!ref.mounted || _authAttemptRevision != revision) return false;

    // A renewal of the source has spent its refresh token by the time it
    // saves the rotated one: the session moves only once that is saved, and
    // no renewal starts until it has moved, or the target would get a spent
    // one.
    final releaseRenewals = await _holdBrowserRenewals([sourceAccountId]);
    try {
      if (!ref.mounted || _authAttemptRevision != revision) return false;
      final attemptRevision = _enterAccountBoundary();
      final bool merged;
      try {
        merged = await storage.mergeActiveAccountInto(
          targetAccountId,
          expectedSourceAccountId: expectedSourceAccountId,
          expectedToken: expectedToken,
        );
      } finally {
        releaseRenewals();
        _invalidateServerProviders();
        if (!_authAttemptSuperseded(attemptRevision)) await refresh();
      }
      // Storage declines when something changed since the check above -- a
      // switch, or the target signed out of. The source then still exists,
      // and may be the active account; its data stays.
      if (!merged) return false;
      await _purgeRemovedAccount(sourceAccountId);
      return true;
    } finally {
      releaseRenewals();
    }
  }

  /// Deletes the local data of [accountId], which storage has just removed.
  ///
  /// The removal has happened by now, so a purge that fails does not turn
  /// it into an error: its record, written before the removal, has the next
  /// start finish it.
  Future<void> _purgeRemovedAccount(String accountId) async {
    try {
      await _accountStorageIsolation.purgeAccount(accountId);
    } catch (error, stackTrace) {
      _logAuthenticationFailure(
        'account-data-purge-failed',
        error,
        stackTrace: stackTrace,
      );
    }
    ref.read(openWebUiAccountSummariesProvider.notifier).reload();
  }

  /// Starts an account boundary: auth tokenless and loading, the storage
  /// barrier told, before anything durable changes.
  int _enterAccountBoundary() {
    final attemptRevision = _beginAuthAttempt();
    _lastTransactionalSessionRevision = null;
    _cacheManager.clearAuthCache();
    _publishTokenlessAuthRejection(status: AuthStatus.loading, isLoading: true);
    _accountStorageIsolation.beginAccountSwitch();
    return attemptRevision;
  }

  /// The storage barrier for account changes. It follows this notifier, so
  /// Riverpod refuses a read from this notifier's ref as a dependency cycle;
  /// these are one-off commands, not dependencies, so they go through the
  /// container.
  OpenWebUiAccountStorageIsolation get _accountStorageIsolation =>
      ref.container.read(openWebUiAccountStorageIsolationProvider.notifier);

  /// Ends an account boundary: restores the new active account's session, or
  /// settles signed out when it has none.
  Future<bool> _settleAtAccountBoundary({
    required int attemptRevision,
    required bool hasSession,
  }) async {
    _invalidateServerProviders();
    if (!hasSession) {
      const signedOut = AuthState(
        status: AuthStatus.unauthenticated,
        isLoading: false,
      );
      _lastSettledState = signedOut;
      _set(signedOut);
      _updateApiServiceToken(null);
      return false;
    }
    await refresh();
    return _current.isAuthenticated;
  }

  void _invalidateServerProviders() {
    if (!ref.mounted) return;
    ref.invalidate(serverConfigsProvider);
    ref.invalidate(activeServerProvider);
    ref.invalidate(apiServiceProvider);
  }

  void _rememberRemotelyRevokedToken(String? token) {
    if (token == null || token.isEmpty) return;
    _recentlyRevokedTokens
      ..remove(token)
      ..add(token);
    if (_recentlyRevokedTokens.length > 8) _recentlyRevokedTokens.removeAt(0);
  }

  /// The sessions vaulted for accounts other than the active one, so signing
  /// out of all accounts can end them on the server once the local wipe has
  /// committed (after it, the vault is gone).
  Future<List<({ServerConfig config, String token})>>
  inactiveAccountSessions() async {
    final sessions = <({ServerConfig config, String token})>[];
    try {
      final storage = ref.read(optimizedStorageServiceProvider);
      final activeId = await storage.getActiveServerId();
      for (final session in await storage.vaultedSessions()) {
        if (session.config.id != activeId) sessions.add(session);
      }
    } catch (error) {
      _logAuthenticationFailure('vaulted-sessions-read-failed', error);
    }
    return sessions;
  }

  /// Asks the server to end each of [sessions]. Best effort.
  Future<void> revokeSessions(
    List<({ServerConfig config, String token})> sessions,
  ) => Future.wait([
    for (final session in sessions)
      _revokeSession(config: session.config, token: session.token),
  ]);

  /// Every account's browser sign-in session, with the address its account
  /// is reached through, so signing out of all accounts can revoke their
  /// refresh tokens once the local wipe has committed (after it, they are
  /// gone). Empty when they cannot be read.
  ///
  /// With [holdRenewalsUntil], no renewal runs from before the read until
  /// it completes, so none rotates a refresh token after the read and
  /// before the wipe, leaving the new one unrevoked.
  Future<List<BrowserSessionRevocation>> browserSignInSessionsForRevocation({
    Future<void>? holdRenewalsUntil,
  }) async {
    try {
      final storage = ref.read(optimizedStorageServiceProvider);
      if (holdRenewalsUntil != null) {
        final accounts = (await storage.getOpenWebUiRegistryStrict()).accounts;
        final release = await _holdBrowserRenewals([
          for (final account in accounts) account.id,
        ]);
        holdRenewalsUntil.whenComplete(release).ignore();
      }
      final stored = await storage.browserSignInSessionsForRevocation();
      if (stored.isEmpty) return const <BrowserSessionRevocation>[];
      final routes = await _accountRoutes(storage);
      return [
        for (final entry in stored)
          (session: entry.session, route: routes[entry.accountId]),
      ];
    } catch (error) {
      _logAuthenticationFailure('browser-sessions-read-failed', error);
      return const <BrowserSessionRevocation>[];
    }
  }

  /// Asks each session's identity provider to revoke its refresh token.
  /// Best effort; never throws.
  Future<void> revokeBrowserSignInSessions(
    List<BrowserSessionRevocation> sessions,
  ) => _revokeBrowserSessions(sessions);

  /// Revokes [sessions] once nothing stored shares their grants
  /// ([BrowserSignInService.revokeEnded]): every revocation goes through
  /// here. Ones asked for while a browser sign-in is under way, or that may
  /// share a grant a retry or second step holds, wait until neither is so,
  /// as [_revokeAbandonedBrowserGrants] explains. False when [stillWanted]
  /// called them off; [stillWanted]'s caller waits on its own.
  Future<bool> _revokeBrowserSessions(
    List<BrowserSessionRevocation> sessions, {
    bool Function()? stillWanted,
  }) async {
    if (sessions.isEmpty || !ref.mounted) return true;
    bool heldBack() =>
        _browserSignInsUnderWay > 0 ||
        sessions.any(
          (revocation) =>
              _mayShareHeldBrowserGrantOfSession(revocation.session),
        );
    if (stillWanted == null && heldBack()) {
      _deferredBrowserRevocations.addAll(sessions);
      return true;
    }
    if (_browserSignInsUnderWay > 0) return false;
    final BrowserSignInService service;
    final OptimizedStorageService storage;
    try {
      service = ref.read(browserSignInServiceProvider);
      storage = ref.read(optimizedStorageServiceProvider);
    } catch (error) {
      _logAuthenticationFailure('browser-session-revoke-failed', error);
      return true;
    }
    final revoking = service.revokeEnded(
      sessions,
      storage: storage,
      stillWanted: stillWanted == null
          ? () => !heldBack()
          : () => _browserSignInsUnderWay == 0 && stillWanted(),
    );
    _browserRevocations.add(revoking);
    final bool revoked;
    try {
      revoked = await revoking;
    } finally {
      _browserRevocations.remove(revoking);
    }
    if (revoked || stillWanted != null) return revoked;
    // Held back while what is stored was read.
    _deferredBrowserRevocations.addAll(sessions);
    _sendDeferredBrowserRevocations();
    return true;
  }

  /// Sends the revocations [_revokeBrowserSessions] held back once no
  /// browser sign-in is under way, but for those that may share a grant a
  /// retry or second step still holds.
  void _sendDeferredBrowserRevocations() {
    if (_browserSignInsUnderWay > 0 ||
        _deferredBrowserRevocations.isEmpty ||
        !ref.mounted) {
      return;
    }
    final going = <BrowserSessionRevocation>[];
    final waiting = <BrowserSessionRevocation>[];
    for (final revocation in _deferredBrowserRevocations) {
      (_mayShareHeldBrowserGrantOfSession(revocation.session)
              ? waiting
              : going)
          .add(revocation);
    }
    if (going.isEmpty) return;
    _deferredBrowserRevocations
      ..clear()
      ..addAll(waiting);
    unawaited(_revokeBrowserSessions(going));
  }

  /// Holds renewals of [accountIds] ([BrowserSignInService.holdRenewalsOf]),
  /// for an operation that reads their sessions to move or end them. A
  /// manager whose service cannot be read holds nothing.
  Future<void Function()> _holdBrowserRenewals(Iterable<String> accountIds) {
    try {
      return ref.read(browserSignInServiceProvider).holdRenewalsOf(accountIds);
    } catch (error) {
      _logAuthenticationFailure('browser-renewal-hold-failed', error);
      return Future.value(() {});
    }
  }

  /// [accountId]'s browser sign-in session, for a sign-out to revoke; null
  /// when it has none or it cannot be read.
  Future<BrowserSessionRevocation?> _browserSessionForRevocation(
    OptimizedStorageService storage,
    String accountId,
  ) async {
    try {
      final session = await storage.browserSignInSessionFor(accountId);
      if (session == null) return null;
      final routes = await _accountRoutes(storage);
      return (session: session, route: routes[accountId]);
    } catch (error) {
      _logAuthenticationFailure('browser-session-read-failed', error);
      return null;
    }
  }

  /// The address each saved account is reached through now, by account id.
  Future<Map<String, ServerConfig>> _accountRoutes(
    OptimizedStorageService storage,
  ) async {
    try {
      return {
        for (final config in await storage.getServerConfigs())
          config.id: config,
      };
    } catch (_) {
      return const <String, ServerConfig>{};
    }
  }

  /// Asks the server to end [accountId]'s vaulted session, through a client
  /// that lives only for that request. Best effort.
  Future<void> _revokeVaultedSession(
    OptimizedStorageService storage,
    String accountId,
  ) async {
    try {
      // The token and where it was kept for, read together: a server edit
      // between two reads would send the old token to its new address.
      for (final session in await storage.vaultedSessions(
        accountIds: {accountId},
      )) {
        await _revokeSession(config: session.config, token: session.token);
      }
    } catch (error) {
      _logAuthenticationFailure('vaulted-session-revoke-failed', error);
    }
  }

  Future<void> _revokeSession({
    required ServerConfig config,
    required String token,
  }) async {
    _rememberRemotelyRevokedToken(token);
    try {
      final api = ref.read(savedCredentialAuthApiFactoryProvider)(
        serverConfig: config,
        workerManager: ref.read(workerManagerProvider),
      );
      try {
        api.updateAuthToken(token);
        await api.logout();
      } finally {
        api.dispose();
      }
    } catch (error) {
      _logAuthenticationFailure('session-revoke-failed', error);
    }
  }

  /// Ends a signed-out session at its server, on a client of its own built
  /// from [config]: that one request, with the session's bearer and the
  /// config's proxy cookie, whatever the incomplete-sign-out marker says for
  /// every other request.
  Future<void> _endSignedOutSessionAtServer({
    required ServerConfig config,
    required String token,
  }) async {
    _rememberRemotelyRevokedToken(token);
    try {
      final api = ref.read(signOutRequestApiFactoryProvider)(
        serverConfig: config,
        workerManager: ref.read(workerManagerProvider),
      );
      try {
        api.updateAuthToken(token);
        await api.logout();
      } finally {
        api.dispose();
      }
    } catch (error) {
      _logAuthenticationFailure('server-logout-failed', error);
    }
  }

  /// Makes [config] the active account, signed out, for a sign-in to it.
  ///
  /// [canCommit] lets the caller withdraw the selection while it is saved:
  /// once it says no, the account active before stays active, as it does
  /// when a newer auth attempt begins. So it does when [joins] says no
  /// about the saved servers as they are written over (see
  /// `OptimizedStorageService.selectUnauthenticatedServerConfig`).
  ///
  /// Returns whether [config] was made active: false when it was declined,
  /// or put back after a newer attempt or [canCommit] overtook it.
  Future<bool> selectUnauthenticatedServerConfig(
    ServerConfig config, {
    bool Function()? canCommit,
    bool Function(OpenWebUiRegistry stored)? joins,
  }) async {
    // The attempt is claimed only as storage begins to write: a selection
    // declined before that ([joins], [canCommit]) supersedes nothing, so an
    // account still settling (a refresh, its start) finishes as it would
    // have. Until then it asks that no other attempt began meanwhile.
    final startRevision = _authAttemptRevision;
    final startSafetyEpoch = _sessionSafetyEpoch;
    int? attemptRevision;
    // What a rollback puts back: the auth state as the claim is made, in the
    // same synchronous step (nothing awaited between), so an account that
    // settled while the selection waited for storage is what comes back.
    late AuthState previousState;
    late int capturedSessionSafetyEpoch;
    void claim() {
      final current = _current;
      previousState = current.isLoading || current.status == AuthStatus.loading
          ? _lastSettledState
          : current;
      capturedSessionSafetyEpoch = _sessionSafetyEpoch;
      attemptRevision = _beginAuthAttempt();
    }

    bool superseded() {
      final claimed = attemptRevision;
      final overtaken = claimed == null
          ? !ref.mounted ||
                _authAttemptRevision != startRevision ||
                _sessionSafetyEpoch != startSafetyEpoch
          : _authAttemptSuperseded(claimed);
      return overtaken || !(canCommit?.call() ?? true);
    }

    final storage = ref.read(optimizedStorageServiceProvider);
    try {
      final selected = await storage.selectUnauthenticatedServerConfig(
        config,
        canCommit: () => !superseded(),
        joins: joins,
        onWriting: claim,
        onRollbackUncertain: () {
          if (!ref.mounted) return;
          _poisonUncertainServerSession(
            failedAttemptRevision: attemptRevision ?? startRevision,
          );
        },
        publish: () {
          if (superseded()) {
            throw StateError(
              'Server selection was superseded before publication.',
            );
          }
          const safeState = AuthState(
            status: AuthStatus.unauthenticated,
            isLoading: false,
          );
          _lastSettledState = safeState;
          _lastTransactionalSessionRevision = null;
          _set(safeState);
          if (superseded()) {
            throw StateError(
              'Server selection was superseded during publication.',
            );
          }
          _updateApiServiceToken(null);
          ref.invalidate(serverConfigsProvider);
          if (superseded()) {
            throw StateError(
              'Server selection was superseded during publication.',
            );
          }
          ref.invalidate(activeServerProvider);
          if (superseded()) {
            throw StateError(
              'Server selection was superseded during publication.',
            );
          }
          ref.invalidate(apiServiceProvider);
          if (superseded()) {
            throw StateError(
              'Server selection was superseded during publication.',
            );
          }
          _clearIncompleteLogoutFenceAfterTokenlessCleanup();
        },
      );
      // Declined before anything was written ([joins] or [canCommit] said
      // no first): no attempt was claimed, the previous account's session
      // was never touched, and a reply it carries keeps its client.
      final claimed = attemptRevision;
      if (!selected && claimed != null) {
        // Put back after it was written or published: the addition it was
        // for ended meanwhile. Storage holds the previous account's session
        // again, so auth shows it again, unless a newer attempt owns it.
        _restoreRolledBackAuthPublication(
          attemptRevision: claimed,
          capturedSessionSafetyEpoch: capturedSessionSafetyEpoch,
          previousState: previousState,
        );
      }
      return selected;
    } catch (error, stackTrace) {
      final claimed = attemptRevision;
      if (error is! ServerConfigSessionRollbackException && claimed != null) {
        _restoreRolledBackAuthPublication(
          attemptRevision: claimed,
          capturedSessionSafetyEpoch: capturedSessionSafetyEpoch,
          previousState: previousState,
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  bool _restoreRolledBackAuthPublication({
    required int attemptRevision,
    required int capturedSessionSafetyEpoch,
    required AuthState previousState,
  }) {
    if (!ref.mounted ||
        _authAttemptRevision != attemptRevision ||
        _sessionSafetyEpoch != capturedSessionSafetyEpoch) {
      return false;
    }
    try {
      _lastTransactionalSessionRevision = null;
      final previousToken = previousState.token;
      final safeState =
          previousToken != null &&
              _recentlyRevokedTokens.contains(previousToken)
          ? const AuthState(
              status: AuthStatus.unauthenticated,
              isLoading: false,
            )
          : previousState;
      _set(safeState);
      _updateApiServiceToken(safeState.hasValidToken ? safeState.token : null);
      ref.invalidate(serverConfigsProvider);
      ref.invalidate(activeServerProvider);
      ref.invalidate(apiServiceProvider);
      final fence = ref.read(incompleteLogoutFenceProvider.notifier);
      if (fence.desiredSuppressed || ref.read(incompleteLogoutFenceProvider)) {
        _setIncompleteLogoutFenceInMemory(true);
      }
      return true;
    } catch (error, stackTrace) {
      _logAuthenticationFailure(
        'auth-publication-rollback-restore-failed',
        error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  /// Accepts a bearer the server just handed to an interactive sign-in.
  ///
  /// Older Open WebUI servers (no jti claim, `JWT_EXPIRES_IN=-1`) issue a
  /// byte-identical token for every login of the same account. Without this
  /// hook, `_recentlyRevokedTokens` would keep rejecting logout -> login until
  /// the app restarts. A token freshly returned by the server during the
  /// current interactive attempt is a live session, so its stale revocation
  /// marker is dropped.
  ///
  /// The removal is skipped while any logout is still executing: that logout's
  /// remote revocation may still land, and the revocation list must keep
  /// rejecting a resurrection of the exact bearer it is signing out (including
  /// stale async capture tasks completing mid-logout).
  void _acceptFreshlyIssuedServerToken(String token, {required String source}) {
    if (_activeLogoutOperations > 0) return;
    if (_recentlyRevokedTokens.remove(token)) {
      DebugLogger.auth(
        'Server reissued a previously revoked bearer during $source sign-in; '
        'accepting it as a fresh session',
      );
    }
  }

  /// Commits a proxy/trusted-header session whose token and user were already
  /// validated with the cookie-scoped discovery client.
  ///
  /// This deliberately skips a second network validation after the provisional
  /// server config is written. The config, active-server id, and token are
  /// committed as one revision-owned attempt; a persistence failure restores
  /// the previous config/session, while a newer auth attempt always wins.
  ///
  /// [canCommit] lets the caller withdraw the commit while it is saved: once
  /// it says no, the account active before stays active, as it does when a
  /// newer auth attempt begins.
  ///
  /// [mayBegin] is asked once, with nothing awaited before the commit's
  /// first write (not even its loading state, which itself moves the
  /// session the caller may be checking): a caller whose facts changed
  /// while it worked stops here, and nothing is written. Once begun, a
  /// newer sign-in or another account stops the commit by its own
  /// revision.
  ///
  /// [configRevision], a `serverConfigRevision` the caller read before it
  /// validated the session, declines the commit once anything was saved
  /// since (checked inside storage's section as the candidate is staged;
  /// a save after that clears the stage, which declines it too).
  Future<bool> commitPrevalidatedProxySession({
    required ServerConfig serverConfig,
    required String token,
    required User user,
    bool Function()? canCommit,
    bool Function()? mayBegin,
    int? configRevision,
  }) async {
    final tokenStr = token.trim();
    if (tokenStr.isEmpty) {
      throw Exception('Token cannot be empty');
    }
    if (TokenValidator.isApiKey(tokenStr)) {
      throw Exception('apiKeyNotSupported');
    }
    if (!_isValidTokenFormat(tokenStr)) {
      throw Exception('Invalid token format');
    }
    if (mayBegin != null && !mayBegin()) return false;
    // An interactive proxy commit validated this token with the server during
    // the current connect attempt; a completed logout's marker no longer
    // applies. While a logout is still in flight, the marker keeps rejecting
    // resurrection of the bearer being revoked.
    _acceptFreshlyIssuedServerToken(tokenStr, source: 'proxy');
    if (_recentlyRevokedTokens.contains(tokenStr)) {
      throw Exception(
        'This sign-in session was already signed out. Please authenticate again.',
      );
    }
    // The proxy discovery client validated this exact pair with the server.
    _recordValidatedIdentity(tokenStr, user);

    final currentState = _current;
    final previousState =
        currentState.isLoading || currentState.status == AuthStatus.loading
        ? _lastSettledState
        : currentState;
    final capturedSessionSafetyEpoch = _sessionSafetyEpoch;
    final attemptRevision = _beginAuthAttempt();
    bool superseded() =>
        _authAttemptSuperseded(attemptRevision) || !_canCommitAuth(canCommit);
    _update(
      (current) => current.copyWith(
        status: AuthStatus.loading,
        isLoading: true,
        clearError: true,
      ),
    );

    final storage = ref.read(optimizedStorageServiceProvider);
    // Stopped by the caller rather than by a newer attempt, this one still
    // owns the state it set loading, and settles it back.
    Future<void> settleStopped() => _restorePrevalidatedProxyAttemptState(
      storage: storage,
      attemptRevision: attemptRevision,
      capturedSessionSafetyEpoch: capturedSessionSafetyEpoch,
      previousState: previousState,
    );
    ServerConfigCandidateSnapshot? candidateSnapshot;
    try {
      if (superseded()) {
        await settleStopped();
        return false;
      }
      final ServerConfigCandidateSnapshot snapshot;
      try {
        snapshot = configRevision == null
            ? await storage.stageServerConfigCandidate(serverConfig)
            : await storage.stageServerConfigCandidate(
                serverConfig,
                unchangedSince: configRevision,
              );
      } on ServerConfigsChangedException {
        // Saved over since the caller read it: nothing is staged, and the
        // caller signs in again.
        await settleStopped();
        return false;
      }
      candidateSnapshot = snapshot;
      if (superseded()) {
        await _restorePrevalidatedProxyConfig(
          storage: storage,
          candidate: serverConfig,
          snapshot: snapshot,
        );
        await settleStopped();
        return false;
      }

      final committed = await _commitSilentLoginResult(
        storage: storage,
        token: tokenStr,
        user: user,
        canCommit: () => !superseded(),
        commitPersistenceAndPublish: ({required token, required publish}) {
          return storage.commitServerConfigCandidateSession(
            candidate: serverConfig,
            transactionId: snapshot.transactionId,
            token: token,
            canCommit: () => !superseded(),
            publish: () async {
              await publish();
              ref.invalidate(serverConfigsProvider);
              _lastTransactionalSessionRevision = attemptRevision;
            },
            onRollbackUncertain: () {
              if (!ref.mounted) return;
              _poisonUncertainServerSession(
                failedAttemptRevision: attemptRevision,
              );
            },
          );
        },
      );
      if (!committed) {
        await _restorePrevalidatedProxyConfig(
          storage: storage,
          candidate: serverConfig,
          snapshot: snapshot,
        );
        await settleStopped();
      }
      return committed;
    } catch (error, stackTrace) {
      final rollbackUncertain = error is ServerConfigSessionRollbackException;
      if (rollbackUncertain &&
          capturedSessionSafetyEpoch == _sessionSafetyEpoch) {
        // Poison the prior session before any provider invalidation. A newer
        // attempt may already be loading while still carrying the old token;
        // revision checks alone cannot make that cross-origin state safe.
        _poisonUncertainServerSession(failedAttemptRevision: attemptRevision);
      }
      final snapshot = candidateSnapshot;
      if (snapshot != null) {
        await _restorePrevalidatedProxyConfig(
          storage: storage,
          candidate: serverConfig,
          snapshot: snapshot,
        );
      }
      if (!rollbackUncertain) await settleStopped();
      final failureMessage = _safeLoginFailureMessage(error);
      _logAuthenticationFailure(
        'prevalidated-proxy-session-commit-failed',
        error,
        stackTrace: stackTrace,
      );
      Error.throwWithStackTrace(Exception(failureMessage), stackTrace);
    }
  }

  Future<void> _restorePrevalidatedProxyAttemptState({
    required OptimizedStorageService storage,
    required int attemptRevision,
    required int capturedSessionSafetyEpoch,
    required AuthState previousState,
  }) async {
    // A save while the attempt ran can have ended the session [previousState]
    // holds: an edit that moves the active account to another address drops
    // its saved token, and changes neither revision checked below. That
    // session is not put back, nor handed to the client the edit rebuilds.
    final held = previousState.hasValidToken ? previousState.token : null;
    var stillSaved = true;
    if (held != null) {
      try {
        stillSaved = await storage.getAuthTokenStrict() == held;
      } catch (_) {
        stillSaved = false;
      }
    }
    if (!ref.mounted || _authAttemptRevision != attemptRevision) return;
    if (stillSaved && capturedSessionSafetyEpoch == _sessionSafetyEpoch) {
      _set(previousState);
      _restoreApiServiceTokenToCurrent();
      return;
    }

    // Another overlapping proxy attempt encountered an incomplete durable
    // rollback, or the session was ended under it. This attempt's captured
    // previousState may hold that token, so it must settle tokenless if it
    // cannot publish a fresh session.
    _set(const AuthState(status: AuthStatus.unauthenticated, isLoading: false));
    _updateApiServiceToken(null);
    ref.invalidate(apiServiceProvider);
  }

  void _poisonUncertainServerSession({required int failedAttemptRevision}) {
    _sessionSafetyEpoch++;
    final current = _current;
    final newerTransactionalSession =
        _authAttemptRevision != failedAttemptRevision &&
        _currentRevisionOwnsCommittedSession();
    if (newerTransactionalSession) {
      // A newer transaction has already published a complete server/token
      // pair after the uncertain lock was released; it supersedes the poison.
      return;
    }

    _lastTransactionalSessionRevision = null;
    const safeState = AuthState(
      status: AuthStatus.unauthenticated,
      isLoading: false,
    );
    _lastSettledState = safeState;
    final newerAttemptOwnsLoading =
        _authAttemptRevision != failedAttemptRevision &&
        (current.isLoading || current.status == AuthStatus.loading);
    if (newerAttemptOwnsLoading) {
      // Preserve the newer attempt's loading ownership while stripping the
      // prior token/user. Its epoch fence prevents failure from restoring them.
      _set(const AuthState(status: AuthStatus.loading, isLoading: true));
    } else {
      _set(safeState);
    }
    _updateApiServiceToken(null);
    ref.invalidate(apiServiceProvider);
  }

  Future<void> _restorePrevalidatedProxyConfig({
    required OptimizedStorageService storage,
    required ServerConfig candidate,
    required ServerConfigCandidateSnapshot snapshot,
  }) async {
    try {
      await storage.discardServerConfigCandidate(
        candidate: candidate,
        transactionId: snapshot.transactionId,
      );
    } catch (error, stackTrace) {
      _logAuthenticationFailure(
        'prevalidated-proxy-config-restore-failed',
        error,
        stackTrace: stackTrace,
      );
    } finally {
      if (ref.mounted) ref.invalidate(serverConfigsProvider);
    }
  }

  Future<bool> _loginWithApiKeyInternal(
    String apiKey, {
    bool rememberCredentials = false,
    String authType = 'token',
    ServerConfig? expectedServerConfig,
    bool showLoading = true,
    bool publishErrors = true,
  }) async {
    _beginAuthAttempt();

    if (showLoading) {
      _update(
        (current) => current.copyWith(
          status: AuthStatus.loading,
          isLoading: true,
          clearError: true,
        ),
      );
    }

    final attemptRevision = _authAttemptRevision;
    try {
      // Validate token is not empty
      if (apiKey.trim().isEmpty) {
        throw Exception('Token cannot be empty');
      }

      final tokenStr = apiKey.trim();

      // Reject API keys - they don't support streaming
      if (TokenValidator.isApiKey(tokenStr)) {
        throw Exception('apiKeyNotSupported');
      }

      // Ensure API service is available
      await _ensureApiServiceAvailable();
      final api = ref.read(apiServiceProvider);
      if (api == null) {
        throw Exception('No server connection available');
      }

      // Reject malformed local input before taking the strict Keychain/config
      // ownership snapshot.
      if (!_isValidTokenFormat(tokenStr)) {
        throw Exception('Invalid token format');
      }
      final storage = ref.read(optimizedStorageServiceProvider);
      final expectedOwnership = expectedServerConfig == null
          ? null
          : await storage.captureServerSessionOwnership(
              validatedConfig: expectedServerConfig,
              requireActive: true,
            );
      final ownership = await _captureLoginServerOwnership(
        storage,
        api,
        requireActive: true,
      );
      if (expectedServerConfig != null &&
          (expectedOwnership == null ||
              expectedOwnership.revision != ownership.revision ||
              expectedOwnership.serverConfig.id != ownership.serverConfig.id)) {
        throw Exception(
          'SSO server configuration changed before token validation. Please retry.',
        );
      }

      // Validate by attempting to fetch user info
      try {
        if (_authAttemptSuperseded(attemptRevision)) {
          _resolveAbortedAuthAttempt(attemptRevision);
          return false;
        }
        final user = await _validateIssuedToken(api, tokenStr);

        // A concurrent login / logout that started during validation owns the
        // session now; don't persist this token or publish over its state.
        if (_authAttemptSuperseded(attemptRevision)) {
          DebugLogger.auth(
            'JWT login superseded by a newer attempt; not committing',
          );
          _resolveAbortedAuthAttempt(attemptRevision);
          return false;
        }

        final committed = await _commitValidatedExistingServerSession(
          storage: storage,
          ownership: ownership,
          token: tokenStr,
          user: user,
          attemptRevision: attemptRevision,
          rememberedCredentials: rememberCredentials
              ? {
                  'serverId': ownership.serverConfig.id,
                  'username': 'jwt_user',
                  'password': tokenStr,
                  'authType': authType,
                }
              : null,
        );
        if (!committed) {
          _resolveAbortedAuthAttempt(attemptRevision);
          return false;
        }

        DebugLogger.auth('JWT token login successful');
        return true;
      } catch (e) {
        // If user fetch fails, the token might be invalid
        if (isConfirmedAuthFailure(e)) {
          throw Exception(
            'authentication failed: invalid token or insufficient permissions',
          );
        }
        rethrow;
      }
    } catch (e, stack) {
      final failureMessage = _safeLoginFailureMessage(e);
      _logAuthenticationFailure('api-key-login-failed', e, stackTrace: stack);
      // Don't clear the API token or publish an error over a newer attempt;
      // restore the interceptor token to the newer attempt's state instead.
      if (_authAttemptSuperseded(attemptRevision)) {
        _resolveAbortedAuthAttempt(attemptRevision);
      } else if (e is! _AuthPublicationRolledBack) {
        _updateApiServiceToken(null);
        if (publishErrors) {
          _update(
            (current) => current.copyWith(
              status: AuthStatus.error,
              error: failureMessage,
              isLoading: false,
              clearToken: true,
            ),
          );
        }
      }
      Error.throwWithStackTrace(Exception(failureMessage), stack);
    }
  }

  /// Perform login with credentials
  Future<bool> login(
    String username,
    String password, {
    bool rememberCredentials = false,
    bool showLoading = true,
    bool publishErrors = true,
  }) {
    return _loginInternal(
      username,
      password,
      rememberCredentials: rememberCredentials,
      showLoading: showLoading,
      publishErrors: publishErrors,
    );
  }

  Future<bool> _loginInternal(
    String username,
    String password, {
    bool rememberCredentials = false,
    bool showLoading = true,
    bool publishErrors = true,
  }) async {
    _beginAuthAttempt();

    if (showLoading) {
      _update(
        (current) => current.copyWith(
          status: AuthStatus.loading,
          isLoading: true,
          clearError: true,
        ),
      );
    }

    final attemptRevision = _authAttemptRevision;
    try {
      // Ensure API service is available (active server/provider rebuild race)
      await _ensureApiServiceAvailable();
      final api = ref.read(apiServiceProvider);
      if (api == null) {
        throw Exception('No server connection available');
      }
      final storage = ref.read(optimizedStorageServiceProvider);
      final ownership = await _captureLoginServerOwnership(
        storage,
        api,
        requireActive: true,
      );

      if (_authAttemptSuperseded(attemptRevision)) {
        _resolveAbortedAuthAttempt(attemptRevision);
        return false;
      }

      // Perform login API call
      final response = await api.login(username, password);
      if (_authAttemptSuperseded(attemptRevision)) {
        _resolveAbortedAuthAttempt(attemptRevision);
        return false;
      }
      final step = _unfinishedSignInStep(response);
      if (step != null) {
        _pendingTwoStep = _PendingTwoStepSignIn(
          serverId: ownership.serverConfig.id,
          authType: 'credentials',
          username: username,
          password: password,
          rememberCredentials: rememberCredentials,
        );
        throw OpenWebUiTwoStepRequired(step);
      }

      // Extract and validate token
      final token = response['token'] ?? response['access_token'];
      if (token == null || token.toString().trim().isEmpty) {
        throw Exception('No authentication token received');
      }

      final tokenStr = token.toString();
      if (!_isValidTokenFormat(tokenStr)) {
        throw Exception('Invalid authentication token format');
      }
      // This exact bearer was just returned by the server's signin endpoint
      // for this interactive attempt, so any completed logout's revocation
      // marker for it is stale.
      _acceptFreshlyIssuedServerToken(tokenStr, source: 'credentials');

      // Validate the issued token before publishing authenticated state. Some
      // servers can return a token that is then rejected by /api/v1/auths/.
      final user = await _validateIssuedToken(api, tokenStr);

      // A concurrent login / logout that started during validation owns the
      // session now; don't persist this token or publish over its state.
      if (_authAttemptSuperseded(attemptRevision)) {
        DebugLogger.auth('Login superseded by a newer attempt; not committing');
        _resolveAbortedAuthAttempt(attemptRevision);
        return false;
      }

      final committed = await _commitValidatedExistingServerSession(
        storage: storage,
        ownership: ownership,
        token: tokenStr,
        user: user,
        attemptRevision: attemptRevision,
        rememberedCredentials: rememberCredentials
            ? {
                'serverId': ownership.serverConfig.id,
                'username': username,
                'password': password,
                'authType': 'credentials',
              }
            : null,
      );
      if (!committed) {
        _resolveAbortedAuthAttempt(attemptRevision);
        return false;
      }

      DebugLogger.auth('Login successful');
      return true;
    } catch (e, stack) {
      if (e is OpenWebUiTwoStepRequired) {
        _settleAtTwoStep();
        rethrow;
      }
      final failureMessage = _safeLoginFailureMessage(
        e,
        credentialRequest: true,
      );
      _logAuthenticationFailure('login-failed', e, stackTrace: stack);
      // Don't clear the API token or publish an error over a newer attempt;
      // restore the interceptor token to the newer attempt's state instead.
      if (_authAttemptSuperseded(attemptRevision)) {
        _resolveAbortedAuthAttempt(attemptRevision);
      } else if (e is! _AuthPublicationRolledBack) {
        _updateApiServiceToken(null);
        if (publishErrors) {
          _update(
            (current) => current.copyWith(
              status: AuthStatus.error,
              error: failureMessage,
              isLoading: false,
              clearToken: true,
            ),
          );
        }
      }
      Error.throwWithStackTrace(Exception(failureMessage), stack);
    }
  }

  /// Perform login with LDAP credentials.
  ///
  /// LDAP uses username (not email) for authentication.
  /// The server must have LDAP enabled, otherwise this will throw an error.
  Future<bool> ldapLogin(
    String username,
    String password, {
    bool rememberCredentials = false,
  }) async {
    _beginAuthAttempt();
    _update(
      (current) => current.copyWith(
        status: AuthStatus.loading,
        isLoading: true,
        clearError: true,
      ),
    );

    final attemptRevision = _authAttemptRevision;
    try {
      // Ensure API service is available
      await _ensureApiServiceAvailable();
      final api = ref.read(apiServiceProvider);
      if (api == null) {
        throw Exception('No server connection available');
      }
      final storage = ref.read(optimizedStorageServiceProvider);
      final ownership = await _captureLoginServerOwnership(
        storage,
        api,
        requireActive: true,
      );

      if (_authAttemptSuperseded(attemptRevision)) {
        _resolveAbortedAuthAttempt(attemptRevision);
        return false;
      }

      // Perform LDAP login API call
      final response = await api.ldapLogin(username, password);
      if (_authAttemptSuperseded(attemptRevision)) {
        _resolveAbortedAuthAttempt(attemptRevision);
        return false;
      }

      // Check if notifier is still mounted after async call
      if (!ref.mounted) return false;
      final step = _unfinishedSignInStep(response);
      if (step != null) {
        _pendingTwoStep = _PendingTwoStepSignIn(
          serverId: ownership.serverConfig.id,
          authType: 'ldap',
          username: username,
          password: password,
          rememberCredentials: rememberCredentials,
        );
        throw OpenWebUiTwoStepRequired(step);
      }

      // Extract and validate token
      final token = response['token'] ?? response['access_token'];
      if (token == null || token.toString().trim().isEmpty) {
        throw Exception('No authentication token received');
      }

      final tokenStr = token.toString();
      if (!_isValidTokenFormat(tokenStr)) {
        throw Exception('Invalid authentication token format');
      }
      // This exact bearer was just returned by the server's signin endpoint
      // for this interactive attempt, so any completed logout's revocation
      // marker for it is stale.
      _acceptFreshlyIssuedServerToken(tokenStr, source: 'credentials');

      // Validate the issued token before publishing authenticated state. Some
      // servers can return a token that is then rejected by /api/v1/auths/.
      final user = await _validateIssuedToken(api, tokenStr);

      // A concurrent login / logout that started during validation owns the
      // session now; don't persist this token or publish over its state.
      if (_authAttemptSuperseded(attemptRevision)) {
        DebugLogger.auth(
          'LDAP login superseded by a newer attempt; not committing',
        );
        _resolveAbortedAuthAttempt(attemptRevision);
        return false;
      }

      final committed = await _commitValidatedExistingServerSession(
        storage: storage,
        ownership: ownership,
        token: tokenStr,
        user: user,
        attemptRevision: attemptRevision,
        rememberedCredentials: rememberCredentials
            ? {
                'serverId': ownership.serverConfig.id,
                'username': 'ldap:$username',
                'password': tokenStr,
                'authType': 'ldap',
              }
            : null,
      );
      if (!committed) {
        _resolveAbortedAuthAttempt(attemptRevision);
        return false;
      }

      DebugLogger.auth('LDAP login successful');
      return true;
    } catch (e, stack) {
      if (e is OpenWebUiTwoStepRequired) {
        _settleAtTwoStep();
        rethrow;
      }
      final failureMessage = _safeLoginFailureMessage(
        e,
        credentialRequest: true,
      );
      _logAuthenticationFailure('ldap-login-failed', e, stackTrace: stack);
      // Don't clear the API token or publish an error over a newer attempt;
      // restore the interceptor token to the newer attempt's state instead.
      if (_authAttemptSuperseded(attemptRevision)) {
        _resolveAbortedAuthAttempt(attemptRevision);
      } else if (e is! _AuthPublicationRolledBack) {
        _update(
          (current) => current.copyWith(
            status: AuthStatus.error,
            error: failureMessage,
            isLoading: false,
            clearToken: true,
          ),
        );
        _updateApiServiceToken(null);
      }
      Error.throwWithStackTrace(Exception(failureMessage), stack);
    }
  }

  /// Wait briefly until the API service becomes available
  Future<void> _ensureApiServiceAvailable({
    Duration timeout = const Duration(seconds: 2),
  }) async {
    final end = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(end)) {
      final api = ref.read(apiServiceProvider);
      if (api != null) return;
      await Future.delayed(const Duration(milliseconds: 50));
    }
  }

  /// With [proxyPageForNow], a page from a proxy in front of the server
  /// fails as [BrowserSignInFailure.proxySignInRequired]: it says nothing
  /// about the session, which a browser sign-in keeps, with its refresh
  /// token, where Open WebUI's own refusal ends them.
  Future<User> _validateIssuedToken(
    ApiService api,
    String token, {
    bool proxyPageForNow = false,
  }) async {
    try {
      final user = await api.getCurrentUser(
        suppressAuthFailureNotification: true,
        candidateAuthToken: token,
      );
      _recordValidatedIdentity(token, user);
      return user;
    } catch (error, stackTrace) {
      if (proxyPageForNow &&
          error is DioException &&
          error.response != null &&
          answeredWithWebPage(error.response!.headers)) {
        Error.throwWithStackTrace(
          const BrowserSignInException(
            BrowserSignInFailure.proxySignInRequired,
          ),
          stackTrace,
        );
      }
      Error.throwWithStackTrace(
        Exception(loginValidationMessage(error)),
        stackTrace,
      );
    }
  }

  void _logAuthenticationFailure(
    String event,
    Object? error, {
    StackTrace? stackTrace,
  }) {
    DebugLogger.error(
      event,
      stackTrace: stackTrace,
      scope: 'auth/state',
      data: {
        'errorType': error?.runtimeType.toString() ?? 'unknown',
        if (error is DioException) ...{
          'dioType': error.type.name,
          'statusCode': error.response?.statusCode,
        },
      },
    );
  }

  String _safeLoginFailureMessage(
    Object error, {
    bool credentialRequest = false,
  }) {
    final statusCode = error is DioException
        ? error.response?.statusCode
        : null;

    // Only recognize the one server response that has a dedicated, safe UI
    // message. Never surface arbitrary response text here: credential errors
    // can reflect request data, headers, or upstream diagnostics.
    final responseData = error is DioException ? error.response?.data : null;
    final responseDetail = responseData is Map
        ? responseData['detail']
        : responseData;
    final text = error.toString().toLowerCase();
    final ldapDisabled =
        responseDetail is String &&
            responseDetail.trim().toLowerCase() ==
                'ldap authentication is not enabled' ||
        text.contains('ldap authentication is not enabled');
    if (ldapDisabled) {
      return 'LDAP authentication is not enabled';
    }
    if (text.contains('twostepverificationrequired')) {
      return 'twoStepVerificationRequired';
    }
    if (text.contains('accountpendingapproval')) {
      return 'accountPendingApproval';
    }

    if (statusCode == 401 ||
        statusCode == 403 ||
        (credentialRequest && statusCode == 400)) {
      return '401 Unauthorized: sign-in rejected by server';
    }

    if (text.contains('apikeynolongersupported')) {
      return 'apiKeyNoLongerSupported';
    }
    if (text.contains('apikeynotsupported')) {
      return 'apiKeyNotSupported';
    }
    if (text.contains('authentication failed')) {
      return '401 Unauthorized: sign-in rejected by server';
    }
    if (text.contains('token cannot be empty')) {
      return 'Token cannot be empty';
    }
    if (text.contains('invalid token format')) {
      return 'Invalid token format';
    }
    if (text.contains('no server connection available')) {
      return 'No server connection available';
    }
    if (text.contains('redirect')) {
      return 'Server redirect detected. Please check your server URL configuration.';
    }

    final timedOut =
        error is DioException &&
        (error.type == DioExceptionType.connectionTimeout ||
            error.type == DioExceptionType.sendTimeout ||
            error.type == DioExceptionType.receiveTimeout);
    if (timedOut || text.contains('timeout')) {
      return signInTimedOutMessage;
    }

    final connectionFailed =
        error is DioException &&
        (error.type == DioExceptionType.connectionError ||
            error.type == DioExceptionType.unknown);
    if (connectionFailed ||
        text.contains('socketexception') ||
        text.contains('connection')) {
      return signInUnreachableMessage;
    }
    return 'Sign-in failed. Please try again.';
  }

  /// Perform silent auto-login with saved credentials
  Future<bool> silentLogin() async {
    // Coalesce concurrent calls (e.g., UI + interceptor retry)
    if (_silentLoginFuture != null) {
      return await _silentLoginFuture!;
    }
    final thisAttempt = _performSilentLogin();
    _silentLoginFuture = thisAttempt;
    try {
      return await thisAttempt;
    } finally {
      if (identical(_silentLoginFuture, thisAttempt)) {
        _silentLoginFuture = null;
      }
    }
  }

  Future<bool> _performSilentLogin() async {
    // Claim our OWN attempt revision up front (don't piggyback on the current
    // one): otherwise, if a manual login is already validating at revision N,
    // this silent re-login would capture the same N and could `claimCommit()`
    // the OLD saved credentials, bumping the revision and making the manual
    // login treat itself as superseded. Claiming here means a manual login that
    // starts AFTER bumps again and wins; a stale silent login can't commit.
    final startRevision = _beginAuthAttempt();
    int? claimRevision;
    bool canCommit() {
      final expectedRevision = claimRevision ?? startRevision;
      return !_authAttemptSuperseded(expectedRevision);
    }

    bool claimCommit() {
      if (!canCommit()) return false;
      claimRevision = _beginAuthAttempt();
      return true;
    }

    final committed = await _performSilentLoginInternal(
      showLoading: true,
      publishNetworkErrors: true,
      canCommit: canCommit,
      claimCommit: claimCommit,
    );
    if (!committed) {
      _resolveAbortedAuthAttempt(claimRevision ?? startRevision);
    }
    return committed;
  }

  /// Bootstrap path (no stored token but saved credentials): runs the
  /// background silent login, then GUARANTEES the bootstrap `loading` state
  /// resolves. On success the login commits `authenticated`; if it commits
  /// nothing (auth/network/unknown failure all `return false` without touching
  /// state in background mode), fall back to `unauthenticated` so the app
  /// reaches the sign-in page instead of hanging on the splash.
  Future<void> _bootstrapSilentLogin(
    Map<String, String> savedCredentials,
  ) async {
    // Capture the attempt revision: every foreground login / logout /
    // token-invalidation bumps it via `_beginAuthAttempt`. If one starts while
    // this background login runs, it is also briefly `loading` with no token, so
    // the fallback below must NOT fire — otherwise this stale task would clobber
    // the newer attempt with `unauthenticated` and bounce the user to sign-in.
    final bootstrapRevision = _authAttemptRevision;
    final committed = await _performSilentLoginInBackground(
      savedCredentials: Map<String, String>.unmodifiable(savedCredentials),
    );
    if (!ref.mounted) return;
    if (bootstrapShouldFallbackToUnauthenticated(
      committed: committed,
      capturedRevision: bootstrapRevision,
      currentRevision: _authAttemptRevision,
      status: _current.status,
      hasValidToken: _current.hasValidToken,
    )) {
      DebugLogger.auth(
        'bootstrap-silent-login-unresolved-needs-login',
        scope: 'auth/state',
      );
      _update(
        (current) => current.copyWith(
          status: AuthStatus.unauthenticated,
          isLoading: false,
          clearToken: true,
        ),
      );
    }
  }

  Future<bool> _performSilentLoginInBackground({
    Map<String, String>? savedCredentials,
  }) async {
    final startRevision = _authAttemptRevision;
    final startSafetyEpoch = _sessionSafetyEpoch;
    int? claimRevision;

    bool canCommit() {
      // Claimed, the commit is this attempt's alone: its own publication
      // (signed in, with the token) must not fail it when storage asks again.
      final claimed = claimRevision;
      if (claimed != null) return !_authAttemptSuperseded(claimed);
      final current = _current;
      // Accept the bootstrap `loading` state too: the no-token-with-credentials
      // path now holds `loading` (not `unauthenticated`) while this background
      // login runs, so a successful login must still be allowed to commit.
      final commitableStatus =
          current.status == AuthStatus.unauthenticated ||
          current.status == AuthStatus.loading;
      return ref.mounted &&
          _sessionSafetyEpoch == startSafetyEpoch &&
          _authAttemptRevision == startRevision &&
          commitableStatus &&
          !current.hasValidToken;
    }

    bool claimCommit() {
      if (!canCommit()) return false;
      claimRevision = _beginAuthAttempt();
      return true;
    }

    try {
      final committed = await _performSilentLoginInternal(
        showLoading: false,
        publishNetworkErrors: false,
        canCommit: canCommit,
        claimCommit: claimCommit,
        savedCredentialsSnapshot: savedCredentials,
      );
      if (!committed && claimRevision != null) {
        _resolveAbortedAuthAttempt(claimRevision!);
      }
      return committed;
    } catch (error) {
      _logAuthenticationFailure('background-silent-login-failed', error);
      return false;
    }
  }

  Future<bool> _performSilentLoginInternal({
    required bool showLoading,
    required bool publishNetworkErrors,
    bool Function()? canCommit,
    bool Function()? claimCommit,
    Map<String, String>? savedCredentialsSnapshot,
    bool renewBrowserSignIn = false,
  }) async {
    if (showLoading) {
      _update(
        (current) => current.copyWith(
          status: AuthStatus.loading,
          isLoading: true,
          clearError: true,
        ),
      );
    }

    // Snapshot the credentials being attempted ONCE and use it for both the
    // login attempt AND the failure cleanup, so a confirmed-auth-failure clears
    // exactly the credentials that were tried (not a re-read that may have
    // changed) and never a concurrent login's freshly saved credentials.
    Map<String, String>? attemptedCredentials = savedCredentialsSnapshot;

    try {
      // Keep the Keychain read inside the same failure boundary as the network
      // attempt. Secure-storage failures are now intentionally propagated; a
      // foreground silent login must publish a terminal error rather than throw
      // past this handler and leave the auth state stuck in `loading`.
      attemptedCredentials ??= await ref
          .read(optimizedStorageServiceProvider)
          .getSavedCredentialsStrict();
      return await _performSilentLoginAttempt(
        savedCredentials: attemptedCredentials,
        canCommit: canCommit,
        claimCommit: claimCommit,
        renewBrowserSignIn: renewBrowserSignIn,
      );
    } catch (e) {
      _logAuthenticationFailure('silent-login-failed', e);

      if (e is _AuthPublicationRolledBack) return false;

      return await _handleSilentLoginFailure(
        e,
        publishNetworkErrors: publishNetworkErrors,
        canCommit: canCommit,
        attemptedCredentials: attemptedCredentials,
      );
    }
  }

  /// [renewBrowserSignIn] renews a browser sign-in without first checking
  /// its saved session token, which the server just refused or which is
  /// about to expire.
  Future<bool> _performSilentLoginAttempt({
    required Map<String, String>? savedCredentials,
    bool Function()? canCommit,
    bool Function()? claimCommit,
    bool renewBrowserSignIn = false,
  }) async {
    final storage = ref.read(optimizedStorageServiceProvider);

    if (savedCredentials == null) {
      if (_canCommitAuth(canCommit)) {
        _update(
          (current) => current.copyWith(
            status: AuthStatus.unauthenticated,
            isLoading: false,
            clearError: true,
          ),
        );
      }
      return false;
    }

    final serverId = savedCredentials['serverId']!;
    final username = savedCredentials['username']!;
    final password = savedCredentials['password']!;

    // Resolve against locked storage, not a potentially stale provider cache.
    // This is both the exact config used for validation and proof that a
    // missing id is safe to clean up below.
    final ownership = await storage.captureSavedServerSessionOwnership(
      serverId,
    );

    if (ownership == null) {
      // The saved credentials point at a server that no longer exists, so they
      // can never log in: clear them (and the dangling active server) so cold
      // start doesn't re-enter this impossible path every launch. Only skip the
      // mutation for a stale background attempt superseded by a newer login.
      if (!_canCommitAuth(canCommit)) {
        DebugLogger.auth(
          'Silent login skipped stale missing-server credential cleanup',
        );
        return false;
      }
      // Atomic compare-and-delete: only clears the exact credentials we
      // attempted, so a concurrent foreground login that saved fresh
      // credentials in the await window above isn't clobbered.
      final clearedCreds = await storage
          .deleteSavedCredentialsIfMatchesAndServerMissing(savedCredentials);
      if (clearedCreds) {
        ref.invalidate(serverConfigsProvider);
        ref.invalidate(activeServerProvider);
      }

      // Re-check freshness after the delete awaits before publishing state.
      if (!clearedCreds || !_canCommitAuth(canCommit)) {
        DebugLogger.auth(
          'Silent login skipped missing-server state commit (stale or creds changed)',
        );
        return false;
      }
      _update(
        (current) => current.copyWith(
          status: AuthStatus.error,
          error: 'Saved server configuration is no longer available. Please reconnect.',
          isLoading: false,
        ),
      );
      return false;
    }

    if (!_canCommitAuth(canCommit)) {
      DebugLogger.auth('Silent login skipped stale saved credentials');
      return false;
    }

    if (!_canCommitAuth(canCommit)) {
      DebugLogger.auth('Silent login skipped stale ownership snapshot');
      return false;
    }

    // Attempt login based on auth type
    final authType = savedCredentials['authType'] ?? 'credentials';
    final tempApi = ref.read(savedCredentialAuthApiFactoryProvider)(
      serverConfig: ownership.serverConfig,
      workerManager: ref.read(workerManagerProvider),
    );

    // A browser sign-in also saves a JWT under `jwt_user`, but renews it with
    // the identity provider's refresh token once the server refuses it.
    if (authType == AuthTypes.ssoBrowser) {
      final ({String token, User user}) renewed;
      try {
        renewed = await _authenticateSavedBrowserSignIn(
          api: tempApi,
          accountId: ownership.serverConfig.id,
          savedToken: password,
          renew: renewBrowserSignIn,
        );
      } finally {
        tempApi.dispose();
      }
      final kept = renewed.token == password;
      return _commitSilentLoginResult(
        storage: storage,
        ownership: ownership,
        token: renewed.token,
        user: renewed.user,
        expectedSavedCredentials: savedCredentials,
        rememberedCredentials: kept
            ? null
            : {
                'serverId': ownership.serverConfig.id,
                'username': 'jwt_user',
                'password': renewed.token,
                'authType': AuthTypes.ssoBrowser,
              },
        // A rotated refresh token was saved before the exchange.
        browserSession: BrowserSessionCommit.keep,
        canCommit: canCommit,
        claimCommit: claimCommit,
      );
    }

    // Handle JWT token-based authentication (includes legacy prefixes)
    // LDAP now also stores JWT tokens for re-auth (not raw passwords)
    final usesSavedJwt =
        username == 'api_key_user' ||
        username == 'jwt_user' ||
        username.startsWith('ldap:') ||
        authType == 'token' ||
        authType == 'sso' ||
        authType == 'ldap';

    final ({String token, User user}) result;
    try {
      result = usesSavedJwt
          ? await _authenticateSavedJwt(tempApi, password)
          : await _authenticateSavedCredentials(tempApi, username, password);
    } finally {
      tempApi.dispose();
    }

    return _commitSilentLoginResult(
      storage: storage,
      ownership: ownership,
      token: result.token,
      user: result.user,
      expectedSavedCredentials: savedCredentials,
      canCommit: canCommit,
      claimCommit: claimCommit,
    );
  }

  Future<({String token, User user})> _authenticateSavedJwt(
    ApiService api,
    String token,
  ) async {
    final tokenStr = token.trim();
    if (tokenStr.isEmpty) {
      throw Exception('Token cannot be empty');
    }
    if (TokenValidator.isApiKey(tokenStr)) {
      throw Exception('apiKeyNotSupported');
    }
    if (!_isValidTokenFormat(tokenStr)) {
      throw Exception('Invalid token format');
    }

    final user = await _validateIssuedToken(api, tokenStr);
    return (token: tokenStr, user: user);
  }

  /// Signs a saved browser sign-in in again: with its saved session token
  /// while the server still accepts it (unless [renew]), and otherwise with
  /// a session renewed through the identity provider's refresh token, which
  /// must sign in as the user the account signed in as.
  Future<({String token, User user})> _authenticateSavedBrowserSignIn({
    required ApiService api,
    required String accountId,
    required String savedToken,
    required bool renew,
  }) async {
    final saved = savedToken.trim();
    if (!renew && saved.isNotEmpty && _isValidTokenFormat(saved)) {
      try {
        final user = await _validateIssuedToken(
          api,
          saved,
          proxyPageForNow: true,
        );
        return (token: saved, user: user);
      } catch (error) {
        if (!isConfirmedAuthFailure(error)) rethrow;
        DebugLogger.auth('Saved browser sign-in session refused - renewing');
      }
    }

    final storage = ref.read(optimizedStorageServiceProvider);
    // Who the account was proved to be, kept apart from its session: one left
    // over from a sign-in as someone else that never finished must not renew
    // as them.
    final provedUserId = (await storage.getOpenWebUiRegistryStrict())
        .account(accountId)
        ?.userId;
    final renewal = await ref
        .read(browserSignInServiceProvider)
        .renew(accountId: accountId, api: api, storage: storage);
    if (!_isValidTokenFormat(renewal.token)) {
      throw const BrowserSignInException(BrowserSignInFailure.failed);
    }
    _acceptFreshlyIssuedServerToken(renewal.token, source: 'browser-renewal');
    final user = await _validateIssuedToken(
      api,
      renewal.token,
      proxyPageForNow: true,
    );
    if (user.id != renewal.session.owuiUserId ||
        (provedUserId != null && user.id != provedUserId)) {
      throw const BrowserSignInException(BrowserSignInFailure.userMismatch);
    }
    DebugLogger.auth('Browser sign-in session renewed');
    return (token: renewal.token, user: user);
  }

  Future<({String token, User user})> _authenticateSavedCredentials(
    ApiService api,
    String username,
    String password,
  ) async {
    final response = await api.login(username, password);
    if (_unfinishedSignInStep(response) != null) {
      throw Exception('twoStepVerificationRequired');
    }
    final token = response['token'] ?? response['access_token'];
    if (token == null || token.toString().trim().isEmpty) {
      throw Exception('No authentication token received');
    }

    final tokenStr = token.toString();
    if (!_isValidTokenFormat(tokenStr)) {
      throw Exception('Invalid authentication token format');
    }

    final user = await _validateIssuedToken(api, tokenStr);
    return (token: tokenStr, user: user);
  }

  /// Open WebUI 0.12 answers a password or LDAP sign-in with a `next_step`
  /// and no session when two-step verification is on: the account must
  /// enroll an authenticator, verify a code, or redeem an administrator's
  /// recovery token, or it is still waiting for approval. Returns the step to
  /// take, throws for an account awaiting approval, and returns null for a
  /// session.
  OpenWebUiTwoStepChallenge? _unfinishedSignInStep(
    Map<String, dynamic> response,
  ) {
    if (response['token'] != null) return null;
    if (response['next_step'] == 'pending') {
      throw Exception('accountPendingApproval');
    }
    return OpenWebUiTwoStepChallenge.fromJson(response);
  }

  /// A sign-in that stopped at a second step is not a failure: settle it
  /// signed out, with no error, for the sign-in page to ask for the code.
  void _settleAtTwoStep() {
    _updateApiServiceToken(null);
    _update(
      (current) => current.copyWith(
        status: AuthStatus.unauthenticated,
        isLoading: false,
        clearError: true,
        clearToken: true,
      ),
    );
  }

  /// The API client of the server a pending two-step sign-in began on.
  ApiService _twoStepApi() {
    final pending = _pendingTwoStep;
    final api = ref.read(apiServiceProvider);
    if (pending == null ||
        api == null ||
        api.serverConfig.id != pending.serverId) {
      throw const OpenWebUiTwoStepException(OpenWebUiTwoStepFailure.expired);
    }
    return api;
  }

  /// The secret to add to an authenticator app for an `enroll` step.
  Future<OpenWebUiTwoStepSetup> startTwoStepEnrollment(
    OpenWebUiTwoStepChallenge challenge,
  ) => _twoStepApi().startTwoStepEnrollment(challenge.challengeToken);

  /// Answers a `verify` or `enroll` step with a [code]; for `verify`, a
  /// recovery code when [recovery] is set. The session it returns is not
  /// signed in to until [finishTwoStepSignIn].
  Future<OpenWebUiTwoStepSession> submitTwoStepCode(
    OpenWebUiTwoStepChallenge challenge,
    String code, {
    bool recovery = false,
  }) {
    final api = _twoStepApi();
    return switch (challenge.kind) {
      OpenWebUiTwoStepKind.enroll => api.confirmTwoStepEnrollment(
        challenge.challengeToken,
        code.trim(),
      ),
      OpenWebUiTwoStepKind.verify => api.verifyTwoStepCode(
        challenge.challengeToken,
        code.trim(),
        recovery: recovery,
      ),
      OpenWebUiTwoStepKind.recover => throw ArgumentError.value(
        challenge.kind,
        'challenge',
        'A recover step takes a recovery token',
      ),
    };
  }

  /// Redeems an administrator's recovery token for a `recover` step,
  /// answering with the `enroll` step for a new authenticator.
  Future<OpenWebUiTwoStepChallenge> redeemTwoStepResetToken(
    OpenWebUiTwoStepChallenge challenge,
    String resetToken,
  ) => _twoStepApi().redeemTwoStepResetToken(
    challenge.challengeToken,
    resetToken.trim(),
  );

  /// Leaves a sign-in waiting on its second step (Back to Sign In). The
  /// pending step is dropped and a newer attempt begins, so a
  /// [finishTwoStepSignIn] still checking its session is superseded at its
  /// commit and signs nobody in. A state it left loading settles signed out.
  void cancelTwoStepSignIn() {
    final current = _current;
    _beginAuthAttempt();
    if (current.isLoading || current.status == AuthStatus.loading) {
      _set(const AuthState(status: AuthStatus.unauthenticated));
      _updateApiServiceToken(null);
    }
  }

  /// Signs in with the session a second step issued, as the password or LDAP
  /// sign-in it finishes would have, remembering what that sign-in was asked
  /// to remember.
  Future<bool> finishTwoStepSignIn(OpenWebUiTwoStepSession session) async {
    final pending = _pendingTwoStep;
    // Kept until the session is signed in to, so a failed attempt can retry.
    _beginAuthAttempt(keepTwoStep: true);
    _update(
      (current) => current.copyWith(
        status: AuthStatus.loading,
        isLoading: true,
        clearError: true,
      ),
    );

    final attemptRevision = _authAttemptRevision;
    try {
      final api = ref.read(apiServiceProvider);
      if (api == null) {
        throw Exception('No server connection available');
      }
      if (pending == null || api.serverConfig.id != pending.serverId) {
        throw Exception(
          'Server configuration changed during authentication. Please retry.',
        );
      }
      final storage = ref.read(optimizedStorageServiceProvider);
      final ownership = await _captureLoginServerOwnership(
        storage,
        api,
        requireActive: true,
      );
      if (_authAttemptSuperseded(attemptRevision)) {
        _resolveAbortedAuthAttempt(attemptRevision);
        return false;
      }

      final token = session.token;
      if (!_isValidTokenFormat(token)) {
        throw Exception('Invalid authentication token format');
      }
      _acceptFreshlyIssuedServerToken(token, source: 'two-step');
      final user = await _validateIssuedToken(api, token);
      if (_authAttemptSuperseded(attemptRevision)) {
        _resolveAbortedAuthAttempt(attemptRevision);
        return false;
      }

      final committed = await _commitValidatedExistingServerSession(
        storage: storage,
        ownership: ownership,
        token: token,
        user: user,
        attemptRevision: attemptRevision,
        rememberedCredentials: pending.rememberedCredentials(
          serverId: ownership.serverConfig.id,
          token: token,
        ),
        browserSession: pending.browserSession(owuiUserId: user.id),
      );
      if (!committed) {
        _resolveAbortedAuthAttempt(attemptRevision);
        return false;
      }
      if (identical(_pendingTwoStep, pending)) {
        _pendingTwoStep = null;
        // Grants it held back: the stored session now keeps those of its own.
        _revokeAbandonedBrowserGrants();
      }

      DebugLogger.auth('Two-step sign-in successful');
      return true;
    } catch (e, stack) {
      // The code was right; a session the server then refuses means the
      // sign-in must start again, not that the password was wrong.
      final failureMessage = isConfirmedAuthFailure(e)
          ? 'twoStepSessionRejected'
          : _safeLoginFailureMessage(e);
      _logAuthenticationFailure('two-step-login-failed', e, stackTrace: stack);
      if (_authAttemptSuperseded(attemptRevision)) {
        _resolveAbortedAuthAttempt(attemptRevision);
      } else if (e is! _AuthPublicationRolledBack) {
        _updateApiServiceToken(null);
        _update(
          (current) => current.copyWith(
            status: AuthStatus.error,
            error: failureMessage,
            isLoading: false,
            clearToken: true,
          ),
        );
      }
      Error.throwWithStackTrace(Exception(failureMessage), stack);
    }
  }

  Future<bool> _commitSilentLoginResult({
    required OptimizedStorageService storage,
    required String token,
    required User user,
    ServerSessionOwnershipSnapshot? ownership,
    Map<String, String>? expectedSavedCredentials,
    Map<String, String>? rememberedCredentials,
    BrowserSessionCommit? browserSession,
    bool Function()? canCommit,
    bool Function()? claimCommit,
    Future<bool> Function({
      required String token,
      required FutureOr<void> Function() publish,
    })?
    commitPersistenceAndPublish,
  }) async {
    if (!_claimAuthCommit(
      operation: 'Silent login',
      claimCommit: claimCommit,
    )) {
      return false;
    }
    final retained = _retainedSessionToken(token);
    rememberedCredentials = _rememberingRetained(
      rememberedCredentials,
      token: token,
      retained: retained,
    );
    token = retained;

    final commitRevision = _authAttemptRevision;
    if (!_canCommitAuth(canCommit)) {
      DebugLogger.auth('Silent login skipped stale persistence commit');
      return false;
    }

    final currentState = _current;
    final previousState =
        currentState.isLoading || currentState.status == AuthStatus.loading
        ? _lastSettledState
        : currentState;
    final publicationSafetyEpoch = _sessionSafetyEpoch;
    var publicationAttempted = false;

    Future<void> publishSession() {
      publicationAttempted = true;
      return _publishCommittedAuthenticatedSession(
        attemptRevision: commitRevision,
        candidateToken: token,
        publish: () {
          _setIncompleteLogoutFenceInMemory(false);
          _updateApiServiceToken(token);
          ref.invalidate(activeServerProvider);
          ref.invalidate(apiServiceProvider);
          if (_authAttemptSuperseded(commitRevision)) {
            throw StateError(
              'Authentication attempt was superseded during publication.',
            );
          }
          _lastTransactionalSessionRevision = commitRevision;
          _update(
            (current) => current.copyWith(
              status: AuthStatus.authenticated,
              token: token,
              user: user,
              isLoading: false,
              clearError: true,
            ),
            cache: true,
          );
        },
      );
    }

    try {
      if (commitPersistenceAndPublish != null) {
        final committed = await commitPersistenceAndPublish(
          token: token,
          publish: publishSession,
        );
        if (committed) DebugLogger.auth('Silent login successful');
        return committed;
      }

      if (ownership == null) {
        throw StateError('Existing-server session commit requires ownership');
      }

      final committed = await storage.commitExistingServerSession(
        ownership: ownership,
        token: token,
        expectedSavedCredentials: expectedSavedCredentials,
        rememberedCredentials: rememberedCredentials,
        browserSession: browserSession,
        canCommit: () => _canCommitAuth(canCommit),
        publish: publishSession,
        onRollbackUncertain: () {
          if (!ref.mounted) return;
          _poisonUncertainServerSession(failedAttemptRevision: commitRevision);
        },
      );
      if (committed) {
        DebugLogger.auth('Silent login successful');
      } else if (publicationAttempted) {
        // Rolled back after it was shown: what was shown before comes back.
        _restoreRolledBackAuthPublication(
          attemptRevision: commitRevision,
          capturedSessionSafetyEpoch: publicationSafetyEpoch,
          previousState: previousState,
        );
      }
      return committed;
    } catch (error, stackTrace) {
      if (publicationAttempted &&
          _restoreRolledBackAuthPublication(
            attemptRevision: commitRevision,
            capturedSessionSafetyEpoch: publicationSafetyEpoch,
            previousState: previousState,
          ) &&
          error is! ServerConfigSessionRollbackException) {
        Error.throwWithStackTrace(
          _AuthPublicationRolledBack(error),
          stackTrace,
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  Future<bool> _handleSilentLoginFailure(
    Object error, {
    required bool publishNetworkErrors,
    bool Function()? canCommit,
    Map<String, String>? attemptedCredentials,
  }) async {
    var errorMessage = _safeLoginFailureMessage(error, credentialRequest: true);
    final errorText = error.toString().toLowerCase();
    final statusCode = error is DioException
        ? error.response?.statusCode
        : null;

    // A browser sign-in's renewal says itself whether it failed for good.
    final browserFailure = error is BrowserSignInException
        ? error.failure
        : null;
    if (browserFailure != null && browserFailure.isSilent) {
      DebugLogger.auth(
        'Browser sign-in renewal stopped: ${browserFailure.name}',
      );
      return false;
    }
    final isBrowserSignInEnded = browserFailure?.isTerminal ?? false;
    if (isBrowserSignInEnded) {
      errorMessage = browserFailure!.renewalErrorMessage;
    }

    // Don't clear credentials on connection errors - only clear on actual auth failures
    // Check if this is a genuine auth failure vs network issue
    final isNetworkError =
        (browserFailure?.isTransient ?? false) ||
        error is SocketException ||
        error is TimeoutException ||
        (error is DioException &&
            (error.type == DioExceptionType.connectionTimeout ||
                error.type == DioExceptionType.sendTimeout ||
                error.type == DioExceptionType.receiveTimeout ||
                error.type == DioExceptionType.connectionError ||
                error.type == DioExceptionType.unknown));

    // Local saved-token validation failures (raised by `_authenticateSavedJwt`
    // before any server request) mean the stored credential can never succeed,
    // so treat them as terminal credential failures too — otherwise they fall
    // to the unknown-error path, keep the bad credential, and repeat the
    // impossible silent login on every cold start.
    final isInvalidSavedToken =
        errorText.contains('apikeynotsupported') ||
        errorText.contains('invalid token format') ||
        errorText.contains('token cannot be empty');

    // A saved password cannot answer a second step, and a server that holds
    // the account for approval answers it the same way on every attempt;
    // under two-step verification each attempt also counts toward the
    // account's sign-in limit. Treat both as terminal, so the user lands on
    // sign-in, where the second step can be taken, instead of retrying.
    final isUnfinishedSignIn =
        errorText.contains('twostepverificationrequired') ||
        errorText.contains('accountpendingapproval');

    if ((!isNetworkError &&
            (statusCode == 400 ||
                statusCode == 401 ||
                statusCode == 403 ||
                errorText.contains('401 unauthorized') ||
                errorText.contains('authentication failed'))) ||
        isInvalidSavedToken ||
        isUnfinishedSignIn ||
        isBrowserSignInEnded) {
      // A confirmed auth failure means the saved secret is bad: clear it so it
      // isn't retried on every cold start (the background bootstrap path turns a
      // bare `false` into a generic unauthenticated state otherwise). Only bail
      // without cleanup when a newer auth attempt has superseded this (stale)
      // background task.
      if (!_canCommitAuth(canCommit)) {
        DebugLogger.auth('Silent login ignored stale credential auth failure');
        return false;
      }

      // Only clear credentials if this is a real auth failure, not a network
      // issue — and only the exact credentials we attempted, so a concurrent
      // login that saved fresh credentials during this attempt isn't clobbered.
      final storage = ref.read(optimizedStorageServiceProvider);
      try {
        // Atomic compare-and-delete: clear only the exact credentials we tried,
        // so a concurrent login that saved fresh credentials isn't clobbered.
        final bool cleared;
        if (attemptedCredentials == null) {
          await storage.deleteSavedCredentials();
          cleared = true;
        } else {
          cleared = await storage.deleteSavedCredentialsIfMatches(
            attemptedCredentials,
          );
        }
        DebugLogger.auth(
          cleared ? 'Cleared invalid credentials after auth failure' : 'Skipped clearing credentials that changed during the auth attempt',
        );
      } catch (deleteError) {
        _logAuthenticationFailure(
          'silent-login-credential-clear-failed',
          deleteError,
        );
        errorMessage =
            '$errorMessage. Also failed to clear saved '
            'credentials; please clear Conduit credentials from '
            'system settings.';
      }

      // The bad credential is gone regardless; only publish the error state if a
      // newer auth attempt hasn't started during the delete await.
      if (!_canCommitAuth(canCommit)) {
        DebugLogger.auth(
          'Silent login cleared bad credentials but skipped stale state commit',
        );
        return false;
      }

      // Set credential error status to trigger login page
      _update(
        (current) => current.copyWith(
          status: AuthStatus.credentialError,
          error: errorMessage,
          isLoading: false,
          clearToken: true,
        ),
      );
      return false;
    } else if (isNetworkError) {
      DebugLogger.auth(
        'Silent login failed due to network error - keeping credentials',
      );
      if (publishNetworkErrors) {
        if (!_canCommitAuth(canCommit)) {
          DebugLogger.auth('Silent login ignored stale network failure');
          return false;
        }
        errorMessage = 'Connection issue - please check your network';
        _update(
          (current) => current.copyWith(
            status: AuthStatus.error,
            error: errorMessage,
            isLoading: false,
          ),
        );
      }
      return false;
    }

    // Unknown error type - treat as connection issue but keep credentials
    if (errorMessage.trim().isEmpty) {
      errorMessage = 'Connection issue - please try again shortly';
    }
    DebugLogger.auth(
      'Silent login failed with unknown error - keeping credentials',
    );
    if (publishNetworkErrors) {
      if (!_canCommitAuth(canCommit)) {
        DebugLogger.auth('Silent login ignored stale failure');
        return false;
      }
      _update(
        (current) => current.copyWith(
          status: AuthStatus.error,
          error: errorMessage,
          isLoading: false,
        ),
      );
    }
    return false;
  }

  /// Reset retry counter (called when user manually retries)
  void resetRetryCounter() {
    _retryResetGeneration++;
    _retryCount = 0;
    _lastRetryTime = null;
    DebugLogger.auth('Retry counter reset for manual retry');
  }

  /// Handle auth issues (called by API service)
  /// This shows connection issue page instead of logging out
  ///
  /// [kind] says why the request was turned away, when the interceptor said.
  /// A session Open WebUI itself refused ([AuthFailureKind.sessionRejected])
  /// that came from a browser sign-in is renewed in the background first:
  /// nothing shows unless that fails. A proxy's refusal never renews it.
  void onAuthIssue([AuthFailureKind? kind]) {
    final current = _current;
    final token = current.token;
    if (kind == AuthFailureKind.sessionRejected &&
        current.isAuthenticated &&
        token != null &&
        token.isNotEmpty) {
      unawaited(_renewBrowserSessionInBackground(token, rejected: true));
      return;
    }
    _publishAuthIssue();
  }

  void _publishAuthIssue() {
    DebugLogger.auth('Auth issue detected - showing connection issue page');
    // Don't clear token or user data - just set error state
    // The router will show connection issue page
    _update(
      (current) => current.copyWith(
        status: AuthStatus.error,
        error: 'Connection issue - please check your connection',
        clearError: false,
      ),
    );
  }

  /// Renews the active account's session [token] in the background, through
  /// the identity provider's refresh token, when its saved sign-in is a
  /// browser sign-in. Publishes nothing until a new session commits.
  ///
  /// [rejected] means the server refused [token]: a session not from a
  /// browser sign-in then shows the connection issue, and a failed renewal is
  /// handled as a silent sign-in's failure (the issue shows for a transient
  /// one, and the saved sign-in ends for good otherwise). Ahead of expiry, a
  /// failure changes nothing. Returns whether a new session committed.
  Future<bool> _renewBrowserSessionInBackground(
    String token, {
    required bool rejected,
  }) async {
    if (_renewingRejectedToken == token) {
      // Already being renewed. A refusal meanwhile is answered once that
      // renewal ends, unless it replaced the token.
      if (rejected) _renewingTokenRefused = true;
      return false;
    }
    _renewingRejectedToken = token;
    _renewingTokenRefused = rejected;
    // Read before the saved sign-in is: a sign-in begun while it is read
    // owns what comes next.
    final startRevision = _authAttemptRevision;
    final startSafetyEpoch = _sessionSafetyEpoch;
    int? claimRevision;
    try {
      final storage = ref.read(optimizedStorageServiceProvider);
      final saved = await _savedBrowserSignIn(storage);
      if (!ref.mounted ||
          _current.token != token ||
          _authAttemptRevision != startRevision) {
        return false;
      }
      if (saved == null) {
        if (rejected) _publishAuthIssue();
        return false;
      }

      bool canCommit() {
        if (!ref.mounted) return false;
        final claimed = claimRevision;
        if (claimed != null) return !_authAttemptSuperseded(claimed);
        return _authAttemptRevision == startRevision &&
            _sessionSafetyEpoch == startSafetyEpoch &&
            _current.token == token;
      }

      bool claimCommit() {
        // A browser sign-in under way owns what comes next. Coming back
        // from its browser resumes the app, which renews.
        if (_browserSignInsUnderWay > 0 || !canCommit()) return false;
        claimRevision = _beginAuthAttempt();
        return true;
      }

      if (!rejected) {
        var committed = false;
        try {
          committed = await _performSilentLoginAttempt(
            savedCredentials: saved,
            canCommit: canCommit,
            claimCommit: claimCommit,
            renewBrowserSignIn: true,
          );
        } catch (error) {
          _logAuthenticationFailure(
            'browser-session-early-renewal-failed',
            error,
          );
        } finally {
          final claimed = claimRevision;
          if (claimed != null && _current.token == token) {
            _resolveAbortedAuthAttempt(claimed);
          }
        }
        return committed;
      }

      final committed = await _performSilentLoginInternal(
        showLoading: false,
        publishNetworkErrors: true,
        canCommit: canCommit,
        claimCommit: claimCommit,
        savedCredentialsSnapshot: saved,
        renewBrowserSignIn: true,
      );
      if (committed || !ref.mounted) return committed;
      final claimed = claimRevision;
      if (claimed != null) _resolveAbortedAuthAttempt(claimed);
      if (_current.status == AuthStatus.credentialError &&
          !_current.hasValidToken) {
        // The saved sign-in ended for good: the refused token goes with it.
        _updateApiServiceToken(null);
        try {
          await storage.deleteAuthTokenIfMatches(token);
        } catch (error) {
          _logAuthenticationFailure('refused-token-delete-failed', error);
        }
      }
      return false;
    } finally {
      var refusedMeanwhile = false;
      if (_renewingRejectedToken == token) {
        refusedMeanwhile = !rejected && _renewingTokenRefused;
        _renewingRejectedToken = null;
        _renewingTokenRefused = false;
      }
      // The server refused the token while it was renewed ahead of expiry,
      // and it is still the one in use: answer the refusal as one, unless a
      // sign-in begun meanwhile owns what comes next.
      final attemptOwned =
          _authAttemptRevision == startRevision ||
          _authAttemptRevision == claimRevision;
      if (refusedMeanwhile &&
          attemptOwned &&
          ref.mounted &&
          _current.token == token) {
        unawaited(_renewBrowserSessionInBackground(token, rejected: true));
      }
    }
  }

  /// Whether the active account's saved sign-in is a browser sign-in with a
  /// session to renew it with. False when either cannot be read.
  Future<bool> _canRenewBrowserSignIn() async {
    final storage = ref.read(optimizedStorageServiceProvider);
    final saved = await _savedBrowserSignIn(storage);
    final accountId = saved?['serverId'];
    if (accountId == null || accountId.isEmpty) return false;
    try {
      return await storage.browserSignInSessionFor(accountId) != null;
    } catch (error) {
      _logAuthenticationFailure('browser-session-read-failed', error);
      return false;
    }
  }

  /// The active account's saved sign-in when it is a browser sign-in, or
  /// null, also when it cannot be read.
  Future<Map<String, String>?> _savedBrowserSignIn(
    OptimizedStorageService storage,
  ) async {
    try {
      final saved = await storage.getSavedCredentialsStrict();
      return saved?['authType'] == AuthTypes.ssoBrowser ? saved : null;
    } catch (error) {
      _logAuthenticationFailure('saved-sign-in-read-failed', error);
      return null;
    }
  }

  /// Deletes, and revokes, browser sign-in sessions an operation interrupted
  /// part-way left behind. Once per process, after the first restore.
  void _sweepOrphanBrowserSessionsOnce() {
    if (_browserSessionSweepStarted) return;
    _browserSessionSweepStarted = true;
    unawaited(_sweepOrphanBrowserSessions());
  }

  Future<void> _sweepOrphanBrowserSessions() async {
    try {
      final storage = ref.read(optimizedStorageServiceProvider);
      final swept = await storage.sweepOrphanBrowserSignInSessions();
      if (swept.isEmpty || !ref.mounted) return;
      final routes = await _accountRoutes(storage);
      await _revokeBrowserSessions([
        for (final entry in swept)
          (session: entry.session, route: routes[entry.accountId]),
      ]);
    } catch (error) {
      _logAuthenticationFailure('browser-session-sweep-failed', error);
    }
  }

  /// Checks the session a connection issue kept, on the address its server
  /// is reached through now, and signs back in only if the server accepts
  /// it there as the same user. Anything else leaves the issue shown and the
  /// session kept, for Retry. Returns whether it signed back in.
  ///
  /// A proxy turning requests away shows a connection issue. A check of the
  /// server's addresses moving to another one asks for this: the client is
  /// rebuilt for it, and nothing else would look at the session again.
  /// Once for each issue: an address refusing the session too would move
  /// the server back, and the check there would be refused again.
  Future<bool> recheckSessionAfterRouteChange() async {
    final kept = _current;
    final token = kept.token;
    final user = kept.user;
    if (_connectionIssueRechecked ||
        kept.status != AuthStatus.error ||
        token == null ||
        token.isEmpty ||
        user == null) {
      return false;
    }
    _connectionIssueRechecked = true;
    final (:accepted, :error) = await _checkKeptSession(token, user);
    if (accepted) {
      DebugLogger.auth('session-rechecked-on-new-route', scope: 'auth/state');
    } else if (error != null) {
      _logAuthenticationFailure('session-recheck-on-new-route-failed', error);
    }
    return accepted;
  }

  /// The connection issue's Retry, for a session the issue kept: the server
  /// is asked about it before it is shown signed in again.
  ///
  /// [refresh] trusts a stored token at once and checks it in the
  /// background, as a launch should. On a Retry that showed the session
  /// signed in while the server, or a proxy in front of it, still turned it
  /// away, until the check came back. Here the server taking the session
  /// as the same user signs back in, and Open WebUI's own 401 or 403 ends
  /// the session as any refused token does. Any other answer leaves the
  /// issue shown with the session kept: a proxy's sign-in page, even one
  /// sent with a 401 or 403, refuses the route and not the token, as the
  /// API client reads it everywhere else; so does a dropped connection or
  /// an answer that never finished. Only a connection that could not be
  /// opened at all (refused, unreachable, or timed out while connecting:
  /// offline) is refreshed as before, as on launch, and so is an issue with
  /// no session kept.
  Future<void> retryConnectionIssue() async {
    final kept = _current;
    final token = kept.token;
    final user = kept.user;
    if (kept.status != AuthStatus.error ||
        token == null ||
        token.isEmpty ||
        user == null) {
      await refresh();
      return;
    }
    final attemptRevision = _authAttemptRevision;
    final safetyEpoch = _sessionSafetyEpoch;
    final (:accepted, :error) = await _checkKeptSession(token, user);
    if (accepted || error == null) return;
    // A newer sign-in attempt may have started while the answer came back
    // (a refresh keeps the token while it runs): the answer is then this
    // Retry's alone, and the newer attempt is left to finish.
    if (!ref.mounted ||
        _authAttemptRevision != attemptRevision ||
        _sessionSafetyEpoch != safetyEpoch ||
        _current.status != AuthStatus.error ||
        _current.token != token) {
      return;
    }
    final proxyPage =
        error is DioException &&
        error.response != null &&
        answeredWithWebPage(error.response!.headers);
    if (!proxyPage && isConfirmedAuthFailure(error)) {
      await onTokenInvalidated();
      return;
    }
    if (error is DioException &&
        error.response == null &&
        (error.type == DioExceptionType.connectionError ||
            error.type == DioExceptionType.connectionTimeout)) {
      // No connection could be opened (a network that drops the packets
      // times out connecting): offline, refreshed as on launch.
      await refresh();
      return;
    }
    _logAuthenticationFailure('connection-issue-retry-refused', error);
  }

  /// Asks the server whether it takes [token] as [user], kept by the
  /// connection issue shown now; signs back in when it does. [error] is the
  /// server's refusal, when the check got that far; neither is set when the
  /// session or the client changed meanwhile.
  Future<({bool accepted, Object? error})> _checkKeptSession(
    String token,
    User user,
  ) async {
    final attemptRevision = _authAttemptRevision;
    final safetyEpoch = _sessionSafetyEpoch;
    bool stillKept() =>
        ref.mounted &&
        _authAttemptRevision == attemptRevision &&
        _sessionSafetyEpoch == safetyEpoch &&
        _current.status == AuthStatus.error &&
        _current.token == token;
    const notAsked = (accepted: false, error: null);
    Object? asked;
    try {
      // The client follows the address moved to once this settles.
      await ref.read(activeServerProvider.future);
      if (!stillKept()) return notAsked;
      final api = ref.read(apiServiceProvider);
      if (api == null || api.authToken != token) return notAsked;
      asked = api;
      final accepted = await api.getCurrentUser(
        suppressAuthFailureNotification: true,
        authSnapshot: api.captureAuthSnapshot(),
      );
      // An address moved to meanwhile has not been asked: the answer speaks
      // only for the client that got it.
      if (!stillKept() ||
          !identical(ref.read(apiServiceProvider), api) ||
          accepted.id != user.id) {
        return notAsked;
      }
      _recordValidatedIdentity(token, accepted);
      _update(
        (current) => current.copyWith(
          status: AuthStatus.authenticated,
          user: accepted,
          isLoading: false,
          clearError: true,
        ),
        cache: true,
      );
      return (accepted: true, error: null);
    } catch (error) {
      // As with an acceptance, a refusal speaks only for the client that
      // got it: an address moved to meanwhile has not been asked.
      if (!stillKept() ||
          (asked != null && !identical(ref.read(apiServiceProvider), asked))) {
        return notAsked;
      }
      return (accepted: false, error: error);
    }
  }

  /// Handle token invalidation (called by API service for explicit token expiry)
  /// This is only used when we need to clear the token for re-login attempts
  Future<void> onTokenInvalidated() async {
    // Capture the token being rejected up-front — synchronously, before any
    // await or revision bump — so every cleanup path below deletes only THIS
    // token and never a fresh one that a concurrent foreground login may have
    // already saved through `_authStateLock`.
    final rejectedToken = _current.hasValidToken ? _current.token : null;
    final silentLoginWasInProgress = _silentLoginFuture != null;
    // Claim ownership before publishing tokenExpired: synchronous listeners
    // may start a replacement login, and that newer attempt must supersede
    // this cleanup rather than being superseded by a later revision bump.
    final claimedAttemptRevision = silentLoginWasInProgress
        ? null
        : _beginAuthAttempt();

    if (rejectedToken != null && rejectedToken.isNotEmpty) {
      _publishTokenlessAuthRejection(
        status: AuthStatus.tokenExpired,
        error: 'Session expired - please sign in again',
        isLoading: false,
      );
    }
    if (!ref.mounted) return;

    // Coalesce onto an in-flight silent re-login (a prior invalidation, a manual
    // retry, or bootstrap). Bumping the attempt revision here would mark that
    // running login stale, and the logic below would then skip starting a
    // replacement (reloginInProgress) — dead-ending in tokenExpired even though
    // valid saved credentials are available. Let the running login resolve.
    //
    // But still clear the REJECTED token before coalescing: that in-flight login
    // may have been started by a manual/bootstrap flow that won't run the
    // invalidation cleanup, and if it ultimately fails the bad token would
    // otherwise linger and be restored on the next cold start. Value-matched so
    // we never clobber a fresh token the in-flight login may have just saved.
    if (_silentLoginFuture != null) {
      if (rejectedToken != null && rejectedToken.isNotEmpty) {
        try {
          await ref
              .read(optimizedStorageServiceProvider)
              .deleteAuthTokenIfMatches(rejectedToken);
        } catch (error) {
          _logAuthenticationFailure('token-delete-failed', error);
        }
      }
      DebugLogger.auth(
        'Token invalidated while a silent re-login is in progress; cleared '
        'the rejected token and coalesced onto it',
      );
      return;
    }
    final attemptRevision = claimedAttemptRevision!;
    var maxRetriesReached = false;
    // A new retry-window mutation owns its delayed reset. Timers left behind by
    // an older burst must never clear failures accumulated after a manual retry
    // or a later token invalidation.
    final retryResetGeneration = ++_retryResetGeneration;
    // Prevent infinite retry loops
    final now = DateTime.now();
    if (_lastRetryTime != null &&
        now.difference(_lastRetryTime!).inSeconds < 5) {
      _retryCount++;
      if (_retryCount >= _maxRetries) {
        DebugLogger.auth(
          'Max retry attempts reached - stopping silent re-login',
        );
        maxRetriesReached = true;
        // Reset after 30 seconds to allow manual retry
        unawaited(
          resetAuthRetryStateWhenCurrent(
            delay: Future<void>.delayed(const Duration(seconds: 30)),
            scheduledGeneration: retryResetGeneration,
            currentGeneration: () => _retryResetGeneration,
            reset: () {
              _retryCount = 0;
              _lastRetryTime = null;
            },
          ),
        );
      }
    } else {
      // Reset counter if enough time has passed
      _retryCount = 0;
    }
    _lastRetryTime = now;

    // Avoid spamming logs if multiple requests invalidate at once
    final reloginInProgress = _silentLoginFuture != null;
    if (!reloginInProgress && !maxRetriesReached) {
      DebugLogger.auth(
        'Auth token invalidated - attempting silent re-login (attempt ${_retryCount + 1}/$_maxRetries)',
      );
    }

    final storage = ref.read(optimizedStorageServiceProvider);
    try {
      // Value-matched delete: only remove the rejected token, never a fresh one
      // a concurrent foreground login may have saved between this 401 arriving
      // and the lock-serialised delete running (which would otherwise leave the
      // app authenticated in memory but with no stored token).
      if (rejectedToken != null && rejectedToken.isNotEmpty) {
        await storage.deleteAuthTokenIfMatches(rejectedToken);
      }
    } catch (e) {
      _logAuthenticationFailure('token-delete-failed', e);
    }
    if (_authAttemptSuperseded(attemptRevision)) {
      DebugLogger.auth('Token invalidation ignored after a newer auth attempt');
      return;
    }

    try {
      await storage.clearUserScopedAuthData();
      DebugLogger.auth('Cleared invalidated token from secure storage');
    } catch (e) {
      _logAuthenticationFailure('user-auth-cache-clear-failed', e);
    }
    if (_authAttemptSuperseded(attemptRevision)) {
      DebugLogger.auth('Token invalidation cleanup lost auth ownership');
      return;
    }
    _updateApiServiceToken(null);
    _lastTransactionalSessionRevision = null;

    _update(
      (current) => current.copyWith(
        status: maxRetriesReached ? AuthStatus.error : AuthStatus.tokenExpired,
        error: maxRetriesReached
            ? 'Connection issue - please retry manually'
            : 'Session expired - please sign in again',
        clearToken: true,
        clearUser: true,
        isLoading: false,
      ),
    );

    if (maxRetriesReached) return;

    // Attempt silent re-login if credentials are available
    final hasCredentials = await storage.getSavedCredentials() != null;
    if (_authAttemptSuperseded(attemptRevision)) {
      DebugLogger.auth(
        'Token invalidation re-login skipped after a newer auth attempt',
      );
      return;
    }
    if (hasCredentials && !reloginInProgress) {
      DebugLogger.auth('Attempting silent re-login after token invalidation');
      final success = await silentLogin();
      if (success) {
        // Reset retry counter on success
        _retryResetGeneration++;
        _retryCount = 0;
        _lastRetryTime = null;
      }
    }
  }

  /// Publishes a tokenless state after logout cleanup.
  ///
  /// With [markerRetired], storage has already cleared the persisted marker
  /// in its hold: nothing more is written to it (a write in flight would read
  /// as a crashed sign-out to a refresh), and only the live suppression is
  /// released, unless a newer request owns the fence.
  void _publishTokenlessLogout({
    required bool durableAuthDataCleared,
    bool markerRetired = false,
    String? error,
  }) {
    final safeState = AuthState(
      status: AuthStatus.unauthenticated,
      isLoading: false,
      error: error,
    );
    _lastSettledState = safeState;
    _lastTransactionalSessionRevision = null;
    _cacheManager.clearAuthCache();
    _set(safeState);
    _updateApiServiceToken(null);
    if (markerRetired) {
      final fence = ref.read(incompleteLogoutFenceProvider.notifier);
      if (!fence.desiredSuppressed && !_incompleteSignOutMarkerStored()) {
        _setIncompleteLogoutFenceInMemory(false);
      }
    } else if (durableAuthDataCleared) {
      _clearIncompleteLogoutFenceAfterTokenlessCleanup();
    } else {
      _setIncompleteLogoutFenceInMemory(true);
    }
    ref.invalidate(serverConfigsProvider);
    ref.invalidate(activeServerProvider);
    ref.invalidate(apiServiceProvider);
  }

  /// Signs out of the account in use, keeping its record to sign in to
  /// again (after a password change, say). Only the session ends: what is
  /// stored here for the account (its chats, drafts, notes and unsent
  /// changes) stays for that sign-in. Its posted notifications go with the
  /// session, as with any other sign-out.
  Future<void> logout() async {
    // Read before anything is awaited, as the logout itself reads it.
    final accountId = _accountLeftByPlainLogout();
    // Revocation markers stay while this runs: see [_runLogout].
    _activeLogoutOperations++;
    final bool signedOut;
    try {
      signedOut = await _signOutSession(accountId);
    } finally {
      _activeLogoutOperations--;
    }
    if (accountId != null && signedOut) notifyHostSignedOut(ref, accountId);
  }

  /// Signs [accountId]'s session out: off this device first, then at its
  /// server.
  ///
  /// What the server needs (the client's config, with its custom headers,
  /// proxy cookie and client certificate, and the token) is captured before
  /// anything is awaited. Storage then takes the session off the device in
  /// one hold of the lock every change of the account in use takes, wherever
  /// a switch, an add, a merge or a park has put it by then, and nothing of
  /// any other account (see [OptimizedStorageService.signOutSession]). Only
  /// then is the server asked to end it, once, from what was captured: its
  /// answer, or none, changes nothing on the device. The state is published
  /// signed out after that answer, as it always was.
  ///
  /// Returns false when nothing of the account was signed out here: it
  /// yielded to a newer sign-in, as a sign-out always has, or the account
  /// signed in again since and that session owns auth.
  Future<bool> _signOutSession(String? accountId) async {
    final logoutApi = ref.read(apiServiceProvider);
    final logoutAuthSnapshot = logoutApi?.captureAuthSnapshot();
    var serverConfig = logoutApi?.serverConfig;
    final clientToken = logoutApi?.authToken;
    var token = clientToken;
    final storage = ref.read(optimizedStorageServiceProvider);
    final fence = ref.read(incompleteLogoutFenceProvider.notifier);
    // The bearer is being ended from here on, before anything is awaited: a
    // sign-in that commits it again meanwhile (a server that issues the same
    // token) is refused at publication, and is never a newer session that
    // keeps this one stored.
    _rememberRemotelyRevokedToken(token);
    _dropRetryableBrowserGrant();
    final attemptRevision = _beginAuthAttempt();
    _update(
      (current) =>
          current.copyWith(status: AuthStatus.loading, isLoading: true),
    );
    // Queued before any newer auth route can construct a WebView: entry
    // points serialize behind it. A host without a WebView has nothing to
    // purge: cleared.
    final cookieJar = ref.read(cookieJarProvider);
    final webViewDataClear = cookieJar.clearAll().then(
      (cleared) => cleared || !cookieJar.isSupported,
    );
    // Awaited in the hold, unless the sign-out yields first: its failure is
    // then the newer sign-in's to meet, never unhandled.
    webViewDataClear.ignore();
    // Renewals of the account wait until it is cleared: a renewal running
    // has rotated its refresh token, and the clear must take the rotated one
    // for it to be revoked.
    final renewalsHeld = accountId == null
        ? null
        : _holdBrowserRenewals([accountId]);
    // Waited on below, after other waits: a hold that fails meanwhile is
    // handled there, not reported as unhandled.
    renewalsHeld?.ignore();
    // The session's server, read before anything else is awaited: a merge
    // meanwhile can remove the account, not where its session is held.
    String? serverId;
    if (accountId != null) {
      try {
        serverId = (await storage.getOpenWebUiRegistryStrict())
            .account(accountId)
            ?.serverId;
      } catch (error) {
        _logAuthenticationFailure('sign-out-server-read-failed', error);
      }
      // With no client to read them from (the server reloading, or a switch
      // that took the token off it), the account's config and saved token
      // come from storage: the server request needs a destination, and the
      // clear the token it began with. A read that fails leaves them unknown.
      if (token == null || token.isEmpty || serverConfig == null) {
        try {
          final saved = await storage.savedSessionFor(accountId);
          serverConfig ??= saved.config;
          if (token == null || token.isEmpty) {
            token = saved.token;
            _rememberRemotelyRevokedToken(token);
          }
        } catch (error) {
          _logAuthenticationFailure('sign-out-session-read-failed', error);
        }
      }
    }

    // Nothing before the clear can keep it from running: each wait here is
    // guarded on its own.
    try {
      // While the session is still stored: the push subscription is removed
      // from its server with the account's own token. Bounded.
      final pushHook = ref.read(pushSignOutHookProvider);
      if (serverConfig != null && pushHook.inUse) {
        await pushHook.beforeOpenWebUiSignOut(serverConfig.id);
      }
    } catch (error) {
      _logAuthenticationFailure('push-sign-out-failed', error);
    }
    try {
      await renewalsHeld;
    } catch (error) {
      _logAuthenticationFailure('browser-renewal-hold-failed', error);
    }
    // As a sign-out always has: a sign-in begun meanwhile is given a moment
    // to commit (bounded), so the hold below yields to it instead of clearing
    // what it has staged.
    await _waitForNewerAuthAttemptToSettle(
      attemptRevision,
      remotelyRevokedToken: token,
    );
    SignOutSessionResult cleared;
    var yielded = false;
    try {
      cleared = await storage.signOutSession(
        accountId: accountId,
        serverId: serverId,
        token: token,
        // Asked once, as the hold begins: yielding, nothing here is
        // touched, as a sign-out always yielded.
        newerSessionCommitted: () =>
            yielded = _newerCommittedSessionOwnsAuthData(
              attemptRevision,
              remotelyRevokedToken: token,
            ),
        markIncomplete: () => fence.persist(true, publishState: false),
        retireMarker: () => fence.persist(false, publishState: false),
        markerFound: _incompleteSignOutMarkerStored,
        webViewPurge: webViewDataClear,
      );
    } catch (error) {
      // Storage could not say what it cleared. Fail safe, as a sign-out
      // always has: the marker kept, so a refresh or the next start clears
      // every saved sign-in rather than restoring this one.
      cleared = (inUse: true, token: null, error: error);
      try {
        await fence.persist(true, publishState: false);
      } catch (persistError) {
        _logAuthenticationFailure('logout-fence-persist-failed', persistError);
      }
    } finally {
      if (renewalsHeld != null) {
        unawaited(
          renewalsHeld.then(
            (release) => release(),
            onError: (Object _, StackTrace _) {},
          ),
        );
      }
    }

    // Only now is the server asked to end the session: once, never again.
    // The live client makes the call while it still holds the session it
    // held when this began, as it always has: bound to that session, it never
    // ends a newer one (with no bearer, its interceptor refuses the request
    // before sending it, as it always did). A move of the account in use
    // closes that client, and a closed client sends nothing; then the token
    // (read from storage as the sign-out began, or found by the clear, when
    // there was no client or a switch had taken it off the client) goes
    // through a client of its own built from that config: that one request,
    // with that session's proxy cookie. Without a bearer there is nothing it
    // could send.
    // The newest token of the session storage cleared (renewed since the
    // sign-out began, perhaps): it ends the session at the server.
    final ended = token != null && token.isNotEmpty
        ? latestOfSession(token, cleared.token)
        : cleared.token;
    final liveClientClosed = logoutApi?.isDisposed ?? false;
    if (logoutApi != null &&
        !liveClientClosed &&
        logoutAuthSnapshot != null &&
        logoutApi.authSnapshotIsCurrent(logoutAuthSnapshot) &&
        (ended == null || sameOpenWebUiSession(ended, clientToken))) {
      _rememberRemotelyRevokedToken(ended);
      try {
        await logoutApi.logout(authSnapshot: logoutAuthSnapshot);
      } catch (error) {
        _logAuthenticationFailure('server-logout-failed', error);
      }
    } else if (ended != null && serverConfig != null) {
      await _endSignedOutSessionAtServer(config: serverConfig, token: ended);
    }
    // Memory holds the session this ended only with its token on its
    // server: another server's account can hold the same token string. The
    // saved servers are read first; the account in use and the bearer are
    // read at the moment of each decision, nothing awaited in between.
    var registry = await _registryForSignOut(storage);
    bool holdsEnded(String? bearer) =>
        ended != null &&
        sameOpenWebUiSession(bearer, ended) &&
        _accountInUseIsOnServer(registry, serverId);

    Object? revokedCopyError;
    // The attempt that committed a renewal of the session this ended, which
    // a 0.14.2 token names: never a sign-in, so this sign-out's own.
    int? renewedAt;
    if (ref.mounted &&
        _newerCommittedSessionReusesRevokedToken(attemptRevision, ended) &&
        holdsEnded(_current.token)) {
      if (openWebUiSessionKey(ended) != ended) renewedAt = _authAttemptRevision;
      // A server that issues the same token again may have handed it to a
      // sign-in that committed meanwhile: the server has just ended it, so
      // it goes from storage as well as from memory.
      _sanitizeRevokedCommittedSession(ended);
      try {
        final again = await storage.signOutSession(
          accountId: accountId,
          serverId: serverId,
          token: ended,
          newerSessionCommitted: () => false,
          byIdIfNotFound: false,
          markIncomplete: () => fence.persist(true, publishState: false),
          retireMarker: () => fence.persist(false, publishState: false),
          markerFound: _incompleteSignOutMarkerStored,
        );
        revokedCopyError = again.error;
      } catch (error) {
        revokedCopyError = error;
        try {
          await fence.persist(true, publishState: false);
        } catch (_) {}
      }
      if (revokedCopyError != null) {
        _logAuthenticationFailure(
          'revoked-session-clear-failed',
          revokedCopyError,
        );
      }
    }

    final complete = cleared.error == null && revokedCopyError == null;
    if (cleared.error case final error?) {
      _logAuthenticationFailure('logout-clear-incomplete', error);
    }

    registry = await _registryForSignOut(storage);
    final newerOwns = _newerCommittedSessionOwnsAuthData(
      attemptRevision,
      remotelyRevokedToken: holdsEnded(_current.token) ? ended : null,
    );
    final superseded =
        _authAttemptSuperseded(attemptRevision) &&
        _authAttemptRevision != renewedAt;
    if (!ref.mounted) {
      // Nothing left to publish to.
    } else if (newerOwns) {
      // A sign-in since owns auth: its state and its client are its own.
      // What this sign-out left undone, the marker holds.
    } else if (!complete &&
        (!superseded ||
            _incompleteSignOutMarkerStored())) {
      // As a sign-out that could not finish always has ended: signed out,
      // the marker kept for the crash recovery, and told so. One a later
      // attempt has superseded whose marker is gone (a later sign-out or
      // refresh finished what it left) shows nothing over that; the live
      // client is still dealt with below.
      _publishTokenlessLogout(
        durableAuthDataCleared: false,
        error: 'Sign out did not finish. Please try again.',
      );
    } else if (!superseded && !cleared.inUse) {
      // Another account was in use by then (a switch already under way when
      // the sign-out began): show it as storage holds it.
      await refresh();
    } else if (!superseded) {
      // Storage cleared the marker with the session; the live fence an
      // earlier failure set is released with it, as a sign-out always did.
      _publishTokenlessLogout(durableAuthDataCleared: true, markerRetired: true);
    } else if ((cleared.inUse &&
            identical(ref.read(apiServiceProvider), logoutApi)) ||
        holdsEnded(_current.token) ||
        holdsEnded(ref.read(apiAuthTokenMirrorProvider))) {
      // A newer attempt that has not committed (one that failed, a switch
      // back to this account, a client rebuilt for another route) keeps its
      // state; memory still carries the session just cleared, in the client
      // it began with or in whichever client now holds its token, until it
      // is rebuilt. Another account's client holds neither.
      _lastTransactionalSessionRevision = null;
      _cacheManager.clearAuthCache();
      _update(
        (current) => current.copyWith(
          status: current.isAuthenticated
              ? AuthStatus.tokenExpired
              : current.status == AuthStatus.loading ||
                    current.status == AuthStatus.initial
              ? AuthStatus.unauthenticated
              : current.status,
          error: current.isAuthenticated
              ? 'Session expired - please sign in again'
              : current.error,
          clearToken: true,
          clearUser: true,
          isLoading: false,
        ),
      );
      _updateApiServiceToken(null);
      logoutApi?.setCookieCustomHeaderSuppressed(true);
      ref.invalidate(serverConfigsProvider);
      ref.invalidate(activeServerProvider);
      ref.invalidate(apiServiceProvider);
    }

    // Signed out here, unless the sign-out yielded (nothing of it was
    // cleared, as a sign-out always yielded) or the account has signed in
    // again since and that session owns auth now: what the host shows for it
    // is the new session's. Read now, as the caller tells the host at once.
    final signedInAgain =
        ref.mounted &&
        _newerCommittedSessionOwnsAuthData(
          attemptRevision,
          remotelyRevokedToken: holdsEnded(_current.token) ? ended : null,
        ) &&
        PreferencesStore.getString(PreferenceKeys.activeServerId) == accountId;
    return !yielded && !signedInAgain;
  }

  /// The saved servers, for telling which server the account in use is on;
  /// null when they could not be read.
  Future<OpenWebUiRegistry?> _registryForSignOut(
    OptimizedStorageService storage,
  ) async {
    try {
      return await storage.getOpenWebUiRegistryStrict();
    } catch (_) {
      return null;
    }
  }

  /// Whether the account in use now is on [serverId], the signed-out
  /// session's server, by [registry]. Unknown counts as on it: no server or
  /// registry, no account in use, or an account the registry does not know.
  /// One added since it was read cannot hold the signed-out token: a sign-in
  /// committing that token is refused while the sign-out runs.
  bool _accountInUseIsOnServer(OpenWebUiRegistry? registry, String? serverId) {
    if (serverId == null || registry == null) return true;
    final active = PreferencesStore.getString(PreferenceKeys.activeServerId);
    if (active == null || active.isEmpty) return true;
    final inUse = registry.account(active)?.serverId;
    return inUse == null || inUse == serverId;
  }


  /// The marker of a sign-out that could not finish, as stored.
  static bool _incompleteSignOutMarkerStored() =>
      PreferencesStore.getBool(PreferenceKeys.incompleteLogoutFence) == true;

  /// The account a plain logout leaves: the one in use, else the one stored
  /// as active while that is still loading. A refresh keeps the account it
  /// is leaving as its value until then, so loading is what tells.
  String? _accountLeftByPlainLogout() {
    final storedActiveId = PreferencesStore.getString(
      PreferenceKeys.activeServerId,
    );
    final activeServer = ref.read(activeServerProvider);
    return (activeServer.isLoading ? null : activeServer.asData?.value?.id) ??
        (storedActiveId == null || storedActiveId.isEmpty
            ? null
            : storedActiveId);
  }

  /// Signs out and wipes all local app data. When [keepServerDetails] is true,
  /// sanitized Open WebUI connection settings are restored after the wipe.
  Future<FullAppDataClearOutcome> logoutAndClearAppData({
    required bool keepServerDetails,
    required Future<void> Function() beforeClear,
  }) {
    return _runLogout(
      keepServerDetails: keepServerDetails,
      beforeFullAppDataClear: beforeClear,
    );
  }

  Future<FullAppDataClearOutcome> _runLogout({
    required bool keepServerDetails,
    Future<void> Function()? beforeFullAppDataClear,
  }) async {
    // While this counter is non-zero, `_acceptFreshlyIssuedServerToken` must
    // not drop revocation markers: the remote sign-out may still revoke the
    // captured bearer, and same-token resurrection has to stay rejected until
    // this logout's cleanup and ownership arbitration have fully settled.
    _activeLogoutOperations++;
    try {
      return await _logoutInternal(
        keepServerDetails: keepServerDetails,
        beforeFullAppDataClear: beforeFullAppDataClear,
      );
    } finally {
      _activeLogoutOperations--;
    }
  }

  Future<FullAppDataClearOutcome> _logoutInternal({
    required bool keepServerDetails,
    Future<void> Function()? beforeFullAppDataClear,
  }) async {
    // Capture the exact client/session synchronously. Persisting the restart
    // fence can yield long enough for another login to rotate the shared API
    // token; the eventual remote sign-out must never adopt that newer token.
    final logoutApi = ref.read(apiServiceProvider);
    final logoutAuthSnapshot = logoutApi?.captureAuthSnapshot();
    final logoutToken = logoutApi?.authToken;
    // Signing out of every account revokes every browser sign-in session
    // itself.
    _dropRetryableBrowserGrant();

    final attemptRevision = _beginAuthAttempt();
    _update(
      (current) =>
          current.copyWith(status: AuthStatus.loading, isLoading: true),
    );
    // Queue the shared WKWebView/Android WebView purge before any newer auth
    // route can construct a WebView. Entry points serialize behind this future,
    // and tokenless route publication below waits for it to complete.
    final cookieJar = ref.read(cookieJarProvider);
    final webViewDataClear = cookieJar.clearAll();

    var durableAuthDataCleared = false;
    var suppressionMarkerPersisted = false;
    var remoteLogoutAttempted = false;
    var fullAppDataClearPrepared = false;
    var fullAppDataClearAttempted = false;
    var completeLocalCleanup = false;
    var finalizationYieldedOwnership = false;
    Object? terminalFailure;
    // Tailscale writes node keys from its own thread: it is stopped before
    // the wipe, and started again if the wipe does not happen.
    var tailscaleStoppedForWipe = false;
    var tailscaleWiped = false;

    // The token whose session this ends, for telling a sign-in since from
    // it: once the server may have been told to end it, and a 0.14.2 token
    // at once, as a commit of its session is a renewal of it, never a
    // sign-in. The attempt that committed such a renewal is this one's own.
    String? endedSession() =>
        remoteLogoutAttempted || openWebUiSessionKey(logoutToken) != logoutToken
        ? logoutToken
        : null;
    int? renewedAt;

    Future<bool> clearAuthDataForCurrentOwnership() async {
      final storage = ref.read(optimizedStorageServiceProvider);
      while (true) {
        final revokedToken = endedSession();
        await _waitForNewerAuthAttemptToSettle(
          attemptRevision,
          remotelyRevokedToken: revokedToken,
        );
        if (_newerCommittedSessionOwnsAuthData(
          attemptRevision,
          remotelyRevokedToken: revokedToken,
        )) {
          return false;
        }

        // A newer transaction may have cleared the original marker before the
        // remote POST returned. Re-arm it from the current ownership decision
        // so failed Keychain cleanup remains fail-closed across restart.
        try {
          suppressionMarkerPersisted = await ref
              .read(incompleteLogoutFenceProvider.notifier)
              .persist(true);
        } catch (error) {
          suppressionMarkerPersisted = false;
          _logAuthenticationFailure('logout-fence-rearm-failed', error);
        }
        // The checked fence write yields. A different-token transaction may
        // have committed while it was queued, and owns both durable auth data
        // and the live API client. Re-evaluate before mutating either one.
        if (_newerCommittedSessionOwnsAuthData(
          attemptRevision,
          remotelyRevokedToken: revokedToken,
        )) {
          return false;
        }
        _updateApiServiceToken(null);
        _setIncompleteLogoutFenceInMemory(true);

        if (!fullAppDataClearPrepared) {
          // Set first: a stop that fails still holds starts until resumed.
          tailscaleStoppedForWipe = true;
          await ref.read(tailscaleControllerProvider.notifier).stopForWipe();
          await beforeFullAppDataClear!.call();
          fullAppDataClearPrepared = true;
          await _waitForNewerAuthAttemptToSettle(
            attemptRevision,
            remotelyRevokedToken: revokedToken,
          );
          if (_newerCommittedSessionOwnsAuthData(
            attemptRevision,
            remotelyRevokedToken: revokedToken,
          )) {
            return false;
          }
        }

        final revokedCommitRevisionBeforeClear =
            _newerCommittedSessionReusesRevokedToken(
              attemptRevision,
              revokedToken,
            )
            ? _authAttemptRevision
            : null;
        fullAppDataClearAttempted = true;
        var cleared = true;
        try {
          cleared = await storage.clearAllIf(
            canClear: () => !_newerCommittedSessionOwnsAuthData(
              attemptRevision,
              remotelyRevokedToken: revokedToken,
            ),
            preserveServerDetails: keepServerDetails,
          );
        } finally {
          // A wipe that failed partway may have removed the node's keys:
          // Tailscale starts over off rather than on its cached copy.
          if (cleared) {
            tailscaleWiped = true;
            ref.read(tailscaleControllerProvider.notifier).resetAfterWipe();
          }
        }
        if (!cleared) return false;

        await _waitForNewerAuthAttemptToSettle(
          attemptRevision,
          remotelyRevokedToken: revokedToken,
        );
        if (!_newerCommittedSessionReusesRevokedToken(
          attemptRevision,
          revokedToken,
        )) {
          return true;
        }
        final resurrectedRevision = _authAttemptRevision;
        if (openWebUiSessionKey(revokedToken) != revokedToken) {
          renewedAt = resurrectedRevision;
        }
        _sanitizeRevokedCommittedSession(revokedToken);
        if (revokedCommitRevisionBeforeClear == resurrectedRevision) {
          // This exact transaction was already present when the locked clear
          // ran, so its durable token was covered by that clear.
          return true;
        }
        // A same-token transaction queued behind the clear and resurrected the
        // jti that the server just revoked. Re-arm and clear that transaction
        // as another locked iteration before publishing any local result.
        DebugLogger.auth('Logout clearing a resurrected revoked session');
      }
    }

    try {
      // Fence restoration durably before the remote request. The live client
      // keeps its credentials long enough to call the server logout endpoint,
      // but a process death from this point onward restarts signed out.
      try {
        suppressionMarkerPersisted = await ref
            .read(incompleteLogoutFenceProvider.notifier)
            .persist(true, publishState: false);
        if (!suppressionMarkerPersisted) {
          throw StateError('Incomplete logout fence could not be persisted.');
        }
      } catch (error, stackTrace) {
        _logAuthenticationFailure('logout-fence-persist-failed', error);
        Error.throwWithStackTrace(error, stackTrace);
      }

      // Call server logout if possible
      if (logoutApi != null) {
        try {
          // Once dispatched, the server may revoke the session even if the
          // client times out, is disposed, or never receives the response.
          // Treat this exact bearer as possibly revoked from this point on.
          remoteLogoutAttempted = true;
          if (logoutToken != null && logoutToken.isNotEmpty) {
            _recentlyRevokedTokens.remove(logoutToken);
            _recentlyRevokedTokens.add(logoutToken);
            if (_recentlyRevokedTokens.length > 8) {
              _recentlyRevokedTokens.removeAt(0);
            }
          }
          await logoutApi.logout(authSnapshot: logoutAuthSnapshot);
        } catch (e) {
          _logAuthenticationFailure('server-logout-failed', e);
        }
      }

      durableAuthDataCleared = await clearAuthDataForCurrentOwnership();
      if (!durableAuthDataCleared) {
        DebugLogger.auth('Logout cleanup yielded to a committed newer session');
        return FullAppDataClearOutcome.ownershipYielded;
      }

      DebugLogger.auth(
        keepServerDetails
            ? 'Logout complete - all app data cleared, server details preserved'
            : 'Logout complete - all app data cleared',
      );
    } catch (e) {
      _logAuthenticationFailure('logout-failed', e);
      if (keepServerDetails && fullAppDataClearAttempted) {
        // The broad wipe continues past individual storage failures. Repeating
        // it after a preservation failure would snapshot the already-cleared
        // server store and could falsely report that requested details survived.
        terminalFailure = e;
      } else {
        // Even if logout fails, clear local state where possible.
        try {
          durableAuthDataCleared = await clearAuthDataForCurrentOwnership();
          if (!durableAuthDataCleared) {
            DebugLogger.auth(
              'Logout retry yielded to a committed newer session',
            );
            return FullAppDataClearOutcome.ownershipYielded;
          }
        } catch (clearError) {
          _logAuthenticationFailure('logout-clear-failed', clearError);
          terminalFailure = clearError;
        }
      }
    } finally {
      if (tailscaleStoppedForWipe && !tailscaleWiped) {
        unawaited(
          ref
              .read(tailscaleControllerProvider.notifier)
              .resumeAfterSkippedWipe(),
        );
      }
      // A host with no browser surface has nothing to clear, so it is
      // trivially clean; only a real surface can fail to purge.
      var webViewDataCleared = !cookieJar.isSupported;
      try {
        final clearResult = await webViewDataClear;
        webViewDataCleared = !cookieJar.isSupported || clearResult;
        if (!webViewDataCleared) {
          terminalFailure ??= StateError(
            'The shared WebView session could not be cleared.',
          );
        }
      } catch (e) {
        terminalFailure ??= e;
        DebugLogger.warning(
          'webview-data-clear-failed',
          scope: 'auth/state',
          data: {'errorType': e.runtimeType.toString()},
        );
      }

      // A changed safety epoch alone does not supersede this logout. Logout is
      // the operation that can resolve an uncertain older session by clearing
      // auth data under the storage lock and retaining the restart fence when
      // that cleanup fails. Only a genuinely newer revision owns final state.
      final superseded =
          !ref.mounted ||
          (_authAttemptRevision != attemptRevision &&
              _authAttemptRevision != renewedAt);
      final newerCommitted = _newerCommittedSessionOwnsAuthData(
        attemptRevision,
        remotelyRevokedToken: endedSession(),
      );
      if (newerCommitted) {
        finalizationYieldedOwnership = true;
        DebugLogger.auth('Logout finalization yielded to a newer auth attempt');
      } else if (superseded) {
        // A newer attempt failed after the old logout was durably fenced. Do
        // not overwrite its error state, but finish revoking the old live
        // transport identity and independent WebView cookie store.
        _lastTransactionalSessionRevision = null;
        _cacheManager.clearAuthCache();
        _update((current) {
          if (current.isAuthenticated) {
            return current.copyWith(
              status: AuthStatus.tokenExpired,
              error: 'Session expired - please sign in again',
              clearToken: true,
              clearUser: true,
              isLoading: false,
            );
          }
          return current.copyWith(
            status:
                current.status == AuthStatus.loading ||
                    current.status == AuthStatus.initial
                ? AuthStatus.unauthenticated
                : current.status,
            clearToken: true,
            clearUser: true,
            isLoading: false,
          );
        });
        _updateApiServiceToken(null);
        _setIncompleteLogoutFenceInMemory(true);
        ref.invalidate(serverConfigsProvider);
        ref.invalidate(activeServerProvider);
        ref.invalidate(apiServiceProvider);
      } else {
        completeLocalCleanup = durableAuthDataCleared && webViewDataCleared;
        final fullyFenced = completeLocalCleanup || suppressionMarkerPersisted;
        _publishTokenlessLogout(
          durableAuthDataCleared: completeLocalCleanup,
          error: terminalFailure == null && fullyFenced
              ? null
              : 'Sign out did not finish. Please try again.',
        );
      }
    }
    if (finalizationYieldedOwnership) {
      return FullAppDataClearOutcome.ownershipYielded;
    }
    return classifyFullAppDataClearOutcome(
      completeLocalCleanup: completeLocalCleanup,
      clearAllAppData: true,
      durableAuthDataCleared: durableAuthDataCleared,
    );
  }

  bool _newerCommittedSessionOwnsAuthData(
    int logoutRevision, {
    String? remotelyRevokedToken,
  }) {
    final currentRevision = _authAttemptRevision;
    final current = _current;
    return currentRevision != logoutRevision &&
        _currentRevisionOwnsCommittedSession() &&
        (remotelyRevokedToken == null ||
            !sameOpenWebUiSession(current.token, remotelyRevokedToken));
  }

  bool _newerCommittedSessionReusesRevokedToken(
    int logoutRevision,
    String? remotelyRevokedToken,
  ) {
    if (remotelyRevokedToken == null) return false;
    final currentRevision = _authAttemptRevision;
    final current = _current;
    return currentRevision != logoutRevision &&
        _currentRevisionOwnsCommittedSession() &&
        sameOpenWebUiSession(current.token, remotelyRevokedToken);
  }

  /// Durable auth ownership is transactional metadata, not presentation
  /// state. A committed session remains the owner while the UI temporarily
  /// shows loading or a recoverable connection error, provided its revision,
  /// bearer, and user identity are still intact.
  bool _currentRevisionOwnsCommittedSession() {
    final current = _current;
    return _lastTransactionalSessionRevision == _authAttemptRevision &&
        current.hasValidToken &&
        current.user != null;
  }

  void _sanitizeRevokedCommittedSession(String? revokedToken) {
    if (!sameOpenWebUiSession(_current.token, revokedToken ?? '')) return;
    _lastTransactionalSessionRevision = null;
    _cacheManager.clearAuthCache();
    _update(
      (current) => current.copyWith(
        status: AuthStatus.tokenExpired,
        error: 'Session expired - please sign in again',
        clearToken: true,
        clearUser: true,
        isLoading: false,
      ),
    );
    _updateApiServiceToken(null);
  }

  Future<void> _waitForNewerAuthAttemptToSettle(
    int logoutRevision, {
    String? remotelyRevokedToken,
  }) async {
    var graceOver = false;
    final grace = Timer(_newerAuthAttemptSettleGrace, () {
      graceOver = true;
      _signalAuthChange();
    });
    try {
      while (ref.mounted && _authAttemptRevision != logoutRevision) {
        if (_newerCommittedSessionOwnsAuthData(
          logoutRevision,
          remotelyRevokedToken: remotelyRevokedToken,
        )) {
          return;
        }
        final current = _current;
        if (!current.isLoading &&
            current.status != AuthStatus.loading &&
            current.status != AuthStatus.initial) {
          return;
        }
        if (graceOver) {
          DebugLogger.warning(
            'newer-auth-attempt-settle-deadline-reached',
            scope: 'auth/state',
            data: {'graceMs': _newerAuthAttemptSettleGrace.inMilliseconds},
          );
          return;
        }
        await (_authChanged ??= Completer<void>()).future;
      }
    } finally {
      grace.cancel();
    }
  }

  /// Notes that the server accepted [token] as [user], so the storage
  /// barrier may carry that user's account database over to this token.
  void _recordValidatedIdentity(String token, User user) {
    if (!ref.mounted) return;
    ref
        .read(openWebUiValidatedIdentityLedgerProvider)
        .record(token: token, userId: user.id);
  }

  /// Preload the default model as soon as authentication succeeds.
  /// Update API service with current token
  void _updateApiServiceToken(String? token) {
    ref.read(apiAuthTokenMirrorProvider.notifier).set(token);
    final api = ref.read(apiServiceProvider);
    api?.updateAuthToken(token);
  }

  void _setIncompleteLogoutFenceInMemory(bool suppressed) {
    final api = ref.read(apiServiceProvider);
    api?.setCookieCustomHeaderSuppressed(suppressed);
    ref.read(incompleteLogoutFenceProvider.notifier).setSuppressed(suppressed);
  }

  void _clearIncompleteLogoutFenceAfterTokenlessCleanup() {
    final fence = ref.read(incompleteLogoutFenceProvider.notifier);

    Future<void> restoreFailedClear(
      Object error,
      StackTrace stack,
      int failedGeneration,
    ) async {
      _logAuthenticationFailure(
        'logout-fence-clear-failed',
        error,
        stackTrace: stack,
      );
      if (!ref.mounted ||
          !fence.desiredSuppressed ||
          !fence.ownsRequest(failedGeneration)) {
        return;
      }
      fence.setSuppressed(true);
      try {
        await fence.persist(true);
      } catch (restoreError, restoreStack) {
        _logAuthenticationFailure(
          'logout-fence-clear-restore-failed',
          restoreError,
          stackTrace: restoreStack,
        );
      }
    }

    final clearOperation = fence.persist(false, publishState: false);
    final clearGeneration = fence.requestGeneration;
    unawaited(
      clearOperation.then<void>(
        (cleared) async {
          if (cleared && ref.mounted && !fence.desiredSuppressed) {
            _setIncompleteLogoutFenceInMemory(false);
            return;
          }
          if (!cleared && fence.ownsRequest(clearGeneration)) {
            await restoreFailedClear(
              StateError('Incomplete logout fence could not be cleared.'),
              StackTrace.current,
              clearGeneration,
            );
          }
        },
        onError: (error, stack) {
          return restoreFailedClear(error, stack, clearGeneration);
        },
      ),
    );
  }

  /// Removes a durable incomplete-logout fence before exposing a newly
  /// authenticated session. This callback is awaited by the storage
  /// transaction while its auth/config locks remain held, so a failed checked
  /// preference write rolls the new token and ownership changes back.
  /// [stillWanted] is the caller's own say, asked with the attempt's
  /// revision: an attempt called off while the fence cleared publishes
  /// nothing, though no newer attempt began.
  Future<void> _publishCommittedAuthenticatedSession({
    required int attemptRevision,
    required String candidateToken,
    required void Function() publish,
    bool Function()? stillWanted,
  }) async {
    bool overtaken() =>
        _authAttemptSuperseded(attemptRevision) ||
        !(stillWanted?.call() ?? true);
    if (overtaken()) {
      throw StateError('Authentication attempt was superseded before publish.');
    }
    final fence = ref.read(incompleteLogoutFenceProvider.notifier);
    final fenceWasSet =
        fence.desiredSuppressed ||
        ref.read(incompleteLogoutFenceProvider) ||
        PreferencesStore.getBool(PreferenceKeys.incompleteLogoutFence) == true;
    int? fenceClearGeneration;
    if (fenceWasSet) {
      try {
        if (overtaken()) {
          throw StateError(
            'Authentication attempt was superseded before fence clear.',
          );
        }
        final clearOperation = fence.persist(false, publishState: false);
        fenceClearGeneration = fence.requestGeneration;
        final cleared = await clearOperation;
        if (!cleared || fence.desiredSuppressed) {
          throw StateError('Incomplete logout fence could not be cleared.');
        }
        if (overtaken()) {
          throw StateError(
            'Authentication attempt was superseded during fence clear.',
          );
        }
      } catch (commitError, commitStackTrace) {
        final newerFenceRequest =
            fenceClearGeneration != null &&
            !fence.ownsRequest(fenceClearGeneration);
        final newerAuthAttempt =
            ref.mounted && _authAttemptRevision != attemptRevision;
        if (!newerFenceRequest && !newerAuthAttempt) {
          try {
            final restored = await fence.persist(true);
            if (!restored) {
              throw StateError(
                'Incomplete logout fence could not be restored.',
              );
            }
          } catch (rollbackError, rollbackStackTrace) {
            _poisonUncertainServerSession(
              failedAttemptRevision: attemptRevision,
            );
            Error.throwWithStackTrace(
              ServerConfigSessionRollbackException(
                commitError: commitError,
                rollbackError: rollbackError,
              ),
              rollbackStackTrace,
            );
          }
        }
        Error.throwWithStackTrace(commitError, commitStackTrace);
      }
    }

    // No await occurs between this ownership check and the synchronous state
    // publication below, so another auth attempt cannot interleave on the
    // isolate after this point.
    if (_authAttemptSuperseded(attemptRevision)) {
      throw StateError('Authentication attempt was superseded before publish.');
    }
    try {
      if (_recentlyRevokedTokens.contains(candidateToken)) {
        throw StateError(
          'Authentication token was revoked before session publication.',
        );
      }
      publish();
      if (_authAttemptSuperseded(attemptRevision)) {
        throw StateError(
          'Authentication attempt was superseded by a publication listener.',
        );
      }
    } catch (commitError, commitStackTrace) {
      // The callback may have partially updated Riverpod state. If publication
      // itself started a newer auth operation through a synchronous listener,
      // that operation now owns memory/API recovery and may need the captured
      // bearer to finish a remote logout. The storage transaction will roll
      // this failed commit back; only an actually uncertain rollback invokes
      // its onRollbackUncertain poison callback. With no newer revision, scrub
      // the partial publication immediately.
      if (ref.mounted && _authAttemptRevision != attemptRevision) {
        if (_lastTransactionalSessionRevision == attemptRevision) {
          _lastTransactionalSessionRevision = null;
        }
      } else {
        // Durable rollback still runs in the storage transaction after this
        // callback throws. Revoke the candidate bearer immediately, but do not
        // advance the uncertainty epoch: a successful rollback restores the
        // captured prior in-memory session at the transaction call boundary.
        try {
          _lastTransactionalSessionRevision = null;
          _set(const AuthState(status: AuthStatus.loading, isLoading: true));
          _updateApiServiceToken(null);
          ref.invalidate(apiServiceProvider);
        } catch (recoveryError, recoveryStackTrace) {
          _logAuthenticationFailure(
            'partial-auth-publication-scrub-failed',
            recoveryError,
            stackTrace: recoveryStackTrace,
          );
        }
      }
      if (fenceWasSet &&
          (!ref.mounted || _authAttemptRevision == attemptRevision)) {
        try {
          final restored = await fence.persist(true);
          if (!restored) {
            throw StateError('Incomplete logout fence could not be restored.');
          }
          if (ref.mounted && _authAttemptRevision == attemptRevision) {
            _setIncompleteLogoutFenceInMemory(true);
          }
        } catch (rollbackError, rollbackStackTrace) {
          Error.throwWithStackTrace(
            ServerConfigSessionRollbackException(
              commitError: commitError,
              rollbackError: rollbackError,
            ),
            rollbackStackTrace,
          );
        }
      }
      Error.throwWithStackTrace(commitError, commitStackTrace);
    }
  }

  /// Validate token format using advanced validation
  bool _isValidTokenFormat(String token) {
    final result = TokenValidator.validateTokenFormat(token);
    return result.isValid;
  }

  /// Check if user has saved credentials (with caching)
  Future<bool> hasSavedCredentials() async {
    // Check cache first
    final cachedResult = _cacheManager.getCachedCredentialsExist();
    if (cachedResult != null) {
      return cachedResult;
    }

    try {
      final storage = ref.read(optimizedStorageServiceProvider);
      final hasCredentials = await storage.hasCredentials();

      // Cache the result
      _cacheManager.cacheCredentialsExist(hasCredentials);

      return hasCredentials;
    } catch (e) {
      return false;
    }
  }

  /// Refresh current auth state
  Future<void> refresh() async {
    final inheritedRevision = _authAttemptRevision;
    final inheritedToken = _currentRevisionOwnsCommittedSession()
        ? _current.token
        : null;
    final attemptRevision = _beginAuthAttempt();
    // Refresh does not create a new durable session; it temporarily advances
    // the attempt revision while retaining the exact already-committed owner.
    // Carry that ownership synchronously so incidental error/loading UI updates
    // cannot open a window where an older logout clears the retained session.
    // `_initialize` revokes this carry as soon as strict storage proves the
    // token missing, changed, fenced, or invalid.
    if (inheritedToken != null &&
        _lastTransactionalSessionRevision == inheritedRevision &&
        _current.token == inheritedToken &&
        _current.user != null) {
      _lastTransactionalSessionRevision = attemptRevision;
    }
    // Clear cache before refresh to ensure fresh data
    _cacheManager.clearAuthCache();

    await _initialize(
      attemptRevision: attemptRevision,
      inheritedTransactionalRevision: inheritedToken == null
          ? null
          : attemptRevision,
      inheritedTransactionalToken: inheritedToken,
    );
  }

  /// Clean up expired caches (called periodically)
  void cleanupCaches() {
    _cacheManager.cleanExpiredCache();
    _cacheManager.optimizeCache();
  }

  /// Get performance statistics
  Map<String, dynamic> getPerformanceStats() {
    return {
      'authCache': _cacheManager.getCacheStats(),
      'storageCache': 'Managed by OptimizedStorageService',
    };
  }
}
