part of 'app_providers.dart';

// Reviewer mode provider (persisted)
@Riverpod(keepAlive: true)
class ReviewerMode extends _$ReviewerMode {
  // Notifier instances survive invalidation, so build() can run more than once.
  late OptimizedStorageService _storage;
  int _loadGeneration = 0;

  @override
  bool build() {
    final storage = ref.watch(optimizedStorageServiceProvider);
    _storage = storage;
    final generation = ++_loadGeneration;
    Future.microtask(() => _load(storage, generation));
    return false;
  }

  Future<void> _load(OptimizedStorageService storage, int generation) async {
    final enabled = await storage.getReviewerMode();
    if (!ref.mounted || generation != _loadGeneration) {
      return;
    }
    state = enabled;
  }

  Future<void> setEnabled(bool enabled) async {
    _loadGeneration++;
    final ends = state && !enabled;
    state = enabled;
    // Its chats are nowhere else, and nobody's.
    if (ends) ref.read(activeConversationProvider.notifier).clear();
    await _storage.setReviewerMode(enabled);
  }

  Future<void> toggle() => setEnabled(!state);
}

/// Whether the demo is on, by [read] or a `watch`. Not where nothing is stored that
/// could say so.
bool demoIsOn(Object? Function(ProviderListenable<Object?> provider) read) {
  try {
    return read(reviewerModeProvider) == true;
  } catch (_) {
    return false;
  }
}

// User Settings providers
@Riverpod(keepAlive: true)
Future<UserSettings> userSettings(Ref ref) async {
  final api = ref.watch(apiServiceProvider);
  if (api == null) {
    // Return default settings if no API
    return const UserSettings();
  }

  try {
    final settingsData = await api.getUserSettings();
    return UserSettings.fromJson(settingsData);
  } catch (e) {
    DebugLogger.error('user-settings-failed', scope: 'settings', error: e);
    // Return default settings on error
    return const UserSettings();
  }
}

final rawUserSettingsProvider = FutureProvider<Map<String, dynamic>>((
  ref,
) async {
  final api = ref.watch(apiServiceProvider);
  if (api == null) {
    return const <String, dynamic>{};
  }

  try {
    return await api.getUserSettings();
  } catch (e) {
    // Kept as a failure, which Riverpod reads again, not as an account that
    // has set nothing.
    DebugLogger.error('raw-user-settings-failed', scope: 'settings', error: e);
    rethrow;
  }
});

/// Whose settings: an account keeps its server's id when another person has it.
typedef _SettingsOwner = ({String? server, int holder});

@Riverpod(keepAlive: true)
class PersonalizationSettings extends _$PersonalizationSettings {
  int _pinnedModelsWriteGeneration = 0;
  _SettingsOwner? _settingsOwner;
  ServerUserSettings? _settingsSnapshot;
  // Server is mirrored into local notification prefs once per server (on first
  // load / server switch). Re-applying on every settings reload could clobber a
  // just-made local toggle whose write-through hasn't reached the server yet.
  _SettingsOwner? _notificationPrefsAppliedFor;

  /// A read or a write that was asked for by another than this lands nowhere.
  _SettingsOwner _ownerNow() => (
    server: ref.read(apiServiceProvider)?.serverConfig.id,
    holder: ref.read(activeAccountHolderProvider),
  );

  @override
  FutureOr<ServerUserSettings> build() {
    ref.watch(activeAccountHolderProvider);
    ref.watch(activeServerProvider.select((s) => s.asData?.value?.id));
    final apiAlive = ref.watch(apiServiceProvider.select((a) => a != null));
    if (!apiAlive) {
      // A first toggle can run immediately. A deferred local snapshot would
      // then overwrite its result before the next toggle.
      return _localPinnedModelSettings();
    }
    _followMemoryDefault();
    return _loadSettings();
  }

