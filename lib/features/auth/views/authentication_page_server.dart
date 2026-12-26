part of 'authentication_page.dart';

/// The server the page signs in to: saved and selected before a sign-in
/// begins, and checked still selected when it does.
extension _SignInServer on _AuthenticationPageState {
  /// Takes what the route was opened with, once that changes: rebuilt with the
  /// same, the page keeps the address it moved the server to.
  void _takeRoute(AuthenticationPage before) {
    if (widget.serverConfig != before.serverConfig) {
      _serverConfig = widget.serverConfig ?? _serverConfig;
    }
    _backendConfig = widget.backendConfig ?? _backendConfig;
  }

  /// Whether Accounts has another account to switch to. While one is being
  /// added, Back leads to where that began.
  bool _otherAccountsSaved() {
    if (ref.watch(accountAdditionOriginProvider) != null) return false;
    final id = _resolvedServerConfig?.id;
    final accounts = ref.watch(openWebUiAccountsProvider).value ?? const [];
    return accounts.any((entry) => entry.account.id != id) ||
        (ref.watch(libreChatBackendEnabledProvider) &&
            (ref.watch(libreChatRegistryProvider).value?.accounts.isNotEmpty ??
                false));
  }

  /// Where a password has to go when the server only sends the app on from its
  /// http address; null in the other methods.
  String? get _httpsForPassword {
    if (_authMode != AuthMode.credentials && _authMode != AuthMode.ldap) {
      return null;
    }
    final server = _resolvedServerConfig;
    if (server == null) return null;
    if (_passwordRefused[_authMode] case (:final from, :final to)
        when from == server.url) {
      return to;
    }
    return ref
        .watch(
          httpsSignInAddressProvider((
            url: server.url,
            routing: server.tailscaleRouting,
            selfSigned: server.allowSelfSignedCertificates,
            headers: server.customHeaders.isNotEmpty,
            ldap: _authMode == AuthMode.ldap,
          )),
        )
        .value;
  }

  /// After a sign-in by [mode] failed: asks anew where a password has to go, and
  /// keeps what the client itself found as it held this one back, for this
  /// [mode] alone, as the other's address may answer at http. The client has the
  /// server's certificate, which the page's own question goes without.
  void _learnHttpsOfPassword(AuthMode mode) {
    ref.invalidate(httpsSignInAddressProvider);
    if (mode != AuthMode.credentials && mode != AuthMode.ldap) return;
    final api = ref.read(apiServiceProvider);
    final to = api?.httpsOfPassword(ldap: mode == AuthMode.ldap);
    if (to != null) {
      _passwordRefused[mode] = (from: api!.serverConfig.url, to: to);
    } else {
      _passwordRefused.remove(mode);
    }
  }

  /// [_loginError], but not a password refused for the redirect that the notice
  /// in place of the fields explains.
  String? get _shownLoginError =>
      _loginError == AppLocalizations.of(context)!.serverRedirectingHttps &&
          _httpsForPassword != null
      ? null
      : _loginError;

  Widget _signInAction(bool cupertino) => switch (_httpsForPassword) {
    final address? => HttpsSignInButton(
      busy: _isSigningIn,
      onPressed: () => _useHttps(address),
    ),
    null when cupertino => _buildCupertinoSignInButton(),
    null => _buildSignInButton(),
  };

  /// Goes on at [address], the https one of the server; why it couldn't, or
  /// null.
  Future<String?> _moveToHttps(String address) async {
    final l10n = AppLocalizations.of(context)!;
    final server = _serverConfig ?? ref.read(activeServerProvider).value;
    if (server == null) return l10n.errorMessage;
    try {
      final failure = await moveToHttps(
        context,
        ProviderScope.containerOf(context, listen: false),
        server: server,
        to: address,
        joining: _serverConfig != null && !_serverConfigSaved,
      );
      if (failure != null) return serverAddressFailureText(failure, l10n);
      if (_serverConfig case final added?) {
        _serverConfig = atHttps(added, address);
      }
      return null;
    } on HttpsMoveDeclined {
      return null;
    } catch (error) {
      DebugLogger.error(
        'sign-in-https-failed',
        scope: 'auth/page',
        data: {'errorType': error.runtimeType.toString()},
      );
      return l10n.errorMessage;
    }
  }

