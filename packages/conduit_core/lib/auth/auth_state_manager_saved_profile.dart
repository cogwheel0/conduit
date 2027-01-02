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

/// The last save there was when the server was asked for a user.
final _askedAfter = Expando<_SavedProfile>('openwebui-user-asked-after');

/// What a save of the profile changes of the signed-in user. It is newer than every
/// copy of the user read or asked for before it, and nobody else's: those are shown,
/// and cached, with what was saved.
extension OpenWebUiSavedProfile on AuthStateManager {
  /// The sign-in in use, which a save names as it begins: the session, which a renewal
  /// keeps. A token that names none tells too little, as some servers give the same
  /// person the same one once more.
  Object get signInNow {
    final session = openWebUiSessionKey(_current.token);
    return session != null && session != _current.token
        ? session
        : (session, _signInsCommitted);
  }

  _SavedProfile? get _saved => _savedProfiles[this];

  /// The user as [api]'s server has it, for [_answered].
  Future<User> _askUser(
    ApiService api, {
    ApiAuthSnapshot? authSnapshot,
    String? candidateAuthToken,
  }) async {
    final saved = _saved;
    final user = await api.getCurrentUser(
      suppressAuthFailureNotification: true,
      authSnapshot: authSnapshot,
      candidateAuthToken: candidateAuthToken,
    );
    _askedAfter[user] = saved;
    return user;
  }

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

  /// [user] as the server answered [_askUser]. Asked after the last save, the answer has
  /// that and whatever came later.
  User _answered(User user) {
    if (!identical(_askedAfter[user], _saved)) return _withSaved(user);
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
