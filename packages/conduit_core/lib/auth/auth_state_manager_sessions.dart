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

/// Whether [signIn]'s cookies are for [account] as it is saved now: the same
/// account, reached where and as whom it was turned away. Its headers can
/// have changed since, by a session another window renewed.
bool _isForAccount(OpenWebUiProxySignIn signIn, ServerConfig account) {
  final turnedAway = signIn.refusal.server;
  return turnedAway != null &&
      turnedAway.id == account.id &&
      OpenWebUiEndpoint.fromConfig(turnedAway)
          .sameSessionOwner(OpenWebUiEndpoint.fromConfig(account));
}

/// One clean-up of an unfinished sign-out, begun under the auth attempt
/// [revision].
final class _FinishingSignOut {
  _FinishingSignOut(this.revision);

  final int revision;

  /// Whether each who asked for it still wants it.
  final askers = <bool Function()>[];
  Future<void>? done;

  /// The device's storage let its lock go again, and holds no write of the
  /// marker.
  var storageAnswered = false;
  var over = false;
}

/// The one under way, at most. One storage never answers stays, and nobody
/// begins another behind it.
final _finishingSignOut = Expando<_FinishingSignOut>(
  'openwebui-finishing-sign-out',
);

/// How long a sign-in waits for the clean-up in all, and before that for
/// the account it is for: together no longer than a sign-out waits for the
/// web view ([OptimizedStorageService.signOutWebViewPurgeLimit]).
const _signOutFinishLimit = Duration(seconds: 10);
const _signInAccountLimit = Duration(seconds: 5);

/// How long a renewal ahead of expiry waits, once it failed for want of a
/// network, before it tries again.
const _renewalRetryDelay = Duration(seconds: 30);

/// The access token of each account's last renewal the server answered but
/// this app did not save (a sign-out had begun): the session's newest token,
/// which a sign-out of it ends it with.
final _unsavedRenewals = Expando<Map<String, String>>(
  'openwebui-session-unsaved-renewals',
);

/// The sessions each account's sign-outs, removal and wipes ended, by a token of
/// each, once past taking up its unsaved renewal: a renewal of one answered
/// later (after the hold's limit) ends it at once, as nothing else will.
/// Each is kept only while a renewal of its account that was running then
/// is still out, and at most [_signedOutKept] per account.
final _sessionsSignedOut = Expando<Map<String, List<String>>>(
  'openwebui-sessions-signed-out',
);

const _signedOutKept = 4;

/// The web sign-in waiting for its callback, at most one.
final _webSignIns = Expando<OpenWebUiWebSignInRequest>(
  'openwebui-web-sign-in',
);

/// How many web sign-ins have begun, and the last one a cancel, a sign-out,
/// the wipe or an account change ended: a begin replaces what waits only
/// when it is eligible and no newer begin or ending came meanwhile.
final _webSignInTurns = Expando<int>('openwebui-web-sign-in-turns');
final _webSignInsEndedUpTo = Expando<int>('openwebui-web-sign-ins-ended-up-to');

