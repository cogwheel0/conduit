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

/// What the device keeps of the person signed in, besides the sign-in itself.
extension _UserCacheClear on OptimizedStorageService {
  /// Each step is tried, whatever became of the one before, and the first failure
  /// is thrown after the last.
  Future<void> _clearUserScopedCacheEntries() async {
    // Capture the logical owner before any database resolution or query can
    // suspend. A concurrent server switch must not make cleanup that started
    // for A remove B's per-server transport preferences after the Drift work
    // settles.
    final initiatingServerId = _rawStoredActiveServerId();
    Object? firstError;
    StackTrace? firstStackTrace;
    Future<void> attempt(Future<void> Function() step) async {
      try {
        await step();
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }

    // Active store: the per-server Drift app cache.
    await attempt(
      () => _withDatabase<void>(
        (database) => database.appCacheDao.deleteKeys(<String>[
          OptimizedStorageService._localUserKey,
          OptimizedStorageService._localUserAvatarKey,
          OptimizedStorageService._localBackendConfigKey,
          OptimizedStorageService._localToolsKey,
          OptimizedStorageService._localDefaultModelKey,
          OptimizedStorageService._localModelsKey,
        ]),
      ),
    );
    // Transport options moved to shared_preferences (PR-1).
    if (initiatingServerId != null && initiatingServerId.isNotEmpty) {
      await attempt(
        () => PreferencesStore.putChecked(
          OptimizedStorageService._transportOptionsKey(initiatingServerId),
          null,
        ),
      );
    }
    // Legacy Hive caches-box cleanup for installs that predate the Drift cache.
    await attempt(() async {
      final boxes = await _resolveBoxes();
      await Future.wait([
        boxes.caches.delete(OptimizedStorageService._localUserKey),
        boxes.caches.delete(OptimizedStorageService._localUserAvatarKey),
        boxes.caches.delete(OptimizedStorageService._localBackendConfigKey),
        boxes.caches.delete(OptimizedStorageService._localTransportOptionsKey),
        boxes.caches.delete(OptimizedStorageService._localToolsKey),
        boxes.caches.delete(OptimizedStorageService._localDefaultModelKey),
        boxes.caches.delete(OptimizedStorageService._localModelsKey),
        boxes.caches.delete(OptimizedStorageService._localConversationsKey),
        boxes.caches.delete(OptimizedStorageService._localFoldersKey),
      ]);
    });
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStackTrace!);
    }
  }
}
