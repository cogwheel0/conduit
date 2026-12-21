import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/browser_sign_in_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/auth/server_sign_in.dart';

import '../../../shared/services/input_validation_service.dart';
import '../../../shared/services/navigation_service.dart';
import '../../../core/services/haptic_service.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../profile/widgets/account_actions.dart'
    show abandonAddedAccount, confirmLeavingActiveAccount;

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_failure.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_service.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/auth/openwebui_two_step.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit/l10n/app_localizations.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';

import '../../../platform/webview_cookie_helper.dart' show isWebViewSupported;
import '../../../shared/widgets/connection_components.dart';
import '../../../shared/widgets/utility_components.dart';
import '../widgets/auth_grouped_form.dart';
import '../utils/browser_sign_in_messages.dart';
import '../widgets/browser_sign_in_section.dart';
import '../widgets/browser_sign_in_settings_sheet.dart';
import '../widgets/openwebui_two_step_form.dart';
import '../widgets/server_sign_in_methods_pending.dart';

export 'package:conduit_core/auth/server_sign_in.dart';

class AuthenticationPage extends ConsumerStatefulWidget {
  final ServerConfig? serverConfig;
  final BackendConfig? backendConfig;

  /// Browser sign-in settings chosen while adding the server, saved on it
  /// by its first sign-in.
  final BrowserSignInConfig? browserSignIn;

  const AuthenticationPage({
    super.key,
    this.serverConfig,
    this.backendConfig,
    this.browserSignIn,
  });

  @override
  ConsumerState<AuthenticationPage> createState() => _AuthenticationPageState();
}

class _AuthenticationPageState extends ConsumerState<AuthenticationPage> {
  final _formKey = GlobalKey<FormState>();
  final TextEditingController _usernameController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();
  final TextEditingController _apiKeyController = TextEditingController();
  final TextEditingController _ldapUsernameController = TextEditingController();
  final TextEditingController _ldapPasswordController = TextEditingController();
  final FocusNode _usernameFocus = FocusNode();
  final FocusNode _passwordFocus = FocusNode();
  final FocusNode _ldapUsernameFocus = FocusNode();
  final FocusNode _ldapPasswordFocus = FocusNode();
  final FocusNode _tokenFocus = FocusNode();

  bool _obscurePassword = true;
  AuthMode _authMode = AuthMode.credentials;

  // The route hands these over in its `extra`, which go_router does not keep
  // when it rebuilds the page from restored route information (it happened
  // on the refresh after a failed sign-in). Keep what this page was opened
  // with, so the methods, the selected tab and its form stay in step.
  late ServerConfig? _serverConfig = widget.serverConfig;
  late BackendConfig? _backendConfig = widget.backendConfig;
  String? _loginError;
  bool _isSigningIn = false;

  /// The second step a password or LDAP sign-in stopped at, while it is
  /// taken, and the username that sign-in began with.
  OpenWebUiTwoStepChallenge? _twoStep;
  String _twoStepAccount = '';
  bool _serverConfigSaved = false;

  /// Whether the addition this page's server was saved for is still under
  /// way, when it was saved for one.
  bool Function()? _additionInProgress;

  /// Whether the user picked the sign-in method, which a browser sign-in
  /// config loaded later must not override.
  bool _authModeChosen = false;

  /// The browser sign-in config chosen on this page, once one was saved or
  /// removed here ([_browserConfigChosen]). A server being added keeps it
  /// here until its first sign-in saves the server
  /// ([_browserConfigPersisted]).
  late BrowserSignInConfig? _chosenBrowserConfig = widget.browserSignIn;
  late bool _browserConfigChosen = widget.browserSignIn != null;
  bool _browserConfigPersisted = false;

  /// Why the last browser sign-in failed, for the section's actions.
  BrowserSignInFailure? _browserFailure;

  /// Whether the system browser is open for a sign-in.
  bool _browserOpen = false;

  /// The actions of the browser sign-in waiting on the browser, to cancel
  /// it with.
  AuthActions? _browserActions;

  ConnectionAttemptState get _attemptState {
    final l10n = AppLocalizations.of(context)!;
    if (_browserOpen) {
      return ConnectionAttemptState.connecting(l10n.browserSignInWaiting);
    }
    if (_isSigningIn) {
      return ConnectionAttemptState.connecting(l10n.signingIn);
    }
    final error = _loginError;
    if (error != null) return ConnectionAttemptState.failed(error);
    return const ConnectionAttemptState.idle();
  }

  ServerSignIn get _signInOptions => ServerSignIn(
    config: _backendConfig,
    webViewSupported: isWebViewSupported,
    browser: _browserAvailability,
    browserConfigured: _browserConfig != null,
  );

  bool get _hasWebViewSso => _signInOptions.webViewSso;

  /// Which of the server's providers can sign in through the system browser,
  /// and whether the device and server can.
  BrowserSignInAvailability get _browserAvailability =>
      browserSignInAvailabilityFor(
        port: ref.read(browserAuthPortProvider),
        backendConfig: _backendConfig,
      );

  /// The account this page signs in: the server being added, or the active
  /// account.
  String? get _signInAccountId =>
      (_serverConfig ?? ref.read(activeServerProvider).value)?.id;

  /// Whether the account this page signs in is saved, so browser sign-in
  /// settings can be saved on its server.
  bool get _signInAccountSaved => _serverConfig == null || _serverConfigSaved;

  /// The browser sign-in config of the account's server: the one chosen on
  /// this page, else the saved one of the server it is on or joins.
  BrowserSignInConfig? get _browserConfig {
    if (_browserConfigChosen) return _chosenBrowserConfig;
    if (!ref.read(browserAuthPortProvider).isSupported) return null;
    final account = _serverConfig ?? ref.read(activeServerProvider).value;
    if (account == null) return null;
    return ref.read(browserSignInConfigProvider(account)).value;
  }

  /// Whether the page's SSO continues in the system browser.
  bool get _browserConfigured => _signInOptions.route == SsoRoute.browser;

  bool get _hasLdapEnabled => _signInOptions.modes.contains(AuthMode.ldap);
  bool get _hasLoginFormEnabled =>
      _signInOptions.modes.contains(AuthMode.credentials);

  /// OAuth providers available on the server.
  OAuthProviders get _oauthProviders =>
      _backendConfig?.oauthProviders ?? const OAuthProviders();

  /// Available sign-in methods for this server.
  List<AuthMode> get _availableAuthModes => _signInOptions.modes;

