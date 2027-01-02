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
    if (enabled != state) {
      // The open chat is of the side that is left, and so is a model picked for a
      // new one.
      ref.read(activeConversationProvider.notifier).clear();
      ref.read(isManualModelSelectionProvider.notifier).set(false);
    }
    state = enabled;
    await _storage.setReviewerMode(enabled);
  }

  Future<void> toggle() => setEnabled(!state);
}

/// Which demo it is: another once one was signed out of, or is entered again after it
/// ended for an account or a connection. What was typed in that one is not the next
/// one's.
final demoRunProvider = NotifierProvider<DemoRun, int>(DemoRun.new);

class DemoRun extends Notifier<int> {
  @override
  int build() => 0;

  void over() => state++;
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

  /// [_settingsOwner]'s. The client sends them one after the other itself.
  var _changes = UnansweredChanges<ServerUserSettings>(inTurn: false);
  // Server is mirrored into local notification prefs once per server (on first
  // load / server switch). Re-applying on every settings reload could clobber a
  // just-made local toggle whose write-through hasn't reached the server yet.
  _SettingsOwner? _notificationPrefsAppliedFor;

  /// A read or a write that was asked for by another than this lands nowhere.
  _SettingsOwner _ownerNow() {
    final server = ref.read(apiServiceProvider)?.serverConfig.id;
    return (
      server: server,
      holder: ref.read(activeAccountHolderProvider.notifier).of(server),
    );
  }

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
        if ((state, _changes.said) case (AsyncData(), final said?)
            when now == _settingsOwner && now.server == api.serverConfig.id) {
          final followed = _withMemoryDefault(said);
          if (followed.memoryEnabled == said.memoryEnabled) return;
          _changes.read(followed);
          _show();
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

  /// The settings as the server last said they are, without a change it has not
  /// answered: for a host whose windows show those themselves.
  ServerUserSettings? get said =>
      _settingsOwner == _ownerNow() ? _changes.said : null;

  void _show() {
    if (_changes.shown case final shown?) state = AsyncData(shown);
  }

  /// The settings and changes are [owner]'s from now on.
  void _belongTo(_SettingsOwner owner) {
    if (owner == _settingsOwner) return;
    _settingsOwner = owner;
    _changes = UnansweredChanges(inTurn: false);
  }

  /// Shows [over] at once, and saves it with [send]; it is gone again when that is
  /// refused. Before the account's settings are known it shows with their answer.
  Future<ServerUserSettings> _change(
    ServerUserSettings Function(ServerUserSettings settings) over,
    Future<ServerUserSettings?> Function(ApiService api) send,
  ) async {
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      throw StateError('No API service available');
    }
    final owner = _ownerNow();
    _belongTo(owner);
    final changes = _changes;
    bool still() =>
        ref.mounted && _isCurrent(owner) && identical(changes, _changes);
    final answer = await changes.change(
      over: over,
      send: () => send(api),
      // Saved but not read back: the rest stays as shown until a read.
      taken: (said, answer) => switch (answer) {
        final answer? => still() ? _withMemoryDefault(answer) : answer,
        null => _withMemoryDefault(over(said ?? const ServerUserSettings())),
      },
      shows: () {
        if (still()) _show();
      },
    );
    if (!still()) {
      return ref.mounted
          ? _currentSettingsOrDefault()
          : answer ?? const ServerUserSettings();
    }
    ref.invalidate(rawUserSettingsProvider);
    ref.invalidate(userSettingsProvider);
    return changes.shown!;
  }

  Future<void> refresh() async {
    state = const AsyncLoading();
    state = await AsyncValue.guard(_loadSettings);
  }

  Future<ServerUserSettings> setSystemPrompt(String? systemPrompt) => _change(
    (settings) => settings.copyWith(
      systemPrompt: normalizeServerSettingText(systemPrompt),
    ),
    (api) => api.updateUserSystemPrompt(systemPrompt),
  );

  Future<ServerUserSettings> setMemoryEnabled(bool enabled) => _change(
    (settings) =>
        settings.copyWith(memoryEnabled: enabled, memorySetting: enabled),
    (api) => api.updateUserMemoryEnabled(enabled),
  );

  Future<ServerUserSettings> setReasoningEffort(String? effort) => _change(
    (settings) =>
        settings.copyWith(reasoningEffort: normalizeServerSettingText(effort)),
    (api) => api.updateUserReasoningEffort(effort),
  );

