part of 'app_providers.dart';

// Model providers
/// Why the list is read, which says what a failure or an empty answer does.
enum _ListRead {
  /// Something changed: the answer is taken as it is.
  changed,

  /// Behind the list kept on the device, also once more after a failure. An
  /// empty answer is asked about once
  /// more ([Models._holdsEmpty]).
  behindCache,

  /// Somebody looks at the list ([Models.readAgain]): as [behindCache], and a
  /// failure leaves the list as it is.
  again,
}

/// For Sync Now, and pulling a list down on the phones: reads the account's
/// rights and the models again too, where anything shows them, and the admin's
/// rule a page waits for.
void readOffersAgain(ProviderContainer container) {
  readRightsAgain(container, asked: true);
  container.read(webEmbedServerRuleWaitProvider).askNow();
  if (!container.read(modelsProvider.exists)) return;
  unawaited(container.read(modelsProvider.notifier).readAgain(asked: true));
}

/// How old the list is when opening the picker reads it again.
const Duration _listFreshFor = Duration(minutes: 1);

/// How long after an empty answer the server is asked once more.
const Duration _emptyListWait = Duration(seconds: 5);

@Riverpod(keepAlive: true)
class Models extends _$Models {
  bool _terminalDirectDiscoveryNeedsReconciliation = false;
  int _hermesDesktopMerges = 0;
  final ListLoads _loads = ListLoads();
  OpenWebUiCacheOwnershipSnapshot? _warmRefreshOwnership;
  OpenWebUiCacheOwnershipSnapshot? _retryOwnership;
  ({
    OpenWebUiCacheOwnershipSnapshot owner,
    bool saidNone,
    List<Model> models,
    DateTime at,
  })?
  _answered;

  /// When the list was last asked for, and in which session.
  ({DateTime at, Object session})? _askedFor;

  /// The session of the newest read ([_startLoad]).
  Object? _loadSession;

  /// The empty answer not taken yet, and when the server is asked once more.
  ({OpenWebUiCacheOwnershipSnapshot owner, Timer timer})? _heldEmpty;

  /// The Desktop gateway's list last read, and the service it came from.
  ({Object? service, List<Model> models})? _hermesListed;

  /// Whether the Open WebUI server's last answer in the session in use was a
  /// list with nothing in it. Not one whose models are all hidden, and not a
  /// list kept on the device, still on its way or refused.
  bool get openWebUiHasNone =>
      openWebUiHasAnswered && (_answered?.saidNone ?? false);

  /// Whether the Open WebUI server gave its list in the session in use, also
  /// while it is being read again.
  bool get openWebUiHasAnswered {
    final owner = _answered?.owner;
    return owner != null && openWebUiCacheOwnershipIsCurrent(ref, owner);
  }

  /// The server's list, hidden models too; null before it gave one.
  List<Model>? get allModels => openWebUiHasAnswered ? _answered!.models : null;

  /// The server's list, hidden models too, where it was read less than a
  /// minute ago or is being read now: nobody needs to ask for it again. Null
  /// where it was not.
  Future<List<Model>?> serverModelsJustRead() async {
    // The read behind the device's list begins just after that is shown.
    await null;
    if (_loads.started > _loads.ended && _loadSession == _listSession) {
      await _loads.settled();
    }
    if (allModels == null) return null;
    final age = clock.now().difference(_answered!.at);
    return age < _listFreshFor ? allModels : null;
  }

  /// What the server had said ([openWebUiHasAnswered], [openWebUiHasNone])
  /// when the list was last shown: the default hangs on that too.
  (bool, bool)? _shownWith;

  /// Shows [models]. An equal list with nothing else said about it is no news,
  /// and what hangs on it does not start over ([_sameModels]).
  void _publish(List<Model> models) {
    final said = (openWebUiHasAnswered, openWebUiHasNone);
    if (state case AsyncData(:final value, isLoading: false)
        when said == _shownWith && _sameModels(value, models)) {
      return;
    }
    _shownWith = said;
    state = AsyncData<List<Model>>(models);
  }

