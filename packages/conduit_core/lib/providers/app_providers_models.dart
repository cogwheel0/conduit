part of 'app_providers.dart';

// Model providers
@visibleForTesting
List<Model> appendHermesModelIfUsable(
  List<Model> models, {
  required bool hermesUsable,
  bool allowSyntheticHermesModel = true,
  List<Model> hermesModels = const [],
  String? hermesConnectionName,
}) {
  final directModels = models.where(isLocallyMintedDirectModel);
  final libreChatModels = models.where(isLibreChatModel);
  final safeModels = sanitizeRemoteLibreChatModels(
    sanitizeRemoteHermesModels(sanitizeRemoteDirectModels(models)),
  );
  return hermesUsable
      ? <Model>[
          ...safeModels,
          ...directModels,
          ...libreChatModels,
          if (allowSyntheticHermesModel)
            hermesSyntheticModel(name: hermesConnectionName),
          ...hermesModels,
        ]
      : <Model>[...safeModels, ...directModels, ...libreChatModels];
}

bool _sameModelCacheOwnership(
  OpenWebUiCacheOwnershipSnapshot? previous,
  OpenWebUiCacheOwnershipSnapshot next,
) =>
    previous != null &&
    identical(previous.api, next.api) &&
    previous.serverId == next.serverId &&
    previous.activeServerId == next.activeServerId &&
    identical(previous.authSessionEpoch, next.authSessionEpoch) &&
    sameOpenWebUiSession(previous.authToken, next.authToken) &&
    previous.authenticated == next.authenticated &&
    previous.databaseAccessPhase == next.databaseAccessPhase &&
    previous.certifiedDatabaseServerId == next.certifiedDatabaseServerId &&
    previous.rawActiveServerId == next.rawActiveServerId;

String _modelBackendForDiagnostics(Model? model) {
  if (model == null) return 'none';
  if (isLocallyMintedDirectModel(model)) return 'direct';
  if (isHermesModel(model)) return 'hermes';
  if (isLibreChatModel(model)) return 'librechat';
  return 'openwebui';
}

/// How long a send with no model picked waits for the default once the models
/// are listed, and a shared file for its new chat's: more than the three
/// seconds the default itself gives the server before it takes the one last
/// used on this device.
const kDefaultModelWait = Duration(seconds: 5);

/// The model a send takes when none is picked: the default model's answer,
/// waited for, which is also what the chat's header shows. With LibreChat in
/// charge, its catalog is waited for first. Null when there is none to take,
/// it can't be worked out, or a server that listed its models doesn't name its
/// default in time; the header still shows it when it comes.
///
/// An open Hermes chat takes no default but goes on with its gateway's model,
/// also before that is listed: whether Hermes can take the turn is asked of
/// Hermes itself, which waits for its saved secrets.
Future<Model?> modelForUnpickedSend(
  T Function<T>(ProviderListenable<T> provider) read,
) async {
  if (isNativeHermesConversation(read(activeConversationProvider))) {
    return hermesChatModelNow(read);
  }
  if (read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
    try {
      await read(libreChatModelCatalogProvider.future);
    } catch (_) {
      // A refresh that failed keeps the models it last listed: one of
      // those is taken, when there are any.
    }
  }
  final answer = read(defaultModelProvider.future);
  if (!read(modelsProvider.notifier).openWebUiHasAnswered) {
    try {
      // Reading an account's first list has limits of its own.
      await Future.any<Object?>([answer, read(modelsProvider.future)]);
    } catch (_) {
      // Without a list the default may still have an answer.
    }
  }
  try {
    return await answer.timeout(kDefaultModelWait);
  } catch (error, stackTrace) {
    DebugLogger.error(
      'default-for-send-failed',
      scope: 'models/default',
      error: error,
      stackTrace: stackTrace,
    );
    return null;
  }
}

/// The model a Hermes session's chat goes on with when none is selected: the
/// first Hermes one listed ([hermesSessionChatModel]), else the connection's
/// agent, which is not listed until Hermes is ready.
Model hermesChatModelNow(
  T Function<T>(ProviderListenable<T> provider) read,
) =>
    hermesSessionChatModel(read(modelsProvider).value ?? const <Model>[]) ??
    hermesSyntheticModel(name: read(hermesConfigProvider).name);

/// The one of [models] to use where nobody picked one and no default is set:
/// the first of the [preferred] backend, or with an Open WebUI account in use
/// ([openWebUiAccount]) the first of its server.
///
/// An account's chats never go to another service unasked: only when its
/// server's last answer was that it has no models ([openWebUiHasNone]) does
/// another service's stand in, as the default everyone sees.
Model? automaticModelAmong(
  Iterable<Model> models, {
  required PreferredBackend preferred,
  required bool openWebUiAccount,
  required bool openWebUiHasNone,
}) {
  final own = _modelForPreferredBackend(models, preferred);
  if (own != null || preferred == PreferredBackend.libreChat) return own;
  if (openWebUiAccount) {
    final servers = models
        .where((model) => ModelService.of(model).isOpenWebUi)
        .firstOrNull;
    if (servers != null || !openWebUiHasNone) return servers;
    return models.firstOrNull;
  }
  return switch (preferred) {
    PreferredBackend.owui || PreferredBackend.unset => models.firstOrNull,
    _ => null,
  };
}

/// [automaticModelAmong] for the account and backend in use now.
Model? automaticModel(
  T Function<T>(ProviderListenable<T> provider) read,
  Iterable<Model> models,
) {
  if (models.isEmpty) return null;
  final libreChat =
      read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat;
  if (!libreChat && read(reviewerModeProvider)) return models.first;
  return automaticModelAmong(
    models,
    preferred: libreChat
        ? PreferredBackend.libreChat
        : read(preferredBackendProvider),
    openWebUiAccount: !libreChat && _openWebUiAccountInUse(read),
    openWebUiHasNone: read(modelsProvider.notifier).openWebUiHasNone,
  );
}

