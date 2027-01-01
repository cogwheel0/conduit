part of 'chat_providers.dart';

// A run whose chat has no id yet takes "no chat open" for its own chat, so
// it would answer into the new chat; New Chat stops only those. A run in a
// chat with an id keeps going, as when another chat is opened.
void resetHermesForNewChat(dynamic ref) {
  final registry = ref.read(hermesRunRegistryProvider) as HermesRunRegistry;
  final unstored = registry.cancelWhere(
    (key) => key.ownerConversationId.startsWith(_hermesPendingRunOwnerPrefix),
    why: kHermesTurnStopped,
  );
  for (final stop in unstored) {
    _observeDetachedCancellation(stop, scope: 'hermes/cancel');
  }
  ref.read(hermesActiveSessionProvider.notifier).set(null);
}

/// [leaveHermesAnswersRunning] of every one, in whatever chat, and of those that were
/// left before and are only asked after since.
Future<void> leaveAllHermesAnswersRunning(ProviderContainer ref) async {
  final store = ref.read(_hermesRunProjectionStoreProvider);
  for (final projection in store._byKey.values) {
    if (projection.finalized || projection.keeper != null) continue;
    final turn = _openHermesTurnOf(
      projection.message,
      projection.sentAfterRow ?? projection.lastRowBefore,
    );
    if (turn == null) continue;
    store.leftAtGateways[(turn.connection, turn.session)] = (
      turn: turn,
      question: projection.question,
    );
  }
  await leaveHermesAnswersRunning(ref, {
    for (final projection in store._byKey.values)
      if (!projection.finalized) projection.message.id,
  });
  final registry = ref.read(hermesRunRegistryProvider);
  for (final ask in ref.read(_hermesAsksProvider)._out.values.toList()) {
    registry.leave(ask.cancelToken);
  }
}

