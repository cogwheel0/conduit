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

  /// Runs [action] with the identities of all saved connections, unless they
  /// can't all be told. In turn with the changes of connections: one under way
  /// can still be taken back.
  Future<void> withSavedIdentities(
    Future<void> Function(Set<String> saved) action,
  ) => _serializeMutation(() async {
    final saved = HermesConnectionStore.savedIdentities();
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