/// Signed in to Open WebUI, or not known to be signed out.
bool _openWebUiAccountInUse(
  T Function<T>(ProviderListenable<T> provider) read,
) {
  final auth = read(_modelAuthReadinessProvider);
  return !_shouldUseAccountlessModelSelection(
    isAuthenticated: auth.authenticated,
    isAuthLoading: auth.loading,
    authStatus: auth.status,
    preferredBackend: read(preferredBackendProvider),
    hasApiService: read(apiServiceProvider) != null,
  );
}

@Riverpod(keepAlive: true)
class Models extends _$Models {
  bool _terminalDirectDiscoveryNeedsReconciliation = false;
  int _hermesDesktopMerges = 0;
  final ListLoads _loads = ListLoads();
  OpenWebUiCacheOwnershipSnapshot? _warmRefreshOwnership;
  OpenWebUiCacheOwnershipSnapshot? _retryOwnership;
  ({OpenWebUiCacheOwnershipSnapshot owner, bool saidNone})? _answered;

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
      return _demoModels();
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
              await refresh();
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

    final load = _loads.start(current: current);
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
          ? ref.read(hermesDesktopModelsProvider).asData?.value ?? const []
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
    state = AsyncData<List<Model>>(merged);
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
  Future<void> refresh() async {
    _retryOwnership = null;
    final load = _loads.start();
    try {
      await _refresh(load);
    } finally {
      load.finish();
    }
    await _loads.settled();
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
    final load = _loads.start();
    try {
      await _refreshOpenWebUi(owner.api, load);
    } finally {
      load.finish();
    }
  }

  Future<void> _refresh(ListLoad load) async {
    if (ref.read(reviewerModeProvider)) {
      state = AsyncData<List<Model>>(_reconcileLocalSelection(_demoModels()));
      return;
    }
    await ref.read(directModelDiscoveryProvider.notifier).refresh();
    if (!ref.mounted || !load.isNewest) return;
    final hermesConfig = ref.read(hermesConfigProvider);
    if (hermesConfig.isUsable &&
        hermesConfig.mode == HermesBackendMode.desktopGateway) {
      // Asked again but not waited for: its list joins when it arrives.
      ref.invalidate(hermesDesktopModelsProvider);
    }
    // LibreChat's catalog is fetched again too: models, agents or specs
    // added on the server since show up without restarting.
    if (ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
      ref.invalidate(libreChatModelCatalogProvider);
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
    await _refreshOpenWebUi(api, load);
  }

  Future<void> _refreshOpenWebUi(ApiService api, ListLoad load) async {
    final result = await AsyncValue.guard(() => _load(api, load));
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
      state = withLocal;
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

  Future<_OwnedModels?> _load(ApiService api, ListLoad load) async {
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
      _answered = (owner: ownership, saidNone: models.isEmpty);
      _persistModelsAsync(visibleModels, ownership: ownership, load: load);
      return (models: visibleModels, ownership: ownership);
    } catch (e, stackTrace) {
      if (!load.isNewest || !openWebUiCacheOwnershipIsCurrent(ref, ownership)) {
        return null;
      }
      if (_answered case final last?) {
        _answered = (owner: last.owner, saidNone: false);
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

  List<Model> _demoModels() => const [
    Model(
      id: 'demo/gemma-2-mini',
      name: 'Gemma 2 Mini (Demo)',
      description: 'Demo model for reviewer mode',
      isMultimodal: true,
      supportsStreaming: true,
      supportedParameters: ['max_tokens', 'stream'],
    ),
    Model(
      id: 'demo/llama-3-8b',
      name: 'Llama 3 8B (Demo)',
      description: 'Fast text model for demo',
      isMultimodal: false,
      supportsStreaming: true,
      supportedParameters: ['max_tokens', 'stream'],
    ),
  ];
}

/// Whether [model] is a Direct or Hermes model that can still send.
bool _localModelStillSends(Ref ref, Model model) =>
    (isLocallyMintedDirectModel(model) &&
        ref.read(directModelRegistryProvider).resolve(model) != null) ||
    (isHermesModel(model) && ref.read(hermesConfigProvider).isUsable);

/// Whether [current], a Direct or Hermes model, stays selected while
/// LibreChat owns the Chats tab: they stay on offer beside LibreChat's
/// models, so one the user chose, or the open chat's, stays while it can
/// still send.
bool _keepsLocalModelBesideLibreChat(Ref ref, Model? current) =>
    current != null &&
    ref.read(preferredBackendProvider) == PreferredBackend.libreChat &&
    _localModelStillSends(ref, current) &&
    (ref.read(isManualModelSelectionProvider) ||
        ref.read(activeConversationProvider) != null);

/// What takes the place of [current], a selected model that is no longer
/// listed: another of its service, else the [automatic] one. A missing Open
/// WebUI model (its list failed to load, or it was removed) is replaced only
/// by another of its server's.
@visibleForTesting
Model? replacementForUnavailableLocalModel({
  required Iterable<Model> models,
  required Model current,
  required Model? automatic,
}) {
  final service = ModelService.of(current);
  return models
          .where((model) => ModelService.of(model) == service)
          .firstOrNull ??
      (service.isOpenWebUi ? null : automatic);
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
    state = model?.isHidden == true && !allowHidden ? null : model;
    ref.read(isManualModelSelectionProvider.notifier)._model = state;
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