  @override
  Future<List<Model>> build() async {
    // This build's own Ref: [ref] reads the provider's current one, so after
    // an await only this one tells whether Riverpod retired the build. A
    // retired build runs on, but reads, publishes and saves nothing more:
    // the build that replaced it does.
    final buildRef = ref;
    bool current() => buildRef.mounted;
    // Reviewer mode returns mock models
    if (ref.watch(reviewerModeProvider)) {
      return _demoModels;
    }

    final hermesUsable = ref.watch(
      hermesConfigProvider.select((config) => config.isUsable),
    );
    final hermesMode = ref.watch(
      hermesConfigProvider.select((config) => config.mode),
    );
    // The synthetic Hermes model carries the active connection's name, so a
    // rename or a switch to a differently named connection rebuilds the list.
    ref.watch(hermesConfigProvider.select((config) => config.name));
    // The first build of a session reads every list.
    if (_askedFor?.session != _listSession) _noteAsked();
    if (ref.watch(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
      // Watched, not waited for: the models usable now (Direct, Hermes) are
      // listed while a slow server answers, and the list is built again with
      // LibreChat's once its catalog arrives.
      final catalog = ref.watch(libreChatModelCatalogProvider);
      if (catalog.hasError && !catalog.isLoading) {
        DebugLogger.error(
          'catalog-failed',
          scope: 'models/librechat',
          error: catalog.error,
          stackTrace: catalog.stackTrace,
        );
      }
    }
    if (hermesUsable && hermesMode == HermesBackendMode.desktopGateway) {
      // Not waited for: a slow or unreachable gateway must not hold the main
      // backend's models (and the default model and sends waiting on them).
      // Listened, not watched: an arrival that retired a build in flight
      // leaves a reader's `future` waiting on a rebuild Riverpod does not
      // schedule while nothing listens to this provider.
      ref.listen<AsyncValue<List<Model>>>(
        hermesDesktopModelsProvider,
        _handleHermesDesktopModels,
      );
    }
    final directModels = ref.watch(
      directModelDiscoveryProvider.select((value) {
        final models = value.value?.models;
        // Keep loading -> empty discovery transitions referentially stable.
        // Otherwise an empty, newly wrapped list can cancel a concurrent
        // modelsProvider rebuild and leave callers awaiting its old future.
        return models == null || models.isEmpty ? const <Model>[] : models;
      }),
    );
    // Initial discovery loading is reconciliation context, not a model-list
    // dependency. Watching it would turn loading -> empty into an otherwise
    // spurious rebuild and could cancel a concurrent Hermes/auth rebuild.
    final directDiscovery = ref.read(directModelDiscoveryProvider);
    final deferDirectSelectionReconciliation =
        directDiscovery.isLoading && !directDiscovery.hasValue;
    // A backend switch must also reconcile a keepAlive model selection. This
    // is especially important after OpenWebUI logout, where the old remote
    // model can otherwise survive while the retained server remains present.
    ref.watch(preferredBackendProvider);
    ref.listen<AsyncValue<DirectModelDiscoveryState>>(
      directModelDiscoveryProvider,
      _handleDirectDiscoveryTransition,
    );
    ref.listen<bool>(hermesConfigProvider.select((config) => config.isUsable), (
      previous,
      next,
    ) {
      if (!next) _clearHermesSelection();
    });
    if (!hermesUsable) {
      // A build cannot synchronously mutate another provider. Queue the clear
      // before any model fetch so a failed cache/API load still fails closed.
      unawaited(
        Future<void>(() {
          if (ref.mounted && !ref.read(hermesConfigProvider).isUsable) {
            _clearHermesSelection();
          }
        }),
      );
    }

    final modelAuth = ref.watch(_modelAuthReadinessProvider);
    // `isAuthenticated` is false during a token-preserving refresh too. Watch
    // the richer auth signals so loading -> terminal sign-out triggers a
    // second reconciliation without clobbering a live mixed-mode selection in
    // the transient loading state.
    if (!modelAuth.authenticated && _modelAuthIsPending(modelAuth)) {
      // Pending credentials are not authority for cache/API work. Preserve an
      // already-rendered in-memory list until auth reaches a terminal state;
      // on cold start, expose only app-owned transports without mutating the
      // persisted OpenWebUI cache.
      final previous = state.value;
      if (previous != null) return previous;
      return _returnWithSelectionReconciliation(
        _withLocalModels(const <Model>[], directModels: directModels),
        deferDirectSelection: deferDirectSelectionReconciliation,
      );
    }
    if (!_modelAuthRetainsOpenWebUiSession(modelAuth)) {
      // Standalone mode surfaces app-owned transports without requiring an
      // Open WebUI session.
      final localModels = _withLocalModels(
        const <Model>[],
        directModels: directModels,
      );
      if (localModels.isNotEmpty) {
        return _returnWithSelectionReconciliation(
          localModels,
          deferDirectSelection: deferDirectSelectionReconciliation,
        );
      }
      DebugLogger.log('skip-unauthed', scope: 'models');
      _persistModelsAsync(
        const <Model>[],
        load: _loads.sinceNow(current: current),
      );
      return _returnWithSelectionReconciliation(
        const <Model>[],
        deferDirectSelection: deferDirectSelectionReconciliation,
      );
    }

    // These ownership dependencies fence only OpenWebUI cache/API work. Do
    // not initialize or subscribe to server storage in accountless
    // Direct/Hermes mode: doing so can repeatedly cancel the otherwise
    // synchronous local-model build while an optional retained server settles.
    ref.watch(openWebUiAuthSessionEpochProvider);
    ref.watch(openWebUiDatabaseAccessProvider);
    ref.watch(openWebUiCertifiedDatabaseServerProvider);
    ref.watch(activeServerProvider.select((value) => value.value?.id));

    // Re-run whenever Hermes connection usability changes so the synthetic
    // model cannot outlive (or appear before) its configured service.
    final api = ref.watch(apiServiceProvider);
    final cacheOwnership = api == null
        ? null
        : captureOpenWebUiCacheOwnership(
            ref,
            api: api,
            requireAuthenticated: false,
          );
    if (api != null && cacheOwnership == null) {
      return _returnWithSelectionReconciliation(
        _withLocalModels(const <Model>[], directModels: directModels),
        deferDirectSelection: deferDirectSelectionReconciliation,
      );
    }
    final storage = ref.watch(optimizedStorageServiceProvider);
    final cacheAsRead = _loads.cacheAsRead(current: current);
    final cacheRead = _loads.sinceNow(current: current);
    try {
      final cached = await storage.getLocalModels();
      if (!current()) return const <Model>[];
      if (cacheOwnership != null &&
          !openWebUiCacheOwnershipIsCurrent(ref, cacheOwnership)) {
        return _returnWithSelectionReconciliation(
          _withLocalModels(const <Model>[], directModels: directModels),
          deferDirectSelection: deferDirectSelectionReconciliation,
        );
      }
      // A read of the server that started while the cache was read is newer
      // than what the cache holds.
      if (cached.isNotEmpty && !cacheRead.isNewest) {
        return await _publishedByNewerLoad(
          _withLocalModels(const <Model>[], directModels: directModels),
        );
      }
      if (cached.isNotEmpty) {
        final visibleCached = sanitizeRemoteHermesModels(
          sanitizeRemoteDirectModels(_visibleModels(cached)),
        );
        DebugLogger.log(
          'cache-restored',
          scope: 'models/cache',
          data: {
            'count': visibleCached.length,
            'hidden': cached.length - visibleCached.length,
          },
        );
        if (visibleCached.length != cached.length && cacheOwnership != null) {
          _persistModelsAsync(
            visibleCached,
            ownership: cacheOwnership,
            load: cacheAsRead,
          );
        }
        if (cacheOwnership != null &&
            !_sameModelCacheOwnership(_warmRefreshOwnership, cacheOwnership)) {
          _warmRefreshOwnership = cacheOwnership;
          Future.microtask(() async {
            if (!ref.mounted) return;
            try {
              await _read(_ListRead.behindCache);
            } catch (error, stackTrace) {
              DebugLogger.error(
                'warm-refresh-failed',
                scope: 'models/cache',
                error: error,
                stackTrace: stackTrace,
              );
            }
          });
        }
        return _returnWithSelectionReconciliation(
          _withLocalModels(visibleCached, directModels: directModels),
          deferDirectSelection: deferDirectSelectionReconciliation,
        );
      }
    } catch (error, stackTrace) {
      DebugLogger.error(
        'cache-load-failed',
        scope: 'models/cache',
        error: error,
        stackTrace: stackTrace,
      );
    }
    if (!current()) return const <Model>[];

    if (api == null) {
      DebugLogger.warning('api-missing', scope: 'models');
      _persistModelsAsync(
        const <Model>[],
        load: _loads.sinceNow(current: current),
      );
      return _returnWithSelectionReconciliation(
        _withLocalModels(const <Model>[], directModels: directModels),
        deferDirectSelection: deferDirectSelectionReconciliation,
      );
    }

    final load = _startLoad(current: current);
    final result = await AsyncValue.guard(() => _load(api, load));
    load.finish();
    if (!load.isNewest) {
      return _publishedByNewerLoad(
        _withLocalModels(const <Model>[], directModels: directModels),
      );
    }
    if (result.hasError) {
      final localModels = _withLocalModels(
        const <Model>[],
        directModels: directModels,
      );
      if (localModels.isNotEmpty) {
        return _returnWithSelectionReconciliation(
          localModels,
          deferDirectSelection: deferDirectSelectionReconciliation,
        );
      }
      _returnWithSelectionReconciliation(
        localModels,
        deferDirectSelection: deferDirectSelectionReconciliation,
      );
      Error.throwWithStackTrace(result.error!, result.stackTrace!);
    }
    final loaded = result.requireValue;
    if (loaded == null ||
        !openWebUiCacheOwnershipIsCurrent(ref, loaded.ownership)) {
      return _returnWithSelectionReconciliation(
        _withLocalModels(const <Model>[], directModels: directModels),
        deferDirectSelection: deferDirectSelectionReconciliation,
      );
    }
    return _returnWithSelectionReconciliation(
      _withLocalModels(loaded.models, directModels: directModels),
      deferDirectSelection: deferDirectSelectionReconciliation,
    );
  }

  /// What [build] returns once a newer read superseded its own: the list
  /// that read published, or [fallback] when it published none.
  Future<List<Model>> _publishedByNewerLoad(List<Model> fallback) async {
    await _loads.settled();
    final published = state;
    if (!published.isLoading && published.hasError) {
      Error.throwWithStackTrace(published.error!, published.stackTrace!);
    }
    return published.value ?? fallback;
  }

  List<Model> _returnWithSelectionReconciliation(
    List<Model> models, {
    bool deferDirectSelection = false,
  }) {
    final mergesAtReturn = _hermesDesktopMerges;
    unawaited(
      Future<void>(() {
        if (ref.mounted) {
          final reconcileTerminalDiscovery =
              _terminalDirectDiscoveryNeedsReconciliation;
          if (reconcileTerminalDiscovery) {
            _terminalDirectDiscoveryNeedsReconciliation = false;
          }
          // A gateway list merged since then is in the list published now.
          final merged = _hermesDesktopMerges != mergesAtReturn;
          _reconcileLocalSelection(
            merged ? state.value ?? models : models,
            deferDirectSelection:
                deferDirectSelection && !reconcileTerminalDiscovery,
          );
        }
      }),
    );
    return models;
  }

  void _handleDirectDiscoveryTransition(
    AsyncValue<DirectModelDiscoveryState>? previous,
    AsyncValue<DirectModelDiscoveryState> next,
  ) {
    final isInitialLoading = next.isLoading && !next.hasValue;
    if (isInitialLoading) {
      _terminalDirectDiscoveryNeedsReconciliation = false;
      return;
    }
    final wasInitialLoading =
        previous?.isLoading == true && previous?.hasValue == false;
    if (!wasInitialLoading) return;

    final discoveredModels = next.value?.models ?? const <Model>[];
    if (discoveredModels.isNotEmpty) {
      _terminalDirectDiscoveryNeedsReconciliation = false;
      return;
    }

    _terminalDirectDiscoveryNeedsReconciliation = true;
    unawaited(
      Future<void>(() {
        if (!ref.mounted ||
            !_terminalDirectDiscoveryNeedsReconciliation ||
            (state.isLoading && !state.hasValue)) {
          return;
        }
        _terminalDirectDiscoveryNeedsReconciliation = false;
        _reconcileLocalSelection(state.value ?? const <Model>[]);
      }),
    );
  }

  List<Model> _libreChatModelsKept() {
    final catalog = ref.read(libreChatModelCatalogProvider);
    return (catalog.hasError ? catalog.value : catalog.asData?.value) ??
        const <Model>[];
  }

  /// The Desktop gateway's list. A read that failed keeps the one this
  /// gateway last answered with.
  List<Model> _hermesDesktopModelsKept() {
    final service = ref.read(hermesApiServiceProvider);
    final listed = ref.read(hermesDesktopModelsProvider);
    if (listed.asData case final data?) {
      _hermesListed = (service: service, models: data.value);
      return data.value;
    }
    final last = _hermesListed;
    return listed.hasError && last != null && identical(last.service, service)
        ? last.models
        : const <Model>[];
  }

  /// Appends locally minted direct/Hermes models after the OpenWebUI list has
  /// been sanitized and persisted. Local transport models remain runtime-only.
  List<Model> _withLocalModels(
    List<Model> models, {
    List<Model>? directModels,
  }) {
    // LibreChat's models, minted for its signed-in account, while it owns
    // the Chats tab: runtime-only like Direct's and Hermes', never cached.
    // A refresh that failed keeps the list last loaded, and with it the
    // model chosen there, until a later one succeeds.
    // Read only then: reading the catalog starts its requests.
    final libreChatModels =
        ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
        ? _libreChatModelsKept()
        : const <Model>[];
    final withDirect = reconcileDirectModelsForDisplay(
      remoteModels: [
        ...sanitizeRemoteLibreChatModels(models),
        ...libreChatModels,
      ],
      directModels:
          directModels ??
          ref.read(directModelDiscoveryProvider).value?.models ??
          const <Model>[],
      registry: ref.read(directModelRegistryProvider),
    );
    final hermesConfig = ref.read(hermesConfigProvider);
    return appendHermesModelIfUsable(
      withDirect,
      hermesUsable: hermesConfig.isUsable,
      allowSyntheticHermesModel: true,
      hermesConnectionName: hermesConfig.name,
      hermesModels: hermesConfig.mode == HermesBackendMode.desktopGateway
          ? _hermesDesktopModelsKept()
          : const [],
    );
  }

  /// Where the open chat, or a pick, says what is selected, has the selection
  /// follow it once the list being put together is published.
  bool _followOpenChat() {
    if (!chatOwnsSelection(ref.container.read)) return false;
    unawaited(
      Future<void>(() {
        if (ref.mounted && chatOwnsSelection(ref.container.read)) {
          showChatModel(ref, relisted: true);
        }
      }),
    );
    return true;
  }

  /// Prevents a disabled or incomplete Hermes connection from leaving the
  /// composer bound to a transport that can no longer handle the selection.
  /// Prefer the first available OpenWebUI model; Hermes-only mode clears it.
  List<Model> _reconcileLocalSelection(
    List<Model> models, {
    bool deferDirectSelection = false,
  }) {
    if (_followOpenChat()) return models;
    final currentSelected = ref.read(selectedModelProvider);
    final modelAuth = ref.read(_modelAuthReadinessProvider);
    if (!modelAuth.authenticated) {
      final shouldReconcile = _shouldUseAccountlessModelSelection(
        isAuthenticated: false,
        isAuthLoading: modelAuth.loading,
        authStatus: modelAuth.status,
        preferredBackend: ref.read(preferredBackendProvider),
        hasApiService: ref.read(apiServiceProvider) != null,
      );
      if (!shouldReconcile) return models;

      if (deferDirectSelection &&
          currentSelected != null &&
          isLocallyMintedDirectModel(currentSelected)) {
        return models;
      }

      if (_keepsLocalModelBesideLibreChat(ref, currentSelected) ||
          _awaitsHermesDesktopList(currentSelected)) {
        return models;
      }
      final replacement = accountlessSelection(
        models: models,
        current: currentSelected,
        preferredBackend: ref.read(preferredBackendProvider),
        preferredModelId: _accountlessDefaultModelId(ref, currentSelected),
      );
      if (identical(currentSelected, replacement)) return models;

      // Rebinding the same trusted model id after discovery should preserve a
      // deliberate manual selection. Crossing transports (or clearing a stale
      // remote selection) restores automatic selection semantics.
      if (currentSelected?.id != replacement?.id) {
        ref.read(isManualModelSelectionProvider.notifier).set(false);
      }
      ref.read(selectedModelProvider.notifier).set(replacement);
      DebugLogger.warning(
        'accountless-selection-reconciled',
        scope: 'models',
        data: {
          'previousBackend': _modelBackendForDiagnostics(currentSelected),
          'replacementBackend': _modelBackendForDiagnostics(replacement),
          'source': 'reconciliation',
        },
      );
      return models;
    }

    final isLocalTransport =
        currentSelected != null &&
        (isHermesModel(currentSelected) ||
            isLibreChatModel(currentSelected) ||
            isLocallyMintedDirectModel(currentSelected));
    if (currentSelected == null || !isLocalTransport) {
      return models;
    }
    if (deferDirectSelection && isLocallyMintedDirectModel(currentSelected)) {
      return models;
    }
    if (_awaitsHermesDesktopList(currentSelected)) return models;

    final matching = models
        .where((model) => model.id == currentSelected.id)
        .firstOrNull;
    if (matching != null) {
      if (isLocallyMintedDirectModel(currentSelected)) {
        final registry = ref.read(directModelRegistryProvider);
        if (!identical(matching, currentSelected) ||
            registry.resolve(currentSelected) == null) {
          ref.read(selectedModelProvider.notifier).set(matching);
          DebugLogger.log(
            'direct-selection-rebound',
            scope: 'models',
            data: {'backend': 'direct', 'source': 'discovery'},
          );
        }
      }
      return models;
    }

    final replacement = _replacementFor(currentSelected, models);
    ref.read(isManualModelSelectionProvider.notifier).set(false);
    ref.read(selectedModelProvider.notifier).set(replacement);
    DebugLogger.warning(
      'local-selection-unavailable',
      scope: 'models',
      data: {
        'replacementBackend': _modelBackendForDiagnostics(replacement),
        'source': 'reconciliation',
      },
    );
    return models;
  }

  void _handleHermesDesktopModels(
    AsyncValue<List<Model>>? previous,
    AsyncValue<List<Model>> next,
  ) {
    if (next.isLoading) return;
    if (next.hasError) {
      DebugLogger.error(
        'desktop-discovery-failed',
        scope: 'models/hermes',
        error: next.error,
        stackTrace: next.stackTrace,
      );
    }
    _mergeHermesDesktopModels();
  }

  /// Puts the gateway's current list into the list shown. A build in flight
  /// may have read the gateway before its list arrived: merged once it lands.
  void _mergeHermesDesktopModels() {
    final listed = state;
    if (listed.isLoading) {
      unawaited(
        future.then<void>((_) {
          if (ref.mounted) _mergeHermesDesktopModels();
        }, onError: (Object _, StackTrace _) {}),
      );
      return;
    }
    // A failed load stays reported; the next build lists the gateway's.
    if (listed.hasError || !listed.hasValue) return;
    final directDiscovery = ref.read(directModelDiscoveryProvider);
    final merged = _reconcileLocalSelection(
      _withLocalModels(
        listed.requireValue
            .where(
              (model) =>
                  !isHermesModel(model) &&
                  !isLocallyMintedDirectModel(model) &&
                  !isLibreChatModel(model),
            )
            .toList(growable: false),
      ),
      deferDirectSelection:
          directDiscovery.isLoading && !directDiscovery.hasValue,
    );
    _hermesDesktopMerges++;
    _publish(merged);
    // The chosen gateway model takes the options the gateway lists now.
    final selected = ref.read(selectedModelProvider);
    if (selected == null || !isHermesModel(selected)) return;
    final fresh = merged
        .where((model) => isHermesModel(model) && model.id == selected.id)
        .firstOrNull;
    if (fresh != null && fresh != selected) {
      ref.read(selectedModelProvider.notifier).set(fresh);
    }
  }

  /// Whether [current] is a model the Desktop gateway offered and the
  /// gateway's list is on its way with none in hand (a cold start, a
  /// reconnect): it stays chosen until the list says whether it still is.
  bool _awaitsHermesDesktopList(Model? current) {
    if (current == null ||
        !isHermesModel(current) ||
        current.id == kHermesDefaultModelId) {
      return false;
    }
    final config = ref.read(hermesConfigProvider);
    if (!config.isUsable || config.mode != HermesBackendMode.desktopGateway) {
      return false;
    }
    final discovery = ref.read(hermesDesktopModelsProvider);
    return discovery.isLoading && discovery.asData == null;
  }

  void _clearHermesSelection() {
    if (_followOpenChat()) return;
    final currentSelected = ref.read(selectedModelProvider);
    if (currentSelected == null || !isHermesModel(currentSelected)) return;

    ref.read(isManualModelSelectionProvider.notifier).set(false);
    ref.read(selectedModelProvider.notifier).clear();
    DebugLogger.warning('hermes-selection-unavailable', scope: 'models');
  }

  /// Reads the list again. A read already under way, which may have asked
  /// before the server's list changed, is superseded rather than joined.
  /// Completes once the newest read has finished.
  Future<void> refresh() => _read(_ListRead.changed);

  ListLoad _startLoad({bool Function()? current}) {
    _loadSession = _listSession;
    return _loads.start(current: current);
  }

  Future<void> _read(_ListRead why) async {
    _retryOwnership = null;
    final load = _startLoad();
    try {
      await _refresh(load, why);
    } finally {
      load.finish();
    }
    await _loads.settled();
  }

  /// Reads the list again behind the one shown, for somebody who looks at it:
  /// once it is a minute old where a picker opens, at once where they [asked]
  /// for it (Sync Now, pulling down). Joins only a read for this session that
  /// is under way or begins while the list is put together, asks nothing while
  /// the device is offline, and never throws: a failed read leaves the list.
  Future<void> readAgain({bool asked = false}) async {
    try {
      if (ref.read(reviewerModeProvider) || !ref.read(isOnlineProvider)) return;
      final ended = _loads.ended;
      if (state.isLoading) await future.then((_) {}, onError: (Object _) {});
      if (_loads.started > ended && _loadSession == _listSession) {
        return await _loads.settled();
      }
      if (!asked && _isFresh) return;
      await _read(_ListRead.again);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'read-again-failed',
        scope: 'models',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Whose lists are read: the account in charge, as it is signed in.
  Object get _listSession {
    final kind = ref.read(primaryAccountKindProvider);
    return (
      kind,
      kind == PrimaryAccountKind.libreChat
          ? ref.read(libreChatApiServiceProvider)
          : ref.read(openWebUiAuthSessionEpochProvider),
    );
  }

  /// Never while the account's server shows no model: it may be starting.
  bool get _isFresh {
    final asked = _askedFor;
    return asked != null &&
        asked.session == _listSession &&
        clock.now().difference(asked.at) < _listFreshFor &&
        (_showsServerModels ||
            ref.read(primaryAccountKindProvider) ==
                PrimaryAccountKind.libreChat ||
            !_openWebUiAccountInUse(ref.read));
  }

  bool get _showsServerModels =>
      state.value?.any((model) => ModelService.of(model).isOpenWebUi) ?? false;

  void _noteAsked() => _askedFor = (at: clock.now(), session: _listSession);

  /// Whether an empty answer of [owner]'s server waits before it is taken. A
  /// server that is starting answers with nothing until its own model
  /// providers are there, so one that had models is asked once more, and that
  /// answer is taken.
  bool _holdsEmpty(OpenWebUiCacheOwnershipSnapshot owner) {
    final held = _heldEmpty;
    if (held != null && _sameModelCacheOwnership(held.owner, owner)) {
      return held.timer.isActive;
    }
    if (!_showsServerModels) return false;
    held?.timer.cancel();
    _heldEmpty = (
      owner: owner,
      timer: Timer(_emptyListWait, () {
        if (ref.mounted && openWebUiCacheOwnershipIsCurrent(ref, owner)) {
          unawaited(readAgain(asked: true));
        }
      }),
    );
    return true;
  }

  /// The server can return without any device connectivity change. Only
  /// retry the failed catalog, leaving other transports alone.
  Future<void> retryAfterPull() async {
    final owner = _retryOwnership;
    if (owner == null ||
        !openWebUiCacheOwnershipIsCurrent(ref, owner) ||
        ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat ||
        ref.read(reviewerModeProvider)) {
      return;
    }
    _retryOwnership = null;
    final load = _startLoad();
    try {
      await _refreshOpenWebUi(owner.api, load, _ListRead.behindCache);
    } finally {
      load.finish();
    }
  }

  Future<void> _refresh(ListLoad load, _ListRead why) async {
    if (ref.read(reviewerModeProvider)) {
      state = AsyncData<List<Model>>(_reconcileLocalSelection(_demoModels));
      return;
    }
    _noteAsked();
    // Reading again shares what is under way; a change starts it over.
    final again = why == _ListRead.again;
    final direct = ref.read(directModelDiscoveryProvider);
    final readingDirect =
        direct.isLoading || (direct.value?.isRefreshing ?? false);
    if (!(again && readingDirect)) {
      await ref.read(directModelDiscoveryProvider.notifier).refresh();
    }
    if (!ref.mounted || !load.isNewest) return;
    final hermesConfig = ref.read(hermesConfigProvider);
    if (hermesConfig.isUsable &&
        hermesConfig.mode == HermesBackendMode.desktopGateway) {
      // Asked again but not waited for: its list joins when it arrives.
      if (!(again && ref.read(hermesDesktopModelsProvider).isLoading)) {
        ref.invalidate(hermesDesktopModelsProvider);
      }
    }
    // LibreChat's catalog is fetched again too: models, agents or specs
    // added on the server since show up without restarting.
    if (ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
      if (!(again && ref.read(libreChatModelCatalogProvider).isLoading)) {
        ref.invalidate(libreChatModelCatalogProvider);
      }
      try {
        await ref.read(libreChatModelCatalogProvider.future);
      } catch (error, stackTrace) {
        DebugLogger.error(
          'catalog-refresh-failed',
          scope: 'models/librechat',
          error: error,
          stackTrace: stackTrace,
        );
      }
      // Switching the primary account while the catalog loaded rebuilt the
      // list for the new account already; this refresh's list is stale.
      if (!ref.mounted ||
          !load.isNewest ||
          ref.read(primaryAccountKindProvider) !=
              PrimaryAccountKind.libreChat) {
        return;
      }
      // Open WebUI is parked while LibreChat is in charge: the list is the
      // app's own transports and the catalog just fetched. Applied here as
      // well, since a refresh while auth settles keeps the list it has.
      state = AsyncData<List<Model>>(
        _reconcileLocalSelection(_withLocalModels(const <Model>[])),
      );
    }
    final modelAuth = ref.read(_modelAuthReadinessProvider);
    if (!modelAuth.authenticated && _modelAuthIsPending(modelAuth)) {
      // An explicit refresh during login/revalidation is deferred. This keeps
      // the current in-memory list intact without treating retained or
      // candidate credentials as permission to touch OpenWebUI cache/API data.
      return;
    }
    if (!_modelAuthRetainsOpenWebUiSession(modelAuth)) {
      final models = _withLocalModels(const <Model>[]);
      state = AsyncData<List<Model>>(_reconcileLocalSelection(models));
      // Keep locally minted transport models runtime-only.
      _persistModelsAsync(const <Model>[], load: load);
      return;
    }
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      state = AsyncData<List<Model>>(
        _reconcileLocalSelection(_withLocalModels(const <Model>[])),
      );
      _persistModelsAsync(const <Model>[], load: load);
      return;
    }
    await _refreshOpenWebUi(api, load, why);
  }

  Future<void> _refreshOpenWebUi(
    ApiService api,
    ListLoad load,
    _ListRead why,
  ) async {
    final result = await AsyncValue.guard(() => _load(api, load, why));
    if (!ref.mounted || !load.isNewest) return;
    final loaded = result.value;
    if (result.hasValue &&
        (loaded == null ||
            !openWebUiCacheOwnershipIsCurrent(ref, loaded.ownership))) {
      return;
    }
    final withLocal = result.whenData(
      (owned) => _reconcileLocalSelection(_withLocalModels(owned!.models)),
    );
    if (withLocal.hasError) {
      if (why == _ListRead.again && state.hasValue) return;
      _shownWith = null;
      final owner = _retryOwnership;
      if (owner != null &&
          _sameModelCacheOwnership(_warmRefreshOwnership, owner) &&
          openWebUiCacheOwnershipIsCurrent(ref, owner) &&
          state.hasValue) {
        return;
      }
      final selected = ref.read(selectedModelProvider);
      final preserveRemoteSelection =
          selected != null &&
          !isHermesModel(selected) &&
          !isLocallyMintedDirectModel(selected);
      if (preserveRemoteSelection) {
        // A transient OpenWebUI refresh failure must not replace an active
        // server model with the first standalone transport model.
        state = withLocal;
      } else {
        final localModels = _reconcileLocalSelection(
          _withLocalModels(const <Model>[]),
        );
        state = localModels.isEmpty
            ? withLocal
            : AsyncData<List<Model>>(localModels);
      }
    } else {
      _publish(withLocal.requireValue);
    }

    if (_followOpenChat()) return;

    // Update selected model with fresh data (e.g., filters) if it exists
    // in the new models list
    final currentState = state;
    if (currentState.hasValue) {
      final freshModels = currentState.value!;
      final currentSelected = ref.read(selectedModelProvider);
      if (currentSelected != null) {
        // A coding agent is listed by its terminal, never in this list.
        // terminalAgentSelectionGuardProvider drops it when its terminal is
        // switched or the server stops offering it.
        if (currentSelected.isHidden ||
            isTerminalAgentModel(currentSelected) ||
            _awaitsHermesDesktopList(currentSelected)) {
          return;
        }
        try {
          final freshModel = freshModels.firstWhere(
            (m) => m.id == currentSelected.id,
          );
          // Update selected model with fresh data (filters, etc.)
          if (freshModel != currentSelected) {
            ref.read(selectedModelProvider.notifier).set(freshModel);
            DebugLogger.log(
              'selected-model-refreshed',
              scope: 'models',
              data: {
                'backend': _modelBackendForDiagnostics(freshModel),
                'filters': freshModel.filters?.length ?? 0,
                'source': 'refresh',
              },
            );
          }
        } catch (_) {
          final replacement = _replacementFor(currentSelected, freshModels);
          ref.read(isManualModelSelectionProvider.notifier).set(false);
          ref.read(selectedModelProvider.notifier).set(replacement);
          DebugLogger.warning(
            'selected-model-unavailable',
            scope: 'models',
            data: {
              'previousBackend': _modelBackendForDiagnostics(currentSelected),
              'replacementBackend': _modelBackendForDiagnostics(replacement),
              'source': 'refresh',
            },
          );
        }
      }
    }
  }

  Model? _replacementFor(Model current, List<Model> models) =>
      replacementForUnavailableLocalModel(
        models: models,
        current: current,
        automatic: automaticModelAmong(
          models,
          preferred: ref.read(preferredBackendProvider),
          openWebUiAccount: _openWebUiAccountInUse(ref.read),
          openWebUiHasNone: openWebUiHasNone,
        ),
      );

  /// The server's list, or null when it is not to be taken: another read or
  /// account came, or it is an empty one that is asked about again.
  Future<_OwnedModels?> _load(
    ApiService api,
    ListLoad load, [
    _ListRead why = _ListRead.changed,
  ]) async {
    final ownership = captureOpenWebUiCacheOwnership(
      ref,
      api: api,
      requireAuthenticated: false,
    );
    if (ownership == null) return null;
    _retryOwnership = null;
    try {
      DebugLogger.log('fetch-start', scope: 'models');
      // The hidden ones too, which tell a list without entries from others.
      final models = await api.getModels(includeHidden: true);
      if (!load.isNewest || !openWebUiCacheOwnershipIsCurrent(ref, ownership)) {
        return null;
      }
      final visibleModels = sanitizeRemoteHermesModels(
        sanitizeRemoteDirectModels(_visibleModels(models)),
      );
      DebugLogger.log(
        'fetch-ok',
        scope: 'models',
        data: {
          'count': visibleModels.length,
          'hidden': models.length - visibleModels.length,
        },
      );
      _warmRefreshOwnership = ownership;
      if (models.isEmpty &&
          why != _ListRead.changed &&
          _holdsEmpty(ownership)) {
        return null;
      }
      _heldEmpty?.timer.cancel();
      _heldEmpty = null;
      _answered = (
        owner: ownership,
        saidNone: models.isEmpty,
        models: models,
        at: clock.now(),
      );
      ref.read(serverModelsReadAtProvider.notifier).set(_answered!.at);
      _persistModelsAsync(visibleModels, ownership: ownership, load: load);
      return (models: visibleModels, ownership: ownership);
    } catch (e, stackTrace) {
      if (!load.isNewest || !openWebUiCacheOwnershipIsCurrent(ref, ownership)) {
        return null;
      }
      if (_answered case final last?) {
        _answered = (
          owner: last.owner,
          saidNone: false,
          models: last.models,
          at: last.at,
        );
      }
      final status = e is DioException ? e.response?.statusCode : null;
      if ((status == null || status >= 500) &&
          ErrorRecoveryPolicy().isRetryable(e)) {
        _retryOwnership = ownership;
      }
      DebugLogger.error(
        'fetch-failed',
        scope: 'models',
        error: e,
        stackTrace: stackTrace,
      );

      // If models endpoint returns 403, this should now clear auth token
      // and redirect user to login since it's marked as a core endpoint
      if (e.toString().contains('403')) {
        DebugLogger.warning('endpoint-403', scope: 'models');
      }
      // Preserve an existing selection on transient refresh failures. Returning
      // an empty list here makes the synthetic Hermes model look like the only
      // successful result and can silently switch an OpenWebUI conversation.
      rethrow;
    }
  }

  List<Model> _visibleModels(List<Model> models) {
    if (models.isEmpty) return const <Model>[];
    return models.where((model) => !model.isHidden).toList();
  }

  /// Writes [models] to the cache for [load] ([ListLoad.write]).
  void _persistModelsAsync(
    List<Model> models, {
    OpenWebUiCacheOwnershipSnapshot? ownership,
    required ListLoad load,
  }) {
    bool owned() =>
        ownership == null || openWebUiCacheOwnershipIsCurrent(ref, ownership);
    if (!owned()) return;
    final storage = ref.read(optimizedStorageServiceProvider);
    final write = load.write(() async {
      if (owned()) await storage.saveLocalModels(models);
    });
    unawaited(
      write.onError((error, stack) {
        DebugLogger.error(
          'Failed to persist models to cache',
          scope: 'models/cache',
          error: error,
          stackTrace: stack,
        );
      }),
    );
  }
}

typedef _OwnedModels = ({
  List<Model> models,
  OpenWebUiCacheOwnershipSnapshot ownership,
});

/// LibreChat's catalog while LibreChat is the preferred backend, and
/// nothing otherwise, so choosing a model elsewhere never builds LibreChat's
/// session or fetches its catalog.
final _preferredLibreChatCatalogProvider = Provider<AsyncValue<List<Model>>>((
  ref,
) {
  if (ref.watch(preferredBackendProvider) != PreferredBackend.libreChat) {
    return const AsyncData<List<Model>>(<Model>[]);
  }
  return ref.watch(libreChatModelCatalogProvider);
});

@Riverpod(keepAlive: true)
class SelectedModel extends _$SelectedModel {
  bool _authenticatedDefaultRestoreScheduled = false;
  bool _accountChanged = false;
  String? _lastSessionKey;
  bool _accountlessBackendReconciliationPending = false;

  @override
  Model? build() {
    // This provider is consumed before auth and secure Hermes secrets finish
    // hydrating on a cold start. Reconcile again when either one settles;
    // callers such as the chat page only await defaultModelProvider once.
    ref.listen<_ModelAuthReadiness>(_modelAuthReadinessProvider, (
      previous,
      next,
    ) {
      if (next.authenticated) {
        _scheduleAuthenticatedDefaultRestore();
      } else {
        _restorePrimaryAccountlessSelection();
      }
    });
    ref.listen<PreferredBackend>(preferredBackendProvider, (previous, next) {
      _accountlessBackendReconciliationPending =
          next == PreferredBackend.direct ||
          next == PreferredBackend.hermes ||
          next == PreferredBackend.libreChat;
      _schedulePrimaryAccountlessRestore();
      // Signing in makes Open WebUI the preferred one only afterwards.
      if (ref.read(_modelAuthReadinessProvider).authenticated) {
        _scheduleAuthenticatedDefaultRestore();
      }
    });
    // LibreChat's models arrive once its account is signed in and its
    // catalog loads; a LibreChat primary picks among them then.
    ref.listen<AsyncValue<List<Model>>>(
      _preferredLibreChatCatalogProvider,
      (previous, next) => _schedulePrimaryAccountlessRestore(),
    );
    ref.listen<bool>(
      hermesConfigProvider.select((config) => config.isUsable),
      (previous, next) => _schedulePrimaryAccountlessRestore(),
    );
    // A Hermes selection belongs to the active saved connection: its synthetic
    // model carries that connection's name, and a Desktop model may not exist
    // on another gateway. Follow switches and renames with the new
    // connection's default agent.
    ref.listen<(String?, String?)>(
      hermesConfigProvider.select(
        (config) => (config.connectionId, config.name),
      ),
      (previous, next) {
        final selected = state;
        if (previous == next ||
            next.$1 == null ||
            selected == null ||
            !isHermesModel(selected)) {
          return;
        }
        // A rename keeps a chosen Desktop model; only the default agent's
        // label changes.
        final switched = previous?.$1 != next.$1;
        if (switched || selected.id == kHermesDefaultModelId) {
          state = hermesSyntheticModel(name: next.$2);
        }
      },
    );
    ref.listen<AsyncValue<DirectModelDiscoveryState>>(
      directModelDiscoveryProvider,
      (previous, next) => _schedulePrimaryAccountlessRestore(),
    );
    ref.listen<ApiService?>(apiServiceProvider, (previous, next) {
      if (next != null) _scheduleAuthenticatedDefaultRestore();
    });
    ref.listen<String?>(openWebUiSessionKeyProvider, (previous, next) {
      // Changing accounts signs out in between, which leaves no key.
      _lastSessionKey = previous ?? _lastSessionKey;
      if (previous != next &&
          ref.read(_modelAuthReadinessProvider).authenticated) {
        _accountChanged = _lastSessionKey != null && _lastSessionKey != next;
        _scheduleAuthenticatedDefaultRestore();
      }
    });

    final initialDecision = _primaryAccountlessDecision(current: null);
    if (initialDecision.shouldReconcile &&
        ref.read(isManualModelSelectionProvider)) {
      // User-scoped sign-out cleanup invalidates the selected model but not the
      // manual-selection bit. Once selection is rebuilt automatically, that
      // bit must not later suppress an authenticated OpenWebUI default.
      unawaited(
        Future<void>.microtask(() {
          if (ref.mounted) {
            ref.read(isManualModelSelectionProvider.notifier).set(false);
          }
        }),
      );
    }
    return initialDecision.model;
  }

  ({bool shouldReconcile, Model? model}) _primaryAccountlessDecision({
    required Model? current,
  }) {
    // Sign-out cleanup invalidates user-scoped model state after auth settles.
    // A retained OpenWebUI server must not make that cleanup erase the primary
    // accountless transport that the router has already admitted to chat.
    final preferredBackend = ref.read(preferredBackendProvider);
    if (preferredBackend != PreferredBackend.hermes &&
        preferredBackend != PreferredBackend.direct &&
        preferredBackend != PreferredBackend.libreChat) {
      return (shouldReconcile: false, model: null);
    }

    final modelAuth = ref.read(_modelAuthReadinessProvider);
    if (modelAuth.authenticated || modelAuth.loading) {
      return (shouldReconcile: false, model: null);
    }
    if (modelAuth.status == AuthStatus.initial ||
        modelAuth.status == AuthStatus.loading ||
        modelAuth.status == AuthStatus.authenticated) {
      return (shouldReconcile: false, model: null);
    }

    if (preferredBackend == PreferredBackend.libreChat) {
      if (_keepsLocalModelBesideLibreChat(ref, current)) {
        return (shouldReconcile: true, model: current);
      }
      final catalog = ref.read(libreChatModelCatalogProvider);
      if (!catalog.hasValue) return (shouldReconcile: false, model: null);
      return (
        shouldReconcile: true,
        model: accountlessSelection(
          models: catalog.requireValue,
          current: current,
          preferredBackend: preferredBackend,
          preferredModelId: _accountlessDefaultModelId(ref, current),
        ),
      );
    }

    if (preferredBackend == PreferredBackend.hermes) {
      final hermesConfig = ref.read(hermesConfigProvider);
      if (!hermesConfig.isUsable) {
        // A false value can be the initial secure-secret hydration state.
        // Models owns clearing a connection that is definitively unusable.
        return (shouldReconcile: false, model: null);
      }
      return (
        shouldReconcile: true,
        model: current != null && isHermesModel(current)
            ? current
            : hermesSyntheticModel(name: hermesConfig.name),
      );
    }

    final discovery = ref.read(directModelDiscoveryProvider);
    if (discovery.isLoading && !discovery.hasValue) {
      return (shouldReconcile: false, model: null);
    }
    final registry = ref.read(directModelRegistryProvider);
    final trustedModels = (discovery.value?.models ?? const <Model>[])
        .where((model) => registry.resolve(model) != null)
        .toList(growable: false);
    return (
      shouldReconcile: true,
      model: accountlessSelection(
        models: trustedModels,
        current: current,
        preferredBackend: preferredBackend,
        preferredModelId:
            current != null && ref.read(isManualModelSelectionProvider)
            ? null
            : ref.read(appSettingsProvider).defaultModel,
      ),
    );
  }

  void _schedulePrimaryAccountlessRestore() {
    unawaited(
      Future<void>.microtask(() {
        if (!ref.mounted) return;
        _restorePrimaryAccountlessSelection();
      }),
    );
  }

  void _restorePrimaryAccountlessSelection() {
    if (!ref.mounted) return;
    // Another primary backend, just chosen, takes over from a pick made in a
    // new chat, but not from a chat.
    if (chatOwnsSelection(ref.container.read) &&
        (!_accountlessBackendReconciliationPending ||
            ref.read(activeConversationProvider) != null)) {
      showChatModel(ref);
      return;
    }
    final current = state;
    if (current != null && ref.read(isManualModelSelectionProvider)) {
      final preferredBackend = ref.read(preferredBackendProvider);
      final manualSelectionIsUsable =
          ref.read(reviewerModeProvider) ||
          switch (preferredBackend) {
            PreferredBackend.direct =>
              isLocallyMintedDirectModel(current) &&
                  ref.read(directModelRegistryProvider).resolve(current) !=
                      null,
            PreferredBackend.hermes =>
              isHermesModel(current) && ref.read(hermesConfigProvider).isUsable,
            PreferredBackend.libreChat =>
              (isLibreChatModel(current) &&
                      (ref
                              .read(libreChatModelCatalogProvider)
                              .asData
                              ?.value
                              .any((model) => identical(model, current)) ??
                          false)) ||
                  _localModelStillSends(ref, current),
            _ => false,
          };
      if (manualSelectionIsUsable &&
          (!_accountlessBackendReconciliationPending ||
              _matchesPreferredBackend(current, preferredBackend))) {
        _accountlessBackendReconciliationPending = false;
        return;
      }
    }
    final decision = _primaryAccountlessDecision(current: current);
    if (!decision.shouldReconcile) return;
    final replacement = decision.model;
    final currentBindingIsValid =
        current != null &&
        isLocallyMintedDirectModel(current) &&
        ref.read(directModelRegistryProvider).resolve(current) != null;
    if (current == null && replacement == null) return;
    if (current != null &&
        replacement != null &&
        current.id == replacement.id &&
        (!isLocallyMintedDirectModel(replacement) || currentBindingIsValid)) {
      _accountlessBackendReconciliationPending = false;
      return;
    }

    if (current?.id != replacement?.id) {
      ref.read(isManualModelSelectionProvider.notifier).set(false);
    }
    state = replacement;
    _accountlessBackendReconciliationPending = false;
    DebugLogger.warning(
      'primary-accountless-selection-restored',
      scope: 'models/default',
      data: {
        'previousBackend': _modelBackendForDiagnostics(current),
        'replacementBackend': _modelBackendForDiagnostics(replacement),
        'source': 'reconciliation',
      },
    );
  }

  void _scheduleAuthenticatedDefaultRestore() {
    if (_authenticatedDefaultRestoreScheduled) return;
    _authenticatedDefaultRestoreScheduled = true;
    unawaited(
      Future<void>.microtask(() {
        _authenticatedDefaultRestoreScheduled = false;
        final accountChanged = _accountChanged;
        _accountChanged = false;
        if (!ref.mounted) return;
        dropUnpicked(accountChanged: accountChanged);
        final current = state;
        final staleLocalTransport =
            current != null &&
            (isHermesModel(current) ||
                isLibreChatModel(current) ||
                isLocallyMintedDirectModel(current));
        if (current != null && !staleLocalTransport) return;
        final auth = ref.read(_modelAuthReadinessProvider);
        if (!auth.authenticated || ref.read(apiServiceProvider) == null) return;

        // A background saved-credential login can finish after an earlier
        // one-shot read cached null. Force a fresh authenticated resolution.
        // Dispatch instead of awaiting so a later token/session transition can
        // invalidate this attempt and immediately start the authoritative one.
        ref.invalidate(defaultModelProvider);
        final restore = ref.read(defaultModelProvider.future);
        unawaited(
          restore.then<void>(
            (_) {},
            onError: (Object error, StackTrace stackTrace) {
              if (!ref.mounted) return;
              DebugLogger.error(
                'authenticated-default-restore-failed',
                scope: 'models/default',
                error: error,
                stackTrace: stackTrace,
              );
            },
          ),
        );
      }),
    );
  }

  /// Clears a model nobody picked for a new chat of the account signed in,
  /// before the default is known, unless it could be that default: another
  /// service's only by the rule ([automaticModel]) or as the Default Model in
  /// Settings, and the server's own, a Direct one it relays included, unless
  /// [accountChanged].
  void dropUnpicked({bool accountChanged = false}) {
    final current = state;
    if (current == null ||
        ref.read(reviewerModeProvider) ||
        ref.read(isManualModelSelectionProvider) ||
        ref.read(activeConversationProvider) != null) {
      return;
    }
    if (ModelService.of(current).isOpenWebUi ||
        directBindingOf(current)?.source == DirectModelSource.openWebUi) {
      if (accountChanged) clear();
      return;
    }
    final listed = ref.read(modelsProvider).value ?? [current];
    if (ref.read(_modelAuthReadinessProvider).authenticated &&
        current.id != ref.read(appSettingsProvider).defaultModel &&
        automaticModel(ref.read, listed)?.id != current.id) {
      clear();
    }
  }

  void set(Model? model, {bool allowHidden = false}) {
    final next = model?.isHidden == true && !allowHidden ? null : model;
    // First: who hears of the selection asks what is picked.
    ref.read(isManualModelSelectionProvider.notifier)._model = next;
    state = next;
  }

  /// An automatic choice of [model]: a default, or what a new list leaves. It
  /// is taken where nothing else decides; for a chat with a model of its own
  /// it is only what may stand in for one that is gone.
  void offer(Model? model) => chatOwnsSelection(ref.container.read)
      ? showChatModel(ref, standIn: (model: model))
      : set(model);

  /// Shows what the open chat uses.
  void show(Model? model) => state = model;

  void clear() => state = null;
}
