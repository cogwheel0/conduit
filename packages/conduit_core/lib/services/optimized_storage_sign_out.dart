part of 'optimized_storage_service.dart';

/// What [OptimizedStorageService.signOutSession] did: whether the session
/// it cleared was the one in use (the live slots), its token (for the server
/// to end), the first step that failed, if any did, and the app sessions
/// (Open WebUI 0.14.2) of other accounts a sign-out that could not finish
/// deleted with every saved sign-in, for their servers to end.
typedef SignOutSessionResult = ({
  bool inUse,
  String? token,
  Object? error,
  List<({ServerConfig config, String token})> othersWiped,
});

/// The marker of sign-outs that say whose they are: what it says, more accounts
/// for the one under way, and taking off those that were cleared.
typedef NamedSignOut = ({
  UnfinishedSignOuts Function() left,
  Future<bool> Function(Set<String> accounts) add,
  Future<bool> Function(Set<String> cleared) retire,
});

/// Storage's side of signing out of one Open WebUI session
/// ([OptimizedStorageService.signOutSession]), kept apart from the rest of
/// the service.
/// One hand-off of a session a sign-out passed on to be ended at its
/// server: the saved server it belongs to, known by its accounts and all its
/// routes, and the session its token names. Each hand-off is its own entry,
/// settled by its own request alone.
final class _SessionBeingEnded {
  _SessionBeingEnded(this.accounts, this.routes, this.session);

  final Set<String> accounts;
  final Set<_Route> routes;
  final String session;

  /// Its server answered: it stays ended, and only the cap drops it.
  var answered = false;

  bool isFor(ServerConfig server, String? session) =>
      this.session == session && accounts.contains(server.id);
}

/// A route as a session's owner is told by
/// ([OpenWebUiEndpoint.sameSessionOwner]): its address, and a digest of its
/// client identity, never the key itself.
typedef _Route = ({String address, String? identity});

/// Sessions being ended, per storage, from the clear that deleted them
/// until their server answered (they stay ended, up to [_answeredKept]) or
/// the request failed ([OpenWebUiSessionsBeingEnded.openWebUiSessionNotEnded]).
final _sessionsBeingEnded = Expando<List<_SessionBeingEnded>>(
  'openwebui-sessions-being-ended',
);

/// How many answered hand-offs the record keeps; one whose request is still
/// out is never dropped for room.
const _answeredKept = 32;

_Route? _routeOf(
  String url, {
  String? certificate,
  String? key,
  String? password,
}) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) return null;
  return (
    address: openWebUiServerIdentityUrl(url),
    identity: certificate == null && key == null && password == null
        ? null
        : sha256
              .convert(utf8.encode(jsonEncode([certificate, key, password])))
              .toString(),
  );
}

_Route? _routeOfConfig(ServerConfig config) => _routeOf(
  config.url,
  certificate: config.mtlsCertificateChainPem,
  key: config.mtlsPrivateKeyPem,
  password: config.mtlsPrivateKeyPassword,
);