/// Lets go of the Hermes [answers] that run, by their ids, as the app ends. Hermes
/// goes on with each: what it has said is stored, with what finds its turn at the next
/// start, and nothing that ends here from now on counts as its end.
Future<void> leaveHermesAnswersRunning(dynamic ref, Set<String> answers) async {
  // The container can be gone where nothing ran.
  if (answers.isEmpty) return;
  final store =
      ref.read(_hermesRunProjectionStoreProvider) as _HermesRunProjectionStore;
  try {
    await store.storeRunning().timeout(const Duration(seconds: 2));
  } catch (error) {
    DebugLogger.warning(
      'running-answers-not-stored',
      scope: 'hermes/transport',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
  final registry = ref.read(hermesRunRegistryProvider) as HermesRunRegistry;
  store.leave(answers).forEach(registry.leave);
}

void resetDirectRunsForNewChat(dynamic ref) {
  final DirectRunRegistry registry = ref.read(directRunRegistryProvider);
  final unstored = registry.cancelWhere(
    (key) => key.ownerConversationId.startsWith(_directPendingRunOwnerPrefix),
  );
  for (final stop in unstored) {
    _observeDetachedCancellation(stop, scope: 'direct-connections/cancel');
  }
}

/// Toggle filters and the code interpreter are composer state, not choices
/// that should cross a conversation boundary when the same model remains
/// selected. The next conversation starts from the model's default filters,
/// as on Open WebUI.
void clearSelectedFiltersForConversationBoundary(dynamic ref) {
  ref.read(selectedFilterIdsProvider.notifier).reset();
  ref.read(codeInterpreterEnabledProvider.notifier).clear();
  // The tools, terminal and features the user picked belong to the chat they
  // were picked in.
  ref.read(chatPicksSessionProvider.notifier).newConversation();
}

/// Returns only selected toggle filters exposed by [model].
///
/// Conversation-boundary clears remain the primary lifecycle rule. This
/// request-time intersection is defense in depth for stale state after model
/// changes or an unanticipated navigation path.
List<String> selectedFilterIdsForModel(dynamic ref, Model model) {
  final allowedIds = <String>{
    for (final filter in model.filters ?? const []) filter.id,
  };
  if (allowedIds.isEmpty) return const <String>[];

  return ref
      .read(selectedFilterIdsProvider)
      .where(allowedIds.contains)
      .toList(growable: false);
}

/// Start a new chat (unified function for both "New Chat" button and home screen)
///
/// On [modelForNewConversation], if given: [pickedFor] says for what.
void startNewChat(
  dynamic ref, {
  Model? modelForNewConversation,
  PickedFor pickedFor = PickedFor.words,
}) {
  (ref.read(launchHoldProvider) as LaunchHold).end();
  resetHermesForNewChat(ref);
  resetDirectRunsForNewChat(ref);
  clearSelectedFiltersForConversationBoundary(ref);

  // Clear active conversation
  ref.read(activeConversationProvider.notifier).clear();

  // Clear messages
  ref.read(chatMessagesProvider.notifier).clearMessages();

  // Clear any pending folder selection
  ref.read(pendingFolderIdProvider.notifier).clear();

  if (modelForNewConversation != null) {
    // Voice startup admits a concrete transport before this reset. Keep that
    // exact model pinned so the asynchronous default restore cannot switch the
    // first voice turn to a different, potentially unauthenticated backend.
    ref
        .read(isManualModelSelectionProvider.notifier)
        .set(true, pickedFor: pickedFor);
    ref
        .read(selectedModelProvider.notifier)
        .set(modelForNewConversation, allowHidden: true);
  } else {
    // Reset to default model for new conversations (fixes #296)
    final settled = restoreNewChatModel(ref);
    unawaited(settled);
    (ref.read(chatPicksSessionProvider.notifier) as ChatPicksSession)
        .modelSettled = settled.then((_) {}, onError: (Object _) {});
  }

  ref.read(temporaryChatEnabledProvider.notifier).startNewChat();
}

/// [startNewChat] by the app itself, for something asked for from outside it:
/// what waits for the front takes that for no choice of the user's, and a model it
/// starts on, a call's, is not for the words waiting in New Chat.
void startNewChatUnchosen(Ref ref, {Model? modelForNewConversation}) {
  final moved = ref.read(frontRequestsProvider).moving();
  startNewChat(
    ref,
    modelForNewConversation: modelForNewConversation,
    pickedFor: PickedFor.chatAlone,
  );
  moved();
}

/// Starts a new chat pinned to the Hermes agent model. Unlike [startNewChat],
/// this does NOT reset to the default model (which would race past and clobber
/// the Hermes selection); it resolves and selects the Hermes model explicitly.
Future<void> startNewHermesChat(dynamic ref) async {
  (ref.read(launchHoldProvider) as LaunchHold).end();
  resetHermesForNewChat(ref);
  resetDirectRunsForNewChat(ref);
  clearSelectedFiltersForConversationBoundary(ref);

  ref.read(activeConversationProvider.notifier).clear();
  ref.read(chatMessagesProvider.notifier).clearMessages();
  ref.read(pendingFolderIdProvider.notifier).clear();

  ref.read(temporaryChatEnabledProvider.notifier).startNewChat();

  // Hermes is app-owned runtime state; starting it must never wait on an
  // unrelated OpenWebUI model request in mixed-backend setups.
  ref.read(isManualModelSelectionProvider.notifier).set(true);
  ref
      .read(selectedModelProvider.notifier)
      .set(hermesSyntheticModel(name: ref.read(hermesConfigProvider).name));
}

/// Opens [chat], a Hermes session's, on [model], which counts as picked by hand in
/// it: no default restored meanwhile takes its place. Only once it is open, as a
/// pick is the open chat's: the one that is left keeps its own.
void openHermesChat(ChatModelRead read, Conversation chat, Model model) {
  // Before the model: it would choose another new chat's box to leave.
  read(draftBoxesProvider).opening(chat);
  read(selectedModelProvider.notifier).show(model);
  read(activeConversationProvider.notifier).set(chat);
  read(isManualModelSelectionProvider.notifier).set(true);
}

/// Selects the model a new chat starts on: the saved default of the folder it
/// goes in ([restoreFolderDraftModel]), else the user's own.
Future<void> restoreNewChatModel(
  dynamic ref, {
  bool Function()? isCurrent,
}) async {
  final folderId = ref.read(activeConversationProvider) == null
      ? ref.read(pendingFolderIdProvider) as String?
      : null;
  return folderId == null
      ? restoreDefaultModel(ref, isCurrent: isCurrent)
      : restoreFolderDraftModel(ref, folderId);
}

/// Has the new chat just started on the usual model take the saved default of the folder
/// new chats go to, if it has one and nothing else was chosen meanwhile. For a
/// New Chat that picks its model itself.
Future<void> takeNewChatFolderModel(ProviderContainer container) async {
  final folder = container.read(pendingFolderIdProvider.notifier);
  final folderId = container.read(pendingFolderIdProvider);
  if (folderId == null || !folder.followsChoice) return;
  final lookups = container.read(folderModelLookupProvider.notifier);
  await lookups._during(
    folderId,
    (counts) async {
      final saved = (await resolveFolderDefaultModels(
        container,
        folderId,
        onSaved: (saved) {
          if (counts()) lookups._takeListed(folderId, saved);
        },
      )).usable.firstOrNull;
      if (saved == null || !counts()) return;
      lookups._take(folderId, saved);
    },
  );
}

/// The folder new chats go in, and the session it can be asked in for its model:
/// none before the sign-in has settled.
final _askableFolderProvider = Provider<({String? id, Object? session})>((ref) {
  final id = ref.watch(newChatFolderProvider);
  if (id == null) return (id: null, session: null);
  ref.watch(openWebUiAccountAvailableProvider);
  ref.watch(authTokenProvider3);
  ref.watch(openWebUiAuthSessionEpochProvider);
  return (
    id: id,
    session: captureOpenWebUiConversationSelectionOwner(ref)?.authSessionEpoch,
  );
});

/// Has the empty new chat take its model again when the folder it goes in
/// changes under it: once the folders are read at launch, or by the setting. At
/// launch that folder can be known before the chat is on show or the sign-in has
/// settled: it is asked once in each session.
void _followNewChatFolder(Ref ref) {
  void follow(({String? id, Object? session}) to, {required bool moved}) {
    if (ref.read(activeConversationProvider) != null ||
        _isPickedForGood(ref.read) ||
        !ref.read(pendingFolderIdProvider.notifier).followsChoice) {
      return;
    }
    final (:id, :session) = to;
    final asks =
        id != null &&
        session != null &&
        !ref.read(folderModelLookupProvider.notifier).hasAsked(id, session);
    if (moved || asks) unawaited(restoreNewChatModel(ref));
  }

  ref.listen(_askableFolderProvider, (last, to) {
    follow(to, moved: last?.id != to.id);
  });
  // Nothing is selected while something is built.
  scheduleMicrotask(() {
    if (ref.mounted) follow(ref.read(_askableFolderProvider), moved: false);
  });
}

/// The models a folder may save as its defaults, and a new draft may start on:
/// plain Open WebUI server models that are not hidden. Direct, Apple and Hermes
/// models belong to this device, not to the server's folder data, so a saved
/// list never names them and never resolves to them.
List<Model> folderDefaultModelCandidates(Iterable<Model> models) => [
  for (final model in models)
    if (!model.isHidden &&
        !isLocallyMintedDirectModel(model) &&
        !isHermesModel(model))
      model,
];

/// The two models a project draft is about to compare, or null for any other
/// draft. What the folder saved is honored only while the draft is still the one
/// it was saved for: same account, still this folder's unopened draft, the first
/// model still selected, and a comparison still possible. A pick made in the
/// model picker, an opened chat, another folder or another account therefore
/// ends it without anything having to clear it. So do words that are there already,
/// for a model of their own.
final folderDraftComparisonModelsProvider = Provider<List<Model>?>((ref) {
  final selection = ref.watch(folderDraftComparisonProvider);
  if (selection == null) return null;
  // Read by the ownership check below, watched here so a sign-in change
  // recomputes this.
  ref.watch(openWebUiAuthSessionEpochProvider);
  ref.watch(openWebUiSessionKeyProvider);
  ref.watch(currentUserProvider2);
  ref.watch(chatPicksSessionProvider);
  if (ref.watch(activeConversationProvider) != null ||
      ref.watch(waitingModelProvider) != null &&
          waitingModel(ref.read) != null ||
      ref.watch(pendingFolderIdProvider) != selection.folderId ||
      ref.watch(selectedModelProvider)?.id != selection.models.first.id ||
      !ref.watch(comparisonRuntimeAvailableProvider) ||
      !openWebUiConversationSelectionOwnerIsCurrent(ref, selection.owner)) {
    return null;
  }
  return selection.models;
});

/// A project that saves exactly two usable models starts its draft comparing
/// them, with no Compare command, whatever Advanced says. Any other list of
/// several models cannot be one comparison, so the draft keeps the first and
/// says so; the saved list itself is never touched.
void _startFolderDraftComparison(
  dynamic ref, {
  required String folderId,
  required OpenWebUiConversationSelectionOwner owner,
  required List<String> saved,
  required List<Model> usable,
}) {
  if (saved.length < 2) return;
  final draft = FolderDefaultModels._resolve(
    saved,
    usable,
    available: () => ref.read(comparisonRuntimeAvailableProvider) as bool,
  );
  if (draft.compare) {
    ref
        .read(folderDraftComparisonProvider.notifier)
        .set(
          FolderDraftComparisonSelection(
            folderId: folderId,
            owner: owner,
            models: draft.usable,
          ),
        );
  }
  if (draft.comparisonFallback) {
    ref.read(folderDraftComparisonNoticeProvider.notifier).set(folderId);
  }
}

/// How long a new folder draft waits for the folder's own project data before it
/// starts from what is cached.
const _folderDetailWait = Duration(seconds: 4);

/// Picks the model for a fresh draft inside [folderId]: the first of the
/// folder's saved default models (`data.model_ids`, in slot order) that this
/// server still offers. Otherwise the user's own default applies as for any new
/// chat, and when the folder had saved models but none is available the draft
/// says so through [folderDraftModelNoticeProvider].
///
/// A folder that saves exactly two models this server offers also starts the
/// draft comparing them, through [folderDraftComparisonModelsProvider]. The
/// first one is the selected model either way.
///
/// The saved list is read from the folder itself as the captured account (the
/// folder list is lean and has no project data), kept on the cached row, and
/// used from the cache alone when the folder cannot answer.
///
/// Runs with Advanced off: applying a saved default is not an editor. Only
/// plain Open WebUI server models qualify, so Direct, Apple and Hermes
/// identities are never chosen from a saved list.
///
/// This is the draft's single model resolution, started by the folder page when
/// it primes the draft. Everything it reads is captured first, and it applies
/// the result only while [FolderModelLookups] says that it counts: a pick the user
/// made meanwhile, words that have a model of their own, another folder's draft,
/// an opened chat or a new account therefore keeps what it has.
///
/// Without [awaitDefault] it ends once the user's own default is asked for, for
/// a send that then waits for the answer itself, and not without end
/// ([modelForUnpickedSend]).
///
/// The default's lookup is joined while the one that is out is for this draft
/// ([DefaultModelRestoreGuard.isFor]): begun again with every Send, a slow
/// server's answer would never be taken. Otherwise it is asked for anew: the
/// last answer can be another draft's, which came to nothing once that was
/// gone.
Future<void> restoreFolderDraftModel(
  dynamic ref,
  String folderId, {
  bool awaitDefault = true,
}) async {
  // The answer is the new chat's, and can come once the page that asks is gone.
  final lookups =
      ref.read(folderModelLookupProvider.notifier) as FolderModelLookups;
  ref = lookups.container;
  Future<void> restoreDefault([bool Function()? isCurrent]) async {
    final restored = restoreDefaultModel(
      ref,
      isCurrent: isCurrent,
      folderId: folderId,
    );
    if (awaitDefault) return restored;
    unawaited(restored);
  }

  final owner = captureOpenWebUiConversationSelectionOwner(ref);
  final api = ref.read(apiServiceProvider) as ApiService?;
  if (owner == null || api == null) {
    await restoreDefault();
    return;
  }

  final folders = ref.read(foldersProvider.notifier) as Folders;
  final projectOwner = folders.captureProjectOwner();
  ref.read(isManualModelSelectionProvider.notifier).set(false);
  // A comparison belongs to the restore that started it; this draft has none
  // until its own restore decides.
  ref.read(folderDraftComparisonProvider.notifier).clear();

  Future<void> look(bool Function() counts) async {
    if (counts()) lookups._startOnKnown(folderId);
    final saved = await _folderSavedModelIds(
      ref,
      folderId,
      folders: folders,
      projectOwner: projectOwner,
      keepGoing: counts,
    );
    if (!counts()) return;
    if (saved.isEmpty) {
      lookups._saysNone();
      await restoreDefault(counts);
      return;
    }

    lookups._takeListed(folderId, saved);
    var models = const <Model>[];
    try {
      models = await _modelsWith(ref, saved);
    } catch (_) {
      // No model list: nothing can be matched, and nothing is claimed missing.
    }
    if (!counts()) return;

    final usable = folderUsableDefaultModels(saved, models);
    final chosen = usable.firstOrNull;
    // Only the folder's own page names two models, and says that one is gone.
    final onItsPage =
        !(ref.read(pendingFolderIdProvider.notifier) as PendingFolderId)
            .followsChoice;
    if (chosen != null) {
      if (!lookups._take(folderId, chosen) || !onItsPage) return;
      _startFolderDraftComparison(
        ref,
        folderId: folderId,
        owner: owner,
        saved: saved,
        usable: usable,
      );
      return;
    }

    lookups._saysNone();
    await restoreDefault(counts);
    if (onItsPage &&
        models.isNotEmpty &&
        counts()) {
      ref.read(folderDraftModelNoticeProvider.notifier).set(folderId);
    }
  }

  await lookups._during(folderId, look);
}

/// A folder's saved default models (`data.model_ids`, in slot order): the
/// cached row's, then the folder's own answer when it comes in good time
/// and [keepGoing] still holds. None when the folder list cannot be read.
Future<List<String>> _folderSavedModelIds(
  dynamic ref,
  String folderId, {
  required Folders folders,
  required FolderProjectOwner? projectOwner,
  required bool Function() keepGoing,
}) async {
  var saved = const <String>[];
  try {
    final listed = await ref.read(foldersProvider.future) as List<Folder>;
    final cached = listed.where((folder) => folder.id == folderId).firstOrNull;
    saved = cached?.projectModelIds ?? saved;
    if (cached != null && projectOwner != null && keepGoing()) {
      // The server's folder list carries no project data, so the cached copy
      // can predate an edit made elsewhere. The folder itself is the
      // authority; when it cannot answer in good time the cache stands.
      final current = await folders
          .refreshProjectData(projectOwner, folderId)
          .timeout(_folderDetailWait);
      saved = current?.projectModelIds ?? saved;
      if (current != null && keepGoing()) {
        (ref.read(folderModelLookupProvider.notifier) as FolderModelLookups)
            ._names(folderId, saved);
      }
    }
  } catch (_) {
    // An unreadable folder list leaves the draft on the user's default.
  }
  return saved;
}

/// The models of [saved] this server still offers to a folder draft, one
/// entry per saved slot, in slot order (the same model saved twice is two
/// slots).
List<Model> folderUsableDefaultModels(List<String> saved, List<Model> models) {
  final available = <String, Model>{
    for (final model in folderDefaultModelCandidates(models)) model.id: model,
  };
  return saved.map((id) => available[id]).nonNulls.toList();
}

/// What a new chat in [folderId] would start on, for a host that keeps its
/// own selection per draft instead of the app-wide one
/// [restoreFolderDraftModel] sets: [FolderDefaultModels.usable] are the
/// folder's saved defaults this server offers, in slot order (the first is
/// the draft's model), and [FolderDefaultModels.missing] says the folder
/// saved some but none is offered, as [folderDraftModelNoticeProvider] does.
/// Selects nothing. [onSaved] is told what the folder saved before the models are
/// waited for. After [patience] the list at hand says which there are, and none is
/// called missing.
Future<FolderDefaultModels> resolveFolderDefaultModels(
  dynamic ref,
  String folderId, {
  void Function(List<String> saved)? onSaved,
  Duration? patience,
}) async {
  const none = FolderDefaultModels(usable: <Model>[]);
  // The account asked for: one signed in meanwhile has other folders and
  // models, so the answer is none rather than a mix of the two.
  final owner = captureOpenWebUiConversationSelectionOwner(ref);
  if (owner == null) return none;
  bool sameAccount() =>
      openWebUiConversationSelectionOwnerIsCurrent(ref, owner);
  final folders = ref.read(foldersProvider.notifier) as Folders;
  final saved = await _folderSavedModelIds(
    ref,
    folderId,
    folders: folders,
    projectOwner: folders.captureProjectOwner(),
    keepGoing: sameAccount,
  );
  if (saved.isEmpty || !sameAccount()) return none;
  onSaved?.call(saved);
  var models = const <Model>[];
  var isNew = true;
  try {
    final reading = _modelsWith(ref, saved);
    models = patience == null
        ? await reading
        : await reading.timeout(
            patience,
            onTimeout: () {
              isNew = false;
              return sameAccount()
                  ? ref.read(modelsProvider).value ?? const []
                  : const [];
            },
          );
  } catch (_) {
    // No model list: nothing can be matched, and nothing is claimed missing.
    return none;
  }
  if (!sameAccount()) return none;
  final usable = folderUsableDefaultModels(saved, models);
  if (usable.isEmpty) {
    return FolderDefaultModels(
      usable: usable,
      missing: isNew && models.isNotEmpty,
    );
  }
  return FolderDefaultModels._resolve(
    saved,
    usable,
    available: () => ref.read(_comparisonModelAvailable(usable.first)) as bool,
  );
}

/// See [resolveFolderDefaultModels].
final class FolderDefaultModels {
  const FolderDefaultModels({
    required this.usable,
    this.missing = false,
    this.compare = false,
    this.comparisonFallback = false,
  });

  factory FolderDefaultModels._resolve(
    List<String> saved,
    List<Model> usable, {
    required bool Function() available,
  }) {
    final compare = usable.length == kComparisonSlotCount && available();
    return FolderDefaultModels(
      usable: List<Model>.unmodifiable(usable),
      compare: compare,
      comparisonFallback:
          saved.length > 1 && (!compare || usable.length != saved.length),
    );
  }

  final List<Model> usable;
  final bool missing;
  final bool compare;
  final bool comparisonFallback;
}

/// Restores the selected model to the user's configured default model.
/// Call this when starting a new conversation or when settings change.
///
/// [isCurrent], when given, says whether the draft this restore belongs to is
/// still the one to receive the default. [defaultModelRestoreGuardProvider]
/// prevents a late answer from replacing a newer draft's selection. For
/// the draft in [folderId], a restore still out for that same draft is waited
/// for instead.
///
/// A new chat is on what is known of it at once ([startOnKnownDefault]).
Future<void> restoreDefaultModel(
  dynamic ref, {
  bool Function()? isCurrent,
  String? folderId,
}) async {
  bool mounted() => ref is! Ref || ref.mounted;
  if (!mounted() || !(isCurrent?.call() ?? true)) return;

  // Mark that this is not a manual selection. A pick made in the open chat
  // stays: the default is for the chats started next.
  if (ref.read(activeConversationProvider) == null) {
    ref.read(isManualModelSelectionProvider.notifier).set(false);
    startOnKnownDefault(ref.read);
  }

  // Invalidate and re-read to force defaultModelProvider to use settings priority
  final guard =
      ref.read(defaultModelRestoreGuardProvider.notifier)
          as DefaultModelRestoreGuard;
  if (folderId == null || !guard.isFor(folderId)) {
    guard.set(isCurrent, folderId: folderId);
    ref.invalidate(defaultModelProvider);
  }

  try {
    await ref.read(defaultModelProvider.future);
  } catch (e) {
    DebugLogger.error('restore-default-failed', scope: 'chat/model', error: e);
  } finally {
    // The resolution read the guard as it began; drop ours unless a newer
    // restore has already replaced it.
    if (mounted() &&
        identical(ref.read(defaultModelRestoreGuardProvider), isCurrent)) {
      guard.set(null);
    }
  }
}
