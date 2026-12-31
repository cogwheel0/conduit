part of 'auth_state_manager.dart';

/// What became of a session that Open WebUI refused
/// ([RefusedOpenWebUiSession.renewRefusedSession]).
sealed class RefusedSessionOutcome {
  const RefusedSessionOutcome();
}

/// Renewed, or signed in to again with what is saved, as the account's user
/// through the new connection, and committed together with it.
final class RefusedSessionRenewed extends RefusedSessionOutcome {
  const RefusedSessionRenewed(this.token);

  final String token;
}

/// Over, by the word of the server or the identity provider, before any token
/// was issued. Nothing is cleared yet
/// ([RefusedOpenWebUiSession.endRefusedSession]).
final class RefusedSessionEnded extends RefusedSessionOutcome {
  const RefusedSessionEnded._(
    this._by,
    this._saved,
    this._token,
    this._signIn,
    this._epoch,
  );

  final Object _by;
  final Map<String, String>? _saved;
  final String _token;
  final int _signIn;
  final int _epoch;
}

/// Not renewed, and not over: all is as it was.
final class RefusedSessionKept extends RefusedSessionOutcome {
  const RefusedSessionKept(this.why);

  final RefusedSessionKeptWhy why;
}

enum RefusedSessionKeptWhy {
  /// The server issued a token and then refused it.
  issuedAndRefused,

  /// What it issued is another person's.
  anotherUser,

  /// Nobody said anything about the session, or something newer has it.
  noAnswer,
}

/// One try to renew a session through a connection that is not saved yet, and
/// what it knows so far. It lives as long as the call.
final class _AttemptThroughProxy {
  _AttemptThroughProxy({
    required this.from,
    required this.through,
    required this.userId,
  });

  /// The account's connection as it is saved, and the new one.
  final ServerConfig from;
  final ServerConfig through;
  final String userId;

  /// The server, or the identity provider, issued a token in it.
  var issued = false;

  /// Whether the account is still reached by [from].
  bool isStill(ServerConfig saved) =>
      OpenWebUiEndpoint.fromConfig(
        saved,
      ).sameConnection(OpenWebUiEndpoint.fromConfig(from)) &&
      const MapEquality<String, String>().equals(
        saved.customHeaders,
        from.customHeaders,
      );

  /// Before anything of [user]'s is committed.
  void require(User user) {
    if (user.id != userId) throw const _IssuedForAnotherUser();
  }

  /// Why the session is kept though [error] stopped its renewal; null when
  /// that says it is over.
  RefusedSessionKeptWhy? keptBy(Object error) {
    if (error is _IssuedForAnotherUser ||
        error is BrowserSignInException &&
            error.failure == BrowserSignInFailure.userMismatch) {
      return RefusedSessionKeptWhy.anotherUser;
    }
    if (issued) {
      return switch (error) {
        OpenWebUiSessionEnded() => RefusedSessionKeptWhy.anotherUser,
        _ when isRefusedToken(error) => RefusedSessionKeptWhy.issuedAndRefused,
        _ => RefusedSessionKeptWhy.noAnswer,
      };
    }
    final response = error is DioException ? error.response : null;
    final over = switch (error) {
      OpenWebUiSessionEnded() => true,
      BrowserSignInException(:final failure) => failure.isTerminal,
      DioException() =>
        isOpenWebUiError(response) &&
            const {400, 401, 403}.contains(response?.statusCode),
      // A password answered with a second step, or an account on hold.
      _ => const {
        'twoStepVerificationRequired',
        'accountPendingApproval',
      }.any(error.toString().contains),
    };
    return over ? null : RefusedSessionKeptWhy.noAnswer;
  }
}

final class _IssuedForAnotherUser implements Exception {
  const _IssuedForAnotherUser();
}

/// The end of the session of [token], the [signIn]th committed.
final class _OwedEnd {
  const _OwedEnd(this.token, this.signIn);

  final String token;
  final int signIn;
}

