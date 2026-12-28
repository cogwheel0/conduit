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

enum SignOutRequestResult { completed, conflictingRequestIgnored }

/// Coordinates a user-requested full local-data sign-out across auth and
/// backend providers. Connection mutation barriers are installed only after
/// auth ownership is confirmed, then held until the wipe commits or aborts.
final class SignOutCoordinator {
  SignOutCoordinator(this._ref);

  final Ref _ref;
  Future<SignOutRequestResult>? _activeSignOut;
  bool? _activeKeepServerDetails;

  Future<SignOutRequestResult> signOut({required bool keepServerDetails}) {
    final active = _activeSignOut;
    if (active != null) {
      if (_activeKeepServerDetails == keepServerDetails) return active;
      return Future<SignOutRequestResult>.value(
        SignOutRequestResult.conflictingRequestIgnored,
      );
    }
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
          }
        });
    _activeKeepServerDetails = keepServerDetails;
    _activeSignOut = operation;
    return operation;
  }

  Future<void> _signOut({required bool keepServerDetails}) async {
    final directProfiles = _ref.read(directConnectionProfilesProvider.notifier);
    final directMcpServers = _ref.read(directMcpServersProvider.notifier);
    final hermesConfig = _ref.read(hermesConfigProvider.notifier);
    final libreChatRegistry = _ref.read(libreChatRegistryProvider.notifier);
    final directRuns = _ref.read(directRunRegistryProvider);
    FullAppDataClearOutcome? outcome;
    var directLocalPurgeCompleted = false;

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

    // Deletes LibreChat's databases and forgets its accounts, then lets new
    // ones be added. When that fails LibreChat stays stopped for this run,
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

    try {
      outcome = await _ref
          .read(authStateManagerProvider.notifier)
          .logoutAndClearAppData(
            keepServerDetails: keepServerDetails,
            beforeClear: prepareForClear,
          )
          .whenComplete(wipeDone.complete);
      switch (outcome) {
        case FullAppDataClearOutcome.cleared ||
            FullAppDataClearOutcome.localDataClearedSessionCleanupIncomplete:
          directRuns.commitAppDataClear();
          forgetWaitingMessages(_ref.container);
          // Signed out for good: every account's notifications go now, so a
          // purge below that fails can't leave their previews on screen.
          notifyHostSignedOut(_ref, null);
          // The wipe took the sessions' tokens with it: tell the servers and
          // identity providers now, before a purge below can fail.
          unawaited(
            _ref
                .read(authStateManagerProvider.notifier)
                .revokeSessions(inactiveSessions),
          );
          unawaited(
            _ref
                .read(authStateManagerProvider.notifier)
                .revokeBrowserSignInSessions(browserSessions),
          );
          // The auth transaction has committed and did not yield to a newer
          // session. Only now is it safe to destructively remove the
          // app-global direct-local database; beforeClear is a reversible
          // admission barrier and may still lose auth ownership.
          await _ref.read(directLocalDatabasePurgeProvider)();
          directLocalPurgeCompleted = true;
          await _purgeAccountDatabases();
          await forgetLibreChatAccounts();
          await disarmIncompleteAppDataClearMarker();
          directProfiles.finishAppDataClear();
          directMcpServers.finishAppDataClear();
          hermesConfig.finishAppDataClear();
          _resetProvidersAfterFullAppDataClear(_ref);
        case FullAppDataClearOutcome.incomplete:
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
        case FullAppDataClearOutcome.ownershipYielded ||
            FullAppDataClearOutcome.clearedThenOwnershipYielded:
          if (outcome == FullAppDataClearOutcome.clearedThenOwnershipYielded) {
            forgetWaitingMessages(_ref.container);
          }
          await disarmIncompleteAppDataClearMarker();
          resumeGlobalAdmission();
          directProfiles.resumeMutationsAfterAppDataClearAbort();
          directMcpServers.resumeMutationsAfterAppDataClearAbort();
          hermesConfig.resumeMutationsAfterAppDataClearAbort();
          libreChatRegistry.resumeAfterAppDataClearAbort();
      }
    } finally {
      final committedClearStillNeedsDirectPurge =
          (outcome == FullAppDataClearOutcome.cleared ||
              outcome ==
                  FullAppDataClearOutcome
                      .localDataClearedSessionCleanupIncomplete) &&
          !directLocalPurgeCompleted;
      if (!committedClearStillNeedsDirectPurge) {
        PreferencesStore.resumeWritesAfterAppDataClear();
        SecureCredentialStorage.resumeDirectIdentityWritesAfterAppDataClear();
      }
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
    // Name the files left, so the next start deletes those and not an account
    // signed in to after this.
    Set<String>? leftover;
    try {
      leftover = await _ref.read(openWebUiDatabaseFilesProvider)();
    } catch (_) {}
    try {
      // Kept closed in this run too: an account signed in to again here has
      // the same file, and would lose what it wrote at the next start.
      await _ref.read(databaseManagerProvider).recordPendingWipe(leftover);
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
