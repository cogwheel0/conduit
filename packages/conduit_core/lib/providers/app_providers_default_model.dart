part of 'app_providers.dart';

// Provider to automatically load and set the default model from user settings or OpenWebUI
@Riverpod(keepAlive: true)
Future<Model?> defaultModel(Ref ref) async {
  Model? resolved;
  var ownerRetries = 0;
  final selected = ref.read(selectedModelProvider);
  if (selected != null && !ModelService.of(selected).isOpenWebUi) {
    // The last chat's, or the last account's, is not shown while the default
    // is worked out. A build may not change another provider before its first
    // wait.
    await null;
    if (!ref.mounted) return null;
    ref.read(selectedModelProvider.notifier).dropUnpicked();
  }
  while (true) {
    final reviewerAtStart = ref.read(reviewerModeProvider);
    final selectedAtStart = ref.read(selectedModelProvider);
    final manualAtStart = _pickedElsewhere(ref);
    final apiAtStart = ref.read(apiServiceProvider);
    final ownerAtStart = apiAtStart == null
        ? null
        : captureOpenWebUiCacheOwnership(
            ref,
            api: apiAtStart,
            requireAuthenticated: false,
          );
    final candidate = await _resolveDefaultModel(ref);
    if (!ref.mounted) return null;

    // A session that settled while this ran -- the same account and token,
    // its database certified meanwhile -- makes the resolver drop its result
    // as another owner's, and nothing asks again. Resolve once more for it,
    // unless the selection moved meanwhile. A different session is left to
    // its own resolution.
    if (ownerAtStart != null &&
        ownerRetries < 2 &&
        !openWebUiCacheOwnershipIsCurrent(ref, ownerAtStart) &&
        ref.read(isAuthenticatedProvider2) &&
        sameOpenWebUiSession(
          ref.read(authTokenProvider3),
          ownerAtStart.authToken,
        ) &&
        ref.read(activeServerProvider).value?.id ==
            ownerAtStart.activeServerId &&
        identical(ref.read(selectedModelProvider), selectedAtStart) &&
        !_pickedElsewhere(ref)) {
      ownerRetries++;
      continue;
    }

    if (ref.read(reviewerModeProvider) != reviewerAtStart) {
      final latestSelected = ref.read(selectedModelProvider);
      final latestManual = _pickedElsewhere(ref);
      final hasNewManualSelection =
          latestSelected != null &&
          latestManual &&
          (!manualAtStart || !identical(latestSelected, selectedAtStart));
      if (hasNewManualSelection) {
        resolved = latestSelected;
        break;
      }
      // The mode may change after the resolver's final internal checkpoint but
      // before this provider resumes its await. Loop once more so the cached
      // value and dependency watches belong to the current reviewer universe.
      continue;
    }
    resolved = candidate;
    break;
  }

  // Register reactive dependencies only after async resolution settles. A
  // later input change invalidates the cached result, while a change during an
  // in-flight one-shot `.future` read cannot cancel and orphan that read.
  ref.watch(preferredBackendProvider);
  ref.watch(hermesConfigProvider);
  ref.watch(apiServiceProvider);
  ref.watch(_modelAuthReadinessProvider);
  ref.watch(reviewerModeProvider);
  ref.watch(modelsProvider);
  ref.watch(appSettingsProvider.select((settings) => settings.defaultModel));
  ref.watch(_setDefaultProvider);
  return resolved;
}

/// LibreChat's models as last read for the account in use, also while they are
/// read again and once that failed. The catalog itself can still hold the last account's then.
final class _LibreChatModelsKept {
  List<Model> _models = const [];
  bool Function() _isTheirs = () => false;

  /// [holding] gives a check of whether the account is still the one of now.
  List<Model> models(Ref ref, bool Function() Function() holding) {
    final catalog = ref.read(libreChatModelCatalogProvider);
    if (catalog.asData?.value case final read? when !catalog.isLoading) {
      _models = read;
      _isTheirs = holding();
    }
    return _isTheirs() ? _models : const [];
  }
}

/// The default as far as it is known now. Worked out again, the one before
/// counts while the account's list still has it: another account's list does
/// not.
Model? defaultModelNow(T Function<T>(ProviderListenable<T> provider) read) {
  final known = read(defaultModelProvider);
  final model = known.value;
  final settled = !known.isLoading && !known.hasError;
  return settled ||
          (read(modelsProvider).value?.any((m) => m.id == model?.id) ?? false)
      ? model
      : null;
}

/// Whether a model picked by hand, and not for the open chat, is selected:
/// the default leaves it. A chat's own is no default, and takes none.
bool _pickedElsewhere(Ref ref) =>
    ref.read(isManualModelSelectionProvider) &&
    (ref.read(reviewerModeProvider) || !chatOwnsSelection(ref.container.read));

