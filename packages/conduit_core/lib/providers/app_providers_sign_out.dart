part of 'app_providers.dart';

typedef _ModelAuthReadiness = ({
  bool authenticated,
  bool loading,
  AuthStatus status,
});

/// Rebuilds every long-lived provider that mirrors data removed by the broad
/// sign-out wipe.
void _resetProvidersAfterFullAppDataClear(Ref ref) {
  ref.read(activeConversationProvider.notifier).set(null);
  ref.invalidate(failedResetHoldProvider);
  ref.invalidate(directLocalDatabaseProvider);
  ref.invalidate(conversationsProvider);

  ref.invalidate(appSettingsProvider);
  ref.invalidate(reviewerModeProvider);
  // Theme and locale live in the app, so the host registers them rather than
  // the core reaching upward for them.
  for (final target in ref.read(signOutResetTargetsProvider)) {
    ref.invalidate(target);
  }
  ref.invalidate(preferredBackendProvider);

  ref.invalidate(directConnectionProfilesProvider);
  ref.invalidate(directMcpServerStoreProvider);
  ref.invalidate(directMcpServersProvider);
  ref.invalidate(directMcpOAuthCoordinatorProvider);
  ref.invalidate(directHistoryPolicyProvider);
  ref.invalidate(directDeviceTrustKeyProvider);
  ref.invalidate(directRunRegistryProvider);
  ref.invalidate(directModelRegistryProvider);
  ref.invalidate(directProviderAdapterRegistryProvider);
  ref.invalidate(directHttpClientPoolProvider);

  ref.invalidate(hermesConfigProvider);
  ref.invalidate(hermesConnectionsRevisionProvider);
  ref.invalidate(hermesConnectionsProvider);
  ref.invalidate(hermesSecretsLoadingProvider);
  ref.invalidate(hermesSecretsErrorProvider);
  ref.invalidate(hermesActiveSessionProvider);
  ref.invalidate(hermesApiServiceProvider);

  ref.invalidate(openWebUiAccountSummariesProvider);
  ref.invalidate(openWebUiAccountsProvider);
  ref.read(openWebUiValidatedIdentityLedgerProvider).clear();
}

/// Called once the user has signed out: of the Open WebUI account
/// [accountId], which is then removed (or, after a plain logout, kept to
/// sign in to again), or of everything when it is null. The host clears what
/// the core cannot name: the notifications posted for it.
final hostSignedOutProvider = Provider<void Function(String? accountId)>(
  (ref) => (_) {},
);

