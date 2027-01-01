part of 'hermes_providers.dart';

extension HermesConnectionSave on HermesConfigController {
  _HermesConnectionTarget _existing(String id) =>
      _HermesConnectionTarget.existing(id, active: _isActive(id));

  /// Connection [connectionId] as the changes under way leave it. One of them
  /// blanks the address for moments, which [savedConnectionConfig] can meet.
  Future<HermesConfig> settledConnectionConfig(String connectionId) async {
    while (true) {
      final changes = _mutationQueue;
      await changes;
      final saved = await savedConnectionConfig(connectionId);
      if (identical(changes, _mutationQueue)) return saved;
    }
  }

  /// The edit from [previous] to [next] has gone through. Copies' earlier
  /// messages saved under the old endpoint or principal can no longer be
  /// opened, so they go, and an open still in flight for them keeps nothing.
  Future<void> _forgetPrevious(
    Ref ref,
    HermesConnectionProfile? previous,
    HermesConnectionProfile next,
  ) async {
    if (previous == null) return;
    final identity = HermesConfigController.connectionIdentityFor(previous);
    if (identity == null ||
        identity == HermesConfigController.connectionIdentityFor(next)) {
      return;
    }
    try {
      await ref
          .read(hermesCopiedHistoryStoreProvider)
          .forgetConnection(identity);
    } catch (error) {
      DebugLogger.warning(
        'copied-history-cleanup-failed',
        scope: 'hermes/config',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  /// Deletes the credentials of [connectionId], which the user signs out of. The
  /// next one who signs in can be another person: its drafts have another owner
  /// from then on. The answer is the connection as it was.
  Future<HermesConnectionProfile?> _signOutOf(String connectionId) async {
    final signedIn = _profile(connectionId);
    if (signedIn == null) {
      await _persistDesktopCredentials(connectionId, null);
      return null;
    }
    // First, and taken back where the credentials can't be deleted. If the app
    // stops in between, the drafts go though the sign-in is still there.
    await _writeProfiles(
      _replacing(
        signedIn.copyWith(draftOwner: HermesConnectionStore.newDraftOwner()),
      ),
    );
    try {
      await _persistDesktopCredentials(connectionId, null);
    } catch (_) {
      await _writeProfiles(_replacing(signedIn));
      rethrow;
    }
    _retireDraftsOf(signedIn);
    return signedIn;
  }

  /// [previous], as it was saved before a change that has gone through, is no
  /// more. Whether its owner is nobody's any more: from now on it counts as
  /// gone, so before anything shows the connection as it is now.
  bool _retireDraftsOf(HermesConnectionProfile? previous) {
    final owner = previous == null
        ? null
        : HermesConnectionStore.draftOwner(previous);
    if (owner == null ||
        _profiles.any((it) => HermesConnectionStore.draftOwner(it) == owner)) {
      return false;
    }
    _retiredDraftOwners.add(owner);
    return true;
  }

  /// What is unsent for the owner of [previous] goes, unless a connection has it
  /// still. So do the names of its projects, where [previous] is gone or has another
  /// owner: signed out of, or on another server or profile.
  Future<void> _clearDraftsOf(HermesConnectionProfile? previous, Ref ref) async {
    if (previous != null) {
      final now = _profile(previous.id);
      if (now == null ||
          HermesConnectionStore.draftOwner(now) !=
              HermesConnectionStore.draftOwner(previous)) {
        await _forgetProjectsOf(previous.id);
      }
    }
    if (_retireDraftsOf(previous)) {
      await clearGoneHermesDrafts(ref, draftOwnerGone);
    }
  }

  /// Whether no saved connection has the drafts of [owner] any more. While one
  /// can't be read, that is known only of the owners that changes in this run
  /// have retired. One that a change under way began with isn't gone before the
  /// change has gone through ([_retireDraftsOf]): it can still be taken back.
  bool draftOwnerGone(String owner) =>
      _retiredDraftOwners.contains(owner) ||
      !_draftOwnersBefore.contains(owner) &&
          !(HermesConnectionStore.savedDraftOwners()?.contains(owner) ?? true);

  /// Runs [change], of the connections, in its turn.
  Future<void> _underWay(Future<void> Function() change) async {
    _draftOwnersBefore = {
      for (final profile in _profiles) ?HermesConnectionStore.draftOwner(profile),
    };
    try {
      await change();
    } finally {
      _draftOwnersBefore = const {};
    }
  }

  /// Whose the drafts of the saved connection [connectionIdentity] are.
  String draftOwnerOf(String connectionIdentity) {
    final saved = connectionForIdentity(connectionIdentity);
    return (saved == null ? null : HermesConnectionStore.draftOwner(saved)) ??
        connectionIdentity;
  }

  /// The connections with [profile] without its address, while its credentials
  /// change. Its drafts are still told by their owner.
  List<HermesConnectionProfile> _withoutAddress(
    HermesConnectionProfile profile,
  ) => _replacing(
    profile.copyWith(
      baseUrl: '',
      draftOwner: HermesConnectionStore.draftOwner(profile),
    ),
  );

  /// Runs [action] in turn with the changes of connections: one under way can
  /// still be taken back.
  Future<void> inTurn(Future<void> Function() action) =>
      _serializeMutation(action);

  /// Saves the draft [draftOver] makes over connection [connectionId] as it is
  /// saved when the queue reaches this save: none lands in between. What
  /// [draftOver] throws refuses the save.
  Future<String> saveConnectionOver(
    String connectionId,
    HermesConnectionDraft Function(HermesConfig saved) draftOver,
  ) async {
    await _serializeMutation(() async {
      final draft = draftOver(await savedConnectionConfig(connectionId));
      final config = draft.config;
      final url = config.baseUrl.trim();
      final origin = HermesConfigController.connectionOrigin(url);
      if (origin == null || url.length > kMaxHermesBaseUrlCharacters) {
        throw ArgumentError.value(url, 'baseUrl', 'Use a valid http(s) URL');
      }
      await _commitConnection(
        _existing(connectionId),
        trimmedUrl: url,
        nextOrigin: origin,
        name: config.name,
        nameSource: draft.nameSource,
        mode: config.mode,
        desktopAuthKind: config.desktopAuthKind,
        desktopProfile: config.desktopProfile,
        allowSelfSignedCertificates: config.allowSelfSignedCertificates,
        tailscaleRouting: config.tailscaleRouting,
        plainHttpConsentOrigin: config.plainHttpConsentOrigin,
        apiKeyChanged: draft.apiKeyChanged,
        apiKey: config.apiKey,
        sessionKeyChanged: draft.sessionKeyChanged,
        sessionKey: config.sessionKey,
        desktopCredentialsChanged: draft.desktopCredentialsChanged,
        desktopCredentials: config.desktopCredentials,
      );
    });
    return connectionId;
  }
}

extension on HermesConfigController {
  /// The answers end here at once; their server may never say so.
  Future<void> _stopRunsForAppDataClear() => _cancelActiveRuns().timeout(
    const Duration(seconds: 5),
    onTimeout: () {},
  );

  /// What stops the answers left at saved connection [id], for the end of a change that
  /// takes its address or sign-in away ([leftHermesAnswersAt]). [config] is the
  /// connection as it is, where that is at hand.
  ///
  /// Null while all app data is cleared, also for a change that was still to run.
  Future<void Function()?> _leftAt(
    Ref ref,
    String id, [
    HermesConfig? config,
  ]) async => _mutationsBlocked
      ? null
      : leftHermesAnswersAt(
          ref.container,
          id,
          () async => config ?? await savedConnectionConfig(id),
          over: _leftStops,
        );

  Future<List<void Function()>> _leftAtAll(Ref ref) async => [
    for (final profile in _profiles) ?await _leftAt(ref, profile.id),
  ];
}

HermesConnectionProfile? _mostRecentlyUsed(
  Iterable<HermesConnectionProfile> profiles,
) {
  HermesConnectionProfile? best;
  for (final profile in profiles) {
    final used = profile.lastUsedAt;
    final bestUsed = best?.lastUsedAt;
    if (best == null ||
        (used != null && (bestUsed == null || used.isAfter(bestUsed)))) {
      best = profile;
    }
  }
  return best;
}