/// What follows once Open WebUI itself refused the session in use, and which
/// saved sign-ins can answer that without the user.
extension RefusedOpenWebUiSession on AuthStateManager {
  /// Whether [saved] signs in with a token it keeps, as a token, an LDAP or an
  /// in-app single sign-on account does (legacy prefixes included).
  static bool _keepsToken(Map<String, String> saved) {
    final username = saved['username'] ?? '';
    return username == 'api_key_user' ||
        username == 'jwt_user' ||
        username.startsWith('ldap:') ||
        const [
          AuthTypes.token,
          AuthTypes.sso,
          AuthTypes.ldap,
        ].contains(saved['authType'] ?? AuthTypes.credentials);
  }

  /// How [error], from signing in again with [saved], ends the session, or null.
  OpenWebUiSessionEndReason? _sessionEndBy(
    Object error,
    Map<String, String>? saved,
  ) {
    if (error is OpenWebUiSessionEnded) return error.reason;
    return _meansSessionEnded(error, saved)
        ? OpenWebUiSessionEndReason.ended
        : null;
  }

  /// Whether [error], from signing in again with [saved], says that the session
  /// is over rather than that what the user typed was wrong: its token is
  /// refused, or the server takes no passwords any more.
  static bool _meansSessionEnded(Object error, Map<String, String>? saved) {
    if (saved == null) return false;
    if (_keepsToken(saved)) return isRefusedToken(error);
    final response = error is DioException ? error.response : null;
    return response != null && openWebUiTakesNoPasswords(response);
  }

  /// Whether [kind], a refusal of the session in use, is being answered: by a
  /// renewal, or by the session's end. One [AuthFailureKind.sessionNotRenewed]
  /// says nothing about a session replaced or ended meanwhile.
  bool _renewsAfter(AuthFailureKind? kind) {
    final tried = kind == AuthFailureKind.sessionNotRenewed;
    if (!tried && kind != AuthFailureKind.sessionRejected) return false;
    final token = _current.token ?? '';
    if (!_current.isAuthenticated || token.isEmpty) return tried;
    unawaited(
      _renewBrowserSessionInBackground(
        token,
        rejected: true,
        renewalTried: tried,
      ),
    );
    return true;
  }

  /// Answers a check of the [token] in use that the server refused. Without a
  /// user for a moment, the account's database and the open chat would close:
  /// one that is shown stays while what is saved signs in again.
  Future<void> _answerRefusalOf(String token) async {
    if (_current.user == null) return onTokenInvalidated();
    await _renewBrowserSessionInBackground(token, rejected: true);
  }

  /// [_answerRefusalOf], and whether the same person has a session that works by
  /// then.
  Future<bool> _answerRefused(String token) async {
    final person = _current.user?.id;
    await _answerRefusalOf(token);
    return _ref.mounted &&
        _current.isAuthenticated &&
        _current.token != token &&
        _current.user?.id == person;
  }

  /// The active account's saved password, or null when it signs in otherwise.
  /// Throws when it cannot be read: that is not "nothing saved".
  Future<Map<String, String>?> _savedPassword(
    OptimizedStorageService storage,
  ) async {
    final saved = await storage.getSavedCredentialsStrict();
    final account = _ref.read(apiServiceProvider)?.serverConfig;
    if (saved == null ||
        (saved['authType'] ?? AuthTypes.credentials) != AuthTypes.credentials ||
        _keepsToken(saved) ||
        account == null ||
        account.id != saved['serverId']) {
      return null;
    }
    // A server upgraded meanwhile is signed in to as the version it now is.
    try {
      await backendConfigOf(account);
    } catch (error) {
      _logAuthenticationFailure('upgrade-check-failed', error);
    }
    return saved;
  }