extension _SignOutSession on OptimizedStorageService {
  Future<SignOutSessionResult> _signOutSessionLocked({
    required String? accountId,
    required String? token,
    required bool Function() newerSessionCommitted,
    required Future<bool> Function() markIncomplete,
    required Future<bool> Function() retireMarker,
    bool Function()? markerFound,
    String? serverId,
    Future<bool>? webViewPurge,
    bool byIdIfNotFound = true,
    NamedSignOut? named,
  }) async {
    final dropped = <StoredBrowserSignInSession>[];
    var othersWiped = const <({ServerConfig config, String token})>[];
    final hasToken = token != null && token.isNotEmpty;
    // The account in use's vaulted session, as storage counts the account in
    // use, read with that account's config before a clear of its slots
    // deletes the token and scrubs the config's captured headers. Unread,
    // it is left out, as an unreadable account is.
    ({ServerConfig config, String token})? inUseVaulted;
    // Its saved server, when the registry names one.
    String? inUseServer;
    Future<void> keepInUseVault() async {
      if (inUseVaulted != null) return;
      try {
        await _serverConfigsLock.synchronized(() async {
          final registry = await _retrySecureStorageRead<OpenWebUiRegistry>(
            () => _getRegistryStrictUnlocked(bypassReadSuppression: true),
            scope: 'storage/optimized/sign-out',
          );
          final selection = _endpointSelection();
          final id = _effectiveActiveServerId(
            configs: registry.projectAll(selectedEndpoints: selection),
            rawActiveServerId: _rawStoredActiveServerId(
              bypassReadSuppression: true,
            ),
          );
          if (id == null) return;
          final config = registry.project(id, selectedEndpoints: selection);
          final held = await _retrySecureStorageRead(
            () => _secureCredentialStorage.getServerToken(id),
            scope: 'storage/optimized/sign-out',
          );
          if (config != null && held != null && held.isNotEmpty) {
            inUseVaulted = (config: config, token: held);
            inUseServer = registry.account(id)?.serverId;
          }
        });
      } catch (_) {}
    }

    // Sessions handed on to be ended at their servers, each recorded as
    // being ended (with its saved server) under this hold, before anything
    // else can commit: a sign-in committing one again is refused until its
    // server has answered.
    Future<void> handOn(
      Iterable<({ServerConfig config, String token})> sessions,
    ) async {
      final added = [
        for (final session in sessions)
          if (!othersWiped.any(
            (it) =>
                it.config.id == session.config.id &&
                sameOpenWebUiSession(it.token, session.token),
          ))
            session,
      ];
      if (added.isEmpty) return;
      othersWiped = [...othersWiped, ...added];
      await _recordBeingEndedUnlocked(added);
    }

    // Ended too once the clear deleted it: the account in use's vaulted
    // session, when it is another session than [ending]. With [endingOf],
    // [ending] is that account's, on [endingOn]: a session naming the same
    // ids on another saved server is another (unknown, it is handed on).
    Future<void> endInUseVaultedBeside(
      String? ending, {
      String? endingOf,
      String? endingOn,
    }) async {
      final kept = inUseVaulted;
      if (kept == null ||
          openWebUiSessionKey(kept.token) == kept.token ||
          (sameOpenWebUiSession(kept.token, ending) &&
              (endingOf == null ||
                  endingOf == kept.config.id ||
                  (endingOn != null && inUseServer == endingOn)))) {
        return;
      }
      await handOn([kept]);
    }

    // The accounts this may clear, or null for every one.
    Set<String>? clears() {
      final left = named?.left();
      return left == null || left.all || accountId == null
          ? null
          : {...left.accounts, accountId};
    }

    // The sessions of [accounts], or of every one, handed on before a clear
    // deletes them: the device keeps no way to end them after it. All but
    // [ending], which this sign-out ends itself. Its account is the one in use
    // when none is named.
    Future<void> handOnBesides(String? ending, Set<String>? accounts) async {
      final more = await _appSessionsBesidesUnlocked(
        ending: ending,
        endingServer: serverId,
        signedOut: accountId,
        alsoHeld: inUseVaulted,
      );
      await handOn(
        more.where((it) => accounts?.contains(it.config.id) ?? true),
      );
    }

    // Every saved sign-in it may clear cleared, the sessions it deletes handed
    // on first.
    var collected = false;
    var everybodyCleared = false;
    Future<void> wipe({required String? ending}) async {
      final accounts = clears();
      if (!collected) {
        collected = true;
        await handOnBesides(ending, accounts);
      }
      await (accounts == null
          ? _clearAuthDataUnlocked(dropped)
          : _clearSignedOutAccountsUnlocked(accounts, dropped));
      everybodyCleared |= accounts == null;
    }

    final SignOutSessionResult result;
    try {
      result = await _authStateLock.synchronized(() async {
        Future<bool> twice(Future<bool> Function() write) async {
          for (var attempt = 0; attempt < 2; attempt++) {
            try {
              if (await write()) return true;
            } catch (_) {}
          }
          return false;
        }

        // A sign-out that cannot finish ends as one always has: every saved
        // sign-in it may clear cleared, the marker kept.
        Future<SignOutSessionResult> failSafe(
          Object error, {
          String? ended,
        }) async {
          final bearer = ended ?? token;
          final inUse = _rawStoredActiveServerId(bypassReadSuppression: true);
          try {
            await wipe(ending: bearer);
          } catch (_) {
            // The marker leaves it to the crash recovery.
          }
          return (
            inUse: inUse == null || (clears()?.contains(inUse) ?? true),
            token: bearer == null || bearer.isEmpty ? null : bearer,
            error: error,
            othersWiped: othersWiped,
          );
        }

        // Where else the session was found: a merge hands it on.
        final alsoHeld = <String>{};
        Future<SignOutSessionResult> finish({
          required bool inUse,
          required String? ended,
        }) async {
          final earlier = {...?clears()}..remove(accountId);
          // Not those it was found at: they are cleared, and one may keep a
          // sign-in newer than the copy it held.
          final others = earlier.difference(alsoHeld);
          if (others.isNotEmpty) {
            try {
              await handOnBesides(ended ?? token, others);
              await _clearSignedOutAccountsUnlocked(others, dropped);
            } catch (error) {
              return failSafe(error, ended: ended);
            }
          }
          var purged = true;
          if (webViewPurge != null) {
            try {
              purged = await webViewPurge.timeout(
                OptimizedStorageService.signOutWebViewPurgeLimit,
                onTimeout: () => false,
              );
            } catch (_) {
              purged = false;
            }
          }
          if (!purged) {
            return failSafe(
              StateError('The WebView could not be purged.'),
              ended: ended,
            );
          }
          if (!await twice(
            named == null || everybodyCleared
                ? retireMarker
                : () => named.retire({...earlier, ...alsoHeld, ?accountId}),
          )) {
            // A failed clear may already have dropped the marker from the
            // preferences held in memory: set it again before the wipe, so
            // what the wipe cannot delete is still recovered at the next
            // start.
            await twice(markIncomplete);
            return failSafe(
              StateError('The incomplete sign-out marker was not cleared.'),
              ended: ended,
            );
          }
          return (
            inUse: inUse,
            token: ended == null || ended.isEmpty ? null : ended,
            error: null,
            othersWiped: othersWiped,
          );
        }

        if (newerSessionCommitted()) {
          return (
            inUse: false,
            token: hasToken ? token : null,
            error: null,
            othersWiped: othersWiped,
          );
        }

        // The bearer to end at the server when a wipe goes first: the one
        // captured, else the account's own, read before anything deletes it.
        Future<String?> heldById() async {
          if (hasToken) return token;
          if (accountId == null) return null;
          try {
            return await _secureCredentialStorage.getServerToken(accountId);
          } catch (_) {
            return null;
          }
        }

        // What a wipe that goes first ends at the server: the newest token
        // of that session, the live slot's when renewed since it was
        // captured (Open WebUI 0.14.2). With none of its own known, the live
        // slot's only while storage still counts this account as the one in
        // use: after a switch the live slot is another account's, and its
        // token must never go to this account's server.
        Future<String?> newestHeld() async {
          final held = await heldById();
          String? live;
          try {
            live = await _getAuthTokenStrictUnlocked(
              bypassReadSuppression: true,
            );
          } catch (_) {}
          if (held != null) return latestOfSession(held, live);
          final inUse = _rawStoredActiveServerId(bypassReadSuppression: true);
          return accountId == null || accountId == inUse ? live : null;
        }

        final unfinishedBefore = markerFound?.call() ?? false;
        if (!await twice(markIncomplete)) {
          return failSafe(
            StateError('The incomplete sign-out marker was not written.'),
            ended: await newestHeld(),
          );
        }

        if (unfinishedBefore && clears() == null) {
          final ended = await newestHeld();
          try {
            await wipe(ending: ended);
          } catch (error) {
            return (
              inUse: true,
              token: ended,
              error: error,
              othersWiped: othersWiped,
            );
          }
          return finish(inUse: true, ended: ended);
        }

        List<ServerConfig>? configs;
        OpenWebUiRegistry? registry;
        String? liveToken;
        var liveRead = false;
        try {
          configs = await _serverConfigsLock.synchronized(
            _getServerConfigsStrictUnlockedBypassingSuppression,
          );
          registry = await _retrySecureStorageRead<OpenWebUiRegistry>(
            () => _getRegistryStrictUnlocked(bypassReadSuppression: true),
            scope: 'storage/optimized/sign-out',
          );
        } catch (_) {}
        try {
          liveToken = await _retrySecureStorageRead(
            () => _getAuthTokenStrictUnlocked(bypassReadSuppression: true),
            scope: 'storage/optimized/sign-out',
          );
          liveRead = true;
        } catch (_) {}
        final server =
            serverId ??
            (accountId == null ? null : registry?.account(accountId)?.serverId);

        if (accountId == null && !hasToken && liveRead) {
          // No account named and no token (no client, and no active id kept
          // while the server reloads): the account in use, as storage counts
          // it, signs out, as it always has, saved password included, live
          // token or not.
          final live = liveToken;
          final inUse = live == null || live.isEmpty ? null : live;
          try {
            await keepInUseVault();
            await _clearActiveAccountAuthDataUnlocked(
              onBrowserSessionDropped: dropped.add,
            );
          } catch (error) {
            return failSafe(error, ended: inUse);
          }
          await endInUseVaultedBeside(inUse);
          return finish(inUse: inUse != null, ended: inUse);
        }
        // With no account known there is no server to tell it by: as a
        // sign-out of the account in use, only the live slots can hold it.
        if (configs == null ||
            registry == null ||
            !liveRead ||
            (server == null && accountId != null)) {
          // Whose the live slots are cannot be told: deleted as a sign-out of
          // the account in use deletes them. The account's own vault is its
          // by its id, with nothing to attribute: it goes too (empty while
          // the account is in use; its session after a switch or a park).
          // What ends it at the server is the newest token of it deleted.
          var ended = await newestHeld();
          try {
            await keepInUseVault();
            await _clearActiveAccountAuthDataUnlocked(
              onBrowserSessionDropped: dropped.add,
            );
          } catch (_) {}
          // [ended] is [accountId]'s, perhaps on another server than the
          // account in use's.
          await endInUseVaultedBeside(
            ended,
            endingOf: accountId,
            endingOn: server,
          );
          if (accountId != null) {
            try {
              // Another token there came with a sign-in since: it stays.
              final held = await _secureCredentialStorage.getServerToken(
                accountId,
              );
              if (!hasToken ||
                  held == null ||
                  sameOpenWebUiSession(held, token)) {
                ended = latestOfSession(ended, held);
                await _clearVaultedAccountUnlocked(accountId, dropped);
              }
            } catch (_) {}
          }
          return (
            inUse: true,
            token: ended,
            error: StateError('Whose the signed-out session is was not read.'),
            othersWiped: othersWiped,
          );
        }

        final activeId = _effectiveActiveServerId(
          configs: configs,
          rawActiveServerId: _rawStoredActiveServerId(
            bypassReadSuppression: true,
          ),
        );
        bool isThisSession(String? id, String? held, {bool live = false}) =>
            OptimizedStorageService._isSignedOutSession(
              token: token,
              server: server,
              registry: registry!,
              id: id,
              held: held,
              live: live,
            );

        String? found;
        try {
          var live = false;
          final vaulted = <String>{};
          // The session's newest token found: what ends it at the server.
          var newest = token;
          if (hasToken) {
            live = isThisSession(activeId, liveToken, live: true);
            if (live) newest = latestOfSession(newest, liveToken);
            for (final config in configs) {
              // Only that server's vaults are read: another account's read
              // failing must not fail this sign-out.
              if (!OptimizedStorageService._onSignedOutServer(server, registry, config.id)) continue;
              final held = await _secureCredentialStorage.getServerToken(
                config.id,
              );
              if (isThisSession(config.id, held)) {
                vaulted.add(config.id);
                newest = latestOfSession(newest, held);
              }
            }
          }
          found = live || vaulted.isNotEmpty ? newest : null;
          // A token found nowhere left only what has no token of its own:
          // another token in the account's slots is a sign-in since (a
          // renewal's bearer is committed as one), never this session.
          if (byIdIfNotFound && !live && vaulted.isEmpty && accountId != null) {
            if (accountId == activeId) {
              if (!hasToken || liveToken == null) {
                found = liveToken;
                live = true;
              }
            } else {
              final held = await _secureCredentialStorage.getServerToken(
                accountId,
              );
              if (!hasToken || held == null) {
                found = held;
                vaulted.add(accountId);
              }
            }
          }

          alsoHeld.addAll([if (live) ?activeId, ...vaulted]);
          if (named != null &&
              alsoHeld.any((id) => id != accountId) &&
              !await twice(() => named.add(alsoHeld))) {
            throw StateError('The incomplete sign-out marker was not written.');
          }

          if (live) {
            // The live session is the active account's, wherever it began: a
            // merge hands it on with the saved sign-in it came with.
            await keepInUseVault();
            await _clearActiveAccountAuthDataUnlocked(
              onBrowserSessionDropped: dropped.add,
            );
            await endInUseVaultedBeside(newest);
            // The signed-out account's own vault, unless it holds another
            // token: a sign-in of its own since.
            if (accountId != null &&
                accountId != activeId &&
                configs.any((config) => config.id == accountId)) {
              final held = await _secureCredentialStorage.getServerToken(
                accountId,
              );
              if (held == null || isThisSession(accountId, held)) {
                vaulted.add(accountId);
              }
            }
          }
          for (final id in vaulted) {
            if (live && id == activeId) continue;
            // A stale copy beside a newer session of the same account (the
            // account in use, its live slots holding another token): only the
            // copy goes. That session's sign-in, browser session and cookies
            // are its own.
            if (id == activeId &&
                liveToken != null &&
                !sameOpenWebUiSession(liveToken, token)) {
              await _clearStaleVaultCopyUnlocked(id);
            } else {
              await _clearVaultedAccountUnlocked(id, dropped);
            }
          }
          _sessionRevocationRevision++;
          return await finish(inUse: live, ended: found);
        } catch (error) {
          return await failSafe(error, ended: found);
        }
      });
    } finally {
      _notifyBrowserSessionsDropped(dropped);
    }
    DebugLogger.log(
      result.error == null
          ? 'Signed-out session cleared'
          : 'Signed-out session not cleared; failing safe',
      scope: 'storage/optimized',
    );
    return result;
  }

