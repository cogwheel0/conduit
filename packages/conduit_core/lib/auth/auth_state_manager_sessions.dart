part of 'auth_state_manager.dart';

// Open WebUI 0.14.2 sessions this app renews (OpenWebUiNativeSession), and
// the sign-in failure readings the manager's sign-ins share.

/// Renewals asked for by a refused request, by the token it was refused,
/// so each refusal of one token waits for the same renewal.
final _refusalRenewals = Expando<Map<String, Future<String?>>>(
  'openwebui-session-refusal-renewals',
);

/// The ahead-of-time renewal waiting for the token in use.
final _renewalTimers = Expando<({String token, Timer timer})>(
  'openwebui-session-renewal-timer',
);

/// How long a renewal ahead of expiry waits, once it failed for want of a
/// network, before it tries again.
const _renewalRetryDelay = Duration(seconds: 30);

extension OpenWebUiNativeSessionSignIn on AuthStateManager {
  /// The session this app renews, opened with [signInToken], which a
  /// sign-in just returned for [user], or null when the token names no
  /// session (a server before 0.14.2). Its token is checked with the server
  /// before it is used, as every issued token is.
  Future<OpenWebUiRenewal?> _openNativeSession(
    ApiService api,
    String signInToken,
    User user,
  ) async {
    if (openWebUiSessionKey(signInToken) == signInToken) return null;
    final version = (await backendConfigOf(api.serverConfig))?.version;
    final opened = await openOpenWebUiNativeSession(
      api,
      signInToken,
      name: _ref.read(openWebUiSessionNameProvider),
      endSignInSession:
          ServerVersionCompat.knownAtLeast(
            version,
            ServerVersionCompat.expiringSignInSessionsVersion,
          ) ==
          false,
    );
    if (opened == null) return null;
    _acceptFreshlyIssuedServerToken(opened.token, source: 'native-session');
    final checked = await _validateIssuedToken(api, opened.token);
    if (checked.id != user.id) {
      throw const OpenWebUiSessionEnded(OpenWebUiSessionEndReason.ended);
    }
    return opened;
  }

  /// Renews the saved session in [saved] through [api] and commits it for
  /// [ownership]'s account: the rotated refresh token is saved with the
  /// account's saved sign-in in the same commit as its access token, before
  /// anything uses it.
  Future<bool> _commitRenewedOpenWebUiSession({
    required OptimizedStorageService storage,
    required ServerSessionOwnershipSnapshot ownership,
    required ApiService api,
    required Map<String, String> saved,
    bool Function()? canCommit,
    bool Function()? claimCommit,
  }) async {
    final accountId = ownership.serverConfig.id;
    final session = OpenWebUiNativeSession.tryDecode(saved['password']);
    if (session == null) {
      throw const OpenWebUiSessionEnded(OpenWebUiSessionEndReason.ended);
    }
    final renewer = _ref.read(openWebUiSessionRenewerProvider);
    final renewal = await renewer.renew(
      accountId: accountId,
      api: api,
      session: session,
    );
    _acceptFreshlyIssuedServerToken(renewal.token, source: 'session-renewal');
    final user = await _validateIssuedToken(api, renewal.token);
    if (user.id != session.userId) {
      throw const OpenWebUiSessionEnded(OpenWebUiSessionEndReason.ended);
    }
    final committed = await _commitSilentLoginResult(
      storage: storage,
      ownership: ownership,
      token: renewal.token,
      user: user,
      expectedSavedCredentials: saved,
      rememberedCredentials: renewal.session.credentials(
        serverId: accountId,
        username: saved['username'] ?? user.email,
      ),
      canCommit: canCommit,
      claimCommit: claimCommit,
    );
    if (committed) {
      await renewer.saved(accountId, spent: session.refreshToken);
    }
    return committed;
  }

  /// Renews the session [staleToken] belongs to, which the server just
  /// refused, and answers the token now in use when that renews it; null
  /// when it could not. Every refusal of one token waits for one renewal.
  Future<String?> renewOpenWebUiSession(String staleToken) {
    final running = _refusalRenewals[this] ??= <String, Future<String?>>{};
    // The callback returns nothing: given the future back, `whenComplete`
    // would wait on itself.
    return running[staleToken] ??= _renewAfterRefusal(staleToken).whenComplete(
      () {
        running.remove(staleToken);
      },
    );
  }

  Future<String?> _renewAfterRefusal(String staleToken) async {
    String? renewedFrom(String? now) =>
        now != null &&
            now != staleToken &&
            sameOpenWebUiSession(now, staleToken)
        ? now
        : null;
    final already = renewedFrom(_current.token);
    if (already != null) return already;
    if (_current.token != staleToken) return null;
    await _renewBrowserSessionInBackground(staleToken, rejected: true);
    return _ref.mounted ? renewedFrom(_current.token) : null;
  }

  /// The saved password of the account in use when the server refused
  /// [token], which names no session, because it now runs Open WebUI 0.14.2
  /// or later, which refuses the tokens of earlier releases. That password
  /// signs in once more, and the session it opens replaces it. Null
  /// otherwise, which leaves the refusal as it was.
  Future<Map<String, String>?> _savedPasswordForUpgrade(
    OptimizedStorageService storage,
    String token,
  ) async {
    if (openWebUiSessionKey(token) != token) return null;
    try {
      final saved = await storage.getSavedCredentialsStrict();
      final username = saved?['username'];
      final api = _ref.read(apiServiceProvider);
      if (saved == null ||
          (saved['authType'] ?? AuthTypes.credentials) !=
              AuthTypes.credentials ||
          username == null ||
          username == 'jwt_user' ||
          username == 'api_key_user' ||
          username.startsWith('ldap:') ||
          api == null ||
          api.serverConfig.id != saved['serverId']) {
        return null;
      }
      final config = await backendConfigOf(api.serverConfig);
      final upgraded = ServerVersionCompat.knownAtLeast(
        config?.version,
        ServerVersionCompat.nativeSessionsVersion,
      );
      return upgraded == true ? saved : null;
    } catch (error) {
      _logAuthenticationFailure('upgrade-check-failed', error);
      return null;
    }
  }

  /// Keeps an ahead-of-time renewal waiting for [next]'s token when it
  /// names a session: at four fifths of its lifetime (`exp` - `iat`, both
  /// the server's clock, so a device clock set wrong does not move it),
  /// counted from when it was first published.
  void _scheduleOpenWebUiSessionRenewal(AuthState next) {
    final token = next.isAuthenticated ? next.token : null;
    final waiting = _renewalTimers[this];
    if (waiting != null && waiting.token == token) return;
    waiting?.timer.cancel();
    _renewalTimers[this] = null;
    if (token == null || openWebUiSessionKey(token) == token) return;
    final claims = jwtClaims(token);
    final issued = claims?['iat'];
    final expires = claims?['exp'];
    if (issued is! num || expires is! num || expires <= issued) return;
    final lifetime = Duration(seconds: (expires - issued).round());
    _armRenewal(token, lifetime * 4 ~/ 5);
  }

  void _armRenewal(String token, Duration after) {
    _renewalTimers[this] = (
      token: token,
      timer: Timer(after, () async {
        if (!_ref.mounted || _current.token != token) return;
        await _renewBrowserSessionInBackground(token, rejected: false);
        // Still the same token: no network, or the commit lost. Try again.
        if (_ref.mounted &&
            _current.token == token &&
            _renewalTimers[this]?.token == token) {
          _armRenewal(token, _renewalRetryDelay);
        }
      }),
    );
  }
}
