part of 'auth_state_manager.dart';

/// How long a sign-out, a removal or the wipe of the app's data waits for
/// the server to end a session: best effort. What is on the device goes
/// whether the server answers or not.
const _signOutServerLimit = Duration(seconds: 5);

/// How long a request ending another account's session, which nobody waits
/// on, may run in all. Past the client's own connect and receive timeouts
/// (30 s each), one still open is having its answer read: Open WebUI ends
/// the session before it answers. Cut off there, it counts as failed, and
/// its session is no longer refused: the server already refuses its token
/// if it ended it, and keeping it refused would refuse it for the process's
/// life.
const _handedOnSignOutLimit = Duration(seconds: 90);

/// The session a sign-out or a wipe ends, held across its waits rather
/// than a token read once: each decision after a wait reads its newest
/// token then. A later token of it (Open WebUI 0.14.2 renews a session's
/// token) is the same session ending, never a newer sign-in.
final class _EndingSession {
  _EndingSession(String? token) {
    observe(token);
  }

  String? _newest;
  final _renewedAt = <int>{};

  /// The newest token of the session known, or null when none is.
  String? get newest => _newest;

  /// Takes [token] as the session's when none is known yet, or when it is
  /// a later token of the same session.
  void observe(String? token) {
    if (token == null || token.isEmpty) return;
    _newest = _newest == null ? token : latestOfSession(_newest, token);
  }

  /// Takes [token] only as a later token of the session already known: with
  /// none known, a token in use may be a newer sign-in's.
  void observeLater(String? token) {
    if (_newest != null) observe(token);
  }

  /// Notes that [token], committed under [revision], renews this session
  /// (a token naming it): that commit was never a newer sign-in.
  void renewedAt(int revision, String? token) {
    final newest = _newest;
    if (newest == null || token == null) return;
    if (openWebUiSessionKey(newest) == newest) return;
    if (!sameOpenWebUiSession(newest, token)) return;
    _renewedAt.add(revision);
    observe(token);
  }

  /// Whether the commit under [revision] renewed this session.
  bool renewedIn(int revision) => _renewedAt.contains(revision);
}

/// How long an account's sign-out waits for its mark in the web views'
/// store: a small write, which never keeps the account on this device.
const _webStoreMarkLimit = Duration(seconds: 5);

extension _SignOut on AuthStateManager {
  /// Has the next account sign-in page clear the web views' store, where a
  /// proxy's or a provider's session would let whoever comes next in as the
  /// account signed out of. Not cleared now: Hermes' dashboard sign-in is
  /// there too, and goes with [everything]. Returns whether the device keeps
  /// that.
  Future<bool> _clearWebStoreBeforeNextSignIn({bool everything = false}) async {
    try {
      return await _ref
          .read(cookieJarProvider)
          .clearBeforeNextSignIn(everything: everything)
          .timeout(_webStoreMarkLimit);
    } catch (error) {
      _logAuthenticationFailure('web-store-mark-failed', error);
      return false;
    }
  }

  /// [_clearWebStoreBeforeNextSignIn], or the store cleared now, Hermes'
  /// dashboard sign-in included, when the device does not keep that: nothing
  /// else would tell the next run. Not waited for: the next page there is.
  Future<void> _leaveWebStoreToNextSignIn() async {
    if (await _clearWebStoreBeforeNextSignIn()) return;
    _ref.read(cookieJarProvider).clearAll().ignore();
  }

  /// Clears the web views' store for the unfinished sign-out of [whose], and
  /// returns whether its marker may go: at once when the device keeps that the
  /// store is to be cleared, else once it is. No sign-in that waits here uses
  /// that store; the pages that do clear it themselves first.
  Future<bool> _clearWebStoreBehind(
    UnfinishedSignOuts whose,
    bool Function() mine,
  ) async {
    final kept = await _clearWebStoreBeforeNextSignIn(everything: whose.all);
    if (!mine()) return false;
    final cleared = _ref.read(cookieJarProvider).completePendingClear();
    if (!kept) return cleared;
    cleared.ignore();
    return true;
  }