/// The default that the account's server names now, while the answer still [counts].
/// Throws where it can't be read ([askDefaultModel]). A list that is read for it is
/// shown, too: a default that was just added is on no other.
Future<Model?> _askServersDefault(
  ChatModelRead read,
  ApiService api,
  bool Function() counts, {
  required bool known,
}) async {
  // The first list of a session is read behind it: one answer serves all.
  final availableModels = await read(modelsProvider.future);
  if (!counts()) return null;
  final held = read(modelsProvider.notifier);
  final justRead = await held.serverModelsJustRead();
  if (!counts()) return null;
  // Unread, the account's own setting can still name a Direct model.
  var models = const <Model>[];
  (Object, StackTrace)? unread;
  void Function()? show;
  void take(List<Model> listed) => models = [
    for (final model in listed)
      if (!model.isHidden) model,
  ];
  Future<void> readNow() async {
    try {
      final listed = await _readBeside(held, api);
      take(listed.models);
      show = listed.show;
    } catch (error, stackTrace) {
      unread = (error, stackTrace);
    }
  }

  try {
    justRead == null ? await readNow() : take(justRead);
    if (!counts()) return null;
    final serverDefault = await askDefaultModel(
      api,
      listed: models,
      known: known,
    );
    if (!counts()) return null;
    if (serverDefault == null || serverDefault.isEmpty) return null;
    final directResolved = read(directModelRegistryProvider)
        .resolveOpenWebUiWireModel(availableModels, serverDefault);
    if (directResolved != null) return directResolved;
    if (justRead != null &&
        !models.any((m) => m.id == serverDefault || m.name == serverDefault)) {
      await readNow();
      if (!counts()) return null;
    }
    if (unread case (final error, final stackTrace)?) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    return resolveSafeRemoteDefaultModel(models, serverDefault);
  } finally {
    // Only now: without the old default in it, another would be shown until the
    // new one is known.
    if (counts()) show?.call();
  }
}

/// What [api]'s server names as the default, with [listed], the models the account
/// can use. Throws [DefaultModelUnread] where that is not sure and a default is
/// [known], which stays then; without one, what the server did name is the best
/// there is.
Future<String?> askDefaultModel(
  ApiService api, {
  required List<Model> listed,
  required bool known,
}) async {
  try {
    return await api.getDefaultModel(listed: listed);
  } on DefaultModelUnread catch (unread) {
    if (known || unread.serverDefault == null) rethrow;
    return unread.serverDefault;
  }
}

/// Reads the server's list beside the one that [held] shows. `show` puts it in that
/// one's place, unless another read has begun since.
Future<({List<Model> models, void Function() show})> _readBeside(
  Models held,
  ApiService api,
) async {
  final load = held._startLoad();
  try {
    if (await held._load(api, load, _ListRead.again) case final owned?) {
      return (
        models: owned.models,
        show: () =>
            held._showOpenWebUi(AsyncData(owned), load, _ListRead.again),
      );
    }
  } finally {
    load.finish();
  }
  // Another read came between, or an empty answer is asked about again.
  await held.loads.settled();
  return (models: held.allModels ?? const <Model>[], show: () {});
}

/// Whether nothing else was selected since [selected]. What the open chat
/// uses changes by itself, and does not concern the default.
bool _selectionStands(Ref ref, Model? selected) =>
    chatOwnsSelection(ref.container.read) ||
    identical(ref.read(selectedModelProvider), selected);