/// The web sign-in whose callback came, while its code is exchanged and its
/// session committed: no second callback finds it, but a cancel or a newer
/// begin still ends it.
final _completingWebSignIns = Expando<OpenWebUiWebSignInRequest>(
  'openwebui-web-sign-in-completing',
);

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
    final OpenWebUiRenewal renewal;
    try {
      renewal = await renewer.renew(
        accountId: accountId,
        api: api,
        session: session,
        stillOwned: () async => _canCommitAuth(canCommit),
      );
    } on DioException catch (error) {
      // The refresh answered by a sign-in proxy: as below. Shown only while
      // this renewal still owns what the user sees.
      if (!turnedAwayByProxy(error)) rethrow;
      if (_canCommitAuth(canCommit)) _noteProxyRefusal(ownership.serverConfig);
      throw const BrowserSignInException(
        BrowserSignInFailure.proxySignInRequired,
      );
    }
    var committed = false;
    try {
      _acceptFreshlyIssuedServerToken(
        renewal.token,
        source: 'session-renewal',
      );
      final User user;
      try {
        // A sign-in proxy's page in front of the server is not the server
        // ending the session: kept, the proxy's need shown, as a request
        // meeting that page shows it.
        user = await _validateIssuedToken(
          api,
          renewal.token,
          proxyPageForNow: true,
        );
      } on BrowserSignInException catch (error) {
        if (error.failure == BrowserSignInFailure.proxySignInRequired &&
            _canCommitAuth(canCommit)) {
          _noteProxyRefusal(ownership.serverConfig);
        }
        rethrow;
      }
      if (user.id != session.userId) {
        throw const OpenWebUiSessionEnded(OpenWebUiSessionEndReason.ended);
      }
      committed = await _commitSilentLoginResult(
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
    } finally {
      settleRenewal(
        accountId,
        config: api.serverConfig,
        token: renewal.token,
        saved: committed,
      );
      renewer.release(session.refreshToken);
    }
  }

  /// What becomes of [accountId]'s renewed [token] once it was [saved] or
  /// not, before the renewal is released. A session that a sign-out, a
  /// removal or a wipe ended meanwhile is ended at [config] with it (true),
  /// saved or not: a removal still running deletes what was saved. Else one
  /// not saved is kept in memory for whichever of them comes next.
  bool settleRenewal(
    String accountId, {
    required ServerConfig config,
    required String token,
    required bool saved,
  }) {
    final unsaved = _unsavedRenewals[this] ??= {};
    if (saved) unsaved.remove(accountId);
    final signedOut = _sessionsSignedOut[this]?[accountId];
    final ended =
        signedOut?.indexWhere((it) => sameOpenWebUiSession(it, token)) ?? -1;
    if (ended < 0) {
      if (!saved) unsaved[accountId] = token;
      return false;
    }
    signedOut!.removeAt(ended);
    unawaited(_endSignedOutSessionAtServer(config: config, token: token));
    return true;
  }

  /// Takes [accountId]'s renewal the server answered and this app did not
  /// save into [ending], the session a sign-out, removal or wipe of it ends,
  /// when it is a later token of that session. A renewal of it answered from
  /// now on ends it itself.
  void _takeUpUnsavedRenewal(_EndingSession ending, String? accountId) {
    if (accountId == null) return;
    final unsaved = _unsavedRenewals[this]?.remove(accountId);
    ending.observeLater(unsaved);
    if (unsaved != null && ending.newest == unsaved) {
      _rememberRemotelyRevokedToken(unsaved);
    }
    final ended = ending.newest;
    final Future<void>? running;
    try {
      running = _ref
          .read(openWebUiSessionRenewerProvider)
          .runningFor(accountId);
    } catch (_) {
      return;
    }
    if (ended == null || running == null) return;
    final signedOut = (_sessionsSignedOut[this] ??= {})[accountId] ??= [];
    signedOut.add(ended);
    if (signedOut.length > _signedOutKept) signedOut.removeAt(0);
    running.whenComplete(() => signedOut.remove(ended)).ignore();
  }

  /// The wipe's [_takeUpUnsavedRenewal]. The wipe's steps, in order:
  /// 1. the session's token: [client]'s, else storage's;
  /// 2. this take-up, in memory only, so nothing before it can fail;
  /// 3. the fence write; when it fails, recovery runs 5 and 6;
  /// 4. [client] ends the session only when it holds its newest token
  ///    ([_wipeEndsWithClient]);
  /// 5. the local clear, which may throw or yield to a newer sign-in;
  /// 6. otherwise the session's newest token ends it (`tellServerOnce`):
  ///    after 5 and, for a 0.14.2 session, whatever 3 or 5 did (the
  ///    wipe's `finally`). A token from before 0.14.2 is sent only after a
  ///    clear that finished: such a server can reissue it to a newer sign-in.
  /// A renewal answered before 2 is taken up here; one answered after 2
  /// ends its session itself ([_sessionsSignedOut]). A refused or failed
  /// request in 4 or 6 leaves the session to expire: nothing is retried.
  /// Its account is [client]'s, else [accountId], the one in use as the
  /// wipe began: read then, never again after a wait.
  void _takeUpWipedRenewal(
    _EndingSession ending,
    ApiService? client,
    String? accountId,
  ) => _takeUpUnsavedRenewal(ending, client?.serverConfig.id ?? accountId);

  /// Whether the wipe's [client] ends the session with [token], which it
  /// held as the wipe began: only while that is the session's newest token.
  bool _wipeEndsWithClient(
    _EndingSession ending,
    ApiService? client,
    String? token,
  ) =>
      client != null &&
      token != null &&
      token.isNotEmpty &&
      ending.newest == token;

  /// [AuthStateManager.renewBrowserSessionIfExpiring]'s work. Every read
  /// it waits on is followed by a check that nothing began meanwhile.
  Future<void> _renewIfExpiring() async {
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
        !_ref.mounted ||
        _current.token != token ||
        _authAttemptRevision != revision) {
      return;
    }
    // An Open WebUI session this app keeps is renewed ahead of time only:
    // the server alone says its token was refused.
    final Map<String, String>? saved;
    try {
      saved = await _savedBrowserSignIn(
        _ref.read(optimizedStorageServiceProvider),
      );
    } catch (error) {
      _logAuthenticationFailure('saved-sign-in-read-failed', error);
      return;
    }
    if (!_ref.mounted ||
        _current.token != token ||
        _authAttemptRevision != revision) {
      return;
    }
    final appSession = saved?['authType'] == AuthTypes.openWebUiSession;
    try {
      await _renewBrowserSessionInBackground(
        token,
        rejected: !appSession && browserSessionExpired(token),
      );
    } catch (error) {
      _logAuthenticationFailure('session-early-renewal-failed', error);
    }
  }

  /// Whether the stored [token] opens the account at start without waiting
  /// for the network (the start's fast path): a token whose format holds,
  /// or an Open WebUI session's that ran out by the device's clock while the
  /// app was closed and names the session the saved sign-in keeps. That one
  /// is kept rather than deleted: the account opens with what it holds,
  /// offline included, and the server's refusal of it renews the session.
  /// A saved sign-in that cannot be read throws: the start fails as any
  /// failed read of it does, the token kept.
  Future<bool> _storedTokenStartsSignedIn(
    OptimizedStorageService storage,
    String token,
  ) async {
    if (_isValidTokenFormat(token)) return true;
    if (!TokenValidator.validateTokenFormat(token).isExpired ||
        openWebUiSessionKey(token) == token) {
      return false;
    }
    return _namesSavedAppSession(storage, token);
  }

  /// Whether the start's check may take a refusal of [token] as its session's
  /// end: not when the session answers its own refusals, and only while the
  /// check still owns the session once that is read ([owns]). A sign-in, a
  /// switch or a sign-out begun during the read owns what comes next.
  Future<bool> _refusalEndsValidatedSession(
    String token,
    bool Function() owns,
  ) async => !await _answersItsOwnRefusals(token) && owns();

  /// Whether a refusal of [token] is answered by renewing its session, never
  /// taken as the session's end: a token of the Open WebUI session the saved
  /// sign-in keeps. That renewal signs out when the server ended the session,
  /// and leaves it as it was when the network kept it from finishing.
  Future<bool> _answersItsOwnRefusals(String token) async {
    try {
      return await _namesSavedAppSession(
        _ref.read(optimizedStorageServiceProvider),
        token,
      );
    } catch (error) {
      // Nothing known: not taken as the session's end either.
      _logAuthenticationFailure('saved-session-read-failed', error);
      return true;
    }
  }

  Future<bool> _namesSavedAppSession(
    OptimizedStorageService storage,
    String token,
  ) async {
    final saved = await storage.getSavedCredentialsStrict();
    if (saved?['authType'] != AuthTypes.openWebUiSession) return false;
    final session = OpenWebUiNativeSession.tryDecode(saved?['password']);
    return session != null && jwtClaims(token)?['sid'] == session.sessionId;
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

  /// Whether a sign-out is unfinished on this device: until it is finished,
  /// no proxy cookie is sent.
  bool get signOutUnfinished =>
      _ref.read(incompleteLogoutFenceProvider.notifier).desiredSuppressed ||
      _ref.read(incompleteLogoutFenceProvider) ||
      AuthStateManager._incompleteSignOutMarkerStored();

  /// Finishes the sign-out an earlier try left unfinished on this device:
  /// what is left of every saved sign-in goes, as at the next start, and only
  /// then may a proxy's cookie be sent again. True once none is owed.
  ///
  /// Only as a sign-in begins, once it is known to be current and for the
  /// account in use, and before any request or window of its own: never for
  /// a result that comes in. One runs at a time, and whoever asks meanwhile
  /// waits for it, [_signOutFinishLimit] at most. It clears only while
  /// somebody who asked still waits and [wanted] says so: whether the sign-in
  /// may still commit, asked before anything else too. A session that signs in
  /// meanwhile, or a newer sign-out, owns what is left; nothing is cleared
  /// under a session in use.
  ///
  /// Throws [OpenWebUiWebSignInFailure.signOutUnfinished] when storage did
  /// not answer in time: its lock is still held, or the marker's write still
  /// out, and the sign-in would wait for it too.
  Future<bool> finishUnfinishedSignOut({required bool Function() wanted}) async {
    var waiting = true;
    _FinishingSignOut? last;
    Future<void> finish() async {
      while (waiting && _ref.mounted && signOutUnfinished && wanted()) {
        final revision = _authAttemptRevision;
        final run = last = _finishingSignOut[this] ??= _FinishingSignOut(
          revision,
        );
        run.askers.add(() => waiting && wanted());
        await (run.done ??= _finishSignOutOnce(run).whenComplete(() {
          run.over = true;
          if (identical(_finishingSignOut[this], run)) {
            _finishingSignOut[this] = null;
          }
        }));
        // One begun before a newer attempt stopped for it: run again.
        if (run.revision == revision) return;
      }
    }

    try {
      await finish().timeout(_signOutFinishLimit);
    } on TimeoutException {
      if (last case final run? when !run.storageAnswered) {
        throw const OpenWebUiWebSignInException(
          OpenWebUiWebSignInFailure.signOutUnfinished,
        );
      }
    } finally {
      waiting = false;
    }
    return _ref.mounted && !signOutUnfinished;
  }

  /// [finishUnfinishedSignOut] for the sign-in that is [attemptRevision].
  Future<bool> _finishSignOutFor(int attemptRevision) =>
      finishUnfinishedSignOut(
        wanted: () => !_authAttemptSuperseded(attemptRevision),
      );

  Future<void> _finishSignOutOnce(_FinishingSignOut run) async {
    bool mine() =>
        !run.over &&
        run.askers.any((asks) => asks()) &&
        _ref.mounted &&
        _authAttemptRevision == run.revision &&
        !_current.hasValidToken &&
        signOutUnfinished;
    try {
      await _clearWhatSignOutLeft(run, mine);
    } catch (error) {
      _logAuthenticationFailure('unfinished-sign-out-not-finished', error);
    }
  }

  Future<void> _clearWhatSignOutLeft(
    _FinishingSignOut run,
    bool Function() mine,
  ) async {
    var began = false;
    try {
      // Asked under the lock every sign-in commits in.
      await _ref
          .read(optimizedStorageServiceProvider)
          .clearAuthDataIf(canClear: () => began = mine());
    } finally {
      run.storageAnswered = !began;
      // Also after a clear that failed half-way: the client in memory may
      // still carry the cookie just cleared, and no longer be the account
      // that is saved. This read can hold storage's lock too.
      if (began && _ref.mounted) {
        _invalidateServerProviders();
        final read = _ref.read(activeServerProvider.future);
        await read.whenComplete(() => run.storageAnswered = true);
      }
    }
    if (!mine()) return;
    if (!await _ref.read(cookieJarProvider).completePendingClear()) return;
    if (!mine()) return;
    // A reset that failed part-way left more than this cleared.
    if (PreferencesStore.getBool(PreferenceKeys.incompleteAppDataClear) ==
        true) {
      _ref.read(failedResetHoldProvider.notifier).set(true);
    }
    // Every write of the marker waits for the one before, a sign-in's own too.
    // Done late, this one is still true: all it stood for is cleared.
    run.storageAnswered = false;
    await _releaseFinishedSignOut(
      _ref.read(incompleteLogoutFenceProvider.notifier),
    );
    run.storageAnswered = true;
  }

  Future<void> _releaseFinishedSignOut(IncompleteLogoutFence fence) async {
    final clearing = fence.persist(false, publishState: false);
    final request = fence.requestGeneration;
    try {
      await clearing;
    } catch (_) {
      // A refused write may have dropped the marker from memory: set again.
      if (fence.ownsRequest(request)) await fence.persist(true);
      rethrow;
    }
    if (!_ref.mounted || fence.desiredSuppressed) return;
    _setIncompleteLogoutFenceInMemory(false);
    if (_current.status == AuthStatus.unauthenticated) {
      _update((current) => current.copyWith(clearError: true));
    }
  }

  /// Begins a web sign-in (Open WebUI 0.14.2 and later) to [accountId], the
  /// account in use when null: asks the server for a sign-in request, and
  /// answers its approval page, asking [provider]'s sign-in at once when
  /// given, and the callback a web view catches. Replaces any sign-in of
  /// this kind still waiting.
  ///
  /// When a sign-in proxy turns the request away it fails with
  /// [OpenWebUiWebSignInFailure.proxySignInRequired]. The host then signs in
  /// at the proxy of the address the refusal names, and begins again with
  /// [atProxy], that refusal and all the cookies left for it. The sign-in,
  /// which waited in its place and goes on once for each refusal, goes through
  /// them, and the account keeps them only once it is signed in
  /// ([withFreshProxyCookies]). An account reached at another address by
  /// then goes on without them. The answer's `server` is the connection the
  /// sign-in goes through, its cookies included: the window's is the same.
  ///
  /// An earlier sign-out unfinished on this device is finished first; when it
  /// can't be, a proxy's refusal is
  /// [OpenWebUiWebSignInFailure.signOutUnfinished].
  ///
  /// A host whose window may go before this answers says so in [wanted]: it
  /// knows no callback to cancel yet. Then nothing is cleared or asked for.
  Future<({Uri approvalUrl, String callbackPrefix, ServerConfig server})>
  beginOpenWebUiWebSignIn({
    String? accountId,
    String? provider,
    OpenWebUiProxySignIn? atProxy,
    bool Function()? wanted,
  }) async {
    final proxyPort = _ref.read(tailscaleControllerProvider.exists)
        ? _ref.read(tailscaleControllerProvider).status.proxyPort
        : 0;
    final startedWithToken = _current.hasValidToken ? _current.token : null;
    // Its turn, taken before anything is awaited: a newer begin, a cancel,
    // or another operation ending sign-ins meanwhile is seen once the
    // account is known, and this one is never published over it.
    // One that goes on from a proxy has its turn.
    final refusal = atProxy?.refusal;
    final turn = refusal?.request?.turn ?? (_webSignInTurns[this] ?? 0) + 1;
    if (refusal == null) _webSignInTurns[this] = turn;
    // Made once the account is known: its callback port is never the
    // server's own on this device, nor that of a request it replaces (an
    // old window's late callback then reaches no newer request).
    OpenWebUiWebSignInRequest? made;
    OpenWebUiWebSignInRequest request() => made!;
    bool stillWanted() => wanted?.call() ?? true;
    bool owned() =>
        identical(_webSignIns[this], made) && !request().ended && stillWanted();
    void stillOwned() {
      if (!owned()) throw const OpenWebUiWebSignInException.expired();
    }

    try {
      final storage = _ref.read(optimizedStorageServiceProvider);
      bool current() =>
          stillWanted() &&
          (refusal?.waits ?? true) &&
          turn > (_webSignInsEndedUpTo[this] ?? 0) &&
          (_webSignIns[this]?.turn ?? 0) <= turn &&
          (_completingWebSignIns[this]?.turn ?? 0) <= turn;
      Future<ServerConfig> eligible() async {
        // Only the account in use signs in here, as its callback must be.
        final active = await storage.getEffectiveActiveServerId();
        final id = accountId ?? active;
        final configs = await storage.getServerConfigsStrict();
        final config = configs.where((c) => c.id == id).firstOrNull;
        // Refused before it touches anything: the sign-in already waiting,
        // another window's, goes on.
        if (config == null || id != active) {
          throw const OpenWebUiWebSignInException(
            OpenWebUiWebSignInFailure.superseded,
          );
        }
        if (!current()) throw const OpenWebUiWebSignInException.expired();
        return config;
      }

      // While a sign-out is unfinished, a delete that stalled can hold the
      // lock this reads the account under.
      var config = await (signOutUnfinished
          ? eligible().timeout(
              _signInAccountLimit,
              onTimeout: () => throw const OpenWebUiWebSignInException(
                OpenWebUiWebSignInFailure.signOutUnfinished,
              ),
            )
          : eligible());
      // The account's proxy cookies go with it, and it takes a while: the
      // account is read, and this sign-in asked about, once more.
      if (signOutUnfinished) {
        await finishUnfinishedSignOut(wanted: current);
        config = await eligible();
      }
      // Eligible: it replaces what waits, the one whose code is being
      // exchanged included, unless a newer begin did, or sign-ins were ended,
      // meanwhile. That uses up the refusal it goes on from. Nothing is
      // awaited from this look until it has the place.
      if (!current()) throw const OpenWebUiWebSignInException.expired();
      final serverPort = Uri.tryParse(config.url)?.port;
      final request = made = OpenWebUiWebSignInRequest.start(
        startedWithToken: startedWithToken,
        takenPorts: {
          proxyPort,
          ?serverPort,
          for (final replaced in [
            _webSignIns[this],
            _completingWebSignIns[this],
          ])
            if (replaced != null) Uri.parse(replaced.callbackPrefix).port,
        },
      )..turn = turn;
      _webSignIns[this]?.ended = true;
      _completingWebSignIns[this]?.ended = true;
      _webSignIns[this] = request;
      request.server = config;
      // Set even when the proxy took the cookies the account had: it may renew
      // them before the callback.
      if (atProxy != null && _isForAccount(atProxy, config)) {
        request.through = withFreshProxyCookies(config, atProxy.cookies);
      }
      final through = request.through ?? config;
      // The server's version first: what it says now, else what the app
      // kept for it. One from before 0.14.2 has no web sign-in to ask for.
      await _noteKeptServerVersion(config);
      stillOwned();
      final api = _ref.read(savedCredentialAuthApiFactoryProvider)(
        serverConfig: through,
        workerManager: _ref.read(workerManagerProvider),
      );
      try {
        await api.verifyAndGetConfig();
        stillOwned();
        if (OpenWebUiServerVersions.beforeSessions(config.url)) {
          throw const OpenWebUiWebSignInException(
            OpenWebUiWebSignInFailure.unsupported,
          );
        }
        final sessionId = await api.requestWebSignIn(
          name: _ref.read(openWebUiSessionNameProvider),
          redirectUri: request.callbackPrefix,
          state: request.state,
          codeChallenge: request.codeChallenge,
        );
        stillOwned();
        request.sessionId = sessionId;
      } catch (error) {
        if (error is OpenWebUiWebSignInException) rethrow;
        if (turnedAwayByProxy(error)) {
          stillOwned();
          throw signOutUnfinished
              ? const OpenWebUiWebSignInException(
                  OpenWebUiWebSignInFailure.signOutUnfinished,
                )
              : request.turnedAway();
        }
        final failure = _webSignInFailureFrom(error);
        if (failure == null) rethrow;
        throw OpenWebUiWebSignInException(failure);
      } finally {
        api.dispose();
      }
      DebugLogger.auth('web-sign-in-started', scope: 'auth/session');
      return (
        approvalUrl: openWebUiApprovalUrl(
          config.url,
          request.sessionId!,
          provider: provider,
        ),
        callbackPrefix: request.callbackPrefix,
        server: through,
      );
    } catch (_) {
      // Turned away, it waits in its place.
      if (made != null &&
          !made.atProxy &&
          identical(_webSignIns[this], made)) {
        _webSignIns[this] = null;
      }
      rethrow;
    }
  }

  /// The web sign-in waiting at a sign-in proxy with [refusal], if it still
  /// does: a host that holds only the refusal's name goes on with it.
  OpenWebUiWebSignInException? webSignInAtProxy(String refusal) =>
      _webSignIns[this]?.waitingWith(refusal);

  /// Ends the web sign-in waiting, if any, when it is the one waiting for
  /// [callbackPrefix] (any when null): a later callback is ignored, and a
  /// code being exchanged commits nothing. A window closed late never ends
  /// the sign-in begun after it. True when a sign-in was ended.
  bool cancelOpenWebUiWebSignIn({String? callbackPrefix}) {
    // Any: a begin still finding its account ends too.
    if (callbackPrefix == null) _endWebSignInsBegunSoFar();
    var ended = false;
    for (final slot in [_webSignIns, _completingWebSignIns]) {
      final request = slot[this];
      if (request != null &&
          (callbackPrefix == null || request.callbackPrefix == callbackPrefix)) {
        request.ended = true;
        slot[this] = null;
        ended = true;
      }
    }
    return ended;
  }

  /// Finishes the web sign-in waiting with [callbackUrl], the navigation a
  /// web view caught: the code it carries is exchanged for a session this
  /// app renews, which signs the account in. Once only: the request ends
  /// here whatever the outcome, but a callback to another address (an
  /// older window's) leaves it waiting. One that began at a sign-in proxy goes
  /// on through [proxyCookies], what its window has by then, when given.
  /// Throws [OpenWebUiWebSignInException].
  Future<bool> completeOpenWebUiWebSignIn(
    String callbackUrl, {
    Map<String, String>? proxyCookies,
  }) async {
    final request = _webSignIns[this];
    final sessionId = request?.sessionId;
    final begunOn = request?.server;
    if (request == null || sessionId == null || begunOn == null) {
      throw const OpenWebUiWebSignInException(
        OpenWebUiWebSignInFailure.expired,
      );
    }
    if (classifyWebSignInNavigation(
          callbackUrl,
          callbackPrefix: request.callbackPrefix,
          serverUrls: const [],
        ) !=
        WebSignInNavigation.callback) {
      throw const OpenWebUiWebSignInException(
        OpenWebUiWebSignInFailure.unexpectedAnswer,
      );
    }
    // What its window has now: the proxy may have renewed what it began with.
    if (proxyCookies != null && request.through != null) {
      request.through = withFreshProxyCookies(begunOn, proxyCookies);
    }
    _webSignIns[this] = null;
    _completingWebSignIns[this] = request;
    try {
      return await _completeClaimedWebSignIn(request, callbackUrl);
    } finally {
      if (identical(_completingWebSignIns[this], request)) {
        _completingWebSignIns[this] = null;
      }
    }
  }

  Future<bool> _completeClaimedWebSignIn(
    OpenWebUiWebSignInRequest request,
    String callbackUrl,
  ) async {
    final sessionId = request.sessionId!;
    final begunOn = request.server!;
    final code = request.codeFrom(callbackUrl);
    if (request.expired) {
      throw const OpenWebUiWebSignInException(
        OpenWebUiWebSignInFailure.expired,
      );
    }
    if (request.ended) {
      throw const OpenWebUiWebSignInException(
        OpenWebUiWebSignInFailure.superseded,
      );
    }
    // Another account in use, or another sign-in finished meanwhile: this
    // one is no longer what was asked for. Storage says which account is in
    // use, below.
    final now = _current.hasValidToken ? _current.token : null;
    final api = _ref.read(apiServiceProvider);
    if ((now != null && !sameOpenWebUiSession(now, request.startedWithToken)) ||
        api == null ||
        api.serverConfig.id != begunOn.id) {
      throw const OpenWebUiWebSignInException(
        OpenWebUiWebSignInFailure.superseded,
      );
    }
    // Owned from here, before anything is awaited: a sign-in, a sign-out or
    // the wipe begun meanwhile supersedes it, and the token it replaces is
    // kept from renewal until it finishes.
    final attemptRevision = _beginAuthAttempt(replacing: true);
    // Superseded by another sign-in, or ended by a cancel or a newer begin.
    bool stale() => _authAttemptSuperseded(attemptRevision) || request.ended;
    Never superseded() {
      _resolveAbortedAuthAttempt(attemptRevision);
      throw const OpenWebUiWebSignInException(
        OpenWebUiWebSignInFailure.superseded,
      );
    }

    // The server issued a session for a sign-in nobody wants any more:
    // nothing will renew or end it, so it is ended here, best effort.
    Future<Never> supersededAfterIssue(OpenWebUiRenewal? issued) async {
      if (issued != null) {
        await _endUnwantedWebSignInSession(request.through ?? begunOn, issued);
      }
      superseded();
    }

    // With fresh proxy cookies, everything asked of the server from here goes
    // through them, on a client of its own.
    final through = request.through;
    final client = through == null
        ? api
        : _ref.read(savedCredentialAuthApiFactoryProvider)(
            serverConfig: through,
            workerManager: _ref.read(workerManagerProvider),
          );
    try {
      final storage = _ref.read(optimizedStorageServiceProvider);
      // The code and verifier go only to the server the request was made
      // to: the account, still the one in use, must still be stored with
      // the server it was begun against, and the client the one it is
      // reached through.
      final stillBegunOn = await storage.captureServerSessionOwnership(
        validatedConfig: begunOn,
        requireActive: true,
      );
      final clientOn = await storage.captureServerSessionOwnership(
        validatedConfig: api.serverConfig,
        requireActive: true,
      );
      // One stored server for both reads: a change between them, even one
      // that left each read looking right, sends nothing.
      if (stillBegunOn == null ||
          clientOn == null ||
          stillBegunOn.revision != clientOn.revision ||
          stillBegunOn.serverConfig != clientOn.serverConfig ||
          stale()) {
        superseded();
      }
      final Map<String, dynamic> answer;
      try {
        answer = await client.exchangeWebSignIn(
          sessionId: sessionId,
          code: code,
          codeVerifier: request.verifier,
          redirectUri: request.callbackPrefix,
        );
      } catch (error) {
        _resolveAbortedAuthAttempt(attemptRevision);
        final failure = _webSignInFailureFrom(error);
        if (failure == null) rethrow;
        throw OpenWebUiWebSignInException(failure);
      }
      final renewal = openWebUiRenewalFrom(answer);
      if (stale()) await supersededAfterIssue(renewal);
      if (renewal == null) {
        _resolveAbortedAuthAttempt(attemptRevision);
        throw const OpenWebUiWebSignInException(
          OpenWebUiWebSignInFailure.refused,
        );
      }
      // From here the server holds a session for this sign-in. Whatever
      // ends the attempt uncommitted once it is stale (a cancel, a newer
      // begin, another sign-in, a sign-out or an account change, a throw
      // included), that session is ended. A check that fails on its own
      // leaves it to expire: on 0.14.3 ending it would drop every live
      // connection of the user's, for a session nobody else asked to end.
      var committed = false;
      try {
        _acceptFreshlyIssuedServerToken(renewal.token, source: 'web-sign-in');
        final user = await _validateIssuedToken(client, renewal.token);
        // Approved as another user than the account was proved to be: the
        // user chose who to sign in as, and the account follows them, as a
        // password sign-in's does (storage isolation keeps the data apart).
        if (user.id != renewal.session.userId) superseded();
        final ownership = await _captureLoginServerOwnership(
          storage,
          api,
          requireActive: true,
        );
        if (stale()) superseded();
        committed = await _commitValidatedExistingServerSession(
          storage: storage,
          ownership: ownership,
          token: renewal.token,
          user: user,
          attemptRevision: attemptRevision,
          canCommit: () => !request.ended,
          sessionHeaders: through?.customHeaders,
          rememberedCredentials: renewal.session.credentials(
            serverId: ownership.serverConfig.id,
            username: user.email,
          ),
        );
        if (!committed) _resolveAbortedAuthAttempt(attemptRevision);
        if (committed && through != null) await _proxySessionKept(through);
        DebugLogger.auth(
          committed ? 'web-sign-in-finished' : 'web-sign-in-not-committed',
          scope: 'auth/session',
        );
        return committed;
      } finally {
        if (!committed) {
          // Shown with the cookies, then rolled back: read again without.
          if (through != null) _invalidateServerProviders();
          if (stale()) {
            await _endUnwantedWebSignInSession(through ?? begunOn, renewal);
          }
        }
      }
    } finally {
      if (!identical(client, api)) client.dispose();
      _endReplacing(attemptRevision);
    }
  }

  /// [account] is signed in through a new proxy session: the refusals of its
  /// route were of the one just replaced.
  Future<void> _proxySessionKept(ServerConfig account) async {
    try {
      final storage = _ref.read(optimizedStorageServiceProvider);
      final route = await storage.routeCarrying(account);
      if (route == null || !_ref.mounted) return;
      _ref
          .read(openWebUiRouteResolverProvider.notifier)
          .proxySessionRenewed(route.id);
    } catch (error) {
      _logAuthenticationFailure('proxy-refusals-not-forgotten', error);
    }
  }

  /// Ends [issued], a session the server at [server] gave a web sign-in
  /// that was cancelled or overtaken before it could be kept: on a client of
  /// its own (the account's may be gone by now), with the session's own
  /// token, briefly, and left to expire when the server does not answer.
  Future<void> _endUnwantedWebSignInSession(
    ServerConfig server,
    OpenWebUiRenewal issued,
  ) async {
    final ended = await _revokeSession(
      config: server,
      token: issued.token,
      remember: false,
    );
    DebugLogger.auth(
      ended ? 'web-sign-in-session-ended' : 'web-sign-in-session-left',
      scope: 'auth/session',
    );
  }

  /// Deletes [attempted], the saved sign-in a silent login just found
  /// refused, unless it changed meanwhile; true when it did. A pasted token's
  /// account keeps the fact (never the token), for the sign-in page's notice
  /// on a server that takes none (Open WebUI 0.14.2 and later).
  Future<bool> _clearRefusedSignIn(
    OptimizedStorageService storage,
    Map<String, String> attempted,
  ) async {
    final cleared = await storage.deleteSavedCredentialsIfMatches(attempted);
    final account = attempted['serverId'];
    if (cleared &&
        attempted['authType'] == AuthTypes.token &&
        account != null) {
      try {
        await storage.notePastedTokenSignInCleared(account);
      } catch (error) {
        _logAuthenticationFailure('pasted-token-note-failed', error);
      }
    }
    return cleared;
  }

  /// Starts an account boundary: auth tokenless and loading, the storage
  /// barrier told, before anything durable changes. A web sign-in waiting
  /// ends with it.
  int _enterAccountBoundary() {
    final attemptRevision = _beginAuthAttempt();
    _endPendingWebSignIn();
    _lastTransactionalSessionRevision = null;
    _cacheManager.clearAuthCache();
    _publishTokenlessAuthRejection(status: AuthStatus.loading, isLoading: true);
    _accountStorageIsolation.beginAccountSwitch();
    return attemptRevision;
  }

  /// Ends the web sign-in waiting, if any, for an operation that replaces
  /// or ends what it would sign in to: its callback is then refused.
  void _endPendingWebSignIn() {
    _webSignIns[this]?.ended = true;
    _endWebSignInsBegunSoFar();
  }

  void _endWebSignInsBegunSoFar() =>
      _webSignInsEndedUpTo[this] = _webSignInTurns[this] ?? 0;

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
    // Unreadable is not "nothing saved": it throws, and nothing changes.
    final saved = await storage.getSavedCredentialsStrict();
    try {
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
    // A sign-in, sign-out or wipe under way keeps the token it replaces or
    // ends until it finishes, and owns what comes next: no trigger renews
    // that token meanwhile.
    if (_replacingAttempt == _authAttemptRevision ||
        _browserSignInsUnderWay > 0) {
      return false;
    }
    if (_renewingRejectedToken == token) {
      // Already being renewed. A refusal meanwhile is answered once that
      // renewal ends, unless it replaced the token: it waits for that.
      if (rejected) {
        _renewingTokenRefused = true;
        await _renewingDone?.future;
      }
      return false;
    }
    _renewingRejectedToken = token;
    _renewingTokenRefused = rejected;
    final done = _renewingDone = Completer<void>();
    // Read before the saved sign-in is: a sign-in begun while it is read
    // owns what comes next.
    final startRevision = _authAttemptRevision;
    final startSafetyEpoch = _sessionSafetyEpoch;
    int? claimRevision;
    try {
      final storage = _ref.read(optimizedStorageServiceProvider);
      final Map<String, String>? saved;
      try {
        saved =
            await _savedBrowserSignIn(storage) ??
            (rejected ? await _savedPasswordForUpgrade(storage, token) : null);
      } catch (error) {
        // Not "nothing saved": everything stays, and the next timer, resume
        // or refusal tries again.
        _logAuthenticationFailure('saved-sign-in-read-failed', error);
        return false;
      }
      if (!_ref.mounted ||
          _current.token != token ||
          _authAttemptRevision != startRevision) {
        return false;
      }
      if (saved == null) {
        if (rejected) _publishAuthIssue();
        return false;
      }

      bool canCommit() {
        if (!_ref.mounted) return false;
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
            'session-early-renewal-failed',
            error,
          );
          // Open WebUI ended the session (revoked, signed out elsewhere):
          // answered as a refusal is, once this ends.
          if (error is OpenWebUiSessionEnded &&
              _renewingRejectedToken == token) {
            _renewingTokenRefused = true;
          }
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
        // An Open WebUI session this app keeps ends only when its server
        // says so: a renewal the network kept from finishing leaves it as it
        // was, and the timer and the next resume try again.
        publishNetworkErrors: saved['authType'] != AuthTypes.openWebUiSession,
        canCommit: canCommit,
        claimCommit: claimCommit,
        savedCredentialsSnapshot: saved,
        renewBrowserSignIn: true,
      );
      if (committed || !_ref.mounted) return committed;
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
      if (identical(_renewingDone, done)) _renewingDone = null;
      // The server refused the token while it was renewed ahead of expiry,
      // and it is still the one in use: answer the refusal as one, unless a
      // sign-in begun meanwhile owns what comes next.
      final attemptOwned =
          _authAttemptRevision == startRevision ||
          _authAttemptRevision == claimRevision;
      if (refusedMeanwhile &&
          attemptOwned &&
          _ref.mounted &&
          _current.token == token) {
        done.complete(
          _renewBrowserSessionInBackground(token, rejected: true).then(
            (_) {},
            onError: (Object _, StackTrace _) {},
          ),
        );
      } else {
        done.complete();
      }
    }
  }

  /// Whether the active account's saved sign-in is a browser sign-in with a
  /// session to renew it with, or an Open WebUI session this app renews.
  /// False when either cannot be read.
  Future<bool> _canRenewBrowserSignIn() async {
    final storage = _ref.read(optimizedStorageServiceProvider);
    final Map<String, String>? saved;
    try {
      saved = await _savedBrowserSignIn(storage);
    } catch (error) {
      _logAuthenticationFailure('saved-sign-in-read-failed', error);
      return false;
    }
    final accountId = saved?['serverId'];
    if (accountId == null || accountId.isEmpty) return false;
    if (saved?['authType'] == AuthTypes.openWebUiSession) return true;
    try {
      return await storage.browserSignInSessionFor(accountId) != null;
    } catch (error) {
      _logAuthenticationFailure('browser-session-read-failed', error);
      return false;
    }
  }

  /// The active account's saved sign-in when it renews a session without
  /// the user (a browser sign-in, or an Open WebUI session this app keeps),
  /// or null. Throws when it cannot be read: that is not "nothing saved".
  Future<Map<String, String>?> _savedBrowserSignIn(
    OptimizedStorageService storage,
  ) async {
    final saved = await storage.getSavedCredentialsStrict();
    return switch (saved?['authType']) {
      AuthTypes.ssoBrowser || AuthTypes.openWebUiSession => saved,
      _ => null,
    };
  }

  /// Holds the renewals of [accountIds], through the identity provider and
  /// of Open WebUI 0.14.2 sessions alike, for an operation that reads their
  /// sessions to move or end them. Both holds are taken at once. A browser
  /// renewal already running is waited for until it ends: the operation
  /// moves or ends the session it rotates, and must take the rotated refresh
  /// token, which a later save could no longer place. With [bounded] (for
  /// accounts the operation does not act on) it is waited for no longer
  /// than a session renewal is ([OpenWebUiSessionRenewer.holdWaitLimit]). A
  /// manager whose services cannot be read holds nothing.
  Future<void Function()> _holdBrowserRenewals(
    Iterable<String> accountIds, {
    bool bounded = false,
  }) async {
    final ids = accountIds.toList();
    void Function() releaseBrowser = () {};
    void Function() releaseNative = () {};
    Future<void> browserHeld = Future<void>.value();
    Future<void> nativeHeld = Future<void>.value();
    try {
      browserHeld = _ref
          .read(browserSignInServiceProvider)
          .holdRenewalsOf(
            ids,
            waitLimit: bounded ? OpenWebUiSessionRenewer.holdWaitLimit : null,
          )
          .then<void>(
            (release) => releaseBrowser = release,
            onError: (Object error) =>
                _logAuthenticationFailure('browser-renewal-hold-failed', error),
          );
    } catch (error) {
      _logAuthenticationFailure('browser-renewal-hold-failed', error);
    }
    try {
      nativeHeld = _ref
          .read(openWebUiSessionRenewerProvider)
          .holdRenewalsOf(ids)
          .then<void>(
            (release) => releaseNative = release,
            onError: (Object error) =>
                _logAuthenticationFailure('session-renewal-hold-failed', error),
          );
    } catch (error) {
      _logAuthenticationFailure('session-renewal-hold-failed', error);
    }
    await Future.wait([browserHeld, nativeHeld]);
    return () {
      releaseBrowser();
      releaseNative();
    };
  }

  /// Ends the mark of [revision] ([AuthStateManager._replacingAttempt]) as
  /// the operation that began it finishes, unless another has replaced it.
  void _endReplacing(int revision) {
    if (_replacingAttempt == revision) _replacingAttempt = null;
  }

  /// [running], a sign-out or wipe that marked its attempt before it first
  /// waited: its mark ends with it.
  Future<T> _endingWith<T>(Future<T> running) {
    final mine = _replacingAttempt;
    return running.whenComplete(() {
      if (mine != null) _endReplacing(mine);
      unawaited(_sweepSessionRequests());
    });
  }

  bool _canCommitAuth(bool Function()? canCommit) {
    return canCommit == null || canCommit();
  }

  /// The sweeps of what an operation left part-way: once per process,
  /// after the first restore.
  void _sweepOrphansOnce() {
    _sweepOrphanBrowserSessionsOnce();
    unawaited(_sweepSessionRequests());
  }

  /// Request records of refresh tokens no saved sign-in holds any more go:
  /// a lost answer's request id lives as long as its account does.
  Future<void> _sweepSessionRequests() async {
    try {
      await _ref
          .read(optimizedStorageServiceProvider)
          .sweepOpenWebUiSessionRequests((password) {
            final session = OpenWebUiNativeSession.tryDecode(password);
            return session == null
                ? null
                : openWebUiSessionRequestKey(session.refreshToken);
          });
    } catch (error) {
      _logAuthenticationFailure('session-request-sweep-failed', error);
    }
  }

  /// A proxy seems to have turned the account in use away: asked about, where
  /// the host says so without the connection issue. One met [through] an
  /// address no longer in use says nothing.
  void _noteProxyRefusal([ServerConfig? through]) {
    final now = _ref.read(apiServiceProvider)?.serverConfig.url;
    if (through != null && now != null && now != through.url) return;
    // Through the container: it follows what this notifier publishes.
    final needed = _ref.container.read(proxySignInNeededProvider.notifier);
    if (!needed.ask()) _publishAuthIssue();
  }

  void _publishAuthIssue() {
    DebugLogger.auth('Auth issue detected - showing connection issue page');
    // Don't clear token or user data - just set error state
    // The router will show connection issue page
    _update(
      (current) => current.copyWith(
        status: AuthStatus.error,
        error: 'Connection issue - please check your connection',
        isLoading: false,
        clearError: false,
      ),
    );
  }

  /// Signs in with a saved password through [api], a client made for it. The
  /// server's version the app keeps is told to that server's clients first:
  /// one from before 0.14.2 then gets a sign-in proxy's cookies as it always
  /// did, though this client has asked it nothing yet.
  Future<({String token, User user})> _authenticateSavedCredentials(
    ApiService api,
    String username,
    String password,
  ) async {
    await _noteKeptServerVersion(api.serverConfig);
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


  /// The version in the config the app keeps for [server], told to every
  /// client of it ([OpenWebUiServerVersions]). Unread, it stays unknown:
  /// a hint for the sign-in's cookies, never a reason to fail the sign-in.
  Future<void> _noteKeptServerVersion(ServerConfig server) async {
    try {
      final kept = await _ref
          .read(optimizedStorageServiceProvider)
          .getLocalBackendConfig();
      if (kept != null && kept.serverId == server.id) {
        OpenWebUiServerVersions.kept(server.url, kept.version);
      }
    } catch (error) {
      _logAuthenticationFailure('kept-config-read-failed', error);
    }
  }
}