  /// Renews the session of [refused], which Open WebUI itself just refused
  /// through the connection [through], or signs in to it again with what is
  /// saved: through [through] alone, and only as [userId], the account's user.
  ///
  /// Renewed, the session and [through]'s session headers, in place of
  /// [from]'s, are committed at once; [mayBegin] is asked right before. Any
  /// other outcome has changed nothing: nothing is cleared or shown, and a
  /// refresh token spent for it is asked for again by the next try. Refusals
  /// of [refused] that come meanwhile wait for this.
  Future<RefusedSessionOutcome> renewRefusedSession(
    String refused, {
    required ServerConfig from,
    required ServerConfig through,
    required String userId,
    required bool Function() mayBegin,
  }) async {
    const noAnswer = RefusedSessionKept(RefusedSessionKeptWhy.noAnswer);
    while (_renewingRejectedToken == refused) {
      await _renewingDone?.future;
      if (!_ref.mounted) return noAnswer;
    }
    if (_current.token != refused ||
        _replacingAttempt == _authAttemptRevision ||
        _browserSignInsUnderWay > 0) {
      return noAnswer;
    }
    _renewingRejectedToken = refused;
    final done = _renewingDone = Completer<void>();
    final startRevision = _authAttemptRevision;
    final startSafetyEpoch = _sessionSafetyEpoch;
    final signIn = _signInsCommitted;
    int? claimed;
    bool canCommit() {
      if (!_ref.mounted) return false;
      if (claimed case final claimed?) return !_authAttemptSuperseded(claimed);
      return _authAttemptRevision == startRevision &&
          _sessionSafetyEpoch == startSafetyEpoch &&
          _current.token == refused;
    }

    final attempt = _AttemptThroughProxy(
      from: from,
      through: through,
      userId: userId,
    );
    try {
      final storage = _ref.read(optimizedStorageServiceProvider);
      final Map<String, String>? all;
      final Map<String, String>? saved;
      try {
        all = await storage.getSavedCredentialsStrict();
        saved =
            await _savedBrowserSignIn(storage) ?? await _savedPassword(storage);
      } catch (error) {
        _logAuthenticationFailure('saved-sign-in-read-failed', error);
        return noAnswer;
      }
      if (!canCommit()) return noAnswer;
      if (saved == null) {
        // The token refused is all there was.
        return RefusedSessionEnded._(
          const OpenWebUiSessionEnded(OpenWebUiSessionEndReason.ended),
          all != null && _keepsToken(all) ? all : const {},
          refused,
          signIn,
          startSafetyEpoch,
        );
      }
      try {
        final committed = await _performSilentLoginAttempt(
          savedCredentials: saved,
          canCommit: canCommit,
          claimCommit: () {
            if (_browserSignInsUnderWay > 0 || !canCommit() || !mayBegin()) {
              return false;
            }
            claimed = _beginAuthAttempt();
            return true;
          },
          renewBrowserSignIn: true,
          attempt: attempt,
        );
        final token = _ref.mounted ? _current.token : null;
        return committed && token != null
            ? RefusedSessionRenewed(token)
            : noAnswer;
      } catch (error) {
        _logAuthenticationFailure('refused-session-not-renewed', error);
        if (attempt.keptBy(error) case final why?) {
          return RefusedSessionKept(why);
        }
        return canCommit()
            ? RefusedSessionEnded._(
                error,
                saved,
                refused,
                signIn,
                startSafetyEpoch,
              )
            : noAnswer;
      }
    } finally {
      if (claimed case final claimed? when _ref.mounted) {
        if (_current.token == refused) _resolveAbortedAuthAttempt(claimed);
      }
      if (_renewingRejectedToken == refused) {
        _renewingRejectedToken = null;
        _renewingTokenRefused = false;
      }
      if (identical(_renewingDone, done)) _renewingDone = null;
      done.complete();
    }
  }