Future<Model?> _resolveDefaultModel(Ref ref) async {
  DebugLogger.log('provider-called', scope: 'models/default');

  final storage = ref.read(optimizedStorageServiceProvider);
  // This provider is commonly consumed through a one-shot `.future` read.
  // Snapshot mutable inputs instead of subscribing across awaits: invalidating
  // an in-flight build can otherwise orphan the caller's future. SelectedModel
  // owns reconciliation, and the post-await checks below reject stale
  // snapshots.
  final preferredBackend = ref.read(preferredBackendProvider);
  final reviewerMode = ref.read(reviewerModeProvider);
  final selectedAtResolutionStart = ref.read(selectedModelProvider);
  final manualAtResolutionStart = _pickedElsewhere(ref);
  final restoreOwnerIsCurrent = ref.read(defaultModelRestoreGuardProvider);
  bool restoreIsCurrent() => restoreOwnerIsCurrent?.call() ?? true;

  bool isGenuinelyNewManualSelection(
    Model? latestSelected,
    bool latestManual,
  ) =>
      latestSelected != null &&
      latestManual &&
      (!manualAtResolutionStart ||
          !identical(latestSelected, selectedAtResolutionStart));

  Future<Model?>? reviewerRedirectAfterAwait() {
    if (ref.read(reviewerModeProvider) == reviewerMode) return null;
    final latestSelected = ref.read(selectedModelProvider);
    final latestManual = _pickedElsewhere(ref);
    if (isGenuinelyNewManualSelection(latestSelected, latestManual)) {
      return Future<Model?>.value(latestSelected);
    }
    // Re-enter from the current reviewer state instead of caching an automatic
    // selection from the backend universe that owned the completed await.
    return _resolveDefaultModel(ref);
  }

  if (reviewerMode) {
    DebugLogger.log('reviewer-mode', scope: 'models/default');
    // Check if a model is manually selected
    final currentSelected = selectedAtResolutionStart;
    final isManualSelection = manualAtResolutionStart;

    if (currentSelected != null && isManualSelection) {
      DebugLogger.log(
        'manual',
        scope: 'models/default',
        data: {
          'backend': _modelBackendForDiagnostics(currentSelected),
          'source': 'user',
        },
      );
      return currentSelected;
    }

    // Get demo models and select the first one
    final models = await ref.read(modelsProvider.future);
    if (!ref.mounted) return null;
    final reviewerRedirect = reviewerRedirectAfterAwait();
    if (reviewerRedirect != null) return await reviewerRedirect;
    final latestSelected = ref.read(selectedModelProvider);
    final latestManual = _pickedElsewhere(ref);
    if (isGenuinelyNewManualSelection(latestSelected, latestManual)) {
      return latestSelected;
    }
    if (!identical(latestSelected, currentSelected) ||
        latestManual != isManualSelection) {
      return _resolveDefaultModel(ref);
    }
    if (!restoreIsCurrent()) return latestSelected;
    if (models.isNotEmpty) {
      final defaultModel = models.first;
      if (!isManualSelection) {
        ref.read(selectedModelProvider.notifier).offer(defaultModel);
        DebugLogger.log(
          'auto-select',
          scope: 'models/default',
          data: {
            'backend': _modelBackendForDiagnostics(defaultModel),
            'source': 'reviewer',
          },
        );
      }
      return defaultModel;
    }
    DebugLogger.warning('no-demo-models', scope: 'models/default');
    return null;
  }

  final api = ref.read(apiServiceProvider);
  var modelAuth = ref.read(_modelAuthReadinessProvider);
  final selectedBeforeAuthSettles = ref.read(selectedModelProvider);
  final authBuildFuture =
      !modelAuth.authenticated &&
          modelAuth.loading &&
          selectedBeforeAuthSettles == null
      ? ref.read(authStateManagerProvider.future)
      : null;
  if (authBuildFuture != null) {
    // A cold-start chat may ask for its default before the initial secure
    // storage read resolves. If this invocation completes with null, there may
    // be no remaining listener to retry when auth settles. Wait for that first
    // AuthStateManager build; inner token refreshes already have AsyncData and
    // return immediately.
    final settledAuth = await authBuildFuture;
    if (!ref.mounted) return null;
    final reviewerRedirect = reviewerRedirectAfterAwait();
    if (reviewerRedirect != null) return await reviewerRedirect;
    modelAuth = (
      authenticated: settledAuth.isAuthenticated,
      loading:
          settledAuth.isLoading ||
          settledAuth.status == AuthStatus.initial ||
          settledAuth.status == AuthStatus.loading,
      status: settledAuth.status,
    );
  }
  if (!modelAuth.authenticated) {
    if (!_shouldUseAccountlessModelSelection(
      isAuthenticated: false,
      isAuthLoading: modelAuth.loading,
      authStatus: modelAuth.status,
      preferredBackend: preferredBackend,
      hasApiService: api != null,
    )) {
      // Authentication hydration/revalidation is not logout. Keep the current
      // model and avoid protected OpenWebUI calls until auth settles.
      return await Future<Model?>.value(ref.read(selectedModelProvider));
    }

    final currentSelected = ref.read(selectedModelProvider);
    // The default does not follow what the open chat uses.
    final current = chatOwnsSelection(ref.container.read)
        ? null
        : currentSelected;
    final configuredDefaultId = _accountlessDefaultModelId(ref, current);
    _SetDefault? setDefault() =>
        _setDefault(ref.container.read, configuredDefaultId);
    final backend = setDefault()?.backend ?? preferredBackend;
    final Model? standalone;
    // Read again: the active connection may have changed during the auth wait,
    // and the synthetic model carries its name.
    final hermesAtSelection = ref.read(hermesConfigProvider);
    if (backend == PreferredBackend.hermes) {
      standalone = hermesModelForNewChat(ref.container.read, current: current);
    } else if (backend == PreferredBackend.direct) {
      final discovery = await ref.read(directModelDiscoveryProvider.future);
      if (!ref.mounted) return null;
      final reviewerRedirect = reviewerRedirectAfterAwait();
      if (reviewerRedirect != null) return await reviewerRedirect;
      final registry = ref.read(directModelRegistryProvider);
      standalone = _accountlessChoice(
        ref,
        discovery.models.where((model) => registry.resolve(model) != null),
        current,
      );
    } else {
      final models = await ref.read(modelsProvider.future);
      if (!ref.mounted) return null;
      final reviewerRedirect = reviewerRedirectAfterAwait();
      if (reviewerRedirect != null) return await reviewerRedirect;
      standalone = _accountlessChoice(ref, models, current);
    }
    // Provider initialization may not synchronously mutate another provider.
    // The remote/default paths already cross an async boundary; keep the
    // locally minted Hermes fast path under the same Riverpod contract.
    await Future<void>.delayed(Duration.zero);
    if (!ref.mounted) return null;
    final reviewerRedirect = reviewerRedirectAfterAwait();
    if (reviewerRedirect != null) return await reviewerRedirect;
    final latestSelected = ref.read(selectedModelProvider);
    final latestAuth = ref.read(_modelAuthReadinessProvider);
    final preferenceIsCurrent =
        ref.read(preferredBackendProvider) == preferredBackend &&
        (setDefault()?.backend ?? preferredBackend) == backend;
    final authStillAllowsAccountless = _shouldUseAccountlessModelSelection(
      isAuthenticated: latestAuth.authenticated,
      isAuthLoading: latestAuth.loading,
      authStatus: latestAuth.status,
      preferredBackend: preferredBackend,
      hasApiService: ref.read(apiServiceProvider) != null,
    );
    final latestHermes = ref.read(hermesConfigProvider);
    final hermesSnapshotIsCurrent =
        backend != PreferredBackend.hermes ||
        standalone == null ||
        latestHermes.isUsable;
    final directBindingIsCurrent =
        standalone == null ||
        !isLocallyMintedDirectModel(standalone) ||
        ref.read(directModelRegistryProvider).resolve(standalone) != null;
    if (!restoreIsCurrent() ||
        !preferenceIsCurrent ||
        !authStillAllowsAccountless ||
        !hermesSnapshotIsCurrent ||
        !directBindingIsCurrent ||
        !_selectionStands(ref, currentSelected)) {
      return latestSelected;
    }
    // Without a Hermes selection, SelectedModel has nothing to follow a
    // switch or rename with; saving now would keep the old name.
    if (backend == PreferredBackend.hermes &&
        (latestHermes.connectionId != hermesAtSelection.connectionId ||
            latestHermes.name != hermesAtSelection.name)) {
      return _resolveDefaultModel(ref);
    }
    if (!identical(currentSelected, standalone)) {
      if (currentSelected?.id != standalone?.id &&
          !chatOwnsSelection(ref.container.read)) {
        ref.read(isManualModelSelectionProvider.notifier).set(false);
      }
      ref.read(selectedModelProvider.notifier).offer(standalone);
    }
    if (standalone != null) return standalone;
    DebugLogger.warning('no-accountless-model', scope: 'models/default');
    return null;
  }

  // Accountless Direct/Hermes selection is independent from the optional
  // OpenWebUI server. Authenticated work captures a point-in-time ownership
  // token below; startup/account listeners invalidate this provider when a
  // fresh resolution is required, so no server dependency needs to be watched
  // across the authentication await above.
  final authenticatedTokenSnapshot = ref.read(authTokenProvider3);
  final apiSnapshot = api;
  final authenticatedOwnershipSnapshot = api == null
      ? null
      : captureOpenWebUiCacheOwnership(
          ref,
          api: api,
          requireAuthenticated: false,
        );

  bool authenticatedResolutionIsCurrent(Model? selectionSnapshot) {
    if (!ref.mounted) return false;
    final latestAuth = ref.read(_modelAuthReadinessProvider);
    final ownershipIsCurrent = apiSnapshot == null
        ? authenticatedOwnershipSnapshot == null
        : authenticatedOwnershipSnapshot != null &&
              openWebUiCacheOwnershipIsCurrent(
                ref,
                authenticatedOwnershipSnapshot,
              );
    return latestAuth.authenticated &&
        ownershipIsCurrent &&
        restoreIsCurrent() &&
        sameOpenWebUiSession(
          ref.read(authTokenProvider3),
          authenticatedTokenSnapshot,
        ) &&
        identical(ref.read(apiServiceProvider), apiSnapshot) &&
        ref.read(preferredBackendProvider) == preferredBackend &&
        _selectionStands(ref, selectionSnapshot);
  }

  if (api == null) {
    final manuallySelected = ref.read(selectedModelProvider);
    if (_pickedElsewhere(ref) &&
        manuallySelected != null &&
        _matchesPreferredBackend(manuallySelected, preferredBackend) &&
        (isHermesModel(manuallySelected) ||
            ref.read(directModelRegistryProvider).resolve(manuallySelected) !=
                null)) {
      return manuallySelected;
    }

    final selectionSnapshot = ref.read(selectedModelProvider);
    final models = await ref.read(modelsProvider.future);
    if (!ref.mounted) return null;
    final reviewerRedirect = reviewerRedirectAfterAwait();
    if (reviewerRedirect != null) return await reviewerRedirect;
    if (!authenticatedResolutionIsCurrent(selectionSnapshot)) {
      return await Future<Model?>.value(ref.read(selectedModelProvider));
    }
    final chosenId = ref.read(appSettingsProvider).defaultModel;
    final standalone =
        models.where((model) => model.id == chosenId).firstOrNull ??
        automaticModel(ref.read, models);
    if (standalone != null && !_pickedElsewhere(ref)) {
      _offerDefault(ref, standalone);
      return standalone;
    }
    if (standalone == null) {
      ref.read(selectedModelProvider.notifier).dropUnpicked();
    }
    DebugLogger.warning('no-api', scope: 'models/default');
    return null;
  }

  DebugLogger.log('api-available', scope: 'models/default');

  try {
    // Respect manual selection if present
    if (_pickedElsewhere(ref)) {
      final current = ref.read(selectedModelProvider);
      if ((current != null && !current.isHidden) || !restoreIsCurrent()) {
        return current;
      }
      ref.read(isManualModelSelectionProvider.notifier).set(false);
      ref.read(selectedModelProvider.notifier).clear();
    }
    final selectionSnapshot = ref.read(selectedModelProvider);

    // 1) Priority: app-local default model preference.
    final settingsDefaultId = ref.read(appSettingsProvider).defaultModel;
    final storedDefaultId =
        settingsDefaultId ??
        await SettingsService.getDefaultModel().catchError((_) => null);
    if (!ref.mounted) return null;
    var reviewerRedirect = reviewerRedirectAfterAwait();
    if (reviewerRedirect != null) return await reviewerRedirect;
    if (!authenticatedResolutionIsCurrent(selectionSnapshot)) {
      return await Future<Model?>.value(ref.read(selectedModelProvider));
    }

    if (storedDefaultId != null && storedDefaultId.isNotEmpty) {
      final availableModels = await ref.read(modelsProvider.future);
      if (!ref.mounted) return null;
      reviewerRedirect = reviewerRedirectAfterAwait();
      if (reviewerRedirect != null) return await reviewerRedirect;
      if (!authenticatedResolutionIsCurrent(selectionSnapshot)) {
        return await Future<Model?>.value(ref.read(selectedModelProvider));
      }
      final availableMatch =
          ref
              .read(directModelRegistryProvider)
              .resolveOpenWebUiWireModel(availableModels, storedDefaultId) ??
          availableModels
              .where((model) => model.id == storedDefaultId)
              .firstOrNull;
      if (availableMatch != null && !_pickedElsewhere(ref)) {
        _offerDefault(ref, availableMatch);
        if (!isLocallyMintedDirectModel(availableMatch) &&
            !isHermesModel(availableMatch) &&
            !isLibreChatModel(availableMatch)) {
          unawaited(
            storage.saveLocalDefaultModel(availableMatch).onError((
              error,
              stack,
            ) {
              DebugLogger.error(
                'Failed to save default model to cache',
                scope: 'models/default',
                error: error,
                stackTrace: stack,
              );
            }),
          );
        }
        DebugLogger.log(
          'settings-default',
          scope: 'models/default',
          data: {
            'backend': _modelBackendForDiagnostics(availableMatch),
            'source': 'available',
          },
        );
        return availableMatch;
      }
      // One that is gone gives way to the server's default.
      final cachedMatch = await selectCachedModel(
        storage,
        storedDefaultId,
        onlyDesired: true,
      );
      if (!ref.mounted) return null;
      reviewerRedirect = reviewerRedirectAfterAwait();
      if (reviewerRedirect != null) return await reviewerRedirect;
      if (!authenticatedResolutionIsCurrent(selectionSnapshot)) {
        return await Future<Model?>.value(ref.read(selectedModelProvider));
      }
      if (cachedMatch != null && !_pickedElsewhere(ref)) {
        _offerDefault(ref, cachedMatch);
        unawaited(
          storage.saveLocalDefaultModel(cachedMatch).catchError((_) {}),
        );
        DebugLogger.log(
          'settings-default',
          scope: 'models/default',
          data: {
            'backend': _modelBackendForDiagnostics(cachedMatch),
            'source': 'settings',
          },
        );
        return cachedMatch;
      }
    }

    // Onboarding into a direct backend should not be silently replaced by an
    // Open WebUI server default merely because both are configured.
    if (preferredBackend == PreferredBackend.direct) {
      final availableModels = await ref.read(modelsProvider.future);
      if (!ref.mounted) return null;
      reviewerRedirect = reviewerRedirectAfterAwait();
      if (reviewerRedirect != null) return await reviewerRedirect;
      if (!authenticatedResolutionIsCurrent(selectionSnapshot)) {
        return await Future<Model?>.value(ref.read(selectedModelProvider));
      }
      final preferred = _modelForPreferredBackend(
        availableModels,
        preferredBackend,
      );
      if (preferred != null && !_pickedElsewhere(ref)) {
        _offerDefault(ref, preferred);
        return preferred;
      }
    }

    // A cached choice may be the local preference the user just cleared.
    // Keep it for offline use, but give the account first say in automatic mode.
    final cached = await storage.getLocalDefaultModel().catchError((_) => null);
    if (!ref.mounted) return null;
    reviewerRedirect = reviewerRedirectAfterAwait();
    if (reviewerRedirect != null) return await reviewerRedirect;
    if (!authenticatedResolutionIsCurrent(selectionSnapshot)) {
      return await Future<Model?>.value(ref.read(selectedModelProvider));
    }
    _noteKeptDefault(ref.container.read, cached);
    final answers = ref.read(_defaultAnswersProvider);
    final question = answers.ask();
    final heard = answers.answered;
    final isFrom = _defaultIsFrom(ref.container.read);
    // The account's own alone, as the device keeps it: another service's only stood
    // in for it.
    final known = knownDefaultModel(ref.container.read);
    final notKeptYet =
        cached == null && known != null && ModelService.of(known).isOpenWebUi;

    try {
      // Whatever is selected by then: it is heard in any case.
      bool counts() =>
          answers.asksTheSame(authenticatedOwnershipSnapshot, isFrom);
      final read = ref.container.read;
      // Stay inside the host's five-second default resolution window when
      // a cached choice is available and any server lookup stalls.
      final lookup =
          _askServersDefault(
            read,
            api,
            counts,
            known: cached != null || notKeptYet,
          ).then((model) {
            return model != null && counts() && answers.hears(question, model)
                ? model
                : null;
          });
      final resolved = await (cached == null
          ? lookup
          : lookup.timeout(
              const Duration(seconds: 3),
              onTimeout: () {
                // It still counts when it comes.
                unawaited(
                  lookup.then((model) {
                    if (model != null) {
                      answers.apply(question, model, counts);
                    }
                  }, onError: (Object _) {}),
                );
                throw TimeoutException('the default model');
              },
            ));
      if (!ref.mounted) return null;
      reviewerRedirect = reviewerRedirectAfterAwait();
      if (reviewerRedirect != null) return await reviewerRedirect;
      if (!authenticatedResolutionIsCurrent(selectionSnapshot)) {
        return await Future<Model?>.value(ref.read(selectedModelProvider));
      }
      if (resolved != null && !_pickedElsewhere(ref)) {
        _offerDefault(ref, resolved);
        DebugLogger.log(
          'server-default',
          scope: 'models/default',
          data: {
            'backend': _modelBackendForDiagnostics(resolved),
            'source': 'server',
          },
        );
        return resolved;
      }
    } catch (_) {
      if (!ref.mounted) return null;
      reviewerRedirect = reviewerRedirectAfterAwait();
      if (reviewerRedirect != null) return await reviewerRedirect;
    }

    if (!authenticatedResolutionIsCurrent(selectionSnapshot)) {
      return await Future<Model?>.value(ref.read(selectedModelProvider));
    }
    try {
      // An earlier question was answered meanwhile: that is news to the cached.
      if ((notKeptYet || answers.answered != heard) && !_pickedElsewhere(ref)) {
        if (knownDefaultModel(ref.container.read) case final known?) {
          _offerDefault(ref, known);
          return known;
        }
      }
      if (cached != null && !_pickedElsewhere(ref)) {
        final cachedMatch = await selectCachedModel(storage, cached.id);
        if (!ref.mounted) return null;
        reviewerRedirect = reviewerRedirectAfterAwait();
        if (reviewerRedirect != null) return await reviewerRedirect;
        if (!authenticatedResolutionIsCurrent(selectionSnapshot)) {
          return await Future<Model?>.value(ref.read(selectedModelProvider));
        }
        if (cachedMatch == null) {
          await storage.saveLocalDefaultModel(null);
          if (!ref.mounted) return null;
          reviewerRedirect = reviewerRedirectAfterAwait();
          if (reviewerRedirect != null) return await reviewerRedirect;
          if (!authenticatedResolutionIsCurrent(selectionSnapshot)) {
            return await Future<Model?>.value(ref.read(selectedModelProvider));
          }
        } else {
          _offerDefault(ref, cachedMatch);
          DebugLogger.log(
            'cached-default',
            scope: 'models/default',
            data: {
              'backend': _modelBackendForDiagnostics(cachedMatch),
              'source': 'cache',
            },
          );
          return cachedMatch;
        }
      }
    } catch (_) {
      if (!ref.mounted) return null;
      reviewerRedirect = reviewerRedirectAfterAwait();
      if (reviewerRedirect != null) return await reviewerRedirect;
      if (!authenticatedResolutionIsCurrent(selectionSnapshot)) {
        return await Future<Model?>.value(ref.read(selectedModelProvider));
      }
    }

    // 4) Fallback: fetch models and pick first available
    DebugLogger.log('fallback-path', scope: 'models/default');
    final models = await ref.read(modelsProvider.future);
    if (!ref.mounted) return null;
    reviewerRedirect = reviewerRedirectAfterAwait();
    if (reviewerRedirect != null) return await reviewerRedirect;
    if (!authenticatedResolutionIsCurrent(selectionSnapshot)) {
      return await Future<Model?>.value(ref.read(selectedModelProvider));
    }
    DebugLogger.log(
      'models-loaded',
      scope: 'models/default',
      data: {'count': models.length},
    );
    final selectedModel = automaticModel(ref.read, models);
    if (selectedModel == null) {
      ref.read(selectedModelProvider.notifier).dropUnpicked();
      DebugLogger.warning('no-models', scope: 'models/default');
      return null;
    }
    if (!_pickedElsewhere(ref)) {
      _offerDefault(ref, selectedModel);
      if (!isLocallyMintedDirectModel(selectedModel) &&
          !isHermesModel(selectedModel) &&
          !isLibreChatModel(selectedModel)) {
        unawaited(
          storage.saveLocalDefaultModel(selectedModel).onError((error, stack) {
            DebugLogger.error(
              'Failed to save default model to cache',
              scope: 'models/default',
              error: error,
              stackTrace: stack,
            );
          }),
        );
      }
      DebugLogger.log(
        'fallback-selected',
        scope: 'models/default',
        data: {
          'backend': _modelBackendForDiagnostics(selectedModel),
          'source': 'fallback',
        },
      );
    } else {
      DebugLogger.log('skip-manual-override', scope: 'models/default');
    }
    return selectedModel;
  } catch (e) {
    if (!ref.mounted) return null;
    final reviewerRedirect = reviewerRedirectAfterAwait();
    if (reviewerRedirect != null) return await reviewerRedirect;
    DebugLogger.error('set-default-failed', scope: 'models/default', error: e);
    return null;
  }
}