  /// Refused, the account's own pins are shown again, and this throws, unless they
  /// were changed once more since.
  Future<ServerUserSettings> setPinnedModels(List<String> modelIds) async {
    final sanitized = SettingsService.sanitizePinnedModels(modelIds);
    final api = ref.read(apiServiceProvider);
    final owner = _ownerNow();
    final writeGeneration = ++_pinnedModelsWriteGeneration;
    _belongTo(owner);
    if (_changes.said == null) _changes.read(const ServerUserSettings());

    if (api == null) {
      final before = _changes.said!.pinnedModelIds;
      _changes.read(_changes.said!.copyWith(pinnedModelIds: sanitized));
      _show();
      try {
        await ref.read(appSettingsProvider.notifier).setPinnedModels(sanitized);
      } catch (_) {
        if (ref.mounted &&
            _isCurrent(owner) &&
            writeGeneration == _pinnedModelsWriteGeneration) {
          _changes.read(_changes.said!.copyWith(pinnedModelIds: before));
          _show();
        }
        rethrow;
      }
      return _changes.shown!;
    }

    final saved = _change(
      (settings) => settings.copyWith(pinnedModelIds: sanitized),
      (api) => api.updateUserPinnedModels(sanitized),
    );
    // Looked at below, whichever ends first.
    saved.ignore();
    try {
      await ref.read(appSettingsProvider.notifier).setPinnedModels(sanitized);
    } catch (error) {
      // The server has the pins; the device's are a copy.
      DebugLogger.warning(
        'pins-copy-not-stored',
        scope: 'settings/pins',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    try {
      final settings = await saved;
      if (ref.mounted && _isCurrent(owner)) {
        _cachePinnedModelsLocally(settings.pinnedModelIds, owner: owner);
      }
      return settings;
    } catch (error, stackTrace) {
      if (!ref.mounted) rethrow;
      if (!_isCurrent(owner) ||
          writeGeneration != _pinnedModelsWriteGeneration) {
        return _currentSettingsOrDefault();
      }
      DebugLogger.error(
        'server-pinned-models-update-failed',
        scope: 'settings',
        error: error,
        stackTrace: stackTrace,
      );
      _cachePinnedModelsLocally(
        _currentSettingsOrDefault().pinnedModelIds,
        owner: owner,
      );
      rethrow;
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
      _belongTo(_ownerNow());
      final localSettings = _localPinnedModelSettings();
      _changes.read(localSettings);
      return localSettings;
    }
    final owner = _ownerNow();
    final notificationChoices = ref
        .read(appSettingsProvider.notifier)
        .notificationChoices;
    final (changes, answers) = (_changes, _changes.answers);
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
    _belongTo(owner);
    // A change answered since says more than a read from before it.
    final older = identical(changes, _changes) && answers != changes.answers;
    if (!older || _changes.said == null) _changes.read(settings);
    final shown = _changes.shown!;
    _cachePinnedModelsLocally(shown.pinnedModelIds, owner: owner);
    return shown;
  }

  ServerUserSettings? _currentSettingsOf(_SettingsOwner owner) {
    return owner == _settingsOwner ? _changes.shown : null;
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

/// What one memory operation goes out with.
typedef _MemoryOperation = ({ApiService api, ApiAuthSnapshot auth});

// A failed read is not retried behind the page: Riverpod keeps `.future`
// pending for a retry that runs only while something listens, and the Memory
// page reads once, so it sat on Loading. Opening it again, or its Retry,
// reads again.
Duration? _doNotRetryMemoriesRead(int retryCount, Object error) => null;

@Riverpod(keepAlive: true, retry: _doNotRetryMemoriesRead)
class UserMemories extends _$UserMemories
    with HeldForAccount<List<ServerMemory>> {
  /// This account's: what its server said, and the changes on their way.
  var _changes = UnansweredChanges<List<ServerMemory>>();
  OpenWebUiCacheOwnershipSnapshot? _changesOf;

  /// The server's ids of memories shown before it had named them, by the ones they
  /// were shown with.
  final _named = <String, String>{};

  /// The memories as the server last said they are, without a change it has not
  /// answered: for a host whose windows show those themselves.
  List<ServerMemory>? get said => switch (_changes.said) {
    final said? => _sortedMemories(said),
    null => null,
  };

  /// The id [memoryId] has by now ([add]).
  String currentId(String memoryId) => _named[memoryId] ?? memoryId;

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
    _keepChangesOf(ownership);
    final auth = api.captureAuthSnapshot();
    // Watched, so that memories allowed later are read then.
    if (!await ref.watch(memoriesPermittedProvider.future) ||
        !openWebUiCacheOwnershipIsCurrent(ref, ownership)) {
      return const <ServerMemory>[];
    }
    return _read(api, auth, ownership);
  }

  void _keepChangesOf(OpenWebUiCacheOwnershipSnapshot ownership) {
    final before = _changesOf;
    if (before != null && openWebUiCacheOwnershipIsCurrent(ref, before)) return;
    _changes = UnansweredChanges();
    _named.clear();
    _changesOf = ownership;
  }

  Future<List<ServerMemory>> _read(
    ApiService api,
    ApiAuthSnapshot auth,
    OpenWebUiCacheOwnershipSnapshot ownership,
  ) async {
    while (true) {
      final answers = _changes.answers;
      final memories = await api.getMemories(authSnapshot: auth);
      if (!openWebUiCacheOwnershipIsCurrent(ref, ownership)) {
        return const <ServerMemory>[];
      }
      // Asked for before a change that has been answered since: read again.
      if (answers != _changes.answers) continue;
      _changes.read(memories);
      return _sortedMemories(_changes.shown!);
    }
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
  /// Like every change here it is shown at once, and gone again when it is refused:
  /// this ends with the server's answer. Until then the memory has an id of its own
  /// ([currentId]), which an edit or a delete may name.
  ///
  /// With an [owner], throws [MemoryOwnerChangedException] instead of sending
  /// anything when that account is no longer the signed-in one.
  Future<ServerMemory> add(
    String content, {
    String type = ServerMemory.userType,
    String? path,
    MemoryOwner? owner,
  }) async {
    final own = 'local:${const Uuid().v4()}';
    final known = {...?_changes.said?.map((memory) => memory.id)};
    return _change(
      owner,
      over: (shown) {
        // A list read meanwhile can have it already, under an id that the changes
        // after this one don't know: it keeps [own] until this is answered.
        final there = shown.where(
          (memory) =>
              memory.content == content &&
              !known.contains(memory.id) &&
              !memory.id.startsWith('local:') &&
              !_named.containsValue(memory.id),
        ).firstOrNull;
        final now = _nowAfter(shown);
        return [
          ServerMemory(
            id: own,
            userId: there?.userId ?? '',
            content: content,
            type: there?.type ?? type,
            path: there?.path ?? path,
            createdAtEpoch: there?.createdAtEpoch ?? now,
            updatedAtEpoch: there?.updatedAtEpoch ?? now,
          ),
          for (final memory in shown)
            if (!identical(memory, there)) memory,
        ];
      },
      send: (operation) async {
        final memory = await operation.api.createMemory(
          content: content,
          type: type,
          path: path,
          authSnapshot: operation.auth,
        );
        _named[own] = memory.id;
        return memory;
      },
      taken: (said, memory) => [
        ...said.where((other) => other.id != memory.id),
        memory,
      ],
    );
  }

  /// Updates a memory's content. [type] and [path] are sent only when given, so
  /// a content-only edit keeps whatever classification the server holds. An
  /// [owner] fences the update as in [add]. Without [content] the memory keeps the
  /// words that the server has as this goes out.
  Future<ServerMemory> updateItem(
    String memoryId,
    String? content, {
    String? type,
    String? path,
    MemoryOwner? owner,
  }) => _change(
    owner,
    over: (shown) => [
      for (final memory in shown)
        if (_isIt(memory, memoryId))
          ServerMemory(
            id: memory.id,
            userId: memory.userId,
            content: content ?? memory.content,
            type: type ?? memory.type,
            path: path == null ? memory.path : (path.isEmpty ? null : path),
            createdAtEpoch: memory.createdAtEpoch,
            updatedAtEpoch: _nowAfter(shown),
          )
        else
          memory,
    ],
    send: (operation) => operation.api.updateMemory(
      memoryId: _idToSend(memoryId),
      content: content ?? _contentOf(memoryId),
      type: type,
      path: path,
      authSnapshot: operation.auth,
    ),
    taken: (said, updated) => [
      for (final memory in said)
        if (_isIt(memory, memoryId)) updated else memory,
    ],
  );

  Future<void> deleteItem(String memoryId, {MemoryOwner? owner}) => _change(
    owner,
    over: (shown) => _without(shown, memoryId),
    send: (operation) => operation.api.deleteMemory(
      _idToSend(memoryId),
      authSnapshot: operation.auth,
    ),
    taken: (said, _) => _without(said, memoryId),
  );

  Future<void> clearAll({MemoryOwner? owner}) => _change(
    owner,
    over: (_) => const <ServerMemory>[],
    send: (operation) =>
        operation.api.clearAllMemories(authSnapshot: operation.auth),
    taken: (_, _) => const <ServerMemory>[],
  );

  bool _isIt(ServerMemory memory, String memoryId) =>
      memory.id == memoryId || memory.id == currentId(memoryId);

  List<ServerMemory> _without(List<ServerMemory> memories, String memoryId) => [
    for (final memory in memories)
      if (!_isIt(memory, memoryId)) memory,
  ];

  /// The server's id of [memoryId]. The changes go out in order, so one added here
  /// has its own by now, unless the server refused it.
  String _idToSend(String memoryId) {
    final id = currentId(memoryId);
    if (id.startsWith('local:')) throw StateError('The memory was not added');
    return id;
  }

  String _contentOf(String memoryId) {
    for (final memory in _changes.said ?? const <ServerMemory>[]) {
      if (_isIt(memory, memoryId)) return memory.content;
    }
    throw StateError('The memory is gone');
  }

  /// A time that puts a memory first among [shown], in the unit theirs have.
  static int _nowAfter(List<ServerMemory> shown) {
    final newest = shown.fold(0, (last, m) => math.max(last, m.updatedAtEpoch));
    final now = clock.now().millisecondsSinceEpoch;
    return math.max(newest > 1000000000000 ? now : now ~/ 1000, newest + 1);
  }

  /// Shows a change for the account that asked for it, and sends it for that one.
  Future<R> _change<R>(
    MemoryOwner? asked, {
    required List<ServerMemory> Function(List<ServerMemory> shown) over,
    required Future<R> Function(_MemoryOperation operation) send,
    required List<ServerMemory> Function(List<ServerMemory> said, R answer) taken,
  }) async {
    final owner = asked ?? captureOwner();
    if (owner == null) throw StateError('No account can hold memories now');
    if (!isCurrentOwner(owner)) throw MemoryOwnerChangedException();
    _keepChangesOf(owner._ownership);
    final changes = _changes;
    return changes.change(
      over: over,
      send: () async => send(await _beginOperation(owner)),
      taken: (said, answer) => said == null ? null : taken(said, answer),
      shows: () {
        if (identical(changes, _changes) && isCurrentOwner(owner)) _show();
      },
    );
  }

  OpenWebUiCacheOwnershipSnapshot? _captureOwnership(ApiService api) {
    return captureOpenWebUiCacheOwnership(
      ref,
      api: api,
      requireAuthenticated: false,
    );
  }

  /// Admits a mutation for [owner], the account that asked for it, then confirms that
  /// account may use memories. The auth snapshot keeps the request itself bound to
  /// that account.
  Future<_MemoryOperation> _beginOperation(MemoryOwner owner) async {
    final MemoryOwner(:_api, :_ownership, :_auth) = owner;
    if (!openWebUiCacheOwnershipIsCurrent(ref, _ownership)) {
      throw MemoryOwnerChangedException();
    }

    // Asked directly rather than through memoriesPermittedProvider: awaiting
    // that provider across an account switch can leave the caller waiting on
    // a build that was already replaced.
    final permitted = await _fetchMemoriesPermitted(
      ref,
      _api,
      ref.read(currentUserProvider2),
      _ownership,
    );
    if (!openWebUiCacheOwnershipIsCurrent(ref, _ownership)) {
      throw MemoryOwnerChangedException();
    }
    if (!permitted) {
      throw const MemoriesNotPermittedException();
    }
    return (api: _api, auth: _auth);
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
    _keepChangesOf(ownership);
    return _read(api, auth, ownership);
  }

  void _show() {
    final shown = _changes.shown;
    if (shown != null) {
      state = AsyncData<List<ServerMemory>>(_sortedMemories(shown));
    } else if (state is AsyncError && !state.isLoading) {
      // A list that failed holds none of the others: it is read anew.
      ref.invalidateSelf();
    }
  }

  List<ServerMemory> _sortedMemories(List<ServerMemory> memories) {
    final sorted = [...memories];
    sorted.sort(
      (left, right) => right.updatedAtEpoch.compareTo(left.updatedAtEpoch),
    );
    return sorted;
  }
}

/// The photo of an edit of the profile on its way, and the [AccountProfile.session] it
/// is for: shown for the account's until the server refused it or [currentUserProvider]
/// has it, which is later than the save.
final accountPhotoOnItsWayProvider =
    NotifierProvider<AccountPhotoOnItsWay, ((String?, String?, String?), String)?>(
      AccountPhotoOnItsWay.new,
    );

class AccountPhotoOnItsWay
    extends Notifier<((String?, String?, String?), String)?> {
  @override
  ((String?, String?, String?), String)? build() => null;

  void _is(((String?, String?, String?), String)? photo) => state = photo;
}

@Riverpod(keepAlive: true)
class AccountProfile extends _$AccountProfile {
  /// The server the profile held was read from, and for which of the people
  /// who had the account. A copy kept through a reload or a failed read may be
  /// another's.
  (String, int)? _readFor;

  (String, int) _now(String serverId) => (
    serverId,
    ref.read(activeAccountHolderProvider.notifier).of(serverId),
  );

  @override
  Future<AccountMetadata?> build() async {
    final api = ref.watch(apiServiceProvider);
    ref.onDispose(_letGoOfSaved);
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

  void _tellPhoto() => ref
      .read(accountPhotoOnItsWayProvider.notifier)
      ._is([
        ?_saved,
        for (final (owner, change) in _sent)
          if (change.profileImageUrl case final photo?) (owner, photo),
      ].lastOrNull);

  /// The photo saved last, while the current user is still read with the one before.
  ((String?, String?, String?), String)? _saved;
  ProviderSubscription<AsyncValue<User?>>? _untilRead;

  void _letGoOfSaved() {
    _saved = null;
    _untilRead?.close();
    _untilRead = null;
  }

  /// [photo] is saved: it is kept until the current user has another than [before].
  void _keepSaved(((String?, String?, String?), String) photo, String? before) {
    _letGoOfSaved();
    _saved = photo;
    // Not [ref]'s own, which is silent while nothing watches this.
    _untilRead = ref.container.listen(currentUserProvider, (_, user) {
      if (user.value?.profileImage == before) return;
      _letGoOfSaved();
      _tellPhoto();
    });
  }

  /// Whether an edit of this [session] is on its way.
  bool get saving => _sent.any((sent) => sent.$1 == session);

  /// [profile], this [session]'s, as it is once the edits on their way are
  /// saved: what the next edit starts from.
  AccountMetadata withEdits(AccountMetadata profile) => [
    for (final (owner, change) in _sent)
      if (owner == session) change,
  ].fold(profile, (profile, change) => change.on(profile));

  /// What was typed last of each field and refused, and the [session] it was typed in.
  ((String?, String?, String?), AccountProfileChange)? _refused;

  /// What this [session] typed and the server didn't take, until its field is changed
  /// once more or [letGo]: its editor starts from that. Null where there is nothing.
  AccountProfileChange? get refused => switch (_refused) {
    (final owner, final change) when owner == session => change,
    _ => null,
  };

  void _refuse(
    (String?, String?, String?) owner,
    AccountProfileChange? change,
  ) => _refused = change == null || change.isEmpty ? null : (owner, change);

  /// The refused words of the fields that [change] has are wanted no more.
  void letGo(AccountProfileChange change) {
    if (refused case final words?) _refuse(session, words.typedWithout(change));
  }

  /// Lets go of the refused words that [change] types back to what the server has.
  /// Whether that is all it does, and nothing is left to save.
  bool typedBack(AccountProfileChange change) {
    final held = profileOn(session.$3 ?? '');
    if (held == null || refused == null) return false;
    final same = change.typedAsOn(withEdits(held));
    letGo(same);
    return change.profileImageUrl == null && change.typedWithout(same).isEmpty;
  }

  /// The last edit: each waits for the one before, so it reads what that saved.
  Future<void> _edits = Future<void>.value();

  /// Saves [change] and nothing else: the rest goes back as the server has it
  /// right before, whatever copy is held here. Refused, with nothing written,
  /// once another [session] is in use.
  Future<AccountMetadata> edit(AccountProfileChange change) {
    final asked = session;
    final sent = (asked, change);
    letGo(change);
    _sent.add(sent);
    _tellPhoto();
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
        String? shown() => ref.read(currentUserProvider).value?.profileImage;
        final photo = change.profileImageUrl;
        final before = photo == null ? null : shown();
        final saved = await save(
          name: next.name,
          profileImageUrl: normalizeProfileImageUrl(next.profileImageUrl),
          bio: next.bio,
          gender: next.gender,
          dateOfBirth: next.dateOfBirth,
        );
        if (photo != null && ref.mounted && shown() == before) {
          _keepSaved((asked, photo), before);
        }
        return saved;
      } catch (_) {
        // A field asked for once more since ends as that edit does.
        final words = [
          for (final (owner, newer) in _sent.skip(_sent.indexOf(sent) + 1))
            if (owner == asked) newer,
        ].fold(
          change.typedWithout(const AccountProfileChange()),
          (words, newer) => words.typedWithout(newer),
        );
        final before = _refused?.$1 == asked ? _refused!.$2 : null;
        _refuse(asked, before?.then(words) ?? words);
        rethrow;
      } finally {
        _sent.remove(sent);
        if (ref.mounted) _tellPhoto();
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
