import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/pasted_token_notice.dart';
import 'package:conduit_core/auth/openwebui_two_step.dart';
import 'package:conduit_core/auth/openwebui_web_sign_in.dart';
import 'package:conduit_core/auth/proxy_renewal.dart';
import 'package:conduit_core/auth/proxy_session.dart';
import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/models/openwebui_registry.dart'
    show isCapturedSessionHeader;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show accountAdditionOriginProvider;
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show witnessedRefusal;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/server_version_compat.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:crypto/crypto.dart';
import 'package:riverpod/riverpod.dart';

import 'account_scope.dart';
import 'package:conduit_core/providers/demo_mode.dart' show switchDemo;
import 'event_bus.dart';
import 'settled.dart';
import 'tailscale_refusal_error.dart';

/// Implements the `auth.*` family over the core's `AuthStateManager`: signing
/// in to the active account. Signing out of one, which hands over to the
/// next, is `accounts.signOut`.
///
/// The manager is where every login path already converges on mobile --
/// password, LDAP, API key, silent restore, trusted proxy -- so this is a
/// projection, not a reimplementation. What it adds is the boundary: a token
/// never leaves, and errors leave as codes rather than as server prose.
final class AuthService {
  AuthService(this._container, {EventBus? events}) : _events = events {
    // Another account in use moves the owner on; a reload of the same one
    // (as when the server ends the session) does not.
    _ownerWatch = _container.listen<AsyncValue<ServerConfig?>>(
      activeServerProvider,
      (previous, next) {
        final id = next.value?.id;
        if (next.hasValue) _twoStep.selectServer(id);
        if (previous?.value?.id != id) {
          _owner++;
          // In the same step: never shown under another account, never back.
          _settingsCodes = null;
        }
      },
    );
    // Every way a session comes to exist for an account (a password, LDAP
    // or token sign-in, a second step finished, a browser or SSO sign-in, a
    // silent sign-in with saved credentials, an account switched to that
    // arrives signed in) ends in a new token here. The same session restored
    // (start-up, a reconnect) keeps its token, and the server ending one
    // clears it: neither is new.
    _sessionWatch = _container.listen<String?>(
      authStateManagerProvider.select((state) => state.value?.token),
      (previous, next) {
        if (next != null) {
          _sessionSeen(sha256.convert(utf8.encode(next)).toString());
        }
      },
      fireImmediately: true,
    );
    if (events == null) return;
    // A session that changes in a way the account list does not show -- a
    // kept session becoming a connection issue, or back, or what its issue
    // says (another window's Retry) -- is announced, so every window asks
    // `auth.status` again.
    _watch = _container.listen<_Announced>(
      authStateManagerProvider.select(
        (state) => (
          state.value?.status,
          state.value?.hasValidToken ?? false,
          _failureOf(state.value),
        ),
      ),
      (previous, next) {
        if (previous != next) _announce();
      },
    );
    _demoWatch = _container.listen<bool>(
      reviewerModeProvider,
      (_, _) => _announce(),
    );
    _proxyWatch = _container.listen<String?>(
      proxySignInNeededProvider,
      (_, _) => _announce(),
    );
  }

  final ProviderContainer _container;
  final EventBus? _events;
  ProviderSubscription<_Announced>? _watch;
  ProviderSubscription<String?>? _proxyWatch;
  ProviderSubscription<bool>? _demoWatch;
  Timer? _announcing;

  /// `auth.changed`, once for a burst of changes.
  void _announce() {
    if (_events == null || _announcing != null) return;
    _announcing = Timer(const Duration(milliseconds: 150), () {
      _announcing = null;
      _events.emit(ConduitEventSpecs.authChanged, null);
    });
  }

  void dispose() {
    _watch?.close();
    _demoWatch?.close();
    _watch = null;
    _proxyWatch?.close();
    _proxyWatch = null;
    _ownerWatch?.close();
    _ownerWatch = null;
    _sessionWatch?.close();
    _sessionWatch = null;
    _announcing?.cancel();
    _announcing = null;
  }

  /// A password or LDAP sign-in waiting on its second step. Held here, as
  /// the phone's sign-in page holds it: the challenge token never leaves.
  final _twoStep = OpenWebUiTwoStepFlow();

  /// Moves on with every sign-in begun here and every change of the account
  /// in use: a two-step change asked under one owner ends no session and
  /// hands nothing to the sign-in under another ([owner]).
  int _owner = 0;
  ProviderSubscription<AsyncValue<ServerConfig?>>? _ownerWatch;
  ProviderSubscription<String?>? _sessionWatch;

  /// The last session's token, as a digest only: never the token.
  String? _lastSession;

  /// A new session: the owner moves, and any codes or notice waiting on
  /// the sign-in go (the account is signed in).
  void _sessionSeen(String session) {
    if (_lastSession == session) return;
    _lastSession = session;
    _twoStep.cancel();
    _owner++;
    _settingsCodes = null;
  }

  /// Read before a two-step change is sent, and compared when its answer
  /// lands.
  int get owner => _owner;

  /// New recovery codes made from Settings, for the sign-in of the account
  /// they belong to while it is signed out; empty when they may have been
  /// made but could not be shown (the notice instead). The sign-in's single
  /// pending step for them, in this process's memory only, never logged or
  /// put in an error. It goes, and never comes back, when another account
  /// comes into use, Continue is pressed, a sign-in begins, or the account
  /// is signed in by any path.
  ({String accountId, List<String> codes})? _settingsCodes;