Model? _modelForPreferredBackend(
  Iterable<Model> models,
  PreferredBackend preferredBackend,
) {
  return switch (preferredBackend) {
    PreferredBackend.direct =>
      models.where(isLocallyMintedDirectModel).firstOrNull,
    PreferredBackend.hermes => models.where(isHermesModel).firstOrNull,
    PreferredBackend.libreChat => models.where(isLibreChatModel).firstOrNull,
    PreferredBackend.owui || PreferredBackend.unset => null,
  };
}

String? _accountlessDefaultModelId(Ref ref, Model? current) =>
    accountlessDefaultModelId(
      current: current,
      manual: current != null && _pickedElsewhere(ref),
      // One with a model of its own needs no default of its own.
      open:
          ref.read(preferredBackendProvider) == PreferredBackend.libreChat &&
              !chatOwnsSelection(ref.container.read)
          ? ref.read(activeConversationProvider)
          : null,
      configured: ref.read(appSettingsProvider).defaultModel,
    );

/// [open] is the open chat when LibreChat is primary. A refresh can race
/// that chat's own restore, so both must prefer the same saved model. A
/// manual selection stays ahead of either default.
String? accountlessDefaultModelId({
  required Model? current,
  required bool manual,
  required Conversation? open,
  required String? configured,
}) {
  if (current != null && manual) return null;
  if (open != null) {
    final saved = isLibreChatConversation(open) ? open.model?.trim() : null;
    if (saved != null && saved.isNotEmpty) return saved;
    if (current != null) return null;
  }
  return configured;
}

