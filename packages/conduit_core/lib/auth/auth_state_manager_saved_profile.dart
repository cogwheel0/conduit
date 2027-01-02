part of 'auth_state_manager.dart';

/// What a save of the profile changes of the signed-in user.
extension OpenWebUiSavedProfile on AuthStateManager {
  /// User [userId] has [name] and [photo] now: shown at once, and cached. A [refresh]
  /// shows the user as cached until the server has answered, which would be the one
  /// from before the save.
  Future<void> profileSaved(
    String userId, {
    required String name,
    required String? photo,
  }) async {
    final current = _current;
    final user = current.user;
    if (user == null || user.id != userId || !current.isAuthenticated) return;
    final saved = current.copyWith(
      user: user.copyWith(name: name, profileImage: photo),
    );
    _set(saved, cache: true);
    await _persistUserWithAvatar(
      saved,
      _ref.read(optimizedStorageServiceProvider),
      attemptRevision: _authAttemptRevision,
      safetyEpoch: _sessionSafetyEpoch,
    );
  }
}