  /// Clears what is left of [accounts]' saved sign-ins, and no other's. The live
  /// slots are the account in use's: moving to another one empties them first.
  Future<void> _clearSignedOutAccountsUnlocked(
    Set<String> accounts,
    List<StoredBrowserSignInSession> dropped,
  ) async {
    final configs = await _serverConfigsLock.synchronized(
      _getServerConfigsStrictUnlockedBypassingSuppression,
    );
    final inUse = _effectiveActiveServerId(
      configs: configs,
      rawActiveServerId: _rawStoredActiveServerId(bypassReadSuppression: true),
    );
    Object? firstError;
    StackTrace? firstStackTrace;
    for (final clear in [
      if (inUse == null || accounts.contains(inUse))
        () => _clearActiveAccountAuthDataUnlocked(
          onBrowserSessionDropped: dropped.add,
        ),
      for (final id in accounts) () => _clearVaultedAccountUnlocked(id, dropped),
    ]) {
      try {
        await clear();
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }
    _sessionRevocationRevision++;
    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStackTrace!);
    }
  }

  /// Records [sessions] as being ended, each with its saved server: its
  /// accounts and the addresses of its routes, as the registry has them.
  /// Under [_authStateLock].
  Future<void> _recordBeingEndedUnlocked(
    List<({ServerConfig config, String token})> sessions,
  ) async {
    final OpenWebUiRegistry registry;
    try {
      registry = await _serverConfigsLock.synchronized(
        () => _getRegistryStrictUnlocked(bypassReadSuppression: true),
      );
    } catch (_) {
      return;
    }
    final record = _sessionsBeingEnded[this] ??= [];
    for (final (:config, :token) in sessions) {
      final session = openWebUiSessionKey(token);
      if (session == null || session == token) continue;
      final serverId = registry.account(config.id)?.serverId;
      final server = serverId == null ? null : registry.server(serverId);
      record.add(
        _SessionBeingEnded(
          {
            config.id,
            for (final account in registry.accounts)
              if (serverId != null && account.serverId == serverId) account.id,
          },
          {
            ?_routeOfConfig(config),
            for (final endpoint in server?.endpoints ?? const [])
              ?_routeOf(
                endpoint.url,
                certificate: endpoint.mtlsCertificateChainPem,
                key: endpoint.mtlsPrivateKeyPem,
                password: endpoint.mtlsPrivateKeyPassword,
              ),
          },
          session,
        ),
      );
    }
    for (var over = record.length - _answeredKept; over > 0; over--) {
      final oldest = record.indexWhere((it) => it.answered);
      if (oldest < 0) break;
      record.removeAt(oldest);
    }
  }

  /// [vaultedSessions]' read, under both locks: each account's vaulted
  /// token with its own account's config, on the route its server is
  /// reached through now. Reading every account, one whose token cannot be
  /// read is left out, and the rest are read; a named one that cannot be
  /// read fails the read.
  Future<List<({ServerConfig config, String token})>> _vaultedSessionsUnlocked({
    Set<String>? accountIds,
    bool bypassReadSuppression = false,
    OpenWebUiRegistry? read,
  }) async {
    final registry =
        read ??
        await _retrySecureStorageRead<OpenWebUiRegistry>(
          () => _getRegistryStrictUnlocked(
            bypassReadSuppression: bypassReadSuppression,
          ),
          scope: 'storage/optimized/registry',
        );
    final selection = _endpointSelection();
    final sessions = <({ServerConfig config, String token})>[];
    for (final account in registry.accounts) {
      if (accountIds != null && !accountIds.contains(account.id)) continue;
      final config = registry.project(
        account.id,
        selectedEndpoints: selection,
      );
      if (config == null) continue;
      final String? token;
      try {
        token = await _retrySecureStorageRead(
          () => _secureCredentialStorage.getServerToken(account.id),
          scope: 'storage/optimized/token-vault-read',
        );
      } catch (error) {
        if (accountIds != null) rethrow;
        DebugLogger.warning(
          'vaulted-session-unread',
          scope: 'storage/optimized',
          data: {'errorType': error.runtimeType.toString()},
        );
        continue;
      }
      if (token != null && token.isNotEmpty) {
        sessions.add((config: config, token: token));
      }
    }
    return sessions;
  }

  /// The app sessions (Open WebUI 0.14.2) a clear of every saved sign-in
  /// deletes, read as signing out of all accounts reads them
  /// ([vaultedSessions]), with the account in use's live token: every
  /// session each account holds, its vault's and its live slot's (a stale
  /// vault copy can name an older session than the live one), the newest
  /// token of each. Left out: [ending], the session the sign-out ends
  /// itself, on its own server ([endingServer], else [signedOut]'s, else the
  /// account in use's).
  ///
  /// Each token is its own account's, with that account's config: one
  /// account's token is never paired with another's server, and a session
  /// is only ever matched within one server. An account whose token cannot
  /// be read is left out, and so is a live token storage does not count as
  /// the account in use's; none when the saved servers cannot be read.
  /// [alsoHeld]: a vaulted token read before a clear that may have deleted
  /// it, with its own account's config as it was then.
  Future<List<({ServerConfig config, String token})>>
  _appSessionsBesidesUnlocked({
    required String? ending,
    required String? endingServer,
    required String? signedOut,
    ({ServerConfig config, String token})? alsoHeld,
  }) async {
    try {
      return await _serverConfigsLock.synchronized(() async {
        final registry = await _retrySecureStorageRead<OpenWebUiRegistry>(
          () => _getRegistryStrictUnlocked(bypassReadSuppression: true),
          scope: 'storage/optimized/registry',
        );
        final selection = _endpointSelection();
        final configs = registry.projectAll(selectedEndpoints: selection);
        // The account in use as storage counts it: the one the preference
        // names, else the one marked active, else the only one.
        final activeId = _effectiveActiveServerId(
          configs: configs,
          rawActiveServerId: _rawStoredActiveServerId(
            bypassReadSuppression: true,
          ),
        );
        final ownId = signedOut ?? activeId;
        final server =
            endingServer ??
            (ownId == null ? null : registry.account(ownId)?.serverId);
        final sessions = <({ServerConfig config, String token})>[];
        void add(ServerConfig read, String token) {
          if (openWebUiSessionKey(token) == token) return;
          // Read again after a clear has scrubbed its captured headers: the
          // config captured before the clear is that account's.
          final config = read.id == alsoHeld?.config.id
              ? alsoHeld!.config
              : read;
          if (server != null &&
              registry.account(config.id)?.serverId == server &&
              sameOpenWebUiSession(token, ending)) {
            return;
          }
          for (var i = 0; i < sessions.length; i++) {
            final (config: kept, token: held) = sessions[i];
            if (kept.id == config.id && sameOpenWebUiSession(held, token)) {
              sessions[i] = (
                config: kept,
                token: latestOfSession(held, token) ?? held,
              );
              return;
            }
          }
          sessions.add((config: config, token: token));
        }

        for (final session in await _vaultedSessionsUnlocked(read: registry)) {
          add(session.config, session.token);
        }
        if (alsoHeld != null) add(alsoHeld.config, alsoHeld.token);
        if (activeId != null) {
          String? live;
          try {
            live = await _getAuthTokenStrictUnlocked(
              bypassReadSuppression: true,
            );
          } catch (error) {
            DebugLogger.warning(
              'live-session-unread',
              scope: 'storage/optimized',
              data: {'errorType': error.runtimeType.toString()},
            );
          }
          final config = registry.project(
            activeId,
            selectedEndpoints: selection,
          );
          // The account in use's, as storage reads the live slot: not when
          // its owner is another account.
          if (config != null &&
              live != null &&
              live.isNotEmpty &&
              !_tokenOwnerConflicts(live, activeId, configs)) {
            add(config, live);
          }
        }
        return sessions;
      });
    } catch (_) {
      return const [];
    }
  }
}