/// Resolve a preferred id, then rebind the current id, then take the
/// backend's first available model. Only locally minted entries qualify
/// for LibreChat, Hermes and Direct. While the preferred one is [unread],
/// nothing takes its place.
Model? accountlessSelection({
  required Iterable<Model> models,
  required Model? current,
  required PreferredBackend preferredBackend,
  String? preferredModelId,
  bool unread = false,
}) {
  final available = models.toList(growable: false);

  final preferredMatch = preferredModelId == null || preferredModelId.isEmpty
      ? null
      : available
            .where(
              (model) =>
                  model.id == preferredModelId &&
                  _matchesPreferredBackend(model, preferredBackend),
            )
            .firstOrNull;
  if (preferredMatch != null || unread) return preferredMatch;

  final currentMatch = current == null
      ? null
      : available.where((model) => model.id == current.id).firstOrNull;
  if (currentMatch != null &&
      _matchesPreferredBackend(currentMatch, preferredBackend)) {
    return currentMatch;
  }
  return automaticModelAmong(
    available,
    preferred: preferredBackend,
    openWebUiAccount: false,
    openWebUiHasNone: false,
  );
}

bool _matchesPreferredBackend(Model model, PreferredBackend preferredBackend) =>
    switch (preferredBackend) {
      PreferredBackend.direct => isLocallyMintedDirectModel(model),
      PreferredBackend.hermes => isHermesModel(model),
      PreferredBackend.libreChat => isLibreChatModel(model),
      PreferredBackend.owui || PreferredBackend.unset =>
        isLocallyMintedDirectModel(model) || isHermesModel(model),
    };