  Future<void> _keepServerSettings(BackendConfig settings, String id) async {
    try {
      await ref.read(backendConfigProvider.future);
      if (!mounted) return;
      await ref
          .read(backendConfigProvider.notifier)
          .cacheForServer(settings, id);
    } catch (error) {
      DebugLogger.warning(
        'sign-in-server-config-not-kept',
        scope: 'auth/page',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  Future<void> _saveServerConfig(ServerConfig config) async {
    // Saved for an added account, the server is that addition's. Left while
    // the save is slow -- Back is then only Back, with the account it was
    // added from still active -- the addition ends, and so must the save:
    // it would make the new account active, signed out, over chat.
    final addition = ref.read(accountAdditionOriginProvider) == null
        ? null
        : ref.read(accountAdditionOriginProvider.notifier).stillInProgress();
    _additionInProgress = addition;
    await ref
        .read(primaryAccountSwitcherProvider)
        .selectUnauthenticatedOpenWebUi(config, canCommit: addition);

    final selectedServer = await ref.read(activeServerProvider.future);
    if (!authenticationServerMatchesSelection(selectedServer, config)) {
      throw StateError('The selected server changed before sign-in was ready.');
    }
    await _waitForApiService(config);

    final backendConfig = _backendConfig;
    if (backendConfig != null) {
      // The config was already verified for this server before sign-in. Keep it
      // associated with the newly active server so capability warnings and
      // transport options do not wait for another fetch after authentication.
      // Only a head start: the sign-in neither needs it nor waits for it.
      unawaited(_keepServerSettings(backendConfig, config.id));
    }

    // Browser sign-in chosen for the server being added: saved on it now that
    // the server is, whichever way this first sign-in goes, and before a
    // browser opens so a cancel keeps it.
    if (_browserConfigChosen && !_browserConfigPersisted) {
      await ref
          .read(authActionsProvider)
          .saveBrowserSignInConfig(
            accountId: config.id,
            config: _chosenBrowserConfig,
          );
      _browserConfigPersisted = true;
    }
  }

  /// Shows the auth state's error when it is this page's to show. The state
  /// names no account: what it says is of the active one, as the core
  /// replaces it whenever another becomes active. A server just added is not
  /// active until its first sign-in begins; a page opened with none is the
  /// active one's.
  ///
  /// Said at once when the active server is known, before the first field is
  /// focused; else once it is read, when the form may be in use already.
  void _showCarriedError() {
    final server = _serverConfig;
    if (server == null) return _checkAuthStateError();
    final active = ref.read(activeServerProvider);
    if (active.isLoading) {
      unawaited(_showCarriedErrorOnceRead(server));
    } else if (active.value?.id == server.id) {
      _checkAuthStateError();
    }
  }

  Future<void> _showCarriedErrorOnceRead(ServerConfig server) async {
    try {
      final active = await ref.read(activeServerProvider.future);
      // A sign-in begun here meanwhile says itself how it went.
      if (!mounted ||
          active?.id != server.id ||
          _isSigningIn ||
          _serverConfigSaved ||
          _loginError != null) {
        return;
      }
      _checkAuthStateError();
    } catch (error) {
      DebugLogger.warning(
        'sign-in-active-server-unread',
        scope: 'auth/page',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  /// An optional notice: a read that fails shows none.
  Future<bool> _lastSignedInWithPastedToken(
    OptimizedStorageService storage,
    String account,
  ) async {
    try {
      return await lastSignedInWithPastedToken(storage, account);
    } catch (error) {
      DebugLogger.warning(
        'pasted-token-fact-read-failed',
        scope: 'auth/page',
        data: {'errorType': error.runtimeType.toString()},
      );
      return false;
    }
  }

  /// [_signInAccountId], once the account in use is read; null when it cannot
  /// be.
  Future<String?> _readSignInAccountId() async {
    if (_serverConfig == null) {
      try {
        await ref.read(activeServerProvider.future);
      } catch (_) {
        return null;
      }
      if (!mounted) return null;
    }
    return _signInAccountId;
  }

  bool get _fieldFocused => [
    _usernameFocus,
    _passwordFocus,
    _ldapUsernameFocus,
    _ldapPasswordFocus,
    _tokenFocus,
  ].any((node) => node.hasFocus);

  /// Whether what this sign-in signs in to is still selected. Cancel, or
  /// Back, while it is prepared ends the addition and makes the account it
  /// began from active again; a sign-in then would save this user's session
  /// under that account.
  ///
  /// Unreadable, it is not known to be: false, which each sign-in reports as
  /// a failure, letting the user try again.
  Future<bool> _signInTargetStillSelected() async {
    final addition = _additionInProgress;
    if (addition != null && !addition()) return false;
    final config = _serverConfig;
    if (config == null) return true;
    try {
      final selected = await ref.read(activeServerProvider.future);
      return mounted && authenticationServerMatchesSelection(selected, config);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'sign-in-selection-read-failed',
        scope: 'auth/page',
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  Future<void> _waitForApiService(ServerConfig selectedServer) async {
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (DateTime.now().isBefore(deadline)) {
      final api = ref.read(apiServiceProvider);
      if (authenticationApiMatchesSelection(api, selectedServer)) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    throw StateError('The selected server connection was not ready in time.');
  }

  String _serverAddressForDisplay(String? rawUrl) {
    if (rawUrl == null || rawUrl.trim().isEmpty) {
      return AppLocalizations.of(context)!.serverAddressUnavailable;
    }

    final value = rawUrl.trim();
    final uri = Uri.tryParse(value);
    final scheme = uri?.scheme.toLowerCase();
    if (uri == null ||
        uri.host.isEmpty ||
        (scheme != 'http' && scheme != 'https')) {
      return AppLocalizations.of(context)!.serverAddressUnavailable;
    }

    final path = uri.path == '/' ? '' : uri.path;
    return '${uri.origin}$path';
  }
}