  AuthStateManager get _manager =>
      _container.read(authStateManagerProvider.notifier);

  /// Waits for the manager's first build before reading state.
  ///
  /// `AuthStateManager.build` is async -- it restores a session from storage
  /// -- and reading the provider synchronously during startup would report
  /// `initial` for a user who is in fact signed in, which the UI would render
  /// as onboarding.
  Future<AuthSnapshot> status() async {
    await readSettled(_container, authStateManagerProvider.future);
    final snapshot = await _snapshot();
    if (snapshot.isAuthenticated || snapshot.notice != null) return snapshot;
    return await _pastedTokenRetired()
        ? snapshot.copyWith(notice: 'pastedTokenRetired')
        : snapshot;
  }

  /// Whether the account in use last signed in with a pasted token, which
  /// its server takes no more (Open WebUI 0.14.2 and later), so the sign-in
  /// page says why it offers none. Its saved sign-in says so while it lasts;
  /// once the core cleared a refused one, the fact the account keeps does.
  /// Only a version the server already said counts (any client's
  /// `/api/config` answer, or the config kept for it): an optional notice
  /// never makes this wait on the server.
  Future<bool> _pastedTokenRetired() async {
    try {
      final active = await readSettled(_container, activeServerProvider.future);
      if (active == null) return false;
      final storage = _container.read(optimizedStorageServiceProvider);
      if (!await lastSignedInWithPastedToken(storage, active.id)) return false;
      final version = OpenWebUiServerVersions.versionOf(active.url);
      return version != null && !ServerVersionCompat.takesPastedToken(version);
    } on Object {
      return false;
    }
  }

  Future<AuthSnapshot> loginWithPassword(PasswordLogin params) => _signIn(
    account: params.username,
    () => _manager.login(
      params.username,
      params.password,
      rememberCredentials: true,
    ),
  );

  Future<AuthSnapshot> loginWithLdap(PasswordLogin params) => _signIn(
    account: params.username,
    () => _manager.ldapLogin(
      params.username,
      params.password,
      rememberCredentials: true,
    ),
  );