bool _shouldUseAccountlessModelSelection({
  required bool isAuthenticated,
  required bool isAuthLoading,
  required AuthStatus authStatus,
  required PreferredBackend preferredBackend,
  required bool hasApiService,
}) {
  if (isAuthenticated || isAuthLoading) return false;
  return switch (authStatus) {
    AuthStatus.unauthenticated ||
    AuthStatus.tokenExpired ||
    AuthStatus.credentialError => true,
    AuthStatus.error || AuthStatus.initial || AuthStatus.loading =>
      preferredBackend == PreferredBackend.direct ||
          preferredBackend == PreferredBackend.hermes ||
          preferredBackend == PreferredBackend.libreChat ||
          !hasApiService,
    AuthStatus.authenticated => false,
  };
}

/// Resolves a server-provided default only after removing identities reserved
/// for Conduit's locally minted Hermes transport.
@visibleForTesting
Model? resolveSafeRemoteDefaultModel(
  List<Model> remoteModels,
  String? serverDefault,
) {
  final models = sanitizeRemoteLibreChatModels(
    sanitizeRemoteHermesModels(sanitizeRemoteDirectModels(remoteModels)),
  );
  if (models.isEmpty) return null;

  if (serverDefault != null && serverDefault.isNotEmpty) {
    for (final model in models) {
      if (model.id == serverDefault) return model;
    }
    final byName = models.where((m) => m.name == serverDefault).toList();
    if (byName.length == 1) return byName.first;
  }
  return models.first;
}