  /// Label for each auth mode segment.
  String _authModeLabel(AuthMode mode) {
    final l10n = AppLocalizations.of(context)!;
    switch (mode) {
      case AuthMode.credentials:
        return l10n.credentials;
      case AuthMode.sso:
        return l10n.sso;
      case AuthMode.ldap:
        return l10n.ldap;
      case AuthMode.token:
        return l10n.jwt;
    }
  }

  @override
  void initState() {
    super.initState();
    for (final controller in [
      _usernameController,
      _passwordController,
      _apiKeyController,
      _ldapUsernameController,
      _ldapPasswordController,
    ]) {
      controller.addListener(_resetTransientLogin);
    }
    _authMode = _signInOptions.initial;
    // Hydrate programmatic field values before surfacing auth errors so the
    // controller listeners cannot immediately clear the message.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        if (_backendConfig == null) await _learnServer();
        if (!mounted) return;
        await _loadSavedCredentials();
      } finally {
        if (mounted) {
          _checkAuthStateError();
          _focusFirstEmptyField();
        }
      }
    });
  }

  /// Opened without what the server offers (restored at launch, or after a
  /// sign-out or an account change): ask it, as the address step does. Its
  /// version decides the methods, and a guess would offer sign-ins that
  /// cannot work on Open WebUI 0.14.2 and later.
  late bool _learning = _backendConfig == null;

  /// The server answered, but with no config this app can read: today's
  /// methods, as before the server's version decided them.
  bool _reachedUnread = false;
  bool get _methodsKnown => _backendConfig != null || _reachedUnread;
  Future<void> _learnServer() async {
    setState(() => _learning = true);
    BackendConfig? config;
    var reached = false;
    try {
      final server =
          _serverConfig ?? await ref.read(activeServerProvider.future);
      final api = ref.read(apiServiceProvider);
      if (server != null && api?.serverConfig.id == server.id) {
        (:config, reachable: reached) = await askSignInServer(api!);
      }
    } catch (error) {
      DebugLogger.warning(
        'sign-in-server-config-unknown',
        scope: 'auth/page',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    if (!mounted) return;
    setState(() {
      _learning = false;
      _reachedUnread = config == null && reached;
      _backendConfig = config ?? _backendConfig;
      if (config != null &&
          (!_authModeChosen || !_availableAuthModes.contains(_authMode))) {
        _authMode = _signInOptions.initial;
      }
    });
  }

  Widget _pendingMethods() => ServerSignInMethodsPending(
    failed: !_learning,
    onRetry: () async {
      await _learnServer();
      // What the server says decides the pasted-token notice too.
      if (mounted && _methodsKnown) await _loadSavedCredentials();
    },
  );

  @override
  void didUpdateWidget(AuthenticationPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    _serverConfig = widget.serverConfig ?? _serverConfig;
    _backendConfig = widget.backendConfig ?? _backendConfig;
  }

  /// What the fields held when the message was last let stand: focusing a
  /// field or moving its cursor notifies its controller too, and must not
  /// clear the message before the user has changed anything.
  String _fieldTexts = '';

  String get _currentFieldTexts => [
    _usernameController.text,
    _passwordController.text,
    _apiKeyController.text,
    _ldapUsernameController.text,
    _ldapPasswordController.text,
  ].join('\u0000');

  void _resetTransientLogin() {
    final texts = _currentFieldTexts;
    if (texts == _fieldTexts) return;
    _fieldTexts = texts;
    if (!mounted || _isSigningIn) return;
    setState(() => _loginError = null);
  }

  bool get _canSubmit => switch (_authMode) {
    AuthMode.credentials =>
      _usernameController.text.trim().isNotEmpty &&
          _passwordController.text.isNotEmpty,
    AuthMode.ldap =>
      _ldapUsernameController.text.trim().isNotEmpty &&
          _ldapPasswordController.text.isNotEmpty,
    AuthMode.token => _apiKeyController.text.trim().isNotEmpty,
    AuthMode.sso => true,
  };

  void _checkAuthStateError() {
    final authState = ref.read(authStateManagerProvider).asData?.value;
    _fieldTexts = _currentFieldTexts;
    if (authState?.error != null && authState!.error!.isNotEmpty) {
      setState(() {
        _loginError = _formatLoginError(authState.error!);
        // Switch to token tab if the error is about API keys
        if (authState.error!.contains('apiKey')) {
          if (_signInOptions.tokenRetired) {
            _loginError = AppLocalizations.of(context)!
                .openWebUiPastedTokenRetired;
          } else {
            _authMode = AuthMode.token;
          }
        }
      });
    }
  }

  Future<void> _loadSavedCredentials() async {
    // While another account is added, the saved sign-in is the one of the
    // account it was added from, not of the one being signed in to.
    if (ref.read(accountAdditionOriginProvider) != null) return;
    final storage = ref.read(optimizedStorageServiceProvider);
    final savedCredentials = await storage.getSavedCredentials();
    final account = _signInAccountId;
    // Signed in last with a pasted token, which this server takes no more:
    // the saved sign-in says so while it lasts, and the account's own record
    // once the core cleared a refused one.
    final savedHere =
        savedCredentials != null && savedCredentials['serverId'] == account;
    final pastedToken = savedHere
        ? savedCredentials['authType'] == AuthTypes.token
        : account != null &&
              _signInOptions.tokenRetired &&
              await _lastSignedInWithPastedToken(account);
    if (!mounted) return;
    setState(() {
      if (savedCredentials != null) {
        _usernameController.text = savedCredentials['username'] ?? '';
      }
      if (pastedToken && _signInOptions.tokenRetired) {
        _loginError = AppLocalizations.of(context)!.openWebUiPastedTokenRetired;
      }
    });
  }

  /// An optional notice: a read that fails shows none.
  Future<bool> _lastSignedInWithPastedToken(String account) async {
    try {
      return await ref
          .read(optimizedStorageServiceProvider)
          .lastSignedInWithPastedToken(account);
    } catch (error) {
      DebugLogger.warning(
        'pasted-token-fact-read-failed',
        scope: 'auth/page',
        data: {'errorType': error.runtimeType.toString()},
      );
      return false;
    }
  }

  /// Puts the cursor where typing starts: the username, or the password when
  /// the username was remembered.
  void _focusFirstEmptyField() {
    if (_twoStep != null) return;
    final FocusNode? node = switch (_authMode) {
      AuthMode.credentials =>
        _usernameController.text.trim().isEmpty
            ? _usernameFocus
            : _passwordFocus,
      AuthMode.ldap =>
        _ldapUsernameController.text.trim().isEmpty
            ? _ldapUsernameFocus
            : _ldapPasswordFocus,
      AuthMode.token => _tokenFocus,
      AuthMode.sso => null,
    };
    if (node != null && node.context != null) node.requestFocus();
  }

  @override
  void dispose() {
    _usernameFocus.dispose();
    _passwordFocus.dispose();
    _ldapUsernameFocus.dispose();
    _ldapPasswordFocus.dispose();
    _tokenFocus.dispose();
    // Left while the browser is open: nothing waits for its answer now.
    if (_browserOpen) unawaited(_browserActions?.cancelBrowserSignIn());
    _usernameController.dispose();
    _passwordController.dispose();
    _apiKeyController.dispose();
    _ldapUsernameController.dispose();
    _ldapPasswordController.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    if (_isSigningIn) return;

    final l10n = AppLocalizations.of(context)!;
    if (!_formKey.currentState!.validate()) return;
    // Sign in with what was validated and submitted: the method and fields
    // can change while the sign-in waits on a confirmation or the server.
    final mode = _authMode;
    final username = mode == AuthMode.ldap
        ? _ldapUsernameController.text.trim()
        : _usernameController.text.trim();
    final password = mode == AuthMode.ldap
        ? _ldapPasswordController.text
        : _passwordController.text;
    final token = _apiKeyController.text.trim();
    if (!await _mayLeaveActiveAccount() || !mounted) return;

    setState(() {
      _isSigningIn = true;
      _loginError = null;
    });

    try {
      // Save server config on first sign-in attempt if it's a new config
      // This persists the server so user can retry with different credentials
      if (_serverConfig != null && !_serverConfigSaved) {
        await _saveServerConfig(_serverConfig!);
        _serverConfigSaved = true;
      }
      if (!await _signInTargetStillSelected()) {
        throw StateError(
          'The selected server changed before sign-in was ready.',
        );
      }
      if (!mounted) return;

      final actions = ref.read(authActionsProvider);
      bool success;

      switch (mode) {
        case AuthMode.credentials:
          success = await actions.login(
            username,
            password,
            rememberCredentials: true,
          );
        case AuthMode.token:
          success = await actions.loginWithApiKey(
            token,
            rememberCredentials: true,
          );
        case AuthMode.ldap:
          success = await actions.ldapLogin(
            username,
            password,
            rememberCredentials: true,
          );
        case AuthMode.sso:
          // SSO is handled by navigating to SsoAuthPage
          return;
      }

      if (!success) {
        final authState = ref.read(authStateManagerProvider);
        throw Exception(authState.error ?? l10n.loginFailed);
      }

      if (!mounted) return;

      ConduitHaptics.success();

      // Success - navigation will be handled by auth state change
    } on OpenWebUiTwoStepRequired catch (e) {
      // The password was right; the server asks for a second step before it
      // issues a session.
      if (!mounted) return;
      setState(() {
        _twoStep = e.challenge;
        _twoStepAccount = username;
      });
    } catch (e) {
      if (!mounted) return;
      // Don't clear server config on auth failure - user should be able to retry
      // The server config is valid (passed OpenWebUI verification), only the
      // credentials were wrong or there was a network issue
      setState(() {
        _loginError = _formatLoginError(e.toString());
      });
      ConduitHaptics.error();
    } finally {
      if (mounted) {
        setState(() {
          _isSigningIn = false;
        });
      }
    }
  }

  /// Back to server setup, except while adding another account: then back
  /// to where that began, or -- once this sign-in has become the active
  /// account -- Cancel, which drops it and returns to the previous account.
  UtilityBackNavigation _backNavigation(
    AppLocalizations l10n, {
    required bool abandonable,
  }) {
    const key = ValueKey<String>('authentication-back-button');
    if (abandonable) {
      return UtilityBackNavigation(
        label: l10n.cancel,
        buttonKey: key,
        onPressed: _cancelAddition,
      );
    }
    if (ref.watch(accountAdditionOriginProvider) != null && context.canPop()) {
      return UtilityBackNavigation(
        label: l10n.back,
        buttonKey: key,
        onPressed: () => context.pop(),
      );
    }
    return UtilityBackNavigation(
      label: l10n.backToServerSetup,
      buttonKey: key,
      onPressed: () => context.go(Routes.serverConnection),
    );
  }

  /// The first attempt makes the server's new account the active one. While
  /// another account is added that leaves the one it was added from, and
  /// stops a reply still being written there, so ask first.
  Future<bool> _mayLeaveActiveAccount() async {
    if (_serverConfig == null ||
        _serverConfigSaved ||
        ref.read(accountAdditionOriginProvider) == null) {
      return true;
    }
    return confirmLeavingActiveAccount(context, ref);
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
        .read(authStateManagerProvider.notifier)
        .selectUnauthenticatedServerConfig(config, canCommit: addition);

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
      await ref.read(backendConfigProvider.future);
      await ref
          .read(backendConfigProvider.notifier)
          .cacheForServer(backendConfig, config.id);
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

  /// Cancel: drops the added account and returns to the account it was
  /// added from, or stays and says so when it could not be dropped.
  Future<void> _cancelAddition() async {
    if (!await abandonAddedAccount(context, ref) && mounted) {
      setState(() => _loginError = AppLocalizations.of(context)!.errorMessage);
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

  String _formatLoginError(String error) {
    final l10n = AppLocalizations.of(context)!;
    return switch (classifySignInFailure(error)) {
      SignInFailure.browserSignInSessionExpired =>
        l10n.browserSignInSessionExpired,
      SignInFailure.openWebUiSessionEnded => l10n.authSessionExpired,
      SignInFailure.openWebUiAppSessionsDisabled =>
        l10n.openWebUiAppSessionsDisabled,
      // Its own words come with the web sign-in's screens.
      SignInFailure.openWebUiSignInTooOld => l10n.genericSignInFailed,
      SignInFailure.twoStepRequired => l10n.signInTwoStepVerificationRequired,
      SignInFailure.twoStepSessionRejected => l10n.twoStepExpired,
      SignInFailure.accountPendingApproval => l10n.signInAccountPendingApproval,
      SignInFailure.apiKeyNotSupported => l10n.apiKeyNotSupported,
      SignInFailure.apiKeyNoLongerSupported => l10n.apiKeyNoLongerSupported,
      SignInFailure.ldapNotEnabled => l10n.ldapNotEnabled,
      SignInFailure.invalidCredentials => l10n.invalidCredentials,
      SignInFailure.serverRedirect => l10n.serverRedirectingHttps,
      SignInFailure.tailscaleAlwaysNotConnected =>
        l10n.tailscaleAlwaysNotConnected,
      SignInFailure.tailscaleAlwaysNotInBuild => l10n.tailscaleAlwaysNotInBuild,
      SignInFailure.unreachable => l10n.unableToConnectServer,
      SignInFailure.timedOut => l10n.requestTimedOut,
      SignInFailure.failed => l10n.genericSignInFailed,
    };
  }

  @override
  Widget build(BuildContext context) {
    // Listen for auth state changes to run post-login side effects.
    ref.listen<AsyncValue<AuthState>>(authStateManagerProvider, (
      previous,
      next,
    ) {
      final nextState = next.asData?.value;
      final prevState = previous?.asData?.value;
      if (mounted &&
          nextState?.isAuthenticated == true &&
          prevState?.isAuthenticated != true) {
        DebugLogger.auth(
          'Authentication successful, initializing background resources',
        );

        // Model selection will be handled by the chat page
        // to avoid widget disposal issues

        // Navigation is handled automatically by the router when auth state
        // changes to authenticated. Calling context.go() here can race with
        // the redirect and duplicate the shell navigator during auth recovery.
      }
    });

    // Rebuilt when the browser sign-in config of the account's server loads
    // or changes; a config that loads after the page opened makes browser
    // sign-in the method, unless the user picked one already.
    if (ref.watch(browserAuthPortProvider).isSupported) {
      final account = _resolvedServerConfig;
      if (account != null) {
        ref.watch(browserSignInConfigProvider(account));
        ref.listen(browserSignInConfigProvider(account), (previous, next) {
          if (!mounted ||
              _authModeChosen ||
              _browserConfigChosen ||
              previous?.value != null ||
              next.value == null) {
            return;
          }
          setState(() => _authMode = AuthMode.sso);
        });
      }
    }

    final l10n = AppLocalizations.of(context)!;
    final abandonable =
        ref.watch(pendingSignInAbandonableProvider).value ?? false;

    final twoStep = _twoStep;
    final cupertino = context.usesCupertinoChrome;
    final backNavigation = _backNavigation(l10n, abandonable: abandonable);

    // The system back and the edge swipe leave as Cancel does, so they cannot
    // leave an added account that never signed in as the active one. During
    // a second step they return to the sign-in form.
    return PopScope(
      canPop: !abandonable && twoStep == null,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_twoStep != null) {
          _leaveTwoStep();
        } else {
          _cancelAddition();
        }
      },
      child: UtilityPageScaffold.auth(
        title: l10n.signIn,
        largeTitle: true,
        backNavigation: backNavigation,
        bottomAction: twoStep == null && _methodsKnown
            ? (cupertino ? _buildCupertinoSignInButton() : _buildSignInButton())
            : null,
        body: Form(
          key: _formKey,
          child: cupertino
              ? _buildCupertinoBody(
                  l10n,
                  twoStep: twoStep,
                  changeServer: abandonable ? null : backNavigation.onPressed,
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildHeader(),
                    const SizedBox(height: Spacing.xl),
                    if (twoStep != null)
                      OpenWebUiTwoStepForm(
                        key: ObjectKey(twoStep),
                        challenge: twoStep,
                        account: _twoStepAccount,
                        onCancel: _leaveTwoStep,
                        mayFinish: _signInTargetStillSelected,
                        formatSignInError: _formatLoginError,
                      )
                    else if (!_methodsKnown)
                      _pendingMethods()
                    else ...[
                      _buildAuthMethodSection(),
                      const SizedBox(height: Spacing.xl),
                      _buildAuthForm(),
                    ],
                  ],
                ),
        ),
      ),
    );
  }

  /// The iOS sign-in: the server as a grouped row with Change, the methods
  /// as a segmented control, and the fields as one grouped section whose
  /// footer guides or, after a failed attempt, says why. Each field names
  /// itself with a leading label, as the server step's address field does,
  /// so a filled form still says what each value is.
  Widget _buildCupertinoBody(
    AppLocalizations l10n, {
    required OpenWebUiTwoStepChallenge? twoStep,
    required VoidCallback? changeServer,
  }) {
    final methods = _availableAuthModes;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildCupertinoServerRow(l10n, changeServer: changeServer),
        const SizedBox(height: Spacing.lg + Spacing.xs),
        if (twoStep != null)
          OpenWebUiTwoStepForm(
            key: ObjectKey(twoStep),
            challenge: twoStep,
            account: _twoStepAccount,
            onCancel: _leaveTwoStep,
            mayFinish: _signInTargetStillSelected,
            formatSignInError: _formatLoginError,
          )
        else if (!_methodsKnown)
          _pendingMethods()
        else ...[
          if (methods.length > 1) ...[
            _buildAuthMethodSection(),
            const SizedBox(height: Spacing.lg),
          ],
          _buildCupertinoAuthForm(l10n),
        ],
      ],
    );
  }

  Widget _buildCupertinoServerRow(
    AppLocalizations l10n, {
    required VoidCallback? changeServer,
  }) {
    final address = _serverAddressForDisplay(_resolvedServerConfig?.url);
    final host = address.replaceFirst(RegExp(r'^https?://'), '');
    return AuthGroupedCard(
      children: [
        AuthGroupedRow(
          key: const ValueKey<String>('authentication-server-row'),
          leading: const AuthIconTile(
            assetName: 'assets/icons/open_webui_tab.png',
            assetSize: 17,
            size: 30,
          ),
          title: host,
          subtitle: l10n.backendChooserOpenWebUITitle,
          semanticLabel: '${l10n.backendChooserOpenWebUITitle}. $address',
          verticalPadding: Spacing.sm,
          trailing: changeServer == null
              ? null
              : AuthRowTextButton(
                  key: const ValueKey<String>('authentication-change-server'),
                  label: l10n.signInChangeServer,
                  onPressed: _isSigningIn ? null : changeServer,
                ),
        ),
      ],
    );
  }

  Widget _buildCupertinoAuthForm(AppLocalizations l10n) {
    final error = _isSigningIn ? null : _loginError;
    final visibilityToggle = _buildVisibilityToggle(l10n);
    switch (_authMode) {
      case AuthMode.credentials when _hasLoginFormEnabled:
        return AutofillGroup(
          onDisposeAction: _autofillDisposeAction,
          child: AuthGroupedSection(
            key: const ValueKey('credentials_form'),
            error: error,
            children: [
              AuthGroupedTextField(
                controller: _usernameController,
                focusNode: _usernameFocus,
                label: l10n.authFieldEmail,
                placeholder: l10n.authEmailPlaceholder,
                semanticLabel: l10n.usernameOrEmail,
                keyboardType: TextInputType.emailAddress,
                textInputAction: TextInputAction.next,
                autofillHints: const [
                  AutofillHints.username,
                  AutofillHints.email,
                ],
                validator: (value) => InputValidationService.combine([
                  InputValidationService.validateRequired,
                  InputValidationService.validateEmailOrUsername,
                ])(value),
                onSubmitted: (_) => _passwordFocus.requestFocus(),
              ),
              AuthGroupedTextField(
                controller: _passwordController,
                focusNode: _passwordFocus,
                label: l10n.password,
                placeholder: l10n.authFieldRequired,
                semanticLabel: l10n.password,
                obscureText: _obscurePassword,
                textInputAction: TextInputAction.go,
                autofillHints: const [AutofillHints.password],
                validator: InputValidationService.validateRequired,
                onSubmitted: (_) => _submitFromKeyboard(),
                trailing: visibilityToggle,
              ),
            ],
          ),
        );
      case AuthMode.ldap when _hasLdapEnabled:
        return AutofillGroup(
          onDisposeAction: _autofillDisposeAction,
          child: AuthGroupedSection(
            key: const ValueKey('ldap_form'),
            footer: l10n.ldapDescription,
            error: error,
            children: [
              AuthGroupedTextField(
                controller: _ldapUsernameController,
                focusNode: _ldapUsernameFocus,
                label: l10n.ldapUsername,
                placeholder: l10n.authFieldRequired,
                semanticLabel: l10n.ldapUsername,
                textInputAction: TextInputAction.next,
                autofillHints: const [AutofillHints.username],
                validator: InputValidationService.validateRequired,
                onSubmitted: (_) => _ldapPasswordFocus.requestFocus(),
              ),
              AuthGroupedTextField(
                controller: _ldapPasswordController,
                focusNode: _ldapPasswordFocus,
                label: l10n.password,
                placeholder: l10n.authFieldRequired,
                semanticLabel: l10n.password,
                obscureText: _obscurePassword,
                textInputAction: TextInputAction.go,
                autofillHints: const [AutofillHints.password],
                validator: InputValidationService.validateRequired,
                onSubmitted: (_) => _submitFromKeyboard(),
                trailing: visibilityToggle,
              ),
            ],
          ),
        );
      case AuthMode.token:
        return AuthGroupedSection(
          key: const ValueKey('api_key_form'),
          footer: l10n.tokenHint,
          error: error,
          children: [
            AuthGroupedTextField(
              controller: _apiKeyController,
              focusNode: _tokenFocus,
              label: l10n.authTokenFieldLabel,
              placeholder: l10n.authFieldRequired,
              semanticLabel: l10n.token,
              obscureText: _obscurePassword,
              textInputAction: TextInputAction.go,
              autofillHints: const [AutofillHints.password],
              validator: (value) =>
                  _validateJwtToken(value ?? _apiKeyController.text),
              onSubmitted: (_) => _submitFromKeyboard(),
              trailing: visibilityToggle,
            ),
          ],
        );
      case AuthMode.sso:
        return _buildCupertinoSsoSection(l10n, error: error);
      case AuthMode.credentials || AuthMode.ldap:
        return const SizedBox.shrink();
    }
  }

  /// The SSO method as grouped rows: the ways in and out of browser sign-in
  /// that [BrowserSignInSection] offers on other platforms.
  Widget _buildCupertinoSsoSection(AppLocalizations l10n, {String? error}) {
    final theme = context.conduitTheme;
    final configured = _browserConfigured;
    final idle = !_isSigningIn;
    final address = Uri.tryParse(_resolvedServerConfig?.url ?? '');
    AuthGroupedRow action(
      String key,
      String title,
      VoidCallback onTap, {
      bool chevron = false,
    }) => AuthGroupedRow(
      key: ValueKey<String>(key),
      title: title,
      titleColor: idle ? theme.buttonPrimary : theme.textTertiary,
      showChevron: chevron,
      onTap: idle ? onTap : null,
    );
    return AuthGroupedSection(
      key: const ValueKey<String>('sso_form'),
      footer: _browserOpen
          ? l10n.browserSignInWaiting
          : [
              if (configured) l10n.browserSignInContinueSubtitle,
              _ssoSubtitle(l10n),
              if (configured && address?.scheme.toLowerCase() == 'http')
                l10n.browserSignInHttpWarning,
            ].join('\n'),
      error: error,
      children: [
        if (configured && _browserFailure == BrowserSignInFailure.userNotFound)
          action('browser-sign-in-retry', l10n.retry, _retryBrowserSignIn),
        if (_offersInAppAfterBrowserFailure)
          action(
            'browser-sign-in-use-in-app',
            l10n.browserSignInUseInApp,
            _navigateToSso,
          ),
        if (_offersSettingsAfterBrowserFailure)
          action(
            'browser-sign-in-settings',
            l10n.browserSignInSettings,
            _openBrowserSignInSettings,
            chevron: true,
          ),
      ],
    );
  }

  void _submitFromKeyboard() {
    if (!_canSubmit) return;
    if (_authMode == AuthMode.sso) {
      _signInWithSso();
    } else {
      _signIn();
    }
  }

  /// The SSO method signs in through the browser when it is set up for this
  /// server.
  bool get _ssoInBrowser => _authMode == AuthMode.sso && _browserConfigured;

  /// The in-app page is offered beside browser sign-in only once the browser
  /// failed in a way its message says the in-app page gets around.
  bool get _offersInAppAfterBrowserFailure {
    final failure = _browserFailure;
    return _browserConfigured &&
        _hasWebViewSso &&
        failure != null &&
        browserSignInSuggestsInApp(failure);
  }

  /// Browser sign-in is set up in the server's settings, so this page offers
  /// its settings only once a sign-in failed in a way they fix.
  bool get _offersSettingsAfterBrowserFailure {
    final failure = _browserFailure;
    return _browserConfigured &&
        failure != null &&
        browserSignInSuggestsSettings(failure);
  }

  /// The SSO method can only set up browser sign-in: it is not set up, and
  /// the in-app page cannot run here.
  bool get _ssoSetUpOnly =>
      _authMode == AuthMode.sso &&
      _signInOptions.route == SsoRoute.browserSetup;

  void _signInWithSso() {
    if (_ssoInBrowser) {
      unawaited(_signInWithBrowser());
    } else if (_ssoSetUpOnly) {
      unawaited(_openBrowserSignInSettings());
    } else {
      unawaited(_navigateToSso());
    }
  }

  Widget _buildVisibilityToggle(AppLocalizations l10n) {
    return AuthPasswordVisibilityButton(
      key: const ValueKey<String>('authentication-password-visibility'),
      obscured: _obscurePassword,
      label: _obscurePassword ? l10n.showPassword : l10n.hidePassword,
      onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
    );
  }

  /// The step's title already says Sign In; the button goes on, as Apple
  /// Account's sign-in does, rather than repeat it.
  Widget _buildCupertinoSignInButton() {
    final l10n = AppLocalizations.of(context)!;
    if (_browserOpen) {
      return AuthPrimaryButton(
        key: const ValueKey<String>('authentication-submit'),
        label: l10n.cancel,
        onPressed: _cancelBrowserSignIn,
      );
    }
    final sso = _authMode == AuthMode.sso;
    return AuthPrimaryButton(
      key: const ValueKey<String>('authentication-submit'),
      label: _ssoSetUpOnly
          ? l10n.browserSignInSetUp
          : sso
          ? l10n.signInContinueWithSso
          : l10n.continueButton,
      busyLabel: l10n.signingIn,
      busy: _isSigningIn,
      onPressed: !_canSubmit ? null : (sso ? _signInWithSso : _signIn),
    );
  }

  void _leaveTwoStep() {
    ref.read(authStateManagerProvider.notifier).cancelTwoStepSignIn();
    setState(() {
      _twoStep = null;
      _loginError = null;
    });
  }

  Widget _buildHeader() {
    return Text(
      _serverAddressForDisplay(_resolvedServerConfig?.url),
      textAlign: TextAlign.center,
      style: AppTypography.bodySmallStyle.copyWith(
        color: context.conduitTheme.textSecondary,
        fontFamily: AppTypography.monospaceFontFamily,
      ),
    );
  }

  /// Leaving the page commits the autofill context, which makes iOS offer to
  /// save the password. Not for one the server just rejected.
  AutofillContextAction get _autofillDisposeAction => _loginError == null
      ? AutofillContextAction.commit
      : AutofillContextAction.cancel;

  ServerConfig? get _resolvedServerConfig {
    final activeServerAsync = ref.watch(activeServerProvider);
    return _serverConfig ??
        activeServerAsync.maybeWhen(data: (s) => s, orElse: () => null);
  }

  Widget _buildAuthMethodSection() {
    final methods = _availableAuthModes;
    if (methods.length <= 1) return const SizedBox.shrink();

    var selectedIndex = methods.indexOf(_authMode);
    if (selectedIndex < 0) selectedIndex = 0;

    return InsetGroupedSection(
      key: const ValueKey<String>('authentication-mode-selector'),
      flat: true,
      padding: EdgeInsets.zero,
      child: AdaptiveSegmentedControl(
        labels: methods.map(_authModeLabel).toList(growable: false),
        selectedIndex: selectedIndex,
        onValueChanged: (index) {
          final mode = methods[index];
          if (mode == _authMode) return;
          setState(() {
            _authModeChosen = true;
            _authMode = mode;
            _loginError = null;
            _obscurePassword = true;
          });
        },
      ),
    );
  }

  String _ssoSubtitle(AppLocalizations l10n) {
    final providers = _oauthProviders.enabledProviders;
    if (providers.length > 1) {
      return providers.map(_oauthProviders.getProviderDisplayName).join(' · ');
    }
    return l10n.ssoDescription;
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

  Widget _buildAuthForm() {
    final form = switch (_authMode) {
      AuthMode.credentials when _hasLoginFormEnabled => _buildCredentialsForm(),
      AuthMode.ldap when _hasLdapEnabled => _buildLdapForm(),
      AuthMode.token => _buildApiKeyForm(),
      AuthMode.sso => _buildSsoSection(),
      _ => const SizedBox.shrink(),
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InsetGroupedSection(flat: true, child: form),
        if (_attemptState.isVisible) ...[
          const SizedBox(height: Spacing.md),
          ConnectionAttemptBanner(state: _attemptState),
        ],
      ],
    );
  }

  Widget _buildSsoSection() {
    final configured = _browserConfigured;
    final address = Uri.tryParse(_resolvedServerConfig?.url ?? '');
    return BrowserSignInSection(
      description: _ssoSubtitle(AppLocalizations.of(context)!),
      configured: configured,
      busy: _isSigningIn,
      insecureAddress: configured && address?.scheme.toLowerCase() == 'http',
      failure: _browserFailure,
      onUseInApp: _offersInAppAfterBrowserFailure ? _navigateToSso : null,
      onOpenSettings: _offersSettingsAfterBrowserFailure
          ? _openBrowserSignInSettings
          : null,
      onRetry: _retryBrowserSignIn,
    );
  }

  /// Opens the browser sign-in settings of the account's server.
  Future<void> _openBrowserSignInSettings() async {
    final current = _browserConfig;
    final failure = _browserFailure;
    await BrowserSignInSettingsSheet.show(
      context,
      providers: _browserAvailability.providers,
      providerLabel: _oauthProviders.getProviderDisplayName,
      initial: current,
      revealIssuer: failure != null && browserSignInNeedsIssuer(failure),
      onTest: (config) => ref
          .read(authActionsProvider)
          .diagnoseBrowserSignIn(config, server: _serverConfig),
      onSave: _saveBrowserSignInConfig,
      onRemove: current == null ? null : () => _saveBrowserSignInConfig(null),
    );
  }

  /// Saves [config] as the browser sign-in settings of the account's server,
  /// or removes them. A server being added keeps them on this page until its
  /// first sign-in saves the server.
  Future<void> _saveBrowserSignInConfig(BrowserSignInConfig? config) async {
    final accountId = _signInAccountId;
    final persist = _signInAccountSaved && accountId != null;
    if (persist) {
      await ref
          .read(authActionsProvider)
          .saveBrowserSignInConfig(accountId: accountId, config: config);
    }
    if (!mounted) return;
    setState(() {
      _chosenBrowserConfig = config;
      _browserConfigChosen = true;
      _browserConfigPersisted = persist;
      _browserFailure = null;
      _loginError = null;
      if (config != null) _authMode = AuthMode.sso;
    });
  }

  /// Signs in through the system browser, behind the same gates as the
  /// in-app SSO: the server is saved first, and must still be selected.
  Future<void> _signInWithBrowser() => _runBrowserSignIn(
    (actions, config) => actions.loginWithBrowser(
      config: config,
      canCommit: _additionInProgress,
    ),
  );

  /// Trades the access token of a sign-in Open WebUI refused for want of a
  /// user again, once the user signed in on the web; or signs in through the
  /// browser again when that is too late.
  Future<void> _retryBrowserSignIn() => _runBrowserSignIn(opensBrowser: false, (
    actions,
    config,
  ) async {
    if (await actions.retryBrowserExchange(canCommit: _additionInProgress)) {
      return true;
    }
    if (!mounted) return false;
    setState(() => _browserOpen = true);
    return actions.loginWithBrowser(
      config: config,
      canCommit: _additionInProgress,
    );
  });

  /// Runs [attempt] with the server's browser sign-in config once the
  /// server it signs in to is saved and still selected; [opensBrowser] says
  /// whether it opens the browser straight away.
  Future<void> _runBrowserSignIn(
    Future<bool> Function(AuthActions actions, BrowserSignInConfig config)
    attempt, {
    bool opensBrowser = true,
  }) async {
    final config = _browserConfig;
    if (!mounted || _isSigningIn || config == null) return;
    if (!await _mayLeaveActiveAccount() || !mounted) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() {
      _isSigningIn = true;
      _loginError = null;
      _browserFailure = null;
    });

    try {
      if (_serverConfig != null && !_serverConfigSaved) {
        await _saveServerConfig(_serverConfig!);
        _serverConfigSaved = true;
      }
      if (!await _signInTargetStillSelected()) {
        throw StateError(
          'The selected server changed before sign-in was ready.',
        );
      }
      if (!mounted) return;
      final actions = ref.read(authActionsProvider);
      _browserActions = actions;
      if (opensBrowser) setState(() => _browserOpen = true);
      if (await attempt(actions, config)) ConduitHaptics.success();
    } on OpenWebUiTwoStepRequired catch (e) {
      // The browser sign-in was right; the server asks for a second step
      // before it issues a session.
      if (!mounted) return;
      final accountId = _signInAccountId;
      setState(() {
        _twoStep = e.challenge;
        _twoStepAccount = accountId == null
            ? ''
            : ref.read(openWebUiAccountSummariesProvider)[accountId]?.email ??
                  '';
      });
    } on BrowserSignInException catch (e) {
      if (!mounted) return;
      final message = browserSignInFailureMessage(l10n, e.failure);
      setState(() {
        _browserFailure = e.failure;
        _loginError = message;
      });
      if (message != null) ConduitHaptics.error();
    } catch (e) {
      if (!mounted) return;
      setState(() => _loginError = _formatLoginError(e.toString()));
      ConduitHaptics.error();
    } finally {
      _browserActions = null;
      if (mounted) {
        setState(() {
          _isSigningIn = false;
          _browserOpen = false;
        });
      }
    }
  }

  /// Ends the browser sign-in waiting on the browser, as closing the browser
  /// would. Some browsers can't be closed from the app (Android's default
  /// browser), and the sign-in would wait for them until it timed out.
  void _cancelBrowserSignIn() {
    final actions = _browserActions;
    if (actions != null) unawaited(actions.cancelBrowserSignIn());
  }

  /// Validates that a token is a JWT and not an API key.
  /// API keys (sk-, api-, key-) don't work with WebSocket authentication.
  String? _validateJwtToken(String? value) {
    final l10n = AppLocalizations.of(context)!;
    return switch (jwtSignInTokenProblem(value)) {
      JwtTokenProblem.missing => l10n.validationMissingRequired,
      JwtTokenProblem.apiKey => l10n.apiKeyNotSupported,
      JwtTokenProblem.tooShort => l10n.tokenTooShort,
      null => null,
    };
  }

  Widget _buildApiKeyForm() {
    final l10n = AppLocalizations.of(context)!;

    return Column(
      key: const ValueKey('api_key_form'),
      children: [
        AccessibleFormField(
          label: l10n.token,
          hint: 'eyJ...',
          controller: _apiKeyController,
          validator: (value) =>
              _validateJwtToken(value ?? _apiKeyController.text),
          obscureText: _obscurePassword,
          isRequired: true,
          autocorrect: false,
          textInputAction: TextInputAction.done,
          suffixIcon: ConduitIconButton(
            icon: _obscurePassword
                ? (context.usesCupertinoChrome
                      ? CupertinoIcons.eye_slash
                      : Icons.visibility_off)
                : (context.usesCupertinoChrome
                      ? CupertinoIcons.eye
                      : Icons.visibility),
            iconColor: context.conduitTheme.iconSecondary,
            onPressed: () =>
                setState(() => _obscurePassword = !_obscurePassword),
            tooltip: _obscurePassword ? l10n.showPassword : l10n.hidePassword,
            isCompact: true,
          ),
          onSubmitted: (_) => _signIn(),
          autofillHints: const [AutofillHints.password],
        ),
        const SizedBox(height: Spacing.sm),
        Text(
          AppLocalizations.of(context)!.tokenHint,
          style: context.conduitTheme.bodySmall?.copyWith(
            color: context.conduitTheme.textSecondary,
          ),
        ),
      ],
    );
  }

  Widget _buildCredentialsForm() {
    final l10n = AppLocalizations.of(context)!;

    return AutofillGroup(
      onDisposeAction: _autofillDisposeAction,
      child: Column(
        key: const ValueKey('credentials_form'),
        children: [
          AccessibleFormField(
            label: l10n.usernameOrEmail,
            hint: l10n.usernameOrEmailHint,
            controller: _usernameController,
            validator: (value) {
              final v = value ?? _usernameController.text;
              return InputValidationService.combine([
                InputValidationService.validateRequired,
                (val) => InputValidationService.validateEmailOrUsername(val),
              ])(v);
            },
            keyboardType: TextInputType.emailAddress,
            textInputAction: TextInputAction.next,
            autocorrect: false,
            isRequired: true,
            onSubmitted: (_) => FocusScope.of(context).nextFocus(),
            autofillHints: const [AutofillHints.username, AutofillHints.email],
          ),
          const SizedBox(height: Spacing.lg),
          AccessibleFormField(
            label: l10n.password,
            hint: l10n.passwordHint,
            controller: _passwordController,
            validator: (value) {
              final v = value ?? _passwordController.text;
              return InputValidationService.combine([
                InputValidationService.validateRequired,
                (val) => InputValidationService.validateMinLength(
                  val,
                  1,
                  fieldName: AppLocalizations.of(context)!.password,
                ),
              ])(v);
            },
            obscureText: _obscurePassword,
            textInputAction: TextInputAction.done,
            autocorrect: false,
            isRequired: true,
            suffixIcon: ConduitIconButton(
              icon: _obscurePassword
                  ? (context.usesCupertinoChrome
                        ? CupertinoIcons.eye_slash
                        : Icons.visibility_off)
                  : (context.usesCupertinoChrome
                        ? CupertinoIcons.eye
                        : Icons.visibility),
              iconColor: context.conduitTheme.iconSecondary,
              onPressed: () =>
                  setState(() => _obscurePassword = !_obscurePassword),
              tooltip: _obscurePassword ? l10n.showPassword : l10n.hidePassword,
              isCompact: true,
            ),
            onSubmitted: (_) => _signIn(),
            autofillHints: const [AutofillHints.password],
          ),
        ],
      ),
    );
  }

  Widget _buildLdapForm() {
    final l10n = AppLocalizations.of(context)!;

    return AutofillGroup(
      onDisposeAction: _autofillDisposeAction,
      child: Column(
        key: const ValueKey('ldap_form'),
        children: [
          AccessibleFormField(
            label: l10n.ldapUsername,
            hint: l10n.ldapUsernameHint,
            controller: _ldapUsernameController,
            validator: (value) => InputValidationService.validateRequired(
              value ?? _ldapUsernameController.text,
            ),
            keyboardType: TextInputType.text,
            textInputAction: TextInputAction.next,
            autocorrect: false,
            isRequired: true,
            onSubmitted: (_) => FocusScope.of(context).nextFocus(),
            autofillHints: const [AutofillHints.username],
          ),
          const SizedBox(height: Spacing.lg),
          AccessibleFormField(
            label: l10n.password,
            hint: l10n.passwordHint,
            controller: _ldapPasswordController,
            validator: (value) {
              final v = value ?? _ldapPasswordController.text;
              return InputValidationService.combine([
                InputValidationService.validateRequired,
                (val) => InputValidationService.validateMinLength(
                  val,
                  1,
                  fieldName: l10n.password,
                ),
              ])(v);
            },
            obscureText: _obscurePassword,
            textInputAction: TextInputAction.done,
            autocorrect: false,
            isRequired: true,
            suffixIcon: ConduitIconButton(
              icon: _obscurePassword
                  ? (context.usesCupertinoChrome
                        ? CupertinoIcons.eye_slash
                        : Icons.visibility_off)
                  : (context.usesCupertinoChrome
                        ? CupertinoIcons.eye
                        : Icons.visibility),
              iconColor: context.conduitTheme.iconSecondary,
              onPressed: () =>
                  setState(() => _obscurePassword = !_obscurePassword),
              tooltip: _obscurePassword ? l10n.showPassword : l10n.hidePassword,
              isCompact: true,
            ),
            onSubmitted: (_) => _signIn(),
            autofillHints: const [AutofillHints.password],
          ),
          const SizedBox(height: Spacing.sm),
          Text(
            l10n.ldapDescription,
            style: context.conduitTheme.bodySmall?.copyWith(
              color: context.conduitTheme.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _navigateToSso() async {
    if (!mounted || _isSigningIn) return;
    if (!await _mayLeaveActiveAccount() || !mounted) return;
    setState(() {
      _isSigningIn = true;
      _loginError = null;
    });

    // Save server config first if needed. _saveServerConfig can throw (for
    // example when the selected server's API client is not ready in time), so
    // surface that like the credentials path instead of silently doing
    // nothing; the user can then retry the SSO button.
    if (_serverConfig != null && !_serverConfigSaved) {
      try {
        await _saveServerConfig(_serverConfig!);
        _serverConfigSaved = true;
      } catch (e) {
        DebugLogger.error(
          'sso-server-config-save-failed',
          scope: 'auth/page',
          data: {'errorType': e.runtimeType.toString()},
        );
        if (mounted) {
          setState(() {
            _loginError = _formatLoginError(e.toString());
          });
          ConduitHaptics.error();
        }
        if (mounted) setState(() => _isSigningIn = false);
        return;
      }
      if (!mounted) return;
    }
    if (!await _signInTargetStillSelected() || !mounted) {
      if (mounted) {
        setState(() {
          _loginError = AppLocalizations.of(context)!.genericSignInFailed;
          _isSigningIn = false;
        });
      }
      return;
    }

    // Opened, not awaited: a router refresh leaves a push's future
    // unanswered, which left this page signing in after the SSO page went.
    unawaited(
      context.pushNamed(
        RouteNames.ssoAuth,
        extra: _serverConfig ?? ref.read(activeServerProvider).value,
      ),
    );
    setState(() => _isSigningIn = false);
  }

  Widget _buildSignInButton() {
    final l10n = AppLocalizations.of(context)!;

    final setUpOnly = _ssoSetUpOnly;

    if (_browserOpen) {
      return ConduitButton(
        key: const ValueKey<String>('authentication-sign-in-button'),
        text: l10n.cancel,
        onPressed: _cancelBrowserSignIn,
        isSecondary: true,
        isFullWidth: true,
      );
    }

    String buttonText;
    if (_isSigningIn) {
      buttonText = l10n.signingIn;
    } else if (setUpOnly) {
      buttonText = l10n.browserSignInSetUp;
    } else {
      switch (_authMode) {
        case AuthMode.credentials:
          buttonText = l10n.signIn;
        case AuthMode.token:
          buttonText = l10n.signInWithToken;
        case AuthMode.ldap:
          buttonText = l10n.signInWithLdap;
        case AuthMode.sso:
          buttonText = l10n.signInWithSso;
      }
    }

    return ConduitButton(
      key: const ValueKey<String>('authentication-sign-in-button'),
      text: buttonText,
      onPressed: _isSigningIn || !_canSubmit
          ? null
          : _authMode == AuthMode.sso
          ? _signInWithSso
          : _signIn,
      isLoading: _isSigningIn,
      isFullWidth: true,
    );
  }
}
