part of 'optimized_storage_service.dart';

/// Clearing what an unfinished sign-out left of the accounts it is of, and
/// of no other.
extension _UnfinishedSignOut on OptimizedStorageService {
  /// Clears what is left of [accounts]' sign-ins, or every account's when
  /// null, or when the live slots cannot be shown to be another account's.
  Future<void> _clearSignedOutUnlocked(
    Set<String>? accounts,
    List<StoredBrowserSignInSession> dropped,
  ) async {
    final active = accounts == null
        ? null
        : await _liveSlotsOwnerUnlocked(accounts);
    if (accounts == null || active == null) {
      return _clearAuthDataUnlocked(dropped);
    }
    await _emptyVaultsUnlocked(accounts, dropped);
    Object? firstError;
    StackTrace? firstStackTrace;
    for (final id in accounts) {
      try {
        if (id == active.id) {
          await _clearActiveAccountAuthDataUnlocked(
            onBrowserSessionDropped: dropped.add,
          );
        } else {
          await _clearVaultedAccountUnlocked(id, dropped);
        }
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

  /// Deletes what [accounts]' vaults hold, or empties what the device refuses
  /// to delete, as a clear of every account does. What neither works for is
  /// left to the deletes that follow, which fail for it.
  Future<void> _emptyVaultsUnlocked(
    Set<String> accounts,
    List<StoredBrowserSignInSession> dropped,
  ) async {
    Future<void> attempt(Future<void> Function() step) async {
      try {
        await step();
      } catch (_) {}
    }

    await attempt(
      () => _secureCredentialStorage.deleteAllServerTokens(only: accounts),
    );
    await attempt(
      () => _secureCredentialStorage.deleteAllServerCredentials(only: accounts),
    );
    var sessions = const <String, String>{};
    await attempt(() async {
      sessions = await _secureCredentialStorage.browserSignInSessions();
    });
    await attempt(
      () => _secureCredentialStorage.deleteAllBrowserSignInSessions(
        only: accounts,
        onDeleted: (id) {
          if (BrowserSignInSession.tryDecode(sessions[id])
              case final session?) {
            dropped.add((accountId: id, session: session));
          }
        },
      ),
    );
  }

  /// The accounts the marker of a sign-out of [accountId] names: every one on
  /// its [server] that holds its session ([token]), as a merge or a switch can
  /// have moved it, and [accountId] unless it holds another session, a
  /// sign-in since. Null when they cannot be told.
  Future<Set<String>?> _sessionHoldersUnlocked({
    required String? accountId,
    required String? token,
    required String? server,
    required List<ServerConfig> configs,
    required OpenWebUiRegistry registry,
    required String? liveToken,
  }) async {
    final activeId = _effectiveActiveServerId(
      configs: configs,
      rawActiveServerId: _rawStoredActiveServerId(bypassReadSuppression: true),
    );
    bool holds(String? id, String? held, {bool live = false}) =>
        OptimizedStorageService._isSignedOutSession(
          token: token,
          server: server,
          registry: registry,
          id: id,
          held: held,
          live: live,
        );
    if (accountId != null && server == null) return null;
    final holders = <String>{};
    var signedInSince = false;
    // With neither known, the account in use signs out.
    if (activeId != null &&
        ((accountId == null && (token == null || token.isEmpty)) ||
            holds(activeId, liveToken, live: true))) {
      holders.add(activeId);
    } else if (activeId == accountId && token != null && token.isNotEmpty) {
      signedInSince = liveToken?.isNotEmpty ?? false;
    }
    try {
      for (final config in configs) {
        if (!OptimizedStorageService._onSignedOutServer(
          server,
          registry,
          config.id,
        )) {
          continue;
        }
        final held = await _secureCredentialStorage.getServerToken(config.id);
        if (holds(config.id, held)) {
          holders.add(config.id);
        } else if (config.id == accountId &&
            token != null &&
            token.isNotEmpty &&
            held != null &&
            held.isNotEmpty) {
          signedInSince = true;
        }
      }
    } catch (_) {
      return null;
    }
    // Named all the same when nothing holds the session: naming nobody
    // stands for every account.
    if (accountId != null && (holders.isEmpty || !signedInSince)) {
      holders.add(accountId);
    }
    return holders.isEmpty ? null : holders;
  }

  /// The account in use, when what the live slots hold is one of
  /// [signedOut]'s or shown to be that account's own; null when that cannot
  /// be told. A delete the device refused can leave a signed-out account's
  /// token live under the account switched to or added next, so being live
  /// under an account proves nothing: only that account's owner marker,
  /// written once its server accepted the token, does.
  Future<({String? id})?> _liveSlotsOwnerUnlocked(Set<String> signedOut) async {
    try {
      final configs = await _serverConfigsLock.synchronized(
        _getServerConfigsStrictUnlockedBypassingSuppression,
      );
      final active = _effectiveActiveServerId(
        configs: configs,
        rawActiveServerId: _rawStoredActiveServerId(
          bypassReadSuppression: true,
        ),
      );
      if (active != null && signedOut.contains(active)) return (id: active);
      final token = await _retrySecureStorageRead(
        () => _getAuthTokenStrictUnlocked(bypassReadSuppression: true),
        scope: 'storage/optimized/sign-out',
      );
      if (token != null &&
          token.isNotEmpty &&
          (active == null ||
              !openWebUiAccountOwnerMarkerMatchesToken(
                marker: const PreferencesOpenWebUiAccountOwnerMarkerStore()
                    .read(active),
                token: token,
              ))) {
        return null;
      }
      final credentials = await _retrySecureStorageRead(
        _secureCredentialStorage.getSavedCredentialsPayloadStrict,
        scope: 'storage/optimized/sign-out',
      );
      if (credentials != null &&
          credentials.isNotEmpty &&
          _savedCredentialsServerId(credentials) == null) {
        return null;
      }
      return (id: active);
    } catch (_) {
      return null;
    }
  }
}