/// How long a send with no model picked waits for the default once the models
/// are listed, and a shared file for its new chat's: more than the three
/// seconds the default itself gives the server before it takes the one last
/// used on this device.
const kDefaultModelWait = Duration(seconds: 5);

/// Begins a [kDefaultModelWait] that several waits share: gives what is left.
Duration Function() beginDefaultModelWait() {
  final began = clock.now();
  return () => kDefaultModelWait - clock.now().difference(began);
}

/// Waits for LibreChat's catalog for a send, where it is unread
/// ([libreChatCatalogUnread]): asked for again at once after a try that failed,
/// which may have been the last. Throws when this try fails too, or takes longer
/// than [kDefaultModelWait].
final libreChatCatalogForSendProvider = Provider<Future<void> Function()>((
  ref,
) {
  // Through the container: Riverpod pauses the listeners of a provider
  // nothing listens to.
  final container = ref.container;
  return () async {
    final before = container.read(libreChatModelCatalogProvider);
    if (!libreChatCatalogUnread(before)) return;
    if (before.hasError) container.invalidate(libreChatModelCatalogProvider);
    final answered = Completer<void>();
    final reading = container.listen(libreChatModelCatalogProvider, (_, now) {
      if (answered.isCompleted) return;
      if (!libreChatCatalogUnread(now)) {
        answered.complete();
      } else if (now.hasError && !identical(now.error, before.error)) {
        answered.completeError(now.error!, now.stackTrace);
      }
    }, fireImmediately: true);
    try {
      await answered.future.timeout(kDefaultModelWait);
    } finally {
      reading.close();
    }
  };
});

