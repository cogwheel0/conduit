part of 'auth_state_manager.dart';

/// What a save of the profile wrote, in the sign-in it was made in, until the server
/// was asked for the user once more.
typedef _SavedProfile = ({
  Object signIn,
  String userId,
  String name,
  String? photo,
});

final _savedProfiles = Expando<_SavedProfile>('openwebui-saved-profile');

/// What a save of the profile changes of the signed-in user. It is newer than every
/// copy of the user read or asked for before it, and nobody else's: those are shown,
/// and cached, with what was saved.
extension OpenWebUiSavedProfile on AuthStateManager {
  /// The sign-in in use, which a save names as it begins. Some servers give the same
  /// person the same token once more, so that alone doesn't tell.
  Object get signInNow => (openWebUiSessionKey(_current.token), _signInsCommitted);

  _SavedProfile? get _saved => _savedProfiles[this];

  /// User [userId] has [name] and [photo] now, saved in [signIn]: shown at once, and
  /// cached. Nothing when that is no longer in use.
  Future<void> profileSaved(
    String userId, {
    required Object signIn,
    required String name,
    required String? photo,
  }) async {
    final current = _current;
    if (signIn != signInNow || !current.hasValidToken) return;
    _savedProfiles[this] = (
      signIn: signIn,
      userId: userId,
      name: name,
      photo: photo,
    );
    final user = current.user;
    // A refresh may be running: it shows the user it ends with in the same way.
    if (user == null || user.id != userId) return;
    final saved = current.copyWith(user: _withSaved(user));
    _set(saved, cache: saved.isAuthenticated);
    await _persistUserWithAvatar(
      saved,
      _ref.read(optimizedStorageServiceProvider),
      attemptRevision: _authAttemptRevision,
      safetyEpoch: _sessionSafetyEpoch,
    );
  }

  User _withSaved(User user) => switch (_saved) {
    final saved? when saved.signIn == signInNow && saved.userId == user.id =>
      user.copyWith(name: saved.name, profileImage: saved.photo),
    _ => user,
  };

  /// [user] as the server answered, which had been asked when [asked] was the last
  /// save ([_saved]). Asked since, the answer has that save and whatever came later.
  User _answered(User user, _SavedProfile? asked) {
    if (!identical(asked, _saved)) return _withSaved(user);
    _savedProfiles[this] = null;
    return user;
  }

  Future<User?> _readCachedUserWithAvatar(
    OptimizedStorageService storage,
  ) async {
    final user = await storage.getLocalUserWithAvatar();
    return user == null ? null : _withSaved(user);
  }
}
