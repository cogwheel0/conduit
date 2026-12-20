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

/// Storage's side of signing out of one Open WebUI session
/// ([OptimizedStorageService.signOutSession]), kept apart from the rest of
/// the service.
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
  }) async {
    final dropped = <StoredBrowserSignInSession>[];
    var othersWiped = const <({ServerConfig config, String token})>[];
    final hasToken = token != null && token.isNotEmpty;
    // Every saved sign-in cleared, the app sessions of other accounts read
    // first: the device keeps no way to end them after this. This sign-out's
    // own account is the one in use when none is named.
    Future<void> wipe() async {
      if (othersWiped.isEmpty) {
        othersWiped = await _appSessionsBesidesUnlocked(
          accountId ?? _rawStoredActiveServerId(bypassReadSuppression: true),
        );
      }
      await _clearAuthDataUnlocked(dropped);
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
        // sign-in cleared, the marker kept.
        Future<SignOutSessionResult> failSafe(
          Object error, {
          String? ended,
        }) async {
          final bearer = ended ?? token;
          try {
            await wipe();
          } catch (_) {
            // The marker leaves it to the crash recovery.
          }
          return (
            inUse: true,
            token: bearer == null || bearer.isEmpty ? null : bearer,
            error: error,
            othersWiped: othersWiped,
          );
        }

        Future<SignOutSessionResult> finish({
          required bool inUse,
          required String? ended,
        }) async {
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
          if (!await twice(retireMarker)) {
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

        if (unfinishedBefore) {
          final ended = await newestHeld();
          try {
            await wipe();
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
            await _clearActiveAccountAuthDataUnlocked(
              onBrowserSessionDropped: dropped.add,
            );
          } catch (error) {
            return failSafe(error, ended: inUse);
          }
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
            await _clearActiveAccountAuthDataUnlocked(
              onBrowserSessionDropped: dropped.add,
            );
          } catch (_) {}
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

          if (live) {
            // The live session is the active account's, wherever it began: a
            // merge hands it on with the saved sign-in it came with.
            await _clearActiveAccountAuthDataUnlocked(
              onBrowserSessionDropped: dropped.add,
            );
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

  /// [vaultedSessions]' read, under both locks: each account's vaulted
  /// token with its own account's config, on the route its server is
  /// reached through now.
  Future<List<({ServerConfig config, String token})>> _vaultedSessionsUnlocked({
    Set<String>? accountIds,
    bool bypassReadSuppression = false,
  }) async {
    final registry = await _retrySecureStorageRead(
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
      final token = await _retrySecureStorageRead(
        () => _secureCredentialStorage.getServerToken(account.id),
        scope: 'storage/optimized/token-vault-read',
      );
      if (token != null && token.isNotEmpty) {
        sessions.add((config: config, token: token));
      }
    }
    return sessions;
  }

  /// The app sessions (Open WebUI 0.14.2) of every account but [signedOut],
  /// read as signing out of all accounts reads them ([vaultedSessions]),
  /// with the account in use's live token where it is that session's
  /// newer one. Each token is its own account's, with that account's
  /// config: one account's token is never paired with another's server.
  /// None when they cannot be read.
  Future<List<({ServerConfig config, String token})>>
  _appSessionsBesidesUnlocked(String? signedOut) async {
    try {
      return await _serverConfigsLock.synchronized(() async {
        final activeId = _rawStoredActiveServerId(bypassReadSuppression: true);
        final live = activeId == null
            ? null
            : await _getAuthTokenStrictUnlocked(bypassReadSuppression: true);
        final byAccount = {
          for (final session in await _vaultedSessionsUnlocked(
            bypassReadSuppression: true,
          ))
            session.config.id: session,
        };
        if (activeId != null && live != null && live.isNotEmpty) {
          final vaulted = byAccount[activeId];
          final config =
              vaulted?.config ??
              (await _getRegistryStrictUnlocked(
                bypassReadSuppression: true,
              )).project(activeId, selectedEndpoints: _endpointSelection());
          if (config != null) {
            byAccount[activeId] = (
              config: config,
              token: vaulted == null
                  ? live
                  : latestOfSession(vaulted.token, live) ?? vaulted.token,
            );
          }
        }
        return [
          for (final MapEntry(key: id, value: session) in byAccount.entries)
            if (id != signedOut &&
                openWebUiSessionKey(session.token) != session.token)
              session,
        ];
      });
    } catch (_) {
      return const [];
    }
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
