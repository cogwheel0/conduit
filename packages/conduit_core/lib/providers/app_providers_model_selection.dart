part of 'app_providers.dart';

/// The folder the next new chat is made in.
///
/// It follows [newChatFolderProvider] until one is [set] for this new chat, as
/// a folder's own page does; [clear] has it follow again.
@Riverpod(keepAlive: true)
class PendingFolderId extends _$PendingFolderId {
  bool _chosen = false;
  ({String? account, int holder})? _account;

  @override
  String? build() {
    final account = ref.watch(activePersonProvider);
    final folder = ref.watch(newChatFolderProvider);
    if (_account?.account != null && account != _account) _chosen = false;
    _account = account;
    return _chosen ? stateOrNull : folder;
  }

  /// Whether nothing was chosen for this new chat alone.
  bool get followsChoice => !_chosen;

  /// Whether it goes in a folder that was chosen for it alone.
  bool get putElsewhere => state != null && !followsChoice;

  /// Shows the new chat of [folderId]'s own page.
  void set(String? folderId) {
    fileIn(folderId);
    _draftIn(folderId);
  }

  /// Has the new chat on show go in [folderId], or in none for null. It stays
  /// the same one, with all that is in its message box.
  void fileIn(String? folderId) {
    _chosen = true;
    state = folderId;
  }

  /// Shows New Chat, or puts it back where new chats go.
  void clear() {
    _chosen = false;
    state = ref.read(newChatFolderProvider);
    _draftIn(null);
  }

  /// The folder [from] has the id [to] now.
  void renamed(String from, String to) {
    if (state == from) state = to;
    if (ref.read(newChatDraftFolderProvider) == from) _draftIn(to);
  }

  /// Another account is in charge: what was chosen named a folder of the last.
  void reset() {
    _chosen = false;
    ref.invalidateSelf();
    _draftIn(null);
  }

  void _draftIn(String? folderId) =>
      ref.read(newChatDraftFolderProvider.notifier)._show(folderId);
}

/// The folder whose page shows the new chat, or null for New Chat's own. What
/// is written in a message box belongs to that place, wherever the chat goes
/// ([PendingFolderId]).
class NewChatDraftFolder extends Notifier<String?> {
  ({String? account, int holder})? _account;

  @override
  String? build() {
    final account = ref.watch(activePersonProvider);
    final same = _account?.account == null || _account == account;
    _account = account;
    return same ? stateOrNull : null;
  }

  void _show(String? folderId) => state = folderId;
}

final newChatDraftFolderProvider =
    NotifierProvider<NewChatDraftFolder, String?>(NewChatDraftFolder.new);

/// [PendingFolderId] of a chat session: a window names its new chat's folder
/// with each request, so none is taken from [newChatFolderProvider].
class _SessionPendingFolderId extends PendingFolderId {
  @override
  String? build() => null;

  @override
  bool get followsChoice => false;

  @override
  void clear() => set(null);
}

/// The folder whose draft could not use its saved default models because none
/// of them is available on this server any more. The folder page tells the user
/// once, then clears it; the saved list itself is never edited by this.
@Riverpod(keepAlive: true)
class FolderDraftModelNotice extends _$FolderDraftModelNotice {
  @override
  String? build() => null;

  void set(String? folderId) => state = folderId;

  void clear() => state = null;
}

/// The models a project draft compares, as its folder saved them: exactly two,
/// in slot order, each one a plain server model this server still offers.
///
/// It records who it was made for, so it is only ever read through
/// `folderDraftComparisonModelsProvider`, which drops it as soon as the draft,
/// the account or the selected model is no longer the one it was made for.
@immutable
final class FolderDraftComparisonSelection {
  const FolderDraftComparisonSelection({
    required this.folderId,
    required this.owner,
    required this.models,
  });

  final String folderId;
  final OpenWebUiConversationSelectionOwner owner;
  final List<Model> models;
}

@Riverpod(keepAlive: true)
class FolderDraftComparison extends _$FolderDraftComparison {
  @override
  FolderDraftComparisonSelection? build() => null;

  void set(FolderDraftComparisonSelection? selection) => state = selection;

  void clear() => state = null;
}

/// The folder whose draft could not start the comparison its saved default
/// models describe, so it starts on the first available model instead. The
/// folder page tells the user once, then clears it; the saved list is never
/// edited by this.
@Riverpod(keepAlive: true)
class FolderDraftComparisonNotice extends _$FolderDraftComparisonNotice {
  @override
  String? build() => null;