/// The model a send takes when none is picked: the default model's answer,
/// waited for, which is also what the chat's header shows. With LibreChat in
/// charge, its catalog is waited for first
/// ([libreChatCatalogForSendProvider]), and Open WebUI's list is asked for once
/// more where it couldn't be read. Null when there is none to take,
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
      await read(libreChatCatalogForSendProvider)();
    } catch (_) {
      // A Direct or Hermes model may still be the default.
    }
  }
  final left = beginDefaultModelWait();
  final model = await _defaultForSend(read);
  if (model != null ||
      !await readOpenWebUiModelsAnew(read, limit: left())) {
    return model;
  }
  return _defaultForSend(read);
}

/// Somebody tries again what found no model, while Open WebUI's list is unread
/// ([openWebUiModelsUnread]): asks for it, or waits for a read under way, for
/// [limit] at most. Only a read that began after this one's start and failed
/// ends it without a list: one from before says nothing of the server now, and
/// one can lose its answer as the account's database settles. Whether the list
/// is there now.
Future<bool> readOpenWebUiModelsAnew(
  T Function<T>(ProviderListenable<T> provider) read, {
  required Duration limit,
}) async {
  if (limit <= Duration.zero || !openWebUiModelsUnread(read)) return false;
  final models = read(modelsProvider.notifier);
  final newest = models.loads.started;
  Future<void> again() async {
    for (var tries = 0; tries < 3; tries++) {
      await models.readAgain(asked: true);
      if (!openWebUiModelsUnread(read) || models.loads.failedAfter(newest)) {
        return;
      }
    }
  }

  await again().timeout(limit, onTimeout: () {});
  return !openWebUiModelsUnread(read);
}

/// The same for the list of the account in charge, whichever server it is on.
Future<bool> readAccountModelsAnew(
  T Function<T>(ProviderListenable<T> provider) read, {
  required Duration limit,
}) async {
  if (!libreChatModelsUnread(read)) {
    return readOpenWebUiModelsAnew(read, limit: limit);
  }
  if (limit <= Duration.zero) return false;
  final ask = read(libreChatCatalogForSendProvider);
  Future<void> again() async {
    // One under way is from before this try: that it fails says nothing of the
    // server now.
    if (read(libreChatModelCatalogProvider).isLoading) {
      try {
        return await ask();
      } catch (_) {}
    }
    await ask();
  }

  try {
    await again().timeout(limit);
  } catch (_) {
    // Still unread, then.
  }
  return !libreChatModelsUnread(read);
}

Future<Model?> _defaultForSend(
  T Function<T>(ProviderListenable<T> provider) read,
) async {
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

/// Whether a send that found no model has none because LibreChat, in charge,
/// has not said what it offers.
bool libreChatModelsUnread(
  T Function<T>(ProviderListenable<T> provider) read,
) =>
    read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat &&
    libreChatCatalogUnread(read(libreChatModelCatalogProvider));

/// The same of the account in charge, whichever server it is on.
bool accountModelsUnread(
  T Function<T>(ProviderListenable<T> provider) read,
) => libreChatModelsUnread(read) || openWebUiModelsUnread(read);

/// The same where no other service offers a model either: there is none to
/// choose, and trying again is all that helps.
bool accountModelsUnreadAndNoneOffered(
  T Function<T>(ProviderListenable<T> provider) read,
) =>
    accountModelsUnread(read) &&
    !(read(modelsProvider).value?.any((model) => !model.isHidden) ?? false);

/// The same of Open WebUI, for the account signed in there.
bool openWebUiModelsUnread(
  T Function<T>(ProviderListenable<T> provider) read,
) =>
    read(primaryAccountKindProvider) == PrimaryAccountKind.openWebUi &&
    read(isAuthenticatedProvider2) &&
    !read(modelsProvider.notifier).openWebUiHasAnswered;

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

/// [automaticModelAmong] for the account and backend in use now. Without an
/// account, none while the Default Model in Settings can't be used yet.
Model? automaticModel(
  T Function<T>(ProviderListenable<T> provider) read,
  Iterable<Model> models,
) {
  if (models.isEmpty) return null;
  final libreChat =
      read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat;
  if (!libreChat && read(reviewerModeProvider)) return models.first;
  final openWebUi = !libreChat && _openWebUiAccountInUse(read);
  if (!openWebUi && defaultModelUnread(read)) return null;
  return automaticModelAmong(
    models,
    preferred: libreChat
        ? PreferredBackend.libreChat
        : read(preferredBackendProvider),
    openWebUiAccount: openWebUi,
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

/// Whether [a] and [b] list the same models. A Direct connection's and
/// LibreChat's are known by the very instance, which says where they go: one
/// made anew is another.
bool _sameModels(List<Model> a, List<Model> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (identical(a[i], b[i])) continue;
    if (a[i] != b[i] ||
        isHermesModel(a[i]) != isHermesModel(b[i]) ||
        [a[i], b[i]].any(
          (model) =>
              isLocallyMintedDirectModel(model) || isLibreChatModel(model),
        )) {
      return false;
    }
  }
  return true;
}