  /// A session token (JWT) pasted from Open WebUI, checked as the phone's
  /// form checks it before the server is asked: API keys never sign in.
  Future<AuthSnapshot> loginWithApiKey(ApiKeyLogin params) async {
    switch (jwtSignInTokenProblem(params.apiKey)) {
      case JwtTokenProblem.apiKey:
        throw const RpcError(code: ConduitErrorCodes.apiKeyNotSupported);
      case JwtTokenProblem.tooShort:
        throw const RpcError(code: ConduitErrorCodes.tokenTooShort);
      case JwtTokenProblem.missing:
        throw const RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'auth.loginWithApiKey needs a token',
        );
      case null:
        break;
    }
    return _signIn(
      () => _manager.loginWithApiKey(params.apiKey, rememberCredentials: true),
    );
  }

  /// Runs a sign-in. A second step is not a failure: the snapshot carries
  /// it for the window to ask for the code. A failure leaves as a code.
  Future<AuthSnapshot> _signIn(
    Future<bool> Function() run, {
    String account = '',
  }) async {
    _owner++;
    _twoStep.cancel();
    _settingsCodes = null;
    // The server a second step belongs to, once it has settled: during
    // startup it is still being read, and a step filed under none would be
    // dropped the moment it is.
    final serverId = (await readSettled(
      _container,
      activeServerProvider.future,
    ))?.id;
    final owner = _owner;
    try {
      await run();
    } on OpenWebUiTwoStepRequired catch (required) {
      if (owner != _owner) {
        throw const RpcError(
          code: ConduitErrorCodes.twoStepExpired,
          args: {'reason': 'superseded'},
        );
      }
      _twoStep.begin(required.challenge, serverId: serverId, account: account);
      _announce();
    } on RpcError {
      rethrow;
    } catch (error) {
      throw _signInError(error);
    }
    return _snapshot();
  }

  /// What to add to an authenticator app for an `enroll` step.
  Future<TwoStepSetup> twoStepSetup() async {
    final pending = _pendingAt(OpenWebUiTwoStepAction.setup);
    final challenge = pending.challenge;
    final OpenWebUiTwoStepSetup setup;
    try {
      setup = await _manager.startTwoStepEnrollment(challenge);
    } catch (error) {
      throw _twoStepError(pending, error);
    }
    // A key for an attempt cancelled or replaced meanwhile: not this one's.
    _requireAttempt(pending);
    return TwoStepSetup(
      manualKey: setup.manualKey,
      qrSvg: setup.qrSvg,
      authenticatorUri: setup
          .authenticatorUri(account: pending.account)
          .toString(),
    );
  }

  /// Answers a `verify` or `enroll` step. A new authenticator comes with
  /// recovery codes, which are shown before the session is signed in to.
  Future<AuthSnapshot> twoStepVerify(TwoStepCode params) async {
    final pending = _pendingAt(OpenWebUiTwoStepAction.verify);
    if (params.code.trim().isEmpty) {
      throw const RpcError(code: ConduitErrorCodes.twoStepInvalidCode);
    }
    final challenge = pending.challenge;
    final OpenWebUiTwoStepSession session;
    try {
      session = await _manager.submitTwoStepCode(
        challenge,
        params.code,
        recovery: params.recovery && pending.allowsRecoveryCode,
      );
    } catch (error) {
      throw _twoStepError(pending, error);
    }
    // Cancelled, or another sign-in began, while the code was checked: the
    // session it brought finishes nothing.
    _requireAttempt(pending);
    if (_twoStep.holdForRecoveryCodes(pending, session)) {
      _announce();
      return _snapshot();
    }
    return _finishTwoStep(pending, session);
  }

  /// Redeems an administrator's recovery token: the step moves on to
  /// adding a new authenticator.
  Future<AuthSnapshot> twoStepRedeem(TwoStepResetToken params) async {
    final pending = _pendingAt(OpenWebUiTwoStepAction.redeem);
    if (params.resetToken.trim().isEmpty) {
      throw const RpcError(code: ConduitErrorCodes.twoStepInvalidCode);
    }
    final challenge = pending.challenge;
    final OpenWebUiTwoStepChallenge next;
    try {
      next = await _manager.redeemTwoStepResetToken(
        challenge,
        params.resetToken,
      );
    } catch (error) {
      throw _twoStepError(pending, error);
    }
    _requireAttempt(pending);
    try {
      _twoStep.redeemed(pending, next);
    } on OpenWebUiTwoStepException catch (error) {
      throw _twoStepError(pending, error);
    }
    _announce();
    return _snapshot();
  }

  /// Signs in with the session whose recovery codes were just shown, or,
  /// after new codes were made in Settings, goes on to the sign-in form.
  Future<AuthSnapshot> twoStepFinish() async {
    final pending = _currentTwoStep();
    final issued = pending?.issued;
    if (pending == null || issued == null) {
      if (_settingsCodes?.codes.isNotEmpty ?? false) {
        _settingsCodes = null;
        _announce();
        return _snapshot();
      }
      throw const RpcError(code: ConduitErrorCodes.twoStepExpired);
    }
    return _finishTwoStep(pending, issued);
  }

  /// After Settings made new recovery codes: the server has signed every
  /// session of the account out, so this one ends too, as signing out
  /// does ([AuthStateManager.logout]: the token and saved credentials go,
  /// so nothing signs back in by itself; the account and what is stored for
  /// it stay). The sign-in then shows [codes] once, as after enrolling,
  /// before its form; with none (made with an answer that could not be read,
  /// or not known) it says the codes may have been replaced instead.
  ///
  /// The codes wait on [accountId]'s sign-in (see [_settingsCodes] for when
  /// they go).
  ///
  /// Nothing at all when [owner] (read before the change was sent) is no
  /// longer the owner: another account, or a sign-in the user began, came
  /// since, and its session and step are not this change's to end. The
  /// owner is checked again after the sign-out's one wait: if it moved
  /// meanwhile, nothing is held. Returns whether the codes (or the notice)
  /// were handed over.
  Future<bool> endSessionShowingRecoveryCodes(
    List<String> codes, {
    required int owner,
    required String accountId,
  }) async {
    // Checked in the same step as the sign-out begins: nothing between.
    final serverId = _container.read(activeServerProvider).value?.id;
    if (owner != _owner || serverId != accountId) return false;
    await _manager.logout();
    if (owner != _owner) return false;
    _settingsCodes = (accountId: accountId, codes: List.unmodifiable(codes));
    _announce();
    return true;
  }

  /// Ends [accountId]'s session so it can sign in again, as Settings'
  /// two-step changes need a recent sign-in: signs out as
  /// [AuthStateManager.logout] does, keeping what is stored for the account.
  /// Nothing, and false, when another account is in use.
  Future<bool> endSessionToSignInAgain(String accountId) async {
    if (_container.read(activeServerProvider).value?.id != accountId) {
      return false;
    }
    await _manager.logout();
    return true;
  }

  /// Back to the sign-in form. The attempt ends in the core too, where its
  /// session would be committed: a code still being checked signs nobody in.
  Future<AuthSnapshot> twoStepCancel() async {
    if (_twoStep.current != null) {
      _manager.cancelTwoStepSignIn();
      _announce();
    }
    _twoStep.cancel();
    return _snapshot();
  }

  Future<AuthSnapshot> _finishTwoStep(
    OpenWebUiTwoStepAttempt pending,
    OpenWebUiTwoStepSession session,
  ) async {
    // Checked with no wait before the core commits the session: once it
    // starts, this attempt is the one in charge.
    _requireAttempt(pending);
    if (!_twoStep.beginCommit(pending)) {
      throw const RpcError(code: ConduitErrorCodes.twoStepExpired);
    }
    final bool signedIn;
    try {
      signedIn = await _manager.finishTwoStepSignIn(session);
    } catch (error) {
      final refusal = _signInError(error);
      final retry = refusal.code != ConduitErrorCodes.twoStepExpired;
      final current = identical(_currentTwoStep(), pending);
      _twoStep.endCommit(pending, retry: retry);
      if (current && !retry) {
        _manager.cancelTwoStepSignIn();
        _announce();
      }
      throw refusal;
    }
    _twoStep.endCommit(pending, retry: false);
    if (!signedIn) {
      throw const RpcError(code: ConduitErrorCodes.signInFailed);
    }
    return _snapshot();
  }

  /// The codes from Settings as [accountId]'s recovery-codes step, if
  /// there are any for it.
  TwoStepChallenge? _codesStep(String? accountId) {
    final pending = _settingsCodes;
    if (pending == null ||
        pending.accountId != accountId ||
        pending.codes.isEmpty) {
      return null;
    }
    return TwoStepChallenge(
      stage: TwoStepStage.recoveryCodes,
      recoveryCodes: pending.codes,
    );
  }

  OpenWebUiTwoStepAttempt? _currentTwoStep() {
    final active = _container.read(activeServerProvider);
    if (active.hasValue) _twoStep.selectServer(active.value?.id);
    return _twoStep.current;
  }

  void _requireAttempt(OpenWebUiTwoStepAttempt pending) {
    if (identical(_currentTwoStep(), pending) && _twoStep.canAnswer(pending)) {
      return;
    }
    throw const RpcError(
      code: ConduitErrorCodes.twoStepExpired,
      args: <String, String>{'reason': 'superseded'},
    );
  }

  void _failStep(
    OpenWebUiTwoStepAttempt pending,
    OpenWebUiTwoStepFailure failure,
  ) {
    _requireAttempt(pending);
    _twoStep.failed(pending, failure);
    if (_twoStep.current == null) {
      _manager.cancelTwoStepSignIn();
      _announce();
    }
  }

  OpenWebUiTwoStepAttempt _pendingAt(OpenWebUiTwoStepAction action) {
    final pending = _currentTwoStep();
    if (pending == null) {
      throw const RpcError(code: ConduitErrorCodes.twoStepExpired);
    }
    if (!_twoStep.canAnswer(pending) || !pending.allows(action)) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'the two-step sign-in is at ${pending.stage.name}',
      );
    }
    return pending;
  }

  /// A failed sign-in as a code, read from what the core threw: its words
  /// are fixed phrases and codes, never server prose.
  static RpcError _signInError(Object error) {
    final failure = classifySignInFailure(error.toString());
    // The refusal this call met, which says its reason as any refused call
    // does; the core's words name only whether the build lacks Tailscale.
    if (failure == SignInFailure.tailscaleAlwaysNotConnected ||
        failure == SignInFailure.tailscaleAlwaysNotInBuild ||
        failure == SignInFailure.tailscaleAlwaysNoRoute ||
        failure == SignInFailure.tailscaleNotAllowed ||
        failure == SignInFailure.savedServersUnread) {
      if (witnessedRefusal() case final refusal? when refusal.saysWhy) {
        return tailscaleRefusalRpcError(refusal)!;
      }
    }
    return RpcError(
      code: _signInFailureCode(failure),
      args:
          _alwaysRefusalArgs(failure) ??
          <String, String>{'reason': failure.name},
    );
  }

  /// A sign-in refused for a server set to Always, or for the saved servers
  /// unread, told as the refusal itself is (`tailscaleRefusalRpcError`); null
  /// for any other failure.
  static Map<String, String>? _alwaysRefusalArgs(SignInFailure failure) =>
      switch (failure) {
        SignInFailure.tailscaleAlwaysNotConnected => const <String, String>{
          'routing': 'always',
        },
        SignInFailure.tailscaleAlwaysNotInBuild => const <String, String>{
          'routing': 'always',
          'reason': 'notInBuild',
        },
        SignInFailure.tailscaleAlwaysNoRoute => const <String, String>{
          'routing': 'always',
          'reason': 'noRoute',
        },
        SignInFailure.tailscaleNotAllowed => const <String, String>{
          'reason': 'notAllowed',
        },
        SignInFailure.savedServersUnread => const <String, String>{
          'reason': 'savedServersUnread',
        },
        _ => null,
      };

  static String _signInFailureCode(SignInFailure failure) => switch (failure) {
    SignInFailure.browserSignInSessionExpired ||
    SignInFailure.openWebUiSessionEnded =>
      ConduitErrorCodes.sessionExpired,
    SignInFailure.openWebUiAppSessionsDisabled =>
      ConduitErrorCodes.signInDisabled,
    SignInFailure.openWebUiSignInTooOld => ConduitErrorCodes.signInTooOld,
    SignInFailure.twoStepRequired => ConduitErrorCodes.twoStepRequired,
    SignInFailure.twoStepSessionRejected => ConduitErrorCodes.twoStepExpired,
    SignInFailure.accountPendingApproval => ConduitErrorCodes.pendingApproval,
    SignInFailure.apiKeyNotSupported => ConduitErrorCodes.apiKeyNotSupported,
    SignInFailure.apiKeyNoLongerSupported =>
      ConduitErrorCodes.apiKeyNoLongerSupported,
    SignInFailure.ldapNotEnabled => ConduitErrorCodes.ldapNotEnabled,
    SignInFailure.accountArchived => ConduitErrorCodes.accountArchived,
    SignInFailure.invalidCredentials => ConduitErrorCodes.invalidCredentials,
    SignInFailure.serverRedirect => ConduitErrorCodes.serverRedirect,
    SignInFailure.tailscaleAlwaysNotConnected ||
    SignInFailure.tailscaleAlwaysNotInBuild ||
    SignInFailure.tailscaleAlwaysNoRoute ||
    SignInFailure.tailscaleNotAllowed ||
    SignInFailure.savedServersUnread =>
      ConduitErrorCodes.tailscaleNotConnected,
    SignInFailure.unreachable => ConduitErrorCodes.connectionFailed,
    SignInFailure.timedOut => ConduitErrorCodes.timeout,
    SignInFailure.signOutUnfinished ||
    SignInFailure.failed => ConduitErrorCodes.signInFailed,
  };

  RpcError _twoStepError(OpenWebUiTwoStepAttempt pending, Object error) {
    final failure = error is OpenWebUiTwoStepException
        ? error.failure
        : OpenWebUiTwoStepFailure.failed;
    _failStep(pending, failure);
    return RpcError(
      code: switch (failure) {
        OpenWebUiTwoStepFailure.invalidCode =>
          ConduitErrorCodes.twoStepInvalidCode,
        OpenWebUiTwoStepFailure.expired => ConduitErrorCodes.twoStepExpired,
        OpenWebUiTwoStepFailure.tooManyAttempts =>
          ConduitErrorCodes.twoStepTooManyAttempts,
        OpenWebUiTwoStepFailure.failed => ConduitErrorCodes.twoStepFailed,
      },
    );
  }

  /// The connection issue's Retry, as the phone's: the kept session is
  /// checked with the server again, or, with none kept, the saved sign-in
  /// is tried. The server is asked before the session is shown signed in
  /// ([AuthStateManager.retryConnectionIssue]): a refresh trusts the stored
  /// token at once, and a proxy still turning it away came back as signed
  /// in until its check failed a moment later.
  Future<AuthSnapshot> retry() async {
    final state = await readSettled(
      _container,
      authStateManagerProvider.future,
    );
    _manager.resetRetryCounter();
    try {
      if (state.hasValidToken) {
        await _manager.retryConnectionIssue();
      } else {
        await _manager.silentLogin();
      }
    } catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.connectionFailed,
        debugMessage: error.runtimeType.toString(),
      );
    }
    // Behind a proxy still turning the session away the check keeps
    // retrying for a while; the window keeps the issue shown meanwhile.
    return _settledSnapshot(limit: const Duration(seconds: 4));
  }

  /// Renews the active account's expired reverse-proxy session in place
  /// with what a proxy sign-in window captured: the account stays, its
  /// saved proxy cookies are replaced, and its session is checked again
  /// (or the window's Open WebUI session adopted, when it signed in too).
  Future<AuthSnapshot> renewProxy(ExternalAuthCompletion params) async {
    final active = await readSettled(_container, activeServerProvider.future);
    if (active == null) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'auth.renewProxy needs an active server',
      );
    }
    // The renewal belongs to the account whose window it was: another
    // account in charge now (on the same origin, say) is never written to,
    // neither when it asks nor at any write after.
    final account = AccountScope.capture(_container);
    final opened = params.account;
    if (opened == null) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'auth.renewProxy needs the account its window was for',
      );
    }
    if (opened != active.id) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: <String, String>{'reason': 'account'},
        debugMessage: 'the proxy sign-in was opened for another account',
      );
    }
    if (!_sameOrigin(active.url, params.origin)) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'origin': params.origin},
        debugMessage:
            'captured origin ${params.origin} is not the active server',
      );
    }
    final capture = ProxyAuthCapture(
      cookies: params.cookies,
      token: params.token,
    );
    if (capture.cookies.isEmpty && !capture.isFullyAuthenticated) {
      // The window closed with nothing to renew with.
      throw const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        args: <String, String>{'reason': 'nothingCaptured'},
      );
    }
    final ProxyRenewalOutcome outcome;
    try {
      outcome = await renewProxySessionInPlace(
        _container,
        activeServer: active,
        capture: capture,
        // Asked right before the first write, after everything that waits:
        // the account AND its session as the renewal began (a newer
        // sign-in on this account is not this renewal's to overwrite).
        canCommit: () => account.isCurrent,
      );
    } on ProxyRenewalWrongUser {
      // Someone else signed in at the proxy's window: nothing was saved.
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: <String, String>{'reason': 'account'},
        debugMessage: 'the proxy sign-in was for another user',
      );
    } catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.connectionFailed,
        debugMessage: error.runtimeType.toString(),
      );
    }
    if (outcome == ProxyRenewalOutcome.overtaken) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: <String, String>{'reason': 'account'},
        debugMessage: 'the account changed while the proxy session renewed',
      );
    }
    return _settledSnapshot();
  }

  Future<AuthSnapshot> silentLogin() async {
    await _manager.silentLogin();
    return _snapshot();
  }

  Future<bool> hasSavedCredentials() => _manager.hasSavedCredentials();

  /// Finishes a sign-in that happened in one of the desktop app's windows.
  ///
  /// Runs the core's [prevalidateProxySession] first, which is the whole
  /// point: trusted-header discovery can report success while handing back a
  /// JWT the server has already expired, so the token is proved with a real
  /// authenticated call before anything is persisted. A window closed halfway
  /// through therefore cannot leave a half-authenticated state.
  Future<AuthSnapshot> completeExternal(ExternalAuthCompletion params) async {
    // First, before anything is awaited: what the capture is for. The
    // account in charge (its session, and the addition it finishes, if one
    // is in progress), the revocations so far, and the saved servers as they
    // are now. If any of them moved by the time it would be kept, nothing of
    // it is kept, and the window signs in again: an edit made meanwhile is
    // never merged into it, nor overwritten by it.
    final storage = _container.read(optimizedStorageServiceProvider);
    final account = AccountScope.capture(_container);
    final revocations = storage.sessionRevocationRevision;
    final configs = storage.serverConfigRevision;
    final stillAdding = _container.read(accountAdditionOriginProvider) == null
        ? null
        : _container
              .read(accountAdditionOriginProvider.notifier)
              .stillInProgress();
    bool accountUnchanged() =>
        account.isCurrent &&
        storage.sessionRevocationRevision == revocations &&
        (stillAdding?.call() ?? true);
    bool unchanged() =>
        accountUnchanged() && storage.serverConfigRevision == configs;

    final active = await readSettled(_container, activeServerProvider.future);
    if (active == null) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'auth.completeExternal needs an active server',
      );
    }
    // Cookies are only meaningful to the origin that set them; attaching a
    // capture from one server to another would leak a session sideways.
    if (!_sameOrigin(active.url, params.origin)) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'origin': params.origin},
        debugMessage:
            'captured origin ${params.origin} is not the active server',
      );
    }

    // The capture is the account's whose window it was: once another account
    // is in charge (on the same origin, say), it is never filed on that one.
    final opened = params.account;
    if (opened != null && opened != active.id) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: <String, String>{'reason': 'account'},
        debugMessage: 'the sign-in window was opened for another account',
      );
    }

    // An earlier sign-out still unfinished (the window's begin could not
    // finish it) holds every proxy cookie back: the server is asked without
    // any, and a sign-in that needs one is refused.
    final held = _manager.signOutUnfinished;
    final server = held ? _withoutProxyCookies(active) : active;
    final cookies = held ? const <String, String>{} : params.cookies;
    final outcome = await prevalidateProxySession(
      serverConfig: server,
      capture: ProxyAuthCapture(cookies: cookies, token: params.token),
      workerManager: _container.read(workerManagerProvider),
    );
    if (outcome is! ProxySessionRejected &&
        (await storage.getEffectiveActiveServerId() != active.id ||
            !unchanged())) {
      throw _signInAgain();
    }

    switch (outcome) {
      case ProxySessionAuthenticated(
        :final serverConfig,
        :final token,
        :final user,
      ):
        final committed = await _manager.commitPrevalidatedProxySession(
          serverConfig: serverConfig,
          token: token,
          user: user,
          // Asked once, right before the commit's first write; the saved
          // servers are checked again inside storage's section as the
          // candidate is staged ([configs]). The commit itself moves the
          // session, so only the addition is asked from then on.
          mayBegin: unchanged,
          configRevision: configs,
          canCommit: stillAdding,
        );
        if (!committed) throw _signInAgain();
      case ProxySessionNeedsSignIn(:final serverConfig):
        // The proxy let us through but Open WebUI still wants credentials.
        // Not an error: the UI shows its sign-in form next, whose requests
        // pass the proxy too -- so the cookie the window captured stays on
        // the account, as the phone's sign-in page carries it on.
        await _keepProxyCookie(server, serverConfig, unchanged);
      case ProxySessionRejected(:final failure)
          when held && failure == ProxySessionFailure.notOpenWebUi:
        throw _webSignInError(OpenWebUiWebSignInFailure.signOutUnfinished);
      case ProxySessionRejected(:final failure):
        throw RpcError(
          code: switch (failure) {
            ProxySessionFailure.serverUnreachable =>
              ConduitErrorCodes.connectionFailed,
            ProxySessionFailure.notOpenWebUi =>
              ConduitErrorCodes.connectionFailed,
            ProxySessionFailure.tokenMissing =>
              ConduitErrorCodes.unauthenticated,
            ProxySessionFailure.tokenRejected =>
              ConduitErrorCodes.sessionExpired,
          },
          args: <String, String>{'reason': failure.name},
        );
    }
    return _snapshot();
  }

  /// `auth.beginWebSignIn`: a sign-in through a web window on Open WebUI
  /// 0.14.2 and later. The daemon asks the server for the request and keeps
  /// its state and PKCE verifier; the window gets the page to show and the
  /// callback to catch.
  Future<WebSignInStarted> beginWebSignIn(WebSignInStart params) async {
    try {
      final started = await _manager.beginOpenWebUiWebSignIn(
        accountId: params.account,
        provider: params.provider,
        atProxy: _throughProxy(params),
      );
      // Accepted, with a page to show: the sign-in owns what comes next. A
      // Settings change still out ends nothing, and its codes go; a begin
      // refused or failed takes nothing over. A sign-out a Settings change
      // began meanwhile ended this sign-in in the core, so it is not here.
      // The core keeps any two-step challenge, which the snapshot shows.
      _owner++;
      if (_settingsCodes != null) {
        _settingsCodes = null;
        _announce();
      }
      return WebSignInStarted(
        approvalUrl: started.approvalUrl.toString(),
        callbackPrefix: started.callbackPrefix,
      );
    } on OpenWebUiWebSignInException catch (error) {
      throw _webSignInError(error.failure, error);
    } on RpcError {
      rethrow;
    } catch (error) {
      throw _signInError(error);
    }
  }

  /// What the window got at the proxy, for the refusal it opened with: its
  /// cookies are only ever that refusal's, and of its address.
  OpenWebUiProxySignIn? _throughProxy(WebSignInStart params) {
    final WebSignInStart(
      proxyCookies: cookies,
      proxyOrigin: origin,
      proxyRefusal: named,
    ) = params;
    if (cookies == null && origin == null && named == null) return null;
    if (cookies == null || origin == null || named == null) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: "a window's cookies, their origin and the refusal they "
            'are for go together',
      );
    }
    final refusal = _manager.webSignInAtProxy(named);
    if (refusal == null) {
      throw _webSignInError(OpenWebUiWebSignInFailure.expired);
    }
    if (!_sameOrigin(refusal.server!.url, origin)) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: "the window's cookies are not of the refusal's address",
      );
    }
    return OpenWebUiProxySignIn(refusal, cookies);
  }

  /// `auth.completeWebSignIn`: the callback the window caught, checked
  /// against the request and traded for a session this app renews.
  Future<AuthSnapshot> completeWebSignIn(WebSignInCallback params) async {
    try {
      final committed = await _manager.completeOpenWebUiWebSignIn(
        params.callbackUrl,
        proxyCookies: params.proxyCookies,
      );
      if (!committed) throw _signInAgain();
    } on OpenWebUiWebSignInException catch (error) {
      throw _webSignInError(error.failure);
    } on RpcError {
      rethrow;
    } catch (error) {
      throw _signInError(error);
    }
    return _snapshot();
  }

  /// `auth.cancelWebSignIn`: the window of the sign-in waiting for
  /// [WebSignInCancel.callbackPrefix] closed. That sign-in only: another
  /// window's, begun since, goes on.
  CancelledResult cancelWebSignIn(WebSignInCancel params) {
    if (params.callbackPrefix.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'auth.cancelWebSignIn needs the sign-in to end',
      );
    }
    return CancelledResult(
      cancelled: _manager.cancelOpenWebUiWebSignIn(
        callbackPrefix: params.callbackPrefix,
      ),
    );
  }

  /// A web sign-in that did not finish, as a code: another account in charge
  /// is `auth.sessionExpired`, as `auth.completeExternal` says it.
  static RpcError _webSignInError(
    OpenWebUiWebSignInFailure failure, [
    OpenWebUiWebSignInException? atProxy,
  ]) =>
      RpcError(
        code: switch (failure) {
          OpenWebUiWebSignInFailure.disabled => ConduitErrorCodes.signInDisabled,
          OpenWebUiWebSignInFailure.superseded =>
            ConduitErrorCodes.sessionExpired,
          OpenWebUiWebSignInFailure.expired ||
          OpenWebUiWebSignInFailure.unexpectedAnswer ||
          OpenWebUiWebSignInFailure.unsupported ||
          OpenWebUiWebSignInFailure.proxySignInRequired ||
          OpenWebUiWebSignInFailure.signOutUnfinished ||
          OpenWebUiWebSignInFailure.refused => ConduitErrorCodes.signInFailed,
        },
        args: <String, String>{
          'reason': failure.name,
          'refusal': ?atProxy?.refusal,
          'address': ?atProxy?.server?.url,
        },
      );

  static ServerConfig _withoutProxyCookies(ServerConfig config) =>
      config.copyWith(
        customHeaders: {
          for (final header in config.customHeaders.entries)
            if (!isCapturedSessionHeader(header.key)) header.key: header.value,
        },
      );

  /// A capture that can no longer be kept as it was made: the window signs
  /// in again.
  static RpcError _signInAgain() => const RpcError(
    code: ConduitErrorCodes.sessionExpired,
    args: <String, String>{'reason': 'changed'},
    debugMessage: 'the account or its saved servers changed during sign-in',
  );

  /// Keeps the cookie a proxy sign-in captured in [config] -- the active
  /// account's connection with it -- on that account, not the shared
  /// address (`isCapturedSessionHeader`). Storage asks [unchanged] inside
  /// its own write, right before it writes; declined, the window signs in
  /// again. A reload of the account that then fails leaves its state
  /// unknown: never reported as kept, the window signs in again too.
  Future<void> _keepProxyCookie(
    ServerConfig before,
    ServerConfig config,
    bool Function() unchanged,
  ) async {
    // None in place of what ran out is kept too.
    if (!before.customHeaders.keys
        .followedBy(config.customHeaders.keys)
        .any(isCapturedSessionHeader)) {
      return;
    }
    final storage = _container.read(optimizedStorageServiceProvider);
    final kept = await storage.saveCapturedSessionHeaders(
      config,
      canCommit: unchanged,
    );
    if (!kept) throw _signInAgain();
    _container
      ..invalidate(serverConfigsProvider)
      ..invalidate(activeServerProvider);
    try {
      await readSettled(_container, activeServerProvider.future);
    } on Object catch (error, stackTrace) {
      DebugLogger.error(
        'proxy-cookie-reload-failed',
        scope: 'daemon/auth',
        error: error,
        stackTrace: stackTrace,
      );
      throw _signInAgain();
    }
  }

  /// Scheme, host and port, ignoring path and trailing slash.
  static bool _sameOrigin(String a, String b) {
    final left = Uri.tryParse(a);
    final right = Uri.tryParse(b);
    if (left == null || right == null) return false;
    return left.scheme == right.scheme &&
        left.host == right.host &&
        left.port == right.port;
  }

  Future<AuthSnapshot> setReviewerMode({required bool enabled}) async {
    await switchDemo(_container, on: enabled);
    return _snapshot();
  }

  static AuthPhase _mapPhase(AuthStatus status) => switch (status) {
    AuthStatus.initial => AuthPhase.initial,
    AuthStatus.loading => AuthPhase.loading,
    AuthStatus.authenticated => AuthPhase.authenticated,
    AuthStatus.unauthenticated => AuthPhase.unauthenticated,
    AuthStatus.tokenExpired => AuthPhase.tokenExpired,
    AuthStatus.error => AuthPhase.error,
    AuthStatus.credentialError => AuthPhase.credentialError,
  };

  /// The session once a check started here settles: `refresh` publishes
  /// loading first and the server's answer after (at most [limit]).
  Future<AuthSnapshot> _settledSnapshot({
    Duration limit = const Duration(seconds: 15),
  }) async {
    final deadline = DateTime.now().add(limit);
    while (DateTime.now().isBefore(deadline)) {
      final state = _container.read(authStateManagerProvider).value;
      if (state != null &&
          !state.isLoading &&
          state.status != AuthStatus.loading) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return _snapshot();
  }

  /// The session now. The active server is read settled: a sign-in or a
  /// renewal that just saved it has its provider rebuilding.
  Future<AuthSnapshot> _snapshot() async {
    ServerConfig? active;
    try {
      active = await readSettled(
        _container,
        activeServerProvider.future,
      ).timeout(const Duration(seconds: 5));
    } on Object {
      active = _container.read(activeServerProvider).asData?.value;
    }
    final state = _container.read(authStateManagerProvider).value;
    if (state == null) {
      return const AuthSnapshot(phase: AuthPhase.loading, isLoading: true);
    }
    final signedIn = state.isAuthenticated;
    if (signedIn) {
      _twoStep.cancel();
      _settingsCodes = null;
    }
    final pending = _settingsCodes;
    return AuthSnapshot(
      phase: _mapPhase(state.status),
      isAuthenticated: signedIn,
      isLoading: state.isLoading,
      // Whether, never what. The token stays in the secure store; every
      // authenticated request is made by this process.
      hasToken: state.hasValidToken,
      user: state.user == null ? null : _mapUser(state.user!),
      errorCode: _errorCodeFor(state),
      errorArgs:
          switch (state) {
            AuthState(status: AuthStatus.error, :final error?) =>
              _alwaysRefusalArgs(classifySignInFailure(error)),
            AuthState(status: AuthStatus.credentialError, :final error?)
                when classifySignInFailure(error) ==
                    SignInFailure.openWebUiAppSessionsDisabled =>
              const <String, String>{'reason': 'openWebUiAppSessionsDisabled'},
            _ => null,
          } ??
          const <String, String>{},
      isReviewerMode: _container.read(reviewerModeProvider),
      twoStep: signedIn
          ? null
          : _currentTwoStep()?.dto ?? _codesStep(active?.id),
      canRenewProxy: serverConfigHasProxyCookie(active),
      proxyAsks:
          signedIn &&
          active != null &&
          _container.read(proxySignInNeededProvider) == active.id,
      notice:
          pending != null &&
              pending.accountId == active?.id &&
              pending.codes.isEmpty
          ? 'twoStepCodesNotShown'
          : null,
    );
  }

  /// The core's `AuthState.error` is a human string, sometimes from the
  /// server. Errors cross the protocol as codes: the phase decides, and an
  /// error is read as the phone's sign-in page reads it (pending approval,
  /// an API key, a second step needed); anything else is a connection
  /// issue. The prose is dropped rather than shown in the server's locale.
  /// What [state]'s error says in a snapshot ([_errorCodeFor], and the
  /// arguments of a refusal): its prose is never compared.
  static (String?, SignInFailure?) _failureOf(AuthState? state) =>
      switch (state) {
        null => (null, null),
        AuthState(status: AuthStatus.error, :final error?) => (
          _errorCodeFor(state),
          classifySignInFailure(error),
        ),
        _ => (_errorCodeFor(state), null),
      };

  static String? _errorCodeFor(AuthState state) => switch (state.status) {
    AuthStatus.credentialError => switch (classifySignInFailure(
      state.error ?? '',
    )) {
      final failure
          when failure == SignInFailure.browserSignInSessionExpired ||
              failure == SignInFailure.openWebUiSessionEnded ||
              failure == SignInFailure.openWebUiAppSessionsDisabled ||
              failure == SignInFailure.openWebUiSignInTooOld ||
              failure == SignInFailure.accountArchived ||
              failure == SignInFailure.twoStepRequired ||
              failure == SignInFailure.accountPendingApproval =>
        _signInFailureCode(failure),
      _ => ConduitErrorCodes.invalidCredentials,
    },
    AuthStatus.tokenExpired => ConduitErrorCodes.sessionExpired,
    AuthStatus.error when state.error != null => switch (classifySignInFailure(
      state.error!,
    )) {
      SignInFailure.failed => ConduitErrorCodes.connectionFailed,
      final failure => _signInFailureCode(failure),
    },
    _ => null,
  };

  static AuthUser _mapUser(User user) => AuthUser(
    id: user.id,
    // `username` is what Open WebUI always populates; `name` is the optional
    // display override, so it wins when present.
    name: user.name?.trim().isNotEmpty ?? false ? user.name! : user.username,
    email: user.email.isEmpty ? null : user.email,
    role: user.role,
    avatarUrl: user.profileImage,
  );
}

typedef _Announced = (AuthStatus?, bool, (String?, SignInFailure?));

extension on OpenWebUiTwoStepAttempt {
  TwoStepStage get stage {
    if (issued != null) return TwoStepStage.recoveryCodes;
    return switch (challenge.kind) {
      OpenWebUiTwoStepKind.verify => TwoStepStage.verify,
      OpenWebUiTwoStepKind.enroll => TwoStepStage.enroll,
      OpenWebUiTwoStepKind.recover => TwoStepStage.recover,
    };
  }

  TwoStepChallenge get dto => TwoStepChallenge(
    stage: stage,
    account: account,
    expiresInSeconds: challenge.expiresIn.inSeconds,
    recoveryCodes: issued?.recoveryCodes ?? const <String>[],
  );
}