  void set(String? folderId) => state = folderId;

  void clear() => state = null;
}

/// Whether the draft a default-model restore was started for is still the one
/// that should receive it.
///
/// [restoreDefaultModel] sets this just before it starts a fresh
/// [defaultModelProvider] resolution, and the resolution reads it once as it
/// begins. Every checkpoint after one of the resolution's own awaits then
/// consults that captured guard, so a restore that started for one folder draft
/// cannot apply the user's default to another draft, chat or account. It is
/// null for restores with no draft owner, which behave as before.
@Riverpod(keepAlive: true)
class DefaultModelRestoreGuard extends _$DefaultModelRestoreGuard {
  @override
  bool Function()? build() => null;

  String? _folderId;

  /// [folderId] names the folder whose draft the restore is for, if it is.
  void set(bool Function()? isCurrent, {String? folderId}) {
    _folderId = folderId;
    state = isCurrent;
  }

  /// Whether a restore for the draft in [folderId] is out, and that draft still
  /// the one.
  bool isFor(String folderId) {
    if (_folderId != folderId) return false;
    try {
      return state?.call() ?? false;
    } catch (_) {
      // The page that asked is gone, and its draft with it.
      return false;
    }
  }
}

/// What a model that counts as picked in a new chat was picked for.
enum PickedFor {
  /// The words that are there, and those to come.
  words,

  /// That chat alone, as a call's. Words waiting in New Chat are for another.
  chatAlone,

  /// Any new chat whose words are not for a model of their own.
  usual,
}

final Expando<String> _pickedOnHermes = Expando<String>();

/// Notes that [model] was just picked: a Hermes agent on the connection in use,
/// for the agents of every connection have the same id.
void notePickedOnHermes(
  T Function<T>(ProviderListenable<T>) read,
  Model model,
) {
  if (isHermesModel(model)) {
    _pickedOnHermes[model] = read(hermesConfigProvider).connectionId;
  }
}

/// The Hermes connection that [pick] was made on, or null.
String? pickedOnHermes(Model pick) => _pickedOnHermes[pick];

// Track if the current model selection is manual (user-selected) or automatic (default)
@Riverpod(keepAlive: true)
class IsManualModelSelection extends _$IsManualModelSelection {
  /// The chat the pick was made in (null: a new chat), and the model picked.
  ChatMutationOwnerToken? _chat;
  Model? _model;

  /// What the pick is for, while there is one.
  PickedFor get pickedFor => _pickedFor;
  PickedFor _pickedFor = PickedFor.words;

  @override
  bool build() {
    _chat = null;
    _model = null;
    _pickedFor = PickedFor.words;
    return false;
  }

  void _take(Model? model) {
    _model = model;
    if (model != null) notePickedOnHermes(ref.read, model);
  }

  void set(bool value, {PickedFor pickedFor = PickedFor.words}) {
    final tells = state == value && _pickedFor != pickedFor;
    _pickedFor = pickedFor;
    final chat = value ? ref.read(activeConversationProvider) : null;
    _chat = chat == null ? null : captureChatMutationOwner(ref, chat);
    _model = value ? ref.read(selectedModelProvider) : null;
    // The usual one gives way to what the draft says.
    if (value && pickedFor != PickedFor.usual) {
      ref.read(waitingModelProvider.notifier).picked();
    }
    state = value;
    if (tells) ref.notifyListeners();
  }

  /// The model picked by hand in [chat], the open one (null: a new chat). A
  /// pick belongs to the chat it was made in, and ends with it.
  Model? pickIn(Conversation? chat) {
    final madeIn = _chat;
    final here = madeIn == null
        ? chat == null
        : chat != null && chatMutationTokenStillActive(ref, madeIn);
    return state && here ? _model : null;
  }

  /// The new chat has become [chat], by a message sent before the pick was
  /// made: the pick is for the next one there.
  void goOnIn(Conversation chat) {
    if (state && _chat == null && _model != null && _model!.id != chat.model) {
      _chat = captureChatMutationOwner(ref, chat);
    }
  }
}

