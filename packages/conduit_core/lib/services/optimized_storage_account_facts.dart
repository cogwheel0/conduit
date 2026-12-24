part of 'optimized_storage_service.dart';

/// Facts storage keeps about an Open WebUI account in its registry, beside
/// its servers: which user it proved to be, and whether its last sign-in was
/// a pasted token the core cleared after the server refused it (the sign-in
/// page's notice on Open WebUI 0.14.2 and later). Neither is an ownership
/// change, and neither holds a credential.
extension _AccountFacts on OptimizedStorageService {
  /// [accountId] proved to be [userId]'s. A kept session shown again proves
  /// it too, so this says nothing about how the account last signed in.
  Future<void> _bindAccountUser(String accountId, String userId) {
    final normalized = userId.trim();
    if (normalized.isEmpty) return Future<void>.value();
    return _updateAccount(
      accountId,
      (account) => account.userId == normalized
          ? null
          : account.copyWith(userId: normalized),
    );
  }

  /// A session the server just accepted was stored for [accountId], so its
  /// last sign-in is that one. The session stands even when this fails.
  Future<void> _forgetClearedPastedTokenUnlocked(String accountId) async {
    try {
      await _updateAccountUnlocked(
        accountId,
        (account) => account.lastSignedInWithPastedToken
            ? account.copyWith(lastSignedInWithPastedToken: false)
            : null,
      );
    } catch (error) {
      DebugLogger.warning(
        'pasted-token-fact-kept',
        scope: 'storage/optimized',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  Future<void> _notePastedTokenSignInCleared(String accountId) =>
      _updateAccount(
        accountId,
        (account) => account.lastSignedInWithPastedToken
            ? null
            : account.copyWith(lastSignedInWithPastedToken: true),
      );

  Future<bool> _lastSignedInWithPastedToken(String accountId) async {
    final registry = await getOpenWebUiRegistryStrict();
    return registry.account(accountId)?.lastSignedInWithPastedToken ?? false;
  }

  /// Writes [change] of [accountId]'s stored account, unless it gives null.
  /// Its read can run the migration too.
  Future<void> _updateAccount(
    String accountId,
    OpenWebUiAccount? Function(OpenWebUiAccount account) change,
  ) => _synchronizedServerConfigsRead(
    () => _updateAccountUnlocked(accountId, change),
  );

  Future<void> _updateAccountUnlocked(
    String accountId,
    OpenWebUiAccount? Function(OpenWebUiAccount account) change,
  ) async {
    final registry = await _registryForWriteUnlocked();
    final account = registry.account(accountId);
    final changed = account == null ? null : change(account);
    if (changed == null) return;
    await _saveRegistryUnlocked(
      registry.withAccount(changed),
      authorizeReads: !_serverConfigsReadSuppressed,
      ownershipChanged: false,
    );
  }
}
