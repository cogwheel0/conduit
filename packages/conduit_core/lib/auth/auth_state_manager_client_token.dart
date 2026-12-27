part of 'auth_state_manager.dart';

/// The session the live client carries.
extension _ClientToken on AuthStateManager {
  /// Gives the live client [token], the session of [account], when it was made
  /// for that account; no token otherwise.
  void _updateApiServiceToken(String? token, {String? account}) {
    final session = _ref.read(apiAuthTokenMirrorProvider.notifier);
    session.set(token, account: account);
    final api = _ref.read(apiServiceProvider);
    api?.updateAuthToken(session.tokenFor(api.serverConfig.id));
  }

  /// `_validateIssuedToken` installs the candidate token on the shared
  /// `ApiService` interceptor before a login is checked for staleness. When a
  /// login is superseded after validation, restore the interceptor token to the
  /// authoritative current auth state so in-flight/subsequent requests don't
  /// keep using the rejected attempt's token until the next update.
  void _restoreApiServiceTokenToCurrent() {
    _updateApiServiceToken(
      _current.hasValidToken ? _current.token : null,
      account: _current.account,
    );
  }

  /// The account in use, for a storage that didn't say whose session it gave
  /// out. The one chosen can have been removed since, so it counts only when
  /// the accounts can't be read.
  Future<String?> _accountInUse(OptimizedStorageService storage) async {
    try {
      return await storage.getEffectiveActiveServerId();
    } catch (error) {
      _logAuthenticationFailure('account-in-use-unread', error);
      return PreferencesStore.getString(PreferenceKeys.activeServerId);
    }
  }
}