  /// An account with no Memory setting shows the server's default as sends
  /// read it, also once a later config read, or a new client for the same
  /// server, changes it.
  void _followMemoryDefault() {
    StreamSubscription<void>? changes;
    ref.onDispose(() => changes?.cancel());
    ref.listen<ApiService?>(apiServiceProvider, (previous, api) {
      unawaited(changes?.cancel());
      changes = null;
      if (api == null) return;
      void follow() {
        final now = _ownerNow();
        if (state case AsyncData(:final value)
            when now == _settingsOwner && now.server == api.serverConfig.id) {
          final followed = _withMemoryDefault(value);
          if (followed.memoryEnabled == value.memoryEnabled) return;
          _settingsSnapshot = followed;
          state = AsyncData(followed);
        }
      }

      changes = api.memoryDefaultChanges.listen((_) => follow());
      // The first call comes during build, which loads the settings itself.
      if (previous != null) follow();
    }, fireImmediately: true);
  }

  /// [settings] with an unset Memory resolved as sends through the client in
  /// use resolve it: a read may have gone through one since replaced.
  ServerUserSettings _withMemoryDefault(ServerUserSettings settings) {
    final api = ref.read(apiServiceProvider);
    if (settings.memorySetting != null || api == null) return settings;
    return settings.copyWith(memoryEnabled: api.serverMemoryDefault);
  }

  /// Shows the settings a write returned, for [owner] still in charge.
  ServerUserSettings _commitWrite(
    _SettingsOwner owner,
    ServerUserSettings written,
  ) {
    final shown = _withMemoryDefault(written);
    _settingsOwner = owner;
    _settingsSnapshot = shown;
    state = AsyncData(shown);
    ref.invalidate(rawUserSettingsProvider);
    ref.invalidate(userSettingsProvider);
    return shown;
  }

  Future<void> refresh() async {
    state = const AsyncLoading();
    state = await AsyncValue.guard(_loadSettings);
  }

  Future<ServerUserSettings> setSystemPrompt(String? systemPrompt) async {
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      throw StateError('No API service available');
    }

