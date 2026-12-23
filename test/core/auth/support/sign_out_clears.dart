import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:mocktail/mocktail.dart';

/// A mocked storage's clears, as a sign-out and its crash recovery ask them.
mixin SignOutClears on Mock implements OptimizedStorageService {
  /// The sign-out's clear, as storage's live path makes it: the marker set,
  /// the account in use cleared unless a newer session owns it (through
  /// [clearActiveAccountAuthDataIf], which each test stubs), and the marker
  /// cleared unless that threw.
  @override
  Future<SignOutSessionResult> signOutSession({
    required String? accountId,
    required String? token,
    required bool Function() newerSessionCommitted,
    required Future<bool> Function(Set<String>? accounts) markIncomplete,
    required Future<bool> Function() retireMarker,
    bool Function()? markerFound,
    Set<String>? Function()? unfinishedAccounts,
    String? serverId,
    Future<bool>? webViewPurge,
    bool byIdIfNotFound = true,
  }) async {
    await markIncomplete(null);
    try {
      final cleared = await clearActiveAccountAuthDataIf(
        canClear: () => !newerSessionCommitted(),
      );
      await retireMarker();
      return (inUse: cleared, token: token, error: null, othersWiped: const <Never>[]);
    } catch (error) {
      return (inUse: true, token: token, error: error, othersWiped: const <Never>[]);
    }
  }

  /// The crash recovery's clear, as storage makes it: every saved sign-in
  /// cleared ([clearAuthData], which each test stubs) while [canClear] says
  /// the marker is still set.
  @override
  Future<bool> clearAuthDataIf({
    required bool Function() canClear,
    Set<String>? Function()? only,
  }) {
    if (!canClear()) return Future.value(false);
    return clearAuthData().then((_) => true);
  }
}
