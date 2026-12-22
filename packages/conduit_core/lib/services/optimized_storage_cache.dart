part of 'optimized_storage_service.dart';

/// What storage keeps in memory of the Open WebUI registry it last read or
/// wrote, so most reads do not reach the secure store.
extension _RegistryCache on OptimizedStorageService {
  void _cacheRegistry(OpenWebUiRegistry registry) {
    final configs = registry.projectAll(
      selectedEndpoints: _endpointSelection(),
    );
    _cacheManager.write('server_config_count', configs.length);
    _cacheManager.write(
      OptimizedStorageService._registryCacheKey,
      registry,
      ttl: _serverConfigsTtl,
    );
    _cacheManager.write(
      OptimizedStorageService._serverConfigsCacheKey,
      List<ServerConfig>.unmodifiable(configs),
      ttl: _serverConfigsTtl,
    );
  }

  void _cacheActiveServerId(String? serverId) {
    _cacheManager.write(
      OptimizedStorageService._activeServerIdKey,
      serverId,
      ttl: _serverIdTtl,
    );
  }
}

/// Reading the Open WebUI list again from the secure store.
extension OptimizedStorageRereads on OptimizedStorageService {
  /// Forgets the registry and server configs held in memory, so the next
  /// read of them reaches the secure store: a list found empty is read
  /// again there, not answered from what that read cached (#1864). Writes
  /// build on the store then, as they do at launch.
  Future<void> forgetCachedServerConfigs() =>
      _serverConfigsLock.synchronized(() {
        _cacheManager
          ..invalidate(OptimizedStorageService._registryCacheKey)
          ..invalidate(OptimizedStorageService._serverConfigsCacheKey);
      });
}