  /// Clears what is left of the session that [ended] and shows its sign-in.
  /// False, and nothing shown, where the account has another session by now, or
  /// a sign-in is replacing this one. What can't be cleared is logged, and said
  /// there.
  Future<bool> endRefusedSession(RefusedSessionEnded ended) async {
    if (!_ref.mounted ||
        _sessionSafetyEpoch != ended._epoch ||
        _signInComesFirst ||
        _signInsCommitted != ended._signIn ||
        _current.token != ended._token) {
      return false;
    }
    // A silent sign-in still asking for this session has nothing to add.
    final attempt = _beginAuthAttempt();
    var shown = false;
    await _handleSilentLoginFailure(
      ended._by,
      publishNetworkErrors: false,
      canCommit: () => !_authAttemptSuperseded(attempt),
      attemptedCredentials: ended._saved,
      onEnded: () => shown = true,
    );
    if (!_ref.mounted) return shown;
    await _dropRefusedToken(
      _ref.read(optimizedStorageServiceProvider),
      ended._token,
    );
    return shown;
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
    _AttemptThroughProxy? attempt,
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

    final storage = _ref.read(optimizedStorageServiceProvider);
    // Who the account was proved to be, kept apart from its session: one left
    // over from a sign-in as someone else that never finished must not renew
    // as them.
    final provedUserId = (await storage.getOpenWebUiRegistryStrict())
        .account(accountId)
        ?.userId;
    final renewal = await _ref
        .read(browserSignInServiceProvider)
        .renew(accountId: accountId, api: api, storage: storage);
    attempt?.issued = true;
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

  /// Ends the session of [token], refused for good with nothing saved to sign
  /// in again with: the sign-in page says so. What is stored stays.
  Future<void> _endRefusedSession(
    OptimizedStorageService storage,
    String token, {
    required bool Function() canCommit,
  }) async {
    final Map<String, String>? saved;
    try {
      saved = await storage.getSavedCredentialsStrict();
    } catch (error) {
      // Not "nothing saved": everything stays, and the next refusal tries
      // again.
      _logAuthenticationFailure('saved-sign-in-read-failed', error);
      return;
    }
    await _handleSilentLoginFailure(
      const OpenWebUiSessionEnded(OpenWebUiSessionEndReason.ended),
      publishNetworkErrors: false,
      canCommit: canCommit,
      attemptedCredentials: saved != null && _keepsToken(saved)
          ? saved
          : const {},
    );
    await _dropRefusedToken(storage, token);
  }

  /// Clears the saved sign-in the server refused and shows the sign-in for it,
  /// each only while nothing newer has taken over.
  Future<void> _endRefusedSignIn(
    OptimizedStorageService storage, {
    required String errorMessage,
    required Map<String, String>? attemptedCredentials,
    required bool Function()? canCommit,
    required void Function()? onEnded,
  }) async {
    // Only clear credentials if this is a real auth failure, not a network
    // issue — and only the exact credentials we attempted, so a concurrent
    // login that saved fresh credentials during this attempt isn't clobbered.
    try {
      // Atomic compare-and-delete: clear only the exact credentials we tried,
      // so a concurrent login that saved fresh credentials isn't clobbered.
      final bool cleared;
      if (attemptedCredentials == null) {
        await storage.deleteSavedCredentials();
        cleared = true;
      } else {
        cleared = await _clearRefusedSignIn(storage, attemptedCredentials);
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
      return;
    }

    // Set credential error status to trigger login page
    onEnded?.call();
    _update(
      (current) => current.copyWith(
        status: AuthStatus.credentialError,
        error: errorMessage,
        isLoading: false,
        clearToken: true,
      ),
    );
  }

  /// [end]s the session [owed] is of, once the messages on their way are sent,
  /// and forgets its token. A sign-in under way by then comes first:
  /// a new session stays, whatever its token, and one that is called off leaves
  /// the refused session, which ends after all.
  Future<void> _endOwedSession(
    OptimizedStorageService storage,
    _OwedEnd owed,
    Future<void> Function(bool Function() canCommit) end,
  ) async {
    bool isInUse() =>
        _ref.mounted && identical(_endOwed, owed) && _endIsOwed;
    try {
      while (isInUse()) {
        if (_signInComesFirst) {
          await (_authChanged ??= Completer<void>()).future;
          continue;
        }
        final revision = _authAttemptRevision;
        await end(() => isInUse() && _authAttemptRevision == revision);
        await _dropRefusedToken(storage, owed.token);
      }
    } finally {
      if (identical(_endOwed, owed)) _endOwed = null;
    }
  }

  /// The saved sign-in ended for good: the refused [token] goes with it, and
  /// the user, here and as stored on the device.
  Future<void> _dropRefusedToken(
    OptimizedStorageService storage,
    String token,
  ) async {
    if (!_ref.mounted ||
        _current.status != AuthStatus.credentialError ||
        _current.hasValidToken) {
      return;
    }
    _updateApiServiceToken(null);
    _lastTransactionalSessionRevision = null;
    final revision = _authAttemptRevision;
    _update((current) => current.copyWith(clearUser: true));
    try {
      await storage.deleteAuthTokenIfMatches(token);
    } catch (error) {
      _logAuthenticationFailure('refused-token-delete-failed', error);
    }
    // A sign-in begun meanwhile keeps what it stored.
    if (!_ref.mounted || _authAttemptRevision != revision) return;
    try {
      await storage.clearUserScopedAuthData();
    } catch (error) {
      _logAuthenticationFailure('user-auth-cache-clear-failed', error);
    }
  }
}
