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

  /// Moves what is unsent in the chats of [previous] to [next], the same
  /// connection with another API key, gateway token, sign-in or access headers.
  /// Nobody can tell whose key it is, but it is the same connection in the same
  /// app, and nobody signed out of it ([_signOutOf]).
  Future<void> _keepUnsent(
    HermesCopiedHistoryStore Function() store,
    HermesConnectionProfile? previous,
    HermesConnectionProfile next,
  ) async {
    if (previous == null) return;
    final from = HermesConnectionStore.draftIdentity(previous);
    final to = HermesConnectionStore.draftIdentity(next);
    if (from == null || to == null || from == to) return;
    try {
      await store().renewConnection(from, to);
    } catch (error) {
      DebugLogger.warning(
        'unsent-not-kept',
        scope: 'hermes/config',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  /// The edit from [previous] to [next] has gone through. Copies' earlier
  /// messages saved under the old endpoint or principal can no longer be
  /// opened, so they go, and an open still in flight for them keeps nothing.
  Future<void> _forgetPrevious(
    HermesCopiedHistoryStore Function() store,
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
      await store().forgetConnection(
        identity,
        unsent: HermesConnectionStore.draftIdentity(previous),
      );
    } catch (error) {
      DebugLogger.warning(
        'copied-history-cleanup-failed',
        scope: 'hermes/config',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  /// Deletes the credentials of [connectionId], which the user signs out of: the
  /// next one who signs in can be another person, so its drafts are of another
  /// identity from now on ([HermesConnectionStore.draftIdentity]). What its
  /// message boxes hold goes at once, before one can be stored under the new
  /// identity. The answer deletes what is stored, on the device and in the open
  /// account; an account that isn't open is cleared as it opens
  /// (`hermesGoneDraftsProvider`).
  Future<Future<void> Function()> _signOutOf(
    String connectionId,
    Ref ref,
  ) async {
    final signedIn = _profile(connectionId);
    if (signedIn == null) {
      await _persistDesktopCredentials(connectionId, null);
      return () async {};
    }
    // First, as either may fail: then nothing is lost.
    await _writeProfiles(
      _replacing(signedIn.copyWith(signOuts: signedIn.signOuts + 1)),
    );
    try {
      await _persistDesktopCredentials(connectionId, null);
    } catch (_) {
      await _writeProfiles(_replacing(signedIn));
      rethrow;
    }
    final identity = HermesConnectionStore.draftIdentity(signedIn);
    if (identity == null) return () async {};
    ref.read(draftBoxesProvider).forgetHermes(connectionId, identity);
    return () async {
      try {
        await ref.read(hermesCopiedHistoryStoreProvider).forgetUnsent(identity);
      } catch (error) {
        DebugLogger.warning(
          'unsent-not-cleared',
          scope: 'hermes/config',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
    };
  }

  /// Whose the drafts of the saved connection [connectionIdentity] are
  /// ([HermesConnectionStore.draftIdentity]).
  String draftIdentityOf(String connectionIdentity) {
    final saved = connectionForIdentity(connectionIdentity);
    return (saved == null ? null : HermesConnectionStore.draftIdentity(saved)) ??
        connectionIdentity;
  }

  /// Runs [action] with the draft identities of all saved connections, unless they
  /// can't all be told. In turn with the changes of connections: one under way
  /// can still be taken back.
  Future<void> withSavedDraftIdentities(
    Future<void> Function(Set<String> saved) action,
  ) => _serializeMutation(() async {
    final saved = HermesConnectionStore.savedDraftIdentities();
    if (saved != null) await action(saved);
  });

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
}