/// The sessions a sign-out handed on to be ended at their servers, while
/// they are being ended.
extension OpenWebUiSessionsBeingEnded on OptimizedStorageService {
  /// Whether [token]'s session is being ended on [server]'s saved server:
  /// [server] is one of its accounts, or reaches it through one of its
  /// routes. Another server whose tokens name the same ids is not.
  bool isOpenWebUiSessionBeingEnded(ServerConfig server, String token) {
    final session = openWebUiSessionKey(token);
    if (session == null || session == token) return false;
    final route = _routeOfConfig(server);
    return _sessionsBeingEnded[this]?.any(
          (it) =>
              it.session == session &&
              (it.accounts.contains(server.id) || it.routes.contains(route)),
        ) ??
        false;
  }

  /// [token]'s session, which [config]'s server did not end (one request
  /// for it failed): that hand-off goes, and once none is left the session,
  /// still live there, is no longer refused.
  void openWebUiSessionNotEnded(ServerConfig config, String token) {
    final record = _sessionsBeingEnded[this];
    final at = record?.indexWhere(
      (it) => !it.answered && it.isFor(config, openWebUiSessionKey(token)),
    );
    if (at != null && at >= 0) record!.removeAt(at);
  }

  /// [token]'s session, which [config]'s server ended (one request for it
  /// was answered): that hand-off stays, as ended.
  void openWebUiSessionEnded(ServerConfig config, String token) {
    final record = _sessionsBeingEnded[this];
    final at = record?.indexWhere(
      (it) => !it.answered && it.isFor(config, openWebUiSessionKey(token)),
    );
    if (at != null && at >= 0) record![at].answered = true;
  }
}