    final owner = _ownerNow();
    // Saved but not read back: the rest stays as shown until a read.
    final updated =
        await api.updateUserSystemPrompt(systemPrompt) ??
        (_currentSettingsOf(owner) ?? const ServerUserSettings()).copyWith(
          systemPrompt: normalizeServerSettingText(systemPrompt),
        );
    if (!ref.mounted) {
      return updated;
    }
    if (!_isCurrent(owner)) {
      return _currentSettingsOrDefault();
    }
    return _commitWrite(owner, updated);
  }

  Future<ServerUserSettings> setMemoryEnabled(bool enabled) async {
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      throw StateError('No API service available');
    }

    final owner = _ownerNow();
    // Saved but not read back: the rest stays as shown until a read.
    final updated =
        await api.updateUserMemoryEnabled(enabled) ??
        (_currentSettingsOf(owner) ?? const ServerUserSettings()).copyWith(
          memoryEnabled: enabled,
          memorySetting: enabled,
        );
    if (!ref.mounted) {
      return updated;
    }
    if (!_isCurrent(owner)) {
      return _currentSettingsOrDefault();
    }
    return _commitWrite(owner, updated);
  }

  Future<ServerUserSettings> setReasoningEffort(String? effort) async {
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      throw StateError('No API service available');
    }

    final owner = _ownerNow();
    // Saved but not read back: the rest stays as shown until a read.
    final updated =
        await api.updateUserReasoningEffort(effort) ??
        (_currentSettingsOf(owner) ?? const ServerUserSettings()).copyWith(
          reasoningEffort: normalizeServerSettingText(effort),
        );
    if (!ref.mounted) return updated;
    if (!_isCurrent(owner)) {
      return _currentSettingsOrDefault();
    }
    return _commitWrite(owner, updated);
  }

  Future<ServerUserSettings> setPinnedModels(List<String> modelIds) async {
    final sanitized = SettingsService.sanitizePinnedModels(modelIds);
    final api = ref.read(apiServiceProvider);
    final owner = _ownerNow();
    final current = _currentSettingsOf(owner) ?? const ServerUserSettings();
    final optimistic = current.copyWith(pinnedModelIds: sanitized);
    final writeGeneration = ++_pinnedModelsWriteGeneration;

    _settingsOwner = owner;
    _settingsSnapshot = optimistic;
    state = AsyncData(optimistic);
    await ref.read(appSettingsProvider.notifier).setPinnedModels(sanitized);

    if (api == null) {
      return optimistic;
    }

    try {
      // Saved but not read back: the pins over what is shown now, which may
      // have changed while the write was out.
      final updated =
          await api.updateUserPinnedModels(sanitized) ??
          (_currentSettingsOf(owner) ?? optimistic).copyWith(
            pinnedModelIds: sanitized,
          );
      if (!ref.mounted) {
        return updated;
      }
      if (!_isCurrent(owner)) {
        return _currentSettingsOrDefault();
      }
      if (writeGeneration != _pinnedModelsWriteGeneration) {
        return state.asData?.value ?? updated;
      }

      _cachePinnedModelsLocally(updated.pinnedModelIds, owner: owner);
      return _commitWrite(owner, updated);
    } catch (error, stackTrace) {
      if (!_isCurrent(owner)) {
        return _currentSettingsOrDefault();
      }
      if (writeGeneration != _pinnedModelsWriteGeneration) {
        return state.asData?.value ?? optimistic;
      }
      DebugLogger.error(
        'server-pinned-models-update-failed',
        scope: 'settings',
        error: error,
        stackTrace: stackTrace,
      );
      return optimistic;
    }
  }

  Future<ServerUserSettings> togglePinnedModel(String modelId) {
    final trimmed = modelId.trim();
    if (trimmed.isEmpty) {
      return Future.value(state.asData?.value ?? const ServerUserSettings());
    }

    final api = ref.read(apiServiceProvider);
    final currentSettings = _currentSettingsOf(_ownerNow());
    if (api != null && currentSettings == null) {
      return Future.value(_currentSettingsOrDefault());
    }

    final currentPinned = currentSettings?.pinnedModelIds;
    final existing = api == null
        ? currentPinned ?? ref.read(appSettingsProvider).pinnedModels
        : currentPinned ?? const <String>[];
    final updated = existing.contains(trimmed)
        ? existing.where((id) => id != trimmed).toList(growable: false)
        : SettingsService.sanitizePinnedModels([...existing, trimmed]);
    return setPinnedModels(updated);
  }

  Future<ServerUserSettings> _loadSettings() async {
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      _settingsOwner = _ownerNow();
      final localSettings = _localPinnedModelSettings();
      _settingsSnapshot = localSettings;
      return localSettings;
    }
    final owner = _ownerNow();
    final readGeneration = _pinnedModelsWriteGeneration;
    final notificationChoices = ref
        .read(appSettingsProvider.notifier)
        .notificationChoices;
    final loaded = await api.getServerUserSettingsModel();
    if (!ref.mounted) {
      return loaded;
    }
    if (!_isCurrent(owner)) {
      return _currentSettingsOrDefault();
    }
    final settings = _withMemoryDefault(loaded);
    // Server is authoritative for the Open WebUI-aligned notification prefs;
    // mirror them into local settings for cross-device parity (no-ops nulls).
    // Only once per server so a fresh local toggle isn't overwritten by a
    // settings reload that raced the write-through.
    if (_notificationPrefsAppliedFor != owner) {
      // Lock the flag only after a successful mirror so a failed apply retries
      // on a later reload instead of staying out of sync for the session.
      unawaited(
        ref
            .read(appSettingsProvider.notifier)
            .applyServerNotificationPrefs(
              accountId: api.serverConfig.id,
              enabled: settings.notificationEnabled,
              sound: settings.notificationSound,
              soundAlways: settings.notificationSoundAlways,
              readAt: notificationChoices,
            )
            .then(
              (_) {
                if (ref.mounted && _isCurrent(owner)) {
                  _notificationPrefsAppliedFor = owner;
                }
              },
              onError: (Object e, StackTrace st) {
                DebugLogger.error(
                  'failed to mirror server notification prefs',
                  error: e,
                  stackTrace: st,
                  scope: 'notifications/settings',
                );
              },
            ),
      );
    }
    if (readGeneration != _pinnedModelsWriteGeneration) {
      final merged = _settingsWithCurrentPinnedModels(settings, owner);
      _settingsOwner = owner;
      _settingsSnapshot = merged;
      return merged;
    }

    _settingsOwner = owner;
    _settingsSnapshot = settings;
    _cachePinnedModelsLocally(settings.pinnedModelIds, owner: owner);
    return settings;
  }

  ServerUserSettings _settingsWithCurrentPinnedModels(
    ServerUserSettings settings,
    _SettingsOwner owner,
  ) {
    final currentPinned = _currentSettingsOf(owner)?.pinnedModelIds;
    return settings.copyWith(
      pinnedModelIds: SettingsService.sanitizePinnedModels(
        currentPinned ?? const <String>[],
      ),
    );
  }

  ServerUserSettings? _currentSettingsOf(_SettingsOwner owner) {
    if (owner != _settingsOwner) {
      return null;
    }
    final current = state.asData?.value;
    return current ?? _settingsSnapshot;
  }

  bool _isCurrent(_SettingsOwner owner) => owner == _ownerNow();

  ServerUserSettings _currentSettingsOrDefault() =>
      _currentSettingsOf(_ownerNow()) ?? const ServerUserSettings();

  bool get canTogglePinnedModels {
    final api = ref.read(apiServiceProvider);
    return api == null || _currentSettingsOf(_ownerNow()) != null;
  }

  ServerUserSettings _localPinnedModelSettings() {
    return ServerUserSettings(
      pinnedModelIds: ref.read(appSettingsProvider).pinnedModels,
    );
  }

  /// Keeps [modelIds], the pins [owner]'s server answered with, as that
  /// account's local copy.
  void _cachePinnedModelsLocally(
    List<String> modelIds, {
    required _SettingsOwner owner,
  }) {
    final local = ref.read(appSettingsProvider).pinnedModels;
    if (const ListEquality<Object?>().equals(local, modelIds)) {
      return;
    }

    unawaited(
      Future<void>.microtask(() async {
        // A switch since would file them under the next account: a write
        // lands under the account stored as active when it starts. With none
        // stored it lands device-wide, which the account in use reads until
        // its own copy is made.
        if (!ref.mounted) return;
        final landsUnder =
            currentPreferenceAccountId() ??
            ref.read(activeServerProvider).asData?.value?.id;
        if (landsUnder != owner.server || !_isCurrent(owner)) return;
        await ref.read(appSettingsProvider.notifier).setPinnedModels(modelIds);
      }).catchError((Object error, StackTrace stackTrace) {
        // The local copy is a cache: a write refused while signing out
        // leaves the server's pins in charge, as before.
        DebugLogger.error(
          'pins-cache-failed',
          scope: 'settings/pins',
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
  }
}

final effectivePinnedModelIdsProvider = Provider<List<String>>((ref) {
  final localPinnedModelIds = ref.watch(
    appSettingsProvider.select((settings) => settings.pinnedModels),
  );
  final apiAlive = ref.watch(apiServiceProvider.select((api) => api != null));
  if (!apiAlive) {
    return localPinnedModelIds;
  }

  final serverSettings = ref.watch(personalizationSettingsProvider);
  return serverSettings.maybeWhen(
    data: (settings) => settings.pinnedModelIds,
    orElse: () => localPinnedModelIds,
  );
});

final canTogglePinnedModelsProvider = Provider<bool>((ref) {
  final api = ref.watch(apiServiceProvider);
  if (api == null) {
    return true;
  }

  ref.watch(personalizationSettingsProvider);
  return ref
      .read(personalizationSettingsProvider.notifier)
      .canTogglePinnedModels;
});

/// Thrown when the signed-in account is not allowed to use server memories.
final class MemoriesNotPermittedException implements Exception {
  const MemoriesNotPermittedException();

  @override
  String toString() =>
      'MemoriesNotPermittedException: memories are disabled '
      'for this account';
}

/// Thrown when the account a memory form or sheet was opened for is no longer
/// the signed-in one. Nothing was sent; the form can keep its input.
final class MemoryOwnerChangedException extends StateError {
  MemoryOwnerChangedException()
    : super('The account changed since this memory form was opened');
}

/// The account a memory form or native sheet was opened for.
///
/// The notifier outlives account switches and rebuilds for the next account, so
/// holding it says nothing about whose memories a later Save would change.
/// Pass the owner back to a mutation and it is rejected, before any request,
/// once the API, auth session or server no longer match.
@immutable
final class MemoryOwner {
  const MemoryOwner._(this._api, this._auth, this._ownership);

  final ApiService _api;
  final ApiAuthSnapshot _auth;
  final OpenWebUiCacheOwnershipSnapshot _ownership;
}

/// The API, auth and ownership state one memory operation was admitted under.
typedef _MemoryOperation = ({
  ApiService api,
  ApiAuthSnapshot auth,
  OpenWebUiCacheOwnershipSnapshot ownership,
});

// A failed read is not retried behind the page: Riverpod keeps `.future`
// pending for a retry that runs only while something listens, and the Memory
// page reads once, so it sat on Loading. Opening it again, or its Retry,
// reads again.
Duration? _doNotRetryMemoriesRead(int retryCount, Object error) => null;

@Riverpod(keepAlive: true, retry: _doNotRetryMemoriesRead)
class UserMemories extends _$UserMemories
    with HeldForAccount<List<ServerMemory>> {
  @override
  Future<List<ServerMemory>> build() async {
    startForAccount();
    ref.watch(activeServerProvider.select((s) => s.asData?.value?.id));
    // A same-server account switch keeps the same ApiService, so the auth
    // session is what retires one account's memories for the next.
    ref.watch(openWebUiAuthSessionEpochProvider);
    final apiAlive = ref.watch(apiServiceProvider.select((a) => a != null));
    final api = ref.read(apiServiceProvider);
    if (!apiAlive || api == null) {
      return const <ServerMemory>[];
    }
    final ownership = _captureOwnership(api);
    if (ownership == null) {
      return const <ServerMemory>[];
    }
    final auth = api.captureAuthSnapshot();
    // Watched, so that memories allowed later are read then.
    if (!await ref.watch(memoriesPermittedProvider.future) ||
        !openWebUiCacheOwnershipIsCurrent(ref, ownership)) {
      return const <ServerMemory>[];
    }
    final memories = await api.getMemories(authSnapshot: auth);
    if (!openWebUiCacheOwnershipIsCurrent(ref, ownership)) {
      return const <ServerMemory>[];
    }
    return _sortedMemories(memories);
  }

  Future<void> refresh() async {
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      state = const AsyncData(<ServerMemory>[]);
      return;
    }
    final ownership = _captureOwnership(api);
    if (ownership == null) {
      return;
    }

    state = const AsyncLoading();
    final result = await AsyncValue.guard(() => _loadMemories(api, ownership));
    if (!openWebUiCacheOwnershipIsCurrent(ref, ownership)) {
      return;
    }
    state = result;
  }

  /// The account that is signed in now, for a form or sheet to hold until it
  /// saves. Null when no account can own memories at the moment.
  MemoryOwner? captureOwner() {
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      return null;
    }
    final ownership = _captureOwnership(api);
    if (ownership == null) {
      return null;
    }
    return MemoryOwner._(api, api.captureAuthSnapshot(), ownership);
  }

  /// Whether [owner] is still the signed-in account.
  bool isCurrentOwner(MemoryOwner owner) =>
      openWebUiCacheOwnershipIsCurrent(ref, owner._ownership);

  /// Adds a memory. Entered memories are classified [type] (`user`, matching
  /// the web client) because the server would otherwise store them as context.
  ///
  /// With an [owner], throws [MemoryOwnerChangedException] instead of sending
  /// anything when that account is no longer the signed-in one.
  Future<ServerMemory> add(
    String content, {
    String type = ServerMemory.userType,
    String? path,
    MemoryOwner? owner,
  }) async {
    final operation = await _beginOperation(owner);
    final memory = await operation.api.createMemory(
      content: content,
      type: type,
      path: path,
      authSnapshot: operation.auth,
    );
    if (!openWebUiCacheOwnershipIsCurrent(ref, operation.ownership)) {
      return memory;
    }

    _replaceState([..._currentMemories(), memory]);
    return memory;
  }

  /// Updates a memory's content. [type] and [path] are sent only when given, so
  /// a content-only edit keeps whatever classification the server holds. An
  /// [owner] fences the update as in [add].
  Future<ServerMemory> updateItem(
    String memoryId,
    String content, {
    String? type,
    String? path,
    MemoryOwner? owner,
  }) async {
    final operation = await _beginOperation(owner);
    final updated = await operation.api.updateMemory(
      memoryId: memoryId,
      content: content,
      type: type,
      path: path,
      authSnapshot: operation.auth,
    );
    if (!openWebUiCacheOwnershipIsCurrent(ref, operation.ownership)) {
      return updated;
    }

    final current = _currentMemories();
    final next = _transformItemById(
      current,
      memoryId,
      (_) => updated,
      idOf: (memory) => memory.id,
    );
    _replaceState(next?.items ?? current);
    return updated;
  }

  Future<void> deleteItem(String memoryId, {MemoryOwner? owner}) async {
    final operation = await _beginOperation(owner);
    await operation.api.deleteMemory(memoryId, authSnapshot: operation.auth);
    if (!openWebUiCacheOwnershipIsCurrent(ref, operation.ownership)) {
      return;
    }

    _replaceState(
      _removeItemById(
        _currentMemories(),
        memoryId,
        idOf: (memory) => memory.id,
      ).items,
    );
  }

  Future<void> clearAll({MemoryOwner? owner}) async {
    final operation = await _beginOperation(owner);
    await operation.api.clearAllMemories(authSnapshot: operation.auth);
    if (!openWebUiCacheOwnershipIsCurrent(ref, operation.ownership)) {
      return;
    }

    _replaceState(const <ServerMemory>[]);
  }

  OpenWebUiCacheOwnershipSnapshot? _captureOwnership(ApiService api) {
    return captureOpenWebUiCacheOwnership(
      ref,
      api: api,
      requireAuthenticated: false,
    );
  }

  /// Admits a mutation for the account that asked for it, then confirms that
  /// account may use memories. That is the form's [owner] when it has one,
  /// otherwise whoever is signed in now. The returned auth snapshot keeps the
  /// request itself bound to that account.
  Future<_MemoryOperation> _beginOperation(MemoryOwner? owner) async {
    final ApiService api;
    final OpenWebUiCacheOwnershipSnapshot ownership;
    final ApiAuthSnapshot auth;
    if (owner != null) {
      if (!openWebUiCacheOwnershipIsCurrent(ref, owner._ownership)) {
        throw MemoryOwnerChangedException();
      }
      api = owner._api;
      ownership = owner._ownership;
      auth = owner._auth;
    } else {
      final current = ref.read(apiServiceProvider);
      if (current == null) {
        throw StateError('No API service available');
      }
      final captured = _captureOwnership(current);
      if (captured == null) {
        throw StateError('Memory ownership is unavailable');
      }
      api = current;
      ownership = captured;
      auth = current.captureAuthSnapshot();
    }

    // Asked directly rather than through memoriesPermittedProvider: awaiting
    // that provider across an account switch can leave the caller waiting on
    // a build that was already replaced.
    final permitted = await _fetchMemoriesPermitted(
      ref,
      api,
      ref.read(currentUserProvider2),
      ownership,
    );
    if (!openWebUiCacheOwnershipIsCurrent(ref, ownership)) {
      throw owner != null
          ? MemoryOwnerChangedException()
          : StateError('Memory ownership changed before the request');
    }
    if (!permitted) {
      throw const MemoriesNotPermittedException();
    }
    return (api: api, auth: auth, ownership: ownership);
  }

  Future<List<ServerMemory>> _loadMemories(
    ApiService api,
    OpenWebUiCacheOwnershipSnapshot ownership,
  ) async {
    final auth = api.captureAuthSnapshot();
    final permitted = await _fetchMemoriesPermitted(
      ref,
      api,
      ref.read(currentUserProvider2),
      ownership,
    );
    if (!permitted || !openWebUiCacheOwnershipIsCurrent(ref, ownership)) {
      return const <ServerMemory>[];
    }
    return _sortedMemories(await api.getMemories(authSnapshot: auth));
  }

  List<ServerMemory> _currentMemories() =>
      state.asData?.value ?? const <ServerMemory>[];

  void _replaceState(List<ServerMemory> memories) {
    // A list on its way was asked for before the change, and one that failed holds
    // none of the others: it is read anew.
    if (state is! AsyncData<List<ServerMemory>> || state.isLoading) {
      ref.invalidateSelf();
      return;
    }
    state = AsyncData<List<ServerMemory>>(_sortedMemories(memories));
  }

  List<ServerMemory> _sortedMemories(List<ServerMemory> memories) {
    final sorted = [...memories];
    sorted.sort(
      (left, right) => right.updatedAtEpoch.compareTo(left.updatedAtEpoch),
    );
    return sorted;
  }
}

@Riverpod(keepAlive: true)
class AccountProfile extends _$AccountProfile {
  /// The server the profile held was read from, and for which of the people
  /// who had the account. A copy kept through a reload or a failed read may be
  /// another's.
  (String, int)? _readFor;

  (String, int) _now(String serverId) =>
      (serverId, ref.read(activeAccountHolderProvider));

  @override
  Future<AccountMetadata?> build() async {
    final api = ref.watch(apiServiceProvider);
    if (api == null) {
      return null;
    }
    final profile = await api.getAccountMetadata();
    // A build another server's replaced meanwhile: its result is dropped,
    // and it says nothing about the profile held.
    if (identical(ref.read(apiServiceProvider), api)) {
      _readFor = _now(api.serverConfig.id);
    }
    return profile;
  }

  /// The profile held, the copy kept from before a refresh included, when
  /// it was read from server [serverId] for who has the account now: null when
  /// it is another's, as after a switch whose read failed.
  AccountMetadata? profileOn(String serverId) {
    final read = _readFor;
    if (read != null && read != _now(serverId)) return null;
    return state.value;
  }

  /// Counts refreshes, so one answered after a newer one is dropped.
  int _refreshes = 0;

  Future<void> refresh() async {
    final api = ref.read(apiServiceProvider);
    final refresh = ++_refreshes;
    state = const AsyncLoading();
    final next = await AsyncValue.guard(() => _loadProfile(api));
    // Another server, or session, took over while it was read: the profile
    // read is the last one's, and the provider has the new one's already.
    if (!ref.mounted || !identical(ref.read(apiServiceProvider), api)) return;
    // A newer refresh began meanwhile: its answer is the one kept.
    if (refresh != _refreshes) return;
    if (next.hasValue && api != null) _readFor = _now(api.serverConfig.id);
    state = next;
  }

  /// Whose profile an edit is for: the user, their sign-in and the server.
  /// Not [openWebUiAuthSessionEpochProvider]: the refresh of the sign-in that
  /// ends a save moves that on, and would refuse the next edit.
  (String?, String?, String?) get session => (
    ref.read(currentUserProvider2)?.id,
    ref.read(openWebUiSessionKeyProvider),
    ref.read(apiServiceProvider)?.serverConfig.id,
  );

  /// The edits not answered yet, each with the [session] it was made in.
  final List<((String?, String?, String?), AccountProfileChange)> _sent = [];

  /// Whether an edit of this [session] is on its way.
  bool get saving => _sent.any((sent) => sent.$1 == session);

  /// [profile], this [session]'s, as it is once the edits on their way are
  /// saved: what the next edit starts from.
  AccountMetadata withEdits(AccountMetadata profile) => [
    for (final (owner, change) in _sent)
      if (owner == session) change,
  ].fold(profile, (profile, change) => change.on(profile));

  /// The last edit: each waits for the one before, so it reads what that saved.
  Future<void> _edits = Future<void>.value();

  /// Saves [change] and nothing else: the rest goes back as the server has it
  /// right before, whatever copy is held here. Refused, with nothing written,
  /// once another [session] is in use.
  Future<AccountMetadata> edit(AccountProfileChange change) {
    final asked = session;
    final sent = (asked, change);
    _sent.add(sent);
    final edited = _edits.then((_) async {
      ApiService mine() {
        final api = ref.read(apiServiceProvider);
        if (api == null || session != asked) {
          throw StateError('The account changed before the profile was saved');
        }
        return api;
      }

      try {
        final next = change.on(await mine().getAccountMetadata());
        mine();
        return await save(
          name: next.name,
          profileImageUrl: normalizeProfileImageUrl(next.profileImageUrl),
          bio: next.bio,
          gender: next.gender,
          dateOfBirth: next.dateOfBirth,
        );
      } finally {
        _sent.remove(sent);
      }
    });
    _edits = edited.then<void>((_) {}, onError: (Object _) {});
    return edited;
  }

  Future<AccountMetadata> save({
    required String name,
    required String profileImageUrl,
    String? bio,
    String? gender,
    String? dateOfBirth,
    String? timezone,
  }) async {
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      throw StateError('No API service available');
    }

    final updated = await api.updateAccountMetadata(
      name: name,
      profileImageUrl: profileImageUrl,
      bio: bio,
      gender: gender,
      dateOfBirth: dateOfBirth,
      timezone: timezone,
    );
    // Another session, or another account's profile read meanwhile: the
    // saved one is not put over it.
    final held = state.value;
    if (!ref.mounted ||
        !identical(api, ref.read(apiServiceProvider)) ||
        (held != null && held.id != updated.id)) {
      return updated;
    }

    _readFor = _now(api.serverConfig.id);
    // A refresh still on its way read the profile before this save: its
    // answer is older than what was just saved, and is dropped.
    _refreshes++;
    state = AsyncData(updated);
    try {
      await ref.read(authActionsProvider).refresh();
    } catch (error) {
      // It is saved all the same.
      DebugLogger.warning(
        'auth-refresh-after-profile-save-failed',
        scope: 'account/profile',
        data: {'error': error.runtimeType.toString()},
      );
    }
    if (ref.mounted) ref.invalidate(currentUserProvider);
    return updated;
  }

  Future<void> updatePassword({
    required String password,
    required String newPassword,
  }) async {
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      throw StateError('No API service available');
    }
    final authenticationEpoch = api.authenticationEpoch;
    await api.updateAccountPassword(
      password: password,
      newPassword: newPassword,
    );
    if (!ref.mounted ||
        !identical(api, ref.read(apiServiceProvider)) ||
        api.authenticationEpoch != authenticationEpoch) {
      return;
    }
    await ref.read(authStateManagerProvider.notifier).logout();
  }

  Future<AccountMetadata?> _loadProfile(ApiService? api) async {
    if (api == null) {
      return null;
    }
    return api.getAccountMetadata();
  }
}

@Riverpod(keepAlive: true)
Future<ServerAboutInfo?> serverAboutInfo(Ref ref) async {
  ref.watch(activeServerProvider.select((s) => s.asData?.value?.id));
  final apiAlive = ref.watch(apiServiceProvider.select((a) => a != null));
  final api = ref.read(apiServiceProvider);
  if (!apiAlive || api == null) {
    return null;
  }
  return api.getServerAboutInfo();
}