/// Tells the host about a sign-out; its failure is only logged.
void notifyHostSignedOut(Ref ref, String? accountId) {
  try {
    ref.read(hostSignedOutProvider)(accountId);
  } catch (error, stackTrace) {
    DebugLogger.error(
      'host-sign-out-hook-failed',
      scope: 'auth/accounts',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

final signOutCoordinatorProvider = Provider<SignOutCoordinator>(
  SignOutCoordinator.new,
);

/// How long a new sign-in waits for the device's own chats to be deleted, once
/// a sign-out has cleared the rest.
const _deviceChatsGoLimit = Duration(seconds: 5);

enum SignOutRequestResult { completed, conflictingRequestIgnored }

/// Coordinates a user-requested full local-data sign-out across auth and
/// backend providers. Connection mutation barriers are installed only after
/// auth ownership is confirmed, then held until the wipe commits or aborts.
final class SignOutCoordinator {
  SignOutCoordinator(this._ref);

  final Ref _ref;
  Future<SignOutRequestResult>? _activeSignOut;
  bool? _activeKeepServerDetails;

  /// The one under way has cleared the device.
  var _activeHasCleared = false;

  /// The session in use as the one under way was asked for.
  String? _sessionLeft;

  Future<SignOutRequestResult> signOut({required bool keepServerDetails}) {
    final active = _activeSignOut;
    if (active != null) {
      if (_signedInSince) {
        return active
            .then<void>((_) {}, onError: (Object _, StackTrace _) {})
            .then((_) => signOut(keepServerDetails: keepServerDetails));
      }
      if (_activeKeepServerDetails == keepServerDetails) return active;
      return Future<SignOutRequestResult>.value(
        SignOutRequestResult.conflictingRequestIgnored,
      );
    }
    _sessionLeft = _ref.read(authStateManagerProvider).value?.token;
    final over = Completer<void>();
    _ref.read(endVoiceCallsProvider)(over: over.future);
    _ref.read(fullSignOutsProvider).begin();
    late final Future<SignOutRequestResult> operation;
    operation = _signOut(keepServerDetails: keepServerDetails)
        .then((_) => SignOutRequestResult.completed)
        .whenComplete(() {
          over.complete();
          fullSignOutOver(_ref.container);
          if (identical(_activeSignOut, operation)) {
            _activeSignOut = null;
            _activeKeepServerDetails = null;
            _activeHasCleared = false;
          }
        });
    _activeKeepServerDetails = keepServerDetails;
    _activeSignOut = operation;
    return operation;
  }

  /// Whether somebody signed in since the sign-out under way was asked for: it
  /// gives way to that sign-in, or has cleared the device before it.
  bool get _signedInSince {
    final auth = _ref.read(authStateManagerProvider).value;
    if (auth?.isAuthenticated ?? false) {
      return _activeHasCleared ||
          !sameOpenWebUiSession(auth!.token, _sessionLeft);
    }
    return _activeHasCleared &&
        _ref.read(activeLibreChatAccountProvider) != null;
  }

  Future<void> _signOut({required bool keepServerDetails}) async {
    final directProfiles = _ref.read(directConnectionProfilesProvider.notifier);
    final directMcpServers = _ref.read(directMcpServersProvider.notifier);
    final hermesConfig = _ref.read(hermesConfigProvider.notifier);
    final libreChatRegistry = _ref.read(libreChatRegistryProvider.notifier);
    final directRuns = _ref.read(directRunRegistryProvider);
    FullAppDataClearOutcome? outcome;

    void resumeGlobalAdmission() {
      directRuns.resumeAdmissionAfterAppDataClearAbort();
      PreferencesStore.resumeWritesAfterAppDataClear();
      SecureCredentialStorage.resumeDirectIdentityWritesAfterAppDataClear();
    }

    Future<void> prepareForClear() async {
      directRuns.blockAdmissionForAppDataClear();
      try {
        await Future.wait<void>([
          PreferencesStore.blockWritesForAppDataClear(),
          SecureCredentialStorage.blockDirectIdentityWritesForAppDataClear(),
          directProfiles.blockMutationsForAppDataClear(),
          directMcpServers.blockMutationsForAppDataClear(),
          hermesConfig.blockMutationsForAppDataClear(),
          // LibreChat's session stops before its storage goes, so it neither
          // keeps serving nor renews into what is being wiped.
          libreChatRegistry.blockForAppDataClear(),
        ]);
        // Armed before anything is wiped: a process death mid-clear must not
        // bring surviving Direct profiles back on restart. Failing to arm it
        // aborts the clear through the catch below.
        await armIncompleteAppDataClearMarker();
        _ref.invalidate(directProviderAdapterRegistryProvider);
        _ref.invalidate(directModelDiscoveryProvider);
        _ref.invalidate(directHttpClientPoolProvider);
        final directCleanup = directRuns.cancelAll();
        await Future.wait<void>([
          for (final cleanup in directCleanup)
            cleanup.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
        ]);
      } catch (_) {
        resumeGlobalAdmission();
        directProfiles.resumeMutationsAfterAppDataClearAbort();
        directMcpServers.resumeMutationsAfterAppDataClearAbort();
        hermesConfig.resumeMutationsAfterAppDataClearAbort();
        libreChatRegistry.resumeAfterAppDataClearAbort();
        rethrow;
      }
    }

    // Before any session ends or anything is wiped: push subscriptions are
    // removed from their servers while the sessions still work. Bounded;
    // never throws.
    final pushHook = _ref.read(pushSignOutHookProvider);
    if (pushHook.inUse) await pushHook.beforeFullSignOut();

    // Every saved account goes, not just the active one: end their sessions
    // on the server too, listed now while the registry still names them.
    final inactiveSessions = await _ref
        .read(authStateManagerProvider.notifier)
        .inactiveAccountSessions();
    // LibreChat's sessions live in the storage the clear empties; read them
    // first so their servers can be told too.
    final libreChatAccounts = await _ref
        .read(libreChatAccountsProvider)
        .sessionsForSignOut();

    // Forgets LibreChat's accounts, then lets new ones be added, and deletes
    // their databases. When that fails LibreChat stays stopped for this run,
    // and the next start forgets what is left before any of it signs in.
    Future<void> forgetLibreChatAccounts() async {
      try {
        await _ref
            .read(libreChatAccountsProvider)
            .forgetAfterSignOut(libreChatAccounts);
      } catch (error, stackTrace) {
        DebugLogger.error(
          'sign-out-librechat-cleanup-failed',
          scope: 'auth/sign-out',
          error: error,
          stackTrace: stackTrace,
        );
        await markLibreChatClearPending();
        return;
      }
      libreChatRegistry.finishAppDataClear();
    }

    // And their browser sign-ins' refresh tokens, active account's included,
    // revoked at the identity provider once the wipe has committed. No
    // renewal runs from this read until the wipe is done: one would rotate a
    // refresh token the read missed.
    final wipeDone = Completer<void>();
    final browserSessions = await _ref
        .read(authStateManagerProvider.notifier)
        .browserSignInSessionsForRevocation(holdRenewalsUntil: wipeDone.future);

    void letRenewalsRun() {
      if (!wipeDone.isCompleted) wipeDone.complete();
    }

    // Everything of the last accounts that a new sign-in could meet, at once:
    // none can be committed before this ends. It asks no server, and the
    // files, held since the clear began, are deleted behind it.
    Future<void>? filesGo;

    // What could not be cleared is tried once more, unless the servers stay.
    // Until that has settled nothing is written, and nothing begins anew.
    var triedAgain = keepServerDetails;
    var waitsForRetry = false;

    Future<void> beginAnew({required bool whole}) async {
      if (whole) {
        await disarmIncompleteAppDataClearMarker();
        directProfiles.finishAppDataClear();
        directMcpServers.finishAppDataClear();
        hermesConfig.finishAppDataClear();
      } else {
        // What could not be deleted of them must not come back.
        directMcpServers.revokeRuntimeAfterIncompleteAppDataClear();
        hermesConfig.revokeRuntimeAfterIncompleteAppDataClear();
        await directProfiles.revokeRuntimeAfterIncompleteAppDataClear();
      }
      PreferencesStore.resumeWritesAfterAppDataClear();
      SecureCredentialStorage.resumeDirectIdentityWritesAfterAppDataClear();
      // Their database first: what is read again below would open it.
      _ref.invalidate(appDatabaseProvider);
      _resetProvidersAfterFullAppDataClear(_ref);
    }

    Future<void> forgetEverythingHere({required bool whole}) async {
      _activeHasCleared = true;
      waitsForRetry = !whole && !triedAgain;
      triedAgain = true;
      directRuns.commitAppDataClear();
      // Whoever waits for the account's database would open it anew as soon
      // as its file is gone, and the account is named for longer than that.
      _ref
          .read(openWebUiAccountStorageIsolationProvider.notifier)
          .beginAccountSwitch();
      forgetWaitingMessages(_ref.container);
      // Signed out for good: every account's notifications go now, so a
      // purge that fails can't leave their previews on screen.
      notifyHostSignedOut(_ref, null);
      final auth = _ref.read(authStateManagerProvider.notifier);
      if (!waitsForRetry) letRenewalsRun();
      // The wipe took the sessions' tokens with it: tell the servers and
      // identity providers now, before a purge can fail.
      unawaited(auth.revokeSessions(inactiveSessions));
      unawaited(auth.revokeBrowserSignInSessions(browserSessions));
      final libreChatGoes = waitsForRetry ? null : forgetLibreChatAccounts();
      // Opened at once or not at all, the device's own chats have to be gone
      // before anything new begins here: should that fail, nothing does.
      Future<void> deviceChatsGo({required bool thenBegin}) async {
        await _ref.read(directLocalDatabasePurgeProvider)();
        if (thenBegin) await beginAnew(whole: whole);
      }

      final begunAnew = deviceChatsGo(thenBegin: !waitsForRetry);
      filesGo = Future.wait<void>([
        begunAnew,
        _purgeAccountDatabases(),
        ?libreChatGoes,
      ])..ignore();
      try {
        await begunAnew.timeout(_deviceChatsGoLimit);
      } catch (_) {
        // Told by [filesGo].
      }
    }

    try {
      outcome = await _ref
          .read(authStateManagerProvider.notifier)
          .logoutAndClearAppData(
            keepServerDetails: keepServerDetails,
            beforeClear: prepareForClear,
            afterClear: forgetEverythingHere,
          )
          .whenComplete(letRenewalsRun);
      if (filesGo case final going?) {
        await going;
        if (waitsForRetry) {
          // The second try gave way, or got no further.
          await forgetLibreChatAccounts();
          await beginAnew(whole: false);
        }
        return;
      }
      // Nothing was cleared.
      if (outcome == FullAppDataClearOutcome.ownershipYielded) {
        await disarmIncompleteAppDataClearMarker();
        resumeGlobalAdmission();
        directProfiles.resumeMutationsAfterAppDataClearAbort();
        directMcpServers.resumeMutationsAfterAppDataClearAbort();
        hermesConfig.resumeMutationsAfterAppDataClearAbort();
        libreChatRegistry.resumeAfterAppDataClearAbort();
        return;
      }
      directRuns.commitAppDataClear();
      forgetWaitingMessages(_ref.container);
      await Future.wait<void>([
        directProfiles.blockMutationsForAppDataClear(),
        directMcpServers.blockMutationsForAppDataClear(),
        hermesConfig.blockMutationsForAppDataClear(),
      ]);
      directMcpServers.revokeRuntimeAfterIncompleteAppDataClear();
      hermesConfig.revokeRuntimeAfterIncompleteAppDataClear();
      // LibreChat's accounts are its own to clear, whatever became of
      // the rest; it stays stopped if that fails too.
      await forgetLibreChatAccounts();
      // Awaited last: it persists the restart marker that keeps surviving
      // Direct profiles hidden, and must be durable before returning.
      await directProfiles.revokeRuntimeAfterIncompleteAppDataClear();
      notifyHostSignedOut(_ref, null);
    } finally {
      if (filesGo == null) {
        PreferencesStore.resumeWritesAfterAppDataClear();
        SecureCredentialStorage.resumeDirectIdentityWritesAfterAppDataClear();
        if (outcome == null) {
          resumeGlobalAdmission();
          directProfiles.resumeMutationsAfterAppDataClearAbort();
          directMcpServers.resumeMutationsAfterAppDataClearAbort();
          hermesConfig.resumeMutationsAfterAppDataClearAbort();
          libreChatRegistry.resumeAfterAppDataClearAbort();
        }
      }
    }
  }
}

extension on SignOutCoordinator {
  /// Deletes every account's database. Ending a session no longer deletes
  /// one, so this is what removes them: all of them, whether or not the
  /// account registry can still name them. If that keeps failing, the next
  /// start finishes the job before any database opens.
  Future<void> _purgeAccountDatabases() async {
    const attempts = 3;
    for (var attempt = 1; attempt <= attempts; attempt++) {
      try {
        await _ref.read(openWebUiDatabaseSweepProvider)();
        return;
      } catch (error, stackTrace) {
        DebugLogger.error(
          'sign-out-account-database-purge-failed',
          scope: 'auth/sign-out',
          error: error,
          stackTrace: stackTrace,
          data: {'attempt': attempt},
        );
        if (attempt < attempts) {
          await Future<void>.delayed(Duration(milliseconds: 50 * attempt));
        }
      }
    }
    try {
      // They stay closed in this run too: an account signed in to again here
      // has the same file, and would lose what it wrote at the next start.
      await _ref.read(databaseManagerProvider).namePendingWipe();
    } catch (error, stackTrace) {
      DebugLogger.error(
        'sign-out-pending-database-wipe-failed',
        scope: 'auth/sign-out',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}

/// A single, value-deduplicated auth dependency for model resolution. Watching
/// the three public derivations independently can restart an async provider
/// several times while one AuthState transition is being published.
final _modelAuthReadinessProvider = Provider<_ModelAuthReadiness>((ref) {
  return (
    authenticated: ref.watch(isAuthenticatedProvider2),
    loading: ref.watch(isAuthLoadingProvider2),
    status: ref.watch(authStatusProvider),
  );
});

bool _modelAuthRetainsOpenWebUiSession(_ModelAuthReadiness auth) =>
    auth.authenticated;

bool _modelAuthIsPending(_ModelAuthReadiness auth) =>
    auth.loading ||
    auth.status == AuthStatus.initial ||
    auth.status == AuthStatus.loading;