/// Storage's side of keeping a lost refresh's request id no longer than its
/// account's saved sign-in.
extension OpenWebUiSessionRequestSweep on OptimizedStorageService {
  /// [SecureCredentialStorage.sweepOpenWebUiSessionRequests], under the lock
  /// every change of a saved sign-in takes: a sign-in moving between the
  /// live slot and its vault is never caught half-way.
  Future<void> sweepOpenWebUiSessionRequests(
    String? Function(String password) requestKeyOf,
  ) => _authStateLock.synchronized(
    () => _secureCredentialStorage.sweepOpenWebUiSessionRequests(requestKeyOf),
  );
}

extension on OptimizedStorageService {
  /// A full sign-out's clear. [onClear] is its first act, once nothing can give
  /// it up any more, and [onCleared] its last, told whether all of it went: both
  /// before any sign-in can be committed, as the caller holds the locks. Neither
  /// may ask this storage for anything.
  Future<void> _clearAllFramed(
    bool preserveServerDetails,
    Future<void> Function()? onClear,
    Future<void> Function({required bool whole})? onCleared,
  ) async {
    await onClear?.call();
    var whole = false;
    try {
      await _clearAllUnlocked(
        preserveServerDetails: preserveServerDetails,
        preserveLogoutFence: true,
        databaseGoes: onClear != null,
      );
      whole = true;
    } finally {
      await onCleared?.call(whole: whole);
    }
  }
}
