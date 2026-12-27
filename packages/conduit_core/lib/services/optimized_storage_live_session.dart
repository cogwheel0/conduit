part of 'optimized_storage_service.dart';

/// Whose the session in the live slot can be.
extension _LiveSession on OptimizedStorageService {
  String _sessionDigest(String token) =>
      sha256.convert(utf8.encode(token)).toString();

  String? _liveOwnerOf(String token) =>
      _liveSessionOwner?.session == _sessionDigest(token)
      ? _liveSessionOwner?.account
      : null;

  bool _tokenOwnerConflicts(
    String token,
    String? active,
    List<ServerConfig> configs,
  ) {
    const markers = PreferencesOpenWebUiAccountOwnerMarkerStore();
    bool matches(String id) => openWebUiAccountOwnerMarkerMatchesToken(
      marker: markers.read(id),
      token: token,
    );
    final foreign = configs.where((config) => config.id != active);
    return foreign.any((config) => config.isActive) ||
        (active != null &&
            !matches(active) &&
            foreign.any((config) => matches(config.id)));
  }
}