  /// A wipe that ends while a newer sign-in is under way: only what it wiped
  /// goes from memory. That sign-in goes on through the client it has, and the
  /// marker stays for it to take off. One in the system's browser shows neither
  /// its start nor its end, so the sign-out stops loading for it.
  void _endWipeUnderSignIn() {
    _lastTransactionalSessionRevision = null;
    _cacheManager.clearAuthCache();
    _lastSettledState = const AuthState(
      status: AuthStatus.unauthenticated,
      isLoading: false,
    );
    final showsItsEnd = _replacingAttempt == _authAttemptRevision;
    _update(
      (current) => current.copyWith(
        status: showsItsEnd ? null : AuthStatus.unauthenticated,
        isLoading: showsItsEnd ? null : false,
        clearToken: true,
        clearUser: true,
      ),
    );
    _tellSignOutHold();
  }

  /// Clears what sign-outs of single accounts left unfinished here, and says
  /// whether the account in use goes on: not while one of those is its own. Null
  /// once [attemptRevision] is superseded.
  Future<bool?> _finishNamedSignOuts(int attemptRevision) async {
    final storage = _ref.read(optimizedStorageServiceProvider);
    final fence = _ref.read(incompleteLogoutFenceProvider.notifier);
    _updateApiServiceToken(null);
    _tellSignOutHold();
    String? inUse;
    try {
      // Read under the lock a sign-out holds while its marker is set: one that
      // finished meanwhile left nobody.
      var accounts = const <String>{};
      final cleared = await storage.clearAuthDataIf(
        canClear: () =>
            !_authAttemptSuperseded(attemptRevision) &&
            (accounts = fence.left.accounts).isNotEmpty,
        whose: () => accounts,
      );
      if (_authAttemptSuperseded(attemptRevision)) return null;
      if (cleared) {
        _ref.invalidate(serverConfigsProvider);
        _ref.invalidate(activeServerProvider);
        final purged = await _ref.read(cookieJarProvider).completePendingClear();
        if (_authAttemptSuperseded(attemptRevision)) return null;
        if (purged) {
          await fence.retire(
            cleared: UnfinishedSignOuts(accounts: accounts),
            publishState: false,
          );
        }
      }
    } catch (error) {
      _logAuthenticationFailure('incomplete-logout-recovery-failed', error);
    }
    try {
      inUse = await storage.getEffectiveActiveServerId();
    } catch (error) {
      _logAuthenticationFailure('sign-out-accounts-read-failed', error);
    }
    if (_authAttemptSuperseded(attemptRevision)) return null;
    _tellSignOutHold();
    return !fence.left.hold(inUse);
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
    final logoutApi = _ref.read(apiServiceProvider);
    final logoutAuthSnapshot = logoutApi?.captureAuthSnapshot();
    var serverConfig = logoutApi?.serverConfig;
    final clientToken = logoutApi?.authToken;
    // The session ended, held across every wait below: each decision after
    // one reads its newest token then (a renewal may land meanwhile).
    final ending = _EndingSession(clientToken);
    final storage = _ref.read(optimizedStorageServiceProvider);
    final fence = _ref.read(incompleteLogoutFenceProvider.notifier);
    // Whose sign-out the marker says it is; with nobody known, everybody's.
    Future<bool> mark([Set<String> also = const {}]) => fence.mark(
      publishState: false,
      accounts: accountId == null ? null : {accountId, ...also},
    );
    final NamedSignOut? named = accountId == null
        ? null
        : (
            left: () => fence.left,
            add: mark,
            retire: (cleared) => fence.retire(
              cleared: UnfinishedSignOuts(accounts: cleared),
              publishState: false,
            ),
          );
    // The bearer is being ended from here on, before anything is awaited: a
    // sign-in that commits it again meanwhile (a server that issues the same
    // token) is refused at publication, and is never a newer session that
    // keeps this one stored.
    _rememberRemotelyRevokedToken(clientToken);
    _dropRetryableBrowserGrant();
    final attemptRevision = _beginAuthAttempt(replacing: true);
    _update(
      (current) =>
          current.copyWith(status: AuthStatus.loading, isLoading: true),
    );
    // Queued before any newer auth route can construct a WebView: entry
    // points serialize behind it. A host without a WebView has nothing to
    // purge: cleared. Marked first, the store is the next sign-in page's to
    // clear, and the purge is neither waited for nor able to fail this.
    final cookieJar = _ref.read(cookieJarProvider);
    final marked = _clearWebStoreBeforeNextSignIn();
    final purged = cookieJar.clearAll().then(
      (cleared) => cleared || !cookieJar.isSupported,
    )..ignore();
    final webViewDataClear = marked.then<bool>((kept) => kept ? true : purged);
    // Awaited in the hold, unless the sign-out yields first: its failure is
    // then the newer sign-in's to meet, never unhandled.
    webViewDataClear.ignore();
    // Renewals wait until the clear is done: a renewal running has rotated
    // its refresh token, and the clear must take the rotated one for it to
    // be revoked. Every account's, as signing out of all accounts holds
    // them: a sign-out that cannot finish clears every saved sign-in.
    final renewalsHeld = _holdRenewalsForSignOut(storage, accountId);
    // Waited on below, after other waits: a hold that fails meanwhile is
    // handled there, not reported as unhandled.
    renewalsHeld.ignore();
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
      if (ending.newest == null || serverConfig == null) {
        try {
          final saved = await storage.savedSessionFor(accountId);
          serverConfig ??= saved.config;
          if (ending.newest == null) {
            ending.observe(saved.token);
            _rememberRemotelyRevokedToken(saved.token);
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
      final pushHook = _ref.read(pushSignOutHookProvider);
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
    // A renewal of the session this waited for was answered but not saved:
    // its token is the one the server still accepts, perhaps the only one.
    _takeUpUnsavedRenewal(ending, accountId ?? serverConfig?.id);
    // As a sign-out always has: a sign-in begun meanwhile is given a moment
    // to commit (bounded), so the hold below yields to it instead of clearing
    // what it has staged.
    await _waitForNewerAuthAttemptToSettle(
      attemptRevision,
      remotelyRevokedToken: ending.newest,
    );
    SignOutSessionResult cleared;
    var yielded = false;
    try {
      cleared = await storage.signOutSession(
        accountId: accountId,
        serverId: serverId,
        token: ending.newest,
        // Asked once, as the hold begins: yielding, nothing here is
        // touched, as a sign-out always yielded.
        newerSessionCommitted: () =>
            yielded = _newerCommittedSessionOwnsAuthData(
              attemptRevision,
              remotelyRevokedToken: ending.newest,
            ),
        markIncomplete: mark,
        named: named,
        retireMarker: () => fence.retire(publishState: false),
        markerFound: () => fence.left.any,
        webViewPurge: webViewDataClear,
      );
    } catch (error) {
      // Storage could not say what it cleared. Fail safe, as a sign-out
      // always has: the marker kept, so a refresh or the next start clears what
      // is left rather than restoring this one.
      cleared = (
        inUse: true,
        token: null,
        error: error,
        othersWiped: const [],
      );
      try {
        await mark();
      } catch (persistError) {
        _logAuthenticationFailure('logout-fence-persist-failed', persistError);
      }
    } finally {
      unawaited(
        renewalsHeld.then(
          (release) => release(),
          onError: (Object _, StackTrace _) {},
        ),
      );
    }

    // The other accounts' sessions a clear of every saved sign-in took,
    // this one's and any repeat's below.
    final othersWiped = [...cleared.othersWiped];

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
    // The newest token of the session, in storage or in memory (renewed
    // since the sign-out began, perhaps): it ends the session at the
    // server. The live client sends only the token it began with.
    ending
      ..observe(cleared.token)
      ..observeLater(_current.token);
    final ended = ending.newest;
    final liveClientClosed = logoutApi?.isDisposed ?? false;
    if (logoutApi != null &&
        !liveClientClosed &&
        logoutAuthSnapshot != null &&
        logoutApi.authSnapshotIsCurrent(logoutAuthSnapshot) &&
        (ended == null || ended == clientToken)) {
      _rememberRemotelyRevokedToken(ended);
      try {
        await logoutApi
            .logout(authSnapshot: logoutAuthSnapshot)
            .timeout(_signOutServerLimit);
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
    OpenWebUiRegistry? registry;
    bool holdsEnded(String? bearer) =>
        ending.newest != null &&
        sameOpenWebUiSession(bearer, ending.newest) &&
        _accountInUseIsOnServer(registry, serverId);

    Object? revokedCopyError;
    // Read again after every wait: a sign-in that committed this session
    // meanwhile goes from storage as well as from memory. A server that
    // issues the same token again may have handed it to a sign-in; a renewal
    // of a 0.14.2 session is this sign-out's own.
    while (true) {
      registry = await _registryForSignOut(storage);
      if (!_ref.mounted ||
          !_newerCommittedSessionReusesRevokedToken(
            attemptRevision,
            ending.newest,
          ) ||
          !holdsEnded(_current.token)) {
        break;
      }
      ending.renewedAt(_authAttemptRevision, _current.token);
      _sanitizeRevokedCommittedSession(ending.newest);
      try {
        final again = await storage.signOutSession(
          accountId: accountId,
          serverId: serverId,
          token: ending.newest,
          newerSessionCommitted: () => false,
          byIdIfNotFound: false,
          markIncomplete: mark,
          named: named,
          retireMarker: () => fence.retire(publishState: false),
          markerFound: () => fence.left.any,
        );
        ending.observe(again.token);
        othersWiped.addAll(again.othersWiped);
        revokedCopyError = again.error ?? revokedCopyError;
      } catch (error) {
        revokedCopyError = error;
        try {
          await mark();
        } catch (_) {}
      }
      if (revokedCopyError != null) {
        _logAuthenticationFailure(
          'revoked-session-clear-failed',
          revokedCopyError,
        );
      }
    }

    // Deleted with every saved sign-in, the other accounts' sessions are
    // ended as signing out of all accounts ends them. Best effort. Storage
    // keeps them as being ended, by their own server, from the clear on.
    if (othersWiped.isNotEmpty) {
      unawaited(_endOtherSessions(storage, othersWiped));
    }

    final complete = cleared.error == null && revokedCopyError == null;
    if (cleared.error case final error?) {
      _logAuthenticationFailure('logout-clear-incomplete', error);
    }
    // The process ended while the server was asked: what storage cleared
    // stays cleared, and there is nothing left to publish to.
    if (!_ref.mounted) return false;

    final newerOwns = _newerCommittedSessionOwnsAuthData(
      attemptRevision,
      remotelyRevokedToken: holdsEnded(_current.token) ? ending.newest : null,
    );
    final superseded =
        _authAttemptSuperseded(attemptRevision) &&
        !ending.renewedIn(_authAttemptRevision);
    if (newerOwns) {
      // A sign-in since owns auth: its state and its client are its own.
      // What this sign-out left undone, the marker holds.
    } else if (!complete && !cleared.inUse) {
      // Another account is in use: it goes on, and the marker holds this one.
      _tellSignOutHold();
      if (!superseded) await refresh();
    } else if (!complete &&
        (!superseded ||
            fence.left.any)) {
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
            identical(_ref.read(apiServiceProvider), logoutApi)) ||
        holdsEnded(_current.token) ||
        holdsEnded(_ref.read(apiAuthTokenMirrorProvider))) {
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
      _ref.invalidate(serverConfigsProvider);
      _ref.invalidate(activeServerProvider);
      _ref.invalidate(apiServiceProvider);
    }

    // Signed out here, unless the sign-out yielded (nothing of it was
    // cleared, as a sign-out always yielded) or the account has signed in
    // again since and that session owns auth now: what the host shows for it
    // is the new session's. Read now, as the caller tells the host at once.
    final signedInAgain =
        _ref.mounted &&
        _newerCommittedSessionOwnsAuthData(
          attemptRevision,
          remotelyRevokedToken: holdsEnded(_current.token)
              ? ending.newest
              : null,
        ) &&
        PreferencesStore.getString(PreferenceKeys.activeServerId) == accountId;
    return !yielded && !signedInAgain;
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

  /// Whether [token] belongs to a session recently ended at its server: the
  /// token itself, or a later one of its session (Open WebUI 0.14.2), which
  /// a renewal or a late capture can bring back while a sign-out runs.
  bool _endedSession(String token) =>
      _recentlyRevokedTokens.any((ended) => sameOpenWebUiSession(ended, token));

  void _rememberRemotelyRevokedToken(
    String? token, {
    List<void Function()>? takeBack,
  }) {
    if (token == null || token.isEmpty) return;
    if (!_recentlyRevokedTokens.remove(token)) {
      takeBack?.add(() => _recentlyRevokedTokens.remove(token));
    }
    _recentlyRevokedTokens.add(token);
    if (_recentlyRevokedTokens.length > 8) _recentlyRevokedTokens.removeAt(0);
  }

  /// Whether [token]'s session is one a sign-out handed on to be ended on
  /// [server]'s saved server, and its server has not refused to end.
  bool _beingEndedOn(ServerConfig? server, String token) =>
      server != null &&
      _ref
          .read(optimizedStorageServiceProvider)
          .isOpenWebUiSessionBeingEnded(server, token);

  /// Ends [sessions], other accounts' a sign-out's clear deleted, each on
  /// its own server. One whose request failed is still live there, and no
  /// longer refused. Nobody waits on these, so each request runs up to
  /// [_handedOnSignOutLimit], not [_signOutServerLimit]: one still running
  /// may yet end its session, and a sign-in must not take it up meanwhile.
  Future<void> _endOtherSessions(
    OptimizedStorageService storage,
    List<({ServerConfig config, String token})> sessions,
  ) => Future.wait([
    for (final (:config, :token) in sessions)
      _endHandedOnSession(config, token).then((ended) {
        if (ended) {
          storage.openWebUiSessionEnded(config, token);
        } else {
          storage.openWebUiSessionNotEnded(config, token);
        }
      }),
  ]);

  /// True once [config]'s server answered the sign-out of [token].
  Future<bool> _endHandedOnSession(ServerConfig config, String token) async {
    try {
      final api = _ref.read(signOutRequestApiFactoryProvider)(
        serverConfig: config,
        workerManager: _ref.read(workerManagerProvider),
      );
      try {
        api.updateAuthToken(token);
        await api.logout().timeout(
          _handedOnSignOutLimit,
          onTimeout: () {
            api.closeNow();
            throw TimeoutException('sign-out', _handedOnSignOutLimit);
          },
        );
        return true;
      } finally {
        api.dispose();
      }
    } catch (error) {
      _logAuthenticationFailure('session-revoke-failed', error);
      return false;
    }
  }

  /// The sessions of [accountId], which is being removed, and where they are
  /// held: read before storage forgets them, for [_endRemovedSessions]. A
  /// renewal of one answered from now on ends it itself
  /// ([_takeUpUnsavedRenewal]). Best effort: one that can't be read is left
  /// to lapse. `takeBack` undoes what this marks, and nothing marked before,
  /// for a removal that fails.
  Future<
    ({
      List<({ServerConfig config, String token})> sessions,
      void Function() takeBack,
    })
  >
  _sessionsToEnd(
    OptimizedStorageService storage,
    String accountId, {
    required bool active,
  }) async {
    final undos = <void Function()>[];
    return (
      sessions: await _markSessionsToEnd(
        storage,
        accountId,
        active: active,
        takeBack: undos,
      ),
      takeBack: () {
        for (final undo in undos) {
          undo();
        }
      },
    );
  }

  Future<List<({ServerConfig config, String token})>> _markSessionsToEnd(
    OptimizedStorageService storage,
    String accountId, {
    required bool active,
    required List<void Function()> takeBack,
  }) async {
    final api = active ? _ref.read(apiServiceProvider) : null;
    final ending = _EndingSession(api?.authToken);
    var config = api?.serverConfig;
    // Remembered before anything is awaited, as a sign-out's is.
    _rememberRemotelyRevokedToken(ending.newest, takeBack: takeBack);
    try {
      if (!active) {
        // The token and where it was kept for, read together: a server edit
        // between two reads would send the old token to its new address.
        final vaulted = await storage.vaultedSessions(accountIds: {accountId});
        return [
          for (final session in vaulted)
            (
              config: session.config,
              token:
                  _newestOf(
                    _EndingSession(session.token),
                    accountId,
                    takeBack,
                  ) ??
                  session.token,
            ),
        ];
      }
      if (ending.newest == null) {
        final saved = await storage.savedSessionFor(accountId);
        config = saved.config ?? config;
        ending.observe(saved.token);
      }
    } catch (error) {
      _logAuthenticationFailure('removal-session-read-failed', error);
    }
    final token = _newestOf(ending, accountId, takeBack);
    return [
      if (token != null && config != null) (config: config, token: token),
    ];
  }

  String? _newestOf(
    _EndingSession ending,
    String accountId,
    List<void Function()> takeBack,
  ) {
    _takeUpUnsavedRenewal(ending, accountId, takeBack: takeBack);
    return ending.newest;
  }

  /// Has their servers end [sessions], of an account that is gone here. Not
  /// waited for; until they answered, a sign-out is still running to a
  /// sign-in that is handed one of these tokens again.
  void _endRemovedSessions(
    List<({ServerConfig config, String token})> sessions,
  ) {
    if (sessions.isEmpty) return;
    _activeLogoutOperations++;
    unawaited(
      Future.wait([
        for (final (:config, :token) in sessions)
          _revokeSession(config: config, token: token),
      ]).whenComplete(() => _activeLogoutOperations--),
    );
  }

  /// Holds the renewals of every saved account: [accountId]'s (the one in
  /// use when none is named) as any operation on an account holds them, and
  /// the others', which only a sign-out that cannot finish clears, with
  /// their browser renewals waited for no longer than a session's.
  Future<void Function()> _holdRenewalsForSignOut(
    OptimizedStorageService storage,
    String? accountId,
  ) async {
    var own = accountId;
    try {
      // The account in use as storage counts it, when none is named.
      own ??= await storage.getEffectiveActiveServerId();
    } catch (error) {
      _logAuthenticationFailure('sign-out-accounts-read-failed', error);
    }
    final others = <String>{};
    try {
      others.addAll([
        for (final account in (await storage.getOpenWebUiRegistryStrict())
            .accounts)
          account.id,
      ]);
    } catch (error) {
      _logAuthenticationFailure('sign-out-accounts-read-failed', error);
    }
    others.remove(own);
    final releases = await Future.wait([
      if (own != null) _holdBrowserRenewals([own]),
      if (others.isNotEmpty) _holdBrowserRenewals(others, bounded: true),
    ]);
    return () {
      for (final release in releases) {
        release();
      }
    };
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

  /// Whose session a token's sign-in through [api] would be. A window's token
  /// is only for the account as it was [opened]: refused here, it was sent to
  /// nobody. It clears nothing. Storage that does not answer in
  /// [_signInAccountLimit] is told as [finishUnfinishedSignOut] tells it, or
  /// with no sign-out unfinished, as too slow.
  Future<ServerSessionOwnershipSnapshot> _tokenOwnership(
    OptimizedStorageService storage,
    ApiService api, {
    required ServerConfig? opened,
  }) {
    Future<ServerSessionOwnershipSnapshot> read() async {
      final expected = opened == null
          ? null
          : await storage.captureServerSessionOwnership(
              validatedConfig: opened,
              requireActive: true,
            );
      final ownership = await _captureLoginServerOwnership(
        storage,
        api,
        requireActive: true,
      );
      if (opened != null &&
          (expected == null ||
              expected.revision != ownership.revision ||
              expected.serverConfig.id != ownership.serverConfig.id)) {
        throw Exception(
          'SSO server configuration changed before token validation. Please retry.',
        );
      }
      return ownership;
    }

    return read().timeout(
      _signInAccountLimit,
      onTimeout: () => throw signOutUnfinished
          ? const OpenWebUiWebSignInException(
              OpenWebUiWebSignInFailure.signOutUnfinished,
            )
          : TimeoutException(signInTimedOutMessage),
    );
  }
}
