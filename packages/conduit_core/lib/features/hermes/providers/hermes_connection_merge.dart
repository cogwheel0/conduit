part of 'hermes_providers.dart';

extension HermesConnectionMerge on HermesConfigController {
  /// Saves what [merge] makes of connection [connectionId] as it is saved when
  /// the queue reaches this save: one queued before it is in what [merge] is
  /// given, and none lands in between. What [merge] throws refuses the save.
  Future<String> saveConnectionMerged(
    String connectionId,
    HermesConnectionDraft Function(HermesConfig saved) merge,
  ) async {
    await _serializeMutation(() async {
      final draft = merge(await savedConnectionConfig(connectionId));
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
