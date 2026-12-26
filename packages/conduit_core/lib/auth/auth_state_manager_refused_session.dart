part of 'auth_state_manager.dart';

/// Whether the last sign-in with what is saved failed as the server refused the
/// token it had just issued for it.
final _refusedItsOwnToken = Expando<bool>('refused-its-own-token');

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
    final reason = error is OpenWebUiSessionEnded
        ? error.reason
        : _meansSessionEnded(error, saved)
        ? OpenWebUiSessionEndReason.ended
        : null;
    // A saved token was not issued just now: its refusal is the session's end.
    _refusedItsOwnToken[this] =
        reason == null && error is! DioException && isRefusedToken(error);
    return reason;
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

  /// The session of [refused], which Open WebUI itself just refused, renewed,
  /// or signed in to again with what is saved, as any refused session is: the
  /// token then in use. With neither, the session ends here, and [ended] says
  /// so. Neither: nobody said that it ended, and it stays as it was; or Open
  /// WebUI refused a token it had issued a moment ago, as it does another
  /// person's through a sign-in proxy that names its user.
  Future<({String? token, bool ended})> renewOrEndRefusedSession(
    String refused,
  ) async {
    _refusedItsOwnToken[this] = false;
    final renewed = await renewOpenWebUiSession(refused);
    if (renewed != null) return (token: renewed, ended: false);
    // One without a renewal of its own: its saved password, or its end.
    if (_ref.mounted && _current.token == refused) {
      await _renewBrowserSessionInBackground(
        refused,
        rejected: true,
        renewalTried: true,
      );
    }
    if (!_ref.mounted) return (token: null, ended: false);
    final now = _current.token;
    return (
      token: now == refused ? null : now,
      ended:
          now == null &&
          _current.status == AuthStatus.credentialError &&
          _refusedItsOwnToken[this] == false,
    );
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

  /// The saved sign-in ended for good: the refused [token] goes with it.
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
    try {
      await storage.deleteAuthTokenIfMatches(token);
    } catch (error) {
      _logAuthenticationFailure('refused-token-delete-failed', error);
    }
  }
}