// Auto-apply model-specific tools when model changes or tools load
final modelToolsAutoSelectionProvider = Provider<void>((ref) {
  // Prevent disposal so listeners remain active throughout app lifecycle
  ref.keepAlive();

  List<String> preserveDirectServerSelections(
    List<String> ids, {
    required Model? model,
  }) {
    // LibreChat's own tool picks stay while a LibreChat model is selected,
    // and go with it.
    final libreChat = model != null && isLibreChatModel(model);
    return ids
        .where(
          (id) =>
              id.startsWith('direct_server:') ||
              id.startsWith(kDirectMcpToolIdPrefix) ||
              (libreChat && isLibreChatToolId(id)),
        )
        .toList();
  }

  // The tools as last set here, and what the user turned on and off since
  // the chat began: each stays the user's choice through later switches,
  // even where a model in between had the same default.
  var lastApplied = <String>[];
  final added = <String>{};
  final removed = <String>{};

  /// The tools for a switch to a model whose default tools are [defaults]. As
  /// on Open WebUI 0.12.5, the new defaults apply while the user's picks
  /// stay: a tool turned on stays on where [isOffered], and one turned off
  /// stays off, even if a later model lists it. Personal servers stay as
  /// they are.
  List<String> mergeModelDefaults(
    List<String> current,
    List<String> defaults, {
    required bool Function(String id) isOffered,
    required Model? model,
  }) {
    final preserved = preserveDirectServerSelections(current, model: model);
    final before = lastApplied.toSet();
    final now = current.toSet();
    for (final id in now.difference(before)) {
      if (preserved.contains(id)) continue;
      added.add(id);
      removed.remove(id);
    }
    for (final id in before.difference(now)) {
      removed.add(id);
      added.remove(id);
    }
    final next = [
      for (final id in defaults)
        if (!removed.contains(id)) id,
      for (final id in added)
        if (!defaults.contains(id) && isOffered(id)) id,
      ...preserved,
    ];
    lastApplied = next;
    return next;
  }

  Future<void> applyTools(Model? model) async {

    // Skip if not authenticated - prevents API calls after logout
    final authState = ref.read(authStateManagerProvider).asData?.value;
    if (authState == null || !authState.isAuthenticated) {
      final current = ref.read(selectedToolIdsProvider);
      final preserved = preserveDirectServerSelections(current, model: model);
      if (!const ListEquality<Object?>().equals(current, preserved)) {
        ref.read(selectedToolIdsProvider.notifier).set(preserved);
      }
      return;
    }

    final modelToolIds = model?.toolIds ?? const <String>[];
    if (model == null || modelToolIds.isEmpty) {
      // No defaults to apply: the user's own picks stay.
      final current = ref.read(selectedToolIdsProvider);
      final next = mergeModelDefaults(
        current,
        const <String>[],
        isOffered: (_) => true,
        model: model,
      );
      if (!const ListEquality<Object?>().equals(current, next)) {
        ref.read(selectedToolIdsProvider.notifier).set(next);
      }
      return;
    }

    void updateSelection(List<Tool> availableTools) {
      final validToolIds = modelToolIds
          .where((id) => availableTools.any((tool) => tool.id == id))
          .toList();

      final currentSelection = ref.read(selectedToolIdsProvider);
      final nextSelection = mergeModelDefaults(
        currentSelection,
        validToolIds,
        isOffered: (id) => availableTools.any((tool) => tool.id == id),
        model: model,
      );
      if (validToolIds.isEmpty) {
        if (!const ListEquality<Object?>().equals(
          currentSelection,
          nextSelection,
        )) {
          ref.read(selectedToolIdsProvider.notifier).set(nextSelection);
        }
        return;
      }
      if (const ListEquality<Object?>().equals(
        currentSelection,
        nextSelection,
      )) {
        return;
      }

      ref.read(selectedToolIdsProvider.notifier).set(nextSelection);
      DebugLogger.log(
        'auto-apply-tools',
        scope: 'models/tools',
        data: {
          'backend': _modelBackendForDiagnostics(model),
          'toolCount': validToolIds.length,
          'source': 'selection',
        },
      );
    }

    final toolsAsync = ref.read(toolsListProvider);
    if (toolsAsync.hasValue) {
      updateSelection(toolsAsync.value ?? const <Tool>[]);
      return;
    }

    try {
      final availableTools = await ref.read(toolsListProvider.future);
      if (!ref.mounted) return;
      updateSelection(availableTools);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'auto-apply-tools-failed',
        scope: 'models/tools',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> scheduleApply(Model? model) async {
    await applyTools(model);
  }

  Future.microtask(() => scheduleApply(ref.read(selectedModelProvider)));

  ref.listen<Model?>(selectedModelProvider, (previous, next) {
    if (previous?.id == next?.id && previous != null) {
      return;
    }
    Future.microtask(() => scheduleApply(next));
  });

  ref.listen(toolsListProvider, (previous, next) {
    if (!next.hasValue) return;
    Future.microtask(() => scheduleApply(ref.read(selectedModelProvider)));
  });

  // Another chat or account: the user's picks belong to the chat they were
  // made in, so the tools start again from the model's defaults.
  ref.listen<Object>(chatPicksSessionProvider, (previous, next) {
    lastApplied = <String>[];
    added.clear();
    removed.clear();
    final current = ref.read(selectedToolIdsProvider);
    // LibreChat's picks are the chat's too: they start again here, rather
    // than going out with the next chat's first turn.
    final preserved = preserveDirectServerSelections(current, model: null);
    if (!const ListEquality<Object?>().equals(current, preserved)) {
      ref.read(selectedToolIdsProvider.notifier).set(preserved);
    }
    Future.microtask(() => scheduleApply(ref.read(selectedModelProvider)));
  });
});

/// What [modelTerminalAutoSelectionProvider] knows about the terminal
/// selected: its own changes from a person's.
final class TerminalChoice {
  /// Kept only where that provider runs; a window of the Mac app chooses its
  /// terminal per turn.
  bool _kept = false;

  // The terminal as last seen there. A change since is the user's choice,
  // none included, which switches of model keep, as on Open WebUI 0.12.5;
  // otherwise each model's default applies, none included.
  String? _lastApplied;
  bool _chosen = false;
  String? _choice;

  /// Whether [_choice] came with a coding agent, not from the user's hand.
  bool _ofAgent = false;

  /// Whether [selected], the terminal now, was picked in this chat by hand.
  bool isByHand(String? selected) =>
      _kept && (_chosen && !_ofAgent || selected != _lastApplied);

  /// Counts [selected] as the user's, unless it is as it was left there.
  void _note(String? selected) {
    if (selected == _lastApplied) return;
    _chosen = true;
    _choice = selected;
    _ofAgent = false;
    _lastApplied = selected;
  }

  /// Whose the terminal now is, for a pick that is refused to go [back] to.
  TerminalStanding get standing =>
      (chosen: _chosen, choice: _choice, ofAgent: _ofAgent);

  void back(TerminalStanding standing) {
    _chosen = standing.chosen;
    _choice = standing.choice;
    _ofAgent = standing.ofAgent;
    _again?.call();
  }

  /// Applies what the chat, its folder or its model has now, where nobody picked.
  void Function()? _again;
}

typedef TerminalStanding = ({bool chosen, String? choice, bool ofAgent});

final terminalChoiceProvider = Provider<TerminalChoice>(
  (_) => TerminalChoice(),
);

// Auto-apply model-specific terminal defaults when model changes.
final modelTerminalAutoSelectionProvider = Provider<void>((ref) {
  ref.keepAlive();

  String? extractModelTerminalId(Model? model) {
    final info = model?.metadata?['info'];
    if (info is! Map) {
      return null;
    }

    final infoMeta = info['meta'];
    if (infoMeta is! Map) {
      return null;
    }

    // Open WebUI 0.13.5 names it `machineId`, and reads it first.
    final terminalId =
        (infoMeta.containsKey('machineId')
                ? infoMeta['machineId']
                : infoMeta['terminalId'])
            ?.toString()
            .trim();
    if (terminalId == null || terminalId.isEmpty) {
      return null;
    }

    return terminalId;
  }

  final kept = ref.read(terminalChoiceProvider).._kept = true;

  void applyTerminalSelection(Model? model) {
    final folder = ref.read(chatFolderMachineProvider);
    // What the chat itself was left on, else the one its folder suggests, stands in
    // for the model's default.
    final own = ref.read(chatOwnTerminalProvider);
    final terminalId = own != null
        ? own.id
        : folder?.selectionId ?? extractModelTerminalId(model);
    final current = ref.read(selectedTerminalIdProvider);
    kept._note(current);
    // A coding agent runs only on its own terminal, which counts as the
    // user's pick: a later switch of model keeps it, as on Open WebUI.
    final agentTerminal = terminalAgentTerminalId(model);
    if (agentTerminal != null) {
      kept._chosen = true;
      kept._choice = agentTerminal;
      kept._ofAgent = true;
      kept._lastApplied = agentTerminal;
      if (current != agentTerminal) {
        ref.read(selectedTerminalIdProvider.notifier).set(agentTerminal);
      }
      return;
    }
    // A folder that fixes its machine leaves no choice.
    if (folder != null && folder.fixed) {
      kept._chosen = false;
      kept._choice = null;
      kept._lastApplied = folder.selectionId;
      if (current != folder.selectionId) {
        ref.read(selectedTerminalIdProvider.notifier).set(folder.selectionId);
      }
      return;
    }
    final next = kept._chosen ? kept._choice : terminalId;
    kept._lastApplied = next;
    if (current == next) {
      return;
    }
    if (kept._chosen) {
      return;
    }

    if (terminalId == null) {
      ref.read(selectedTerminalIdProvider.notifier).clear();
      return;
    }
    ref.read(selectedTerminalIdProvider.notifier).set(terminalId);
    DebugLogger.log(
      'auto-apply-terminal',
      scope: 'models/terminal',
      data: {
        'backend': _modelBackendForDiagnostics(model),
        'source': 'selection',
      },
    );
  }

  void applyInOpenChat() {
    if (!ref.mounted) return;
    final model = ref.read(selectedModelProvider);
    // The last chat's coding agent is selected until this one's model is
    // found, which selects another.
    if (terminalAgentTerminalId(model) != null &&
        !openChatIsOn(ref.container.read, model)) {
      return;
    }
    applyTerminalSelection(model);
  }

  // What came while a pick was out was left for it.
  kept._again = () => Future.microtask(applyInOpenChat);
  ref.onDispose(() => kept._again = null);

  Future.microtask(
    () => applyTerminalSelection(ref.read(selectedModelProvider)),
  );

  // As it changes: one picked may be the same again by the time this looks.
  ref.listen<String?>(
    selectedTerminalIdProvider,
    (previous, next) => kept._note(next),
  );

  ref.listen<Model?>(selectedModelProvider, (previous, next) {
    final opening = ref.read(chatPicksSessionProvider);
    Future.microtask(() {
      // Another chat since has the terminal applied for itself.
      if (ref.mounted &&
          identical(ref.read(chatPicksSessionProvider), opening)) {
        applyTerminalSelection(next);
      }
    });
  });

  // Another chat or account starts from the model's default terminal, even
  // when its model is the one already selected, which emits nothing.
  ref.listen<Object>(chatPicksSessionProvider, (previous, next) {
    // Read first: the last account's goes with it, which nobody picked.
    kept._lastApplied = ref.read(selectedTerminalIdProvider);
    kept._chosen = false;
    kept._choice = null;
    Future.microtask(applyInOpenChat);
  });

  // The chat's own is known once the terminals have been read.
  ref.listen<({String? id})?>(
    chatOwnTerminalProvider,
    (previous, next) => Future.microtask(applyInOpenChat),
  );

  // The folder's machine is known once its settings have been read.
  ref.listen<FolderMachine?>(chatFolderMachineProvider, (previous, next) {
    if (previous == next) return;
    Future.microtask(applyInOpenChat);
  });
});

// Auto-clear invalid filter selections when model changes
// Filters are model-specific, so we need to validate selections against new model
final modelFiltersAutoSelectionProvider = Provider<void>((ref) {
  // Prevent disposal so listeners remain active throughout app lifecycle
  ref.keepAlive();

  void validateFilters(Model? model) {
    final currentFilterIds = ref.read(selectedFilterIdsProvider);
    if (currentFilterIds.isEmpty) return;

    // Get available filters from the model
    final availableFilters = model?.filters ?? const [];
    final validFilterIds = availableFilters.map((f) => f.id).toSet();

    // Filter out any selected IDs that aren't valid for this model
    final validSelection = currentFilterIds
        .where((id) => validFilterIds.contains(id))
        .toList();

    // Only update if something changed
    if (validSelection.length != currentFilterIds.length) {
      ref.read(selectedFilterIdsProvider.notifier).set(validSelection);
      DebugLogger.log(
        'filter-selection-validated',
        scope: 'models/filters',
        data: {
          'backend': _modelBackendForDiagnostics(model),
          'previousCount': currentFilterIds.length,
          'validCount': validSelection.length,
          'source': 'selection',
        },
      );
    }
  }

  // Validate on model change
  ref.listen<Model?>(selectedModelProvider, (previous, next) {
    if (previous?.id == next?.id && previous != null) {
      return;
    }
    Future.microtask(() => validateFilters(next));
  });
});

// Auto-apply default model from settings when it changes (and not manually overridden)
// keepAlive to maintain listener throughout app lifecycle
final defaultModelAutoSelectionProvider = Provider<void>((ref) {
  // Prevent disposal so listeners remain active throughout app lifecycle
  ref.keepAlive();

  // Initialize the model tools and filters auto-selection
  ref.watch(modelToolsAutoSelectionProvider);
  ref.watch(modelTerminalAutoSelectionProvider);
  ref.watch(modelFiltersAutoSelectionProvider);
  ref.watch(modelsProvider);
  ref.watch(defaultModelProvider);
  ref.watch(defaultModelSettingSelectionProvider);
});

/// Applies a changed Default Model setting to the selection (resetting a
/// manual pick), or the server's default when it goes back to automatic.
///
/// Part of [defaultModelAutoSelectionProvider] on mobile; a host without
/// the tool, terminal and filter auto-selection (the desktop daemon, whose
/// windows choose those per turn) keeps just this one alive.
final defaultModelSettingSelectionProvider = Provider<void>((ref) {
  ref.keepAlive();
  ref.listen<AppSettings>(appSettingsProvider, (previous, next) {
    // Only react when default model value changes
    if (previous?.defaultModel == next.defaultModel) return;
    // The default is for the chats started next.
    if (chatOwnsSelection(ref.container.read) &&
        ref.read(activeConversationProvider) != null) {
      return;
    }

    // Reset manual selection flag when default model setting changes
    ref.read(isManualModelSelectionProvider.notifier).set(false);
    // This one was chosen just now: the chat there takes it, words or not.
    ref.read(_givenModelProvider)._id = null;

    final desired = next.defaultModel;

    // If auto-select (null), invalidate defaultModelProvider to re-fetch server default
    if (desired == null || desired.isEmpty) {
      DebugLogger.log('auto-select-enabled', scope: 'models/default');
      ref.invalidate(defaultModelProvider);
      // Trigger re-read to apply server default
      Future(() async {
        try {
          await ref.read(defaultModelProvider.future);
        } catch (e) {
          DebugLogger.error(
            'auto-select-failed',
            scope: 'models/default',
            error: e,
          );
        }
      });
      return;
    }

    // Resolve the desired model against available models (by ID only)
    Future(() async {
      try {
        // Prefer already-loaded models to avoid unnecessary fetches
        List<Model> models;
        final modelsAsync = ref.read(modelsProvider);
        if (modelsAsync.hasValue) {
          models = modelsAsync.value!;
        } else {
          models = await ref.read(modelsProvider.future);
        }
        Model? selected;
        try {
          selected = ref
              .read(directModelRegistryProvider)
              .resolveOpenWebUiWireModel(models, desired);
          selected ??= models.firstWhere((model) => model.id == desired);
        } catch (_) {
          selected = null;
        }

        final current = ref.read(selectedModelProvider);
        if (selected == null &&
            current != null &&
            !current.isHidden &&
            models.any((model) => model.id == current.id)) {
          selected = models.firstWhere((model) => model.id == current.id);
        }

        selected ??= automaticModel(ref.read, models);

        if (selected != null) {
          ref.read(selectedModelProvider.notifier).offer(selected);
          DebugLogger.log(
            'auto-apply',
            scope: 'models/default',
            data: {
              'backend': _modelBackendForDiagnostics(selected),
              'source': 'preference',
            },
          );
        }
      } catch (e) {
        DebugLogger.error(
          'auto-select-failed',
          scope: 'models/default',
          error: e,
        );
      }
    });
  });
});

/// When the server last gave its list of models: also one that changes nothing
/// shown, as a hidden model may have come or gone.
final serverModelsReadAtProvider =
    NotifierProvider<ServerModelsReadAt, DateTime?>(ServerModelsReadAt.new);

class ServerModelsReadAt extends Notifier<DateTime?> {
  @override
  DateTime? build() => null;

  void set(DateTime at) => state = at;
}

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

List<Model> _visibleModels(List<Model> models) =>
    models.where((model) => !model.isHidden).toList();

/// Why the list is read, which says what a failure or an empty answer does.
enum _ListRead {
  /// Something changed: the answer is taken as it is.
  changed,

  /// Behind the list kept on the device, also once more after a failure. An
  /// empty answer is asked about once more ([Models._holdsEmpty]).
  behindCache,

  /// Somebody looks at the list ([Models.readAgain]): as [behindCache], and a
  /// failure leaves the list as it is.
  again,
}

typedef _OwnedModels = ({
  List<Model> models,
  OpenWebUiCacheOwnershipSnapshot ownership,
});
