part of 'chat_providers.dart';

// Available tools provider
final availableToolsProvider =
    NotifierProvider<AvailableToolsNotifier, List<String>>(
      AvailableToolsNotifier.new,
    );

// Web search enabled state for API-based web search
final webSearchEnabledProvider =
    NotifierProvider<WebSearchEnabledNotifier, bool>(
      WebSearchEnabledNotifier.new,
    );

// The composer edits the choice even when a temporary tool conflict
// prevents the current request from using it.
final composerWebSearchProvider = Provider<bool>(_composerWebSearch);

bool _composerWebSearch(Ref ref) =>
    ref.watch(webSearchEnabledProvider) ||
    ref.watch(webSearchEnabledProvider.notifier)._pausedChoice;

// Image generation enabled state - behaves like web search
final imageGenerationEnabledProvider =
    NotifierProvider<ImageGenerationEnabledNotifier, bool>(
      ImageGenerationEnabledNotifier.new,
    );

// Code interpreter selection. Unlike web search and image generation it is
// never a saved preference: running code is chosen for the conversation at
// hand, so it starts off, ends with the conversation, ends when the account,
// sign-in session or server changes, and ends when a terminal is selected (the
// two are exclusive in Open WebUI). The Advanced setting does not end it.
final codeInterpreterEnabledProvider =
    NotifierProvider<CodeInterpreterEnabledNotifier, bool>(
      CodeInterpreterEnabledNotifier.new,
    );

/// Whether the interpreter may run for the selected model right now, or why
/// not. Null means it may.
final codeInterpreterBlockProvider = Provider<CodeInterpreterBlock?>(
  _codeInterpreterBlock,
);

CodeInterpreterBlock? _codeInterpreterBlock(Ref ref) => codeInterpreterBlockFor(
  ref.watch,
  ref.watch(selectedModelProvider),
  folderTerminal: _folderTerminal(ref.watch),
);

CodeInterpreterBlock? _codeInterpreterBlockForModel(
  dynamic ref,
  Model? model,
) => codeInterpreterBlockFor(
  ref.read,
  model,
  folderTerminal: _folderTerminal(ref.read),
);

({String? id})? _folderTerminal(ChatModelRead read) {
  final folder = read(chatFolderMachineProvider);
  return folder != null && folder.fixed ? (id: folder.selectionId) : null;
}

/// [codeInterpreterBlockProvider]'s answer for [model], which need not be the
/// one selected, in a chat whose folder fixes [folderTerminal] (an `id` of null:
/// it runs on none; null: the folder fixes nothing). [chatTerminal] is the one the chat
/// was put on, where that says it, in place of the one selected.
CodeInterpreterBlock? codeInterpreterBlockFor(
  ChatModelRead read,
  Model? model, {
  required ({String? id})? folderTerminal,
  ({String? id})? chatTerminal,
}) {
  final api = read(apiServiceProvider);
  if (api == null ||
      model == null ||
      !read(isAuthenticatedProvider2) ||
      isHermesModel(model) ||
      isLibreChatModel(model) ||
      hasReservedDirectIdentity(model)) {
    return CodeInterpreterBlock.notOpenWebUi;
  }
  return _evaluateCodeInterpreterSupport(
    config: settledServerAnswer<BackendConfig?>(read(backendConfigProvider)),
    serverId: api.serverConfig.id,
    user: read(currentUserProvider2),
    permissions: read(accountPermissionsProvider),
    model: model,
    terminalId: switch (folderTerminal ?? chatTerminal) {
      null => selectedTerminalIdForChat(read),
      (:final id) => id,
    },
    folderFixesTerminal: folderTerminal != null,
  );
}

/// What the composer shows for the interpreter, or null for nothing.
///
/// The action is offered whenever the interpreter is usable. It also appears,
/// disabled, where the server's browser engine or the terminal picked is all
/// that is in the way, to say so: the rows below it stay where they are as a
/// terminal is turned on and off. A selection already made stays visible so the
/// user can turn it off, and [block] says why it will not run, if it will not.
/// Turns that never reach an Open WebUI server get no offer.
typedef CodeInterpreterOffer = ({bool selected, CodeInterpreterBlock? block});

final codeInterpreterOfferProvider = Provider<CodeInterpreterOffer?>(
  _codeInterpreterOffer,
);

CodeInterpreterOffer? _codeInterpreterOffer(Ref ref) {
  final selected = ref.watch(codeInterpreterEnabledProvider);
  final block = ref.watch(codeInterpreterBlockProvider);
  if (block == CodeInterpreterBlock.notOpenWebUi) return null;
  return selected || offersCodeInterpreter(block)
      ? (selected: selected, block: block)
      : null;
}

/// Whether the action is there with nothing chosen yet, where [block] says
/// whether the interpreter may run ([CodeInterpreterOffer]).
bool offersCodeInterpreter(CodeInterpreterBlock? block) =>
    block == null ||
    block == CodeInterpreterBlock.unsupportedEngine ||
    block == CodeInterpreterBlock.terminalActive;

/// Why Open WebUI's code interpreter cannot run a turn.
enum CodeInterpreterBlock {
  /// The turn does not go through an Open WebUI server's chat completion.
  notOpenWebUi,

  /// The server has not said, for this server and account, that it runs the
  /// interpreter. Nothing is assumed in its place.
  unverified,

  /// The server's administrator has turned the interpreter off.
  serverDisabled,

  /// The server asks the client to run the code (its Pyodide engine). Only the
  /// server's own Jupyter engine is supported. Named only when nothing else is
  /// in the way: another engine would not help an account or a model that may
  /// not use the interpreter.
  unsupportedEngine,

  /// The signed-in account is not allowed to use the interpreter.
  noPermission,

  /// The model's own settings turn the interpreter off.
  modelUnsupported,

  /// A terminal is selected for the turn, and it replaces the interpreter,
  /// which would run without it.
  terminalActive,

  /// The same with a terminal that is not the user's to turn off: the chat's
  /// folder fixes it, or the model is a coding agent and runs on its own.
  terminalFixed,
}

/// Open WebUI's own rule for offering the interpreter, from the same inputs:
/// the server's flag and engine, the account's permission, the model's
/// capability and the selected terminal.
///
/// Anything the server has not reported stays unsupported, except a listed
/// model with no capability entry, which Open WebUI treats as capable. A null
/// [model] is one the server has not vouched for. [config] counts only when it
/// was fetched from [serverId].
CodeInterpreterBlock? _evaluateCodeInterpreterSupport({
  required BackendConfig? config,
  required String serverId,
  required User? user,
  required Map<String, dynamic>? permissions,
  required Model? model,
  required String? terminalId,
  bool folderFixesTerminal = false,
}) {
  final serverBlock = codeInterpreterServerBlock(
    config: config,
    serverId: serverId,
    user: user,
    permissions: permissions,
  );
  if (serverBlock != null &&
      serverBlock != CodeInterpreterBlock.unsupportedEngine) {
    return serverBlock;
  }

  if (model == null) return CodeInterpreterBlock.unverified;
  if (_explicitModelCapability(model, 'code_interpreter') == false) {
    return CodeInterpreterBlock.modelUnsupported;
  }
  if (serverBlock == null &&
      terminalIdForModelRequest(model, selectedTerminalId: terminalId) !=
          null) {
    return folderFixesTerminal || isTerminalAgentModel(model)
        ? CodeInterpreterBlock.terminalFixed
        : CodeInterpreterBlock.terminalActive;
  }
  return serverBlock;
}

/// The half of Open WebUI's rule that holds for every model: the server's
/// flag and engine, and the account's permission. Null means the server and
/// the account would run the interpreter; the model and the terminal
/// selection still decide each turn ([codeInterpreterBlockProvider]).
CodeInterpreterBlock? codeInterpreterServerBlock({
  required BackendConfig? config,
  required String serverId,
  required User? user,
  required Map<String, dynamic>? permissions,
}) {
  if (config == null ||
      config.serverId != serverId ||
      config.enableCodeInterpreter == null) {
    return CodeInterpreterBlock.unverified;
  }
  if (config.enableCodeInterpreter != true) {
    return CodeInterpreterBlock.serverDisabled;
  }
  final engine = config.codeInterpreterEngine;
  if (engine == null) return CodeInterpreterBlock.unverified;

  if (user?.role != 'admin') {
    if (permissions == null) return CodeInterpreterBlock.unverified;
    final features = permissions['features'];
    if (features is! Map || features['code_interpreter'] != true) {
      return CodeInterpreterBlock.noPermission;
    }
  }
  return engine == 'jupyter' ? null : CodeInterpreterBlock.unsupportedEngine;
}

/// Whether the signed-in Open WebUI account's server runs the interpreter
/// for it, whatever model is selected: [codeInterpreterServerBlock] with
/// nothing in the way. False while the server's answers load, and for a
/// session with no signed-in Open WebUI account.
final codeInterpreterAvailableProvider = Provider<bool>((ref) {
  final api = ref.watch(apiServiceProvider);
  if (api == null || !ref.watch(openWebUiAccountAvailableProvider)) {
    return false;
  }
  return codeInterpreterServerBlock(
        config: settledServerAnswer<BackendConfig?>(
          ref.watch(backendConfigProvider),
        ),
        serverId: api.serverConfig.id,
        user: ref.watch(currentUserProvider2),
        permissions: ref.watch(accountPermissionsProvider),
      ) ==
      null;
});

/// The effort picked for [model], for a request that goes straight to its
/// provider or gateway; null for none, which it is told nothing of.
String? _reasoningEffortOf(dynamic ref, Model? model) {
  final effort = reasoningEffortForModel(ref.read, model);
  return effort == kAutomaticReasoningEffort ? null : effort;
}

/// Whether a request built now may carry the interpreter flag: it is selected,
/// and the server, the account, the model and the terminal selection allow it.
bool _admitCodeInterpreter(dynamic ref, Model? model) =>
    ref.read(codeInterpreterEnabledProvider) &&
    _codeInterpreterBlockForModel(ref, model) == null;

/// Raised for a queued turn that asked for the interpreter after the server,
/// the account, or the model stopped allowing it. The turn is not sent without
/// the interpreter, since that would answer with a different workflow.
class CodeInterpreterUnavailableException implements Exception {
  const CodeInterpreterUnavailableException(this.reason);

  final CodeInterpreterBlock reason;

  String get message => switch (reason) {
    CodeInterpreterBlock.serverDisabled =>
      'The server no longer allows the code interpreter.',
    CodeInterpreterBlock.unsupportedEngine => codeRunsInBrowserMessage,
    CodeInterpreterBlock.noPermission =>
      'Your account can no longer use the code interpreter.',
    CodeInterpreterBlock.modelUnsupported =>
      'This model no longer supports the code interpreter.',
    CodeInterpreterBlock.terminalActive || CodeInterpreterBlock.terminalFixed =>
      'A terminal was selected, which replaces the code interpreter.',
    CodeInterpreterBlock.unverified || CodeInterpreterBlock.notOpenWebUi =>
      'The server did not confirm that it can run the code interpreter.',
  };

  @override
  String toString() => 'CodeInterpreterUnavailableException: $message';
}

/// A queued turn's interpreter support could not be read from the server. It is
/// an ordinary failure, so the outbox's backoff and retry limit apply.
class CodeInterpreterRecheckFailed implements Exception {
  const CodeInterpreterRecheckFailed(this.cause);

  final Object cause;

  @override
  String toString() => 'CodeInterpreterRecheckFailed: $cause';
}

/// Rechecks a queued turn that was admitted with the interpreter, against the
/// server and the account that own it, right before it is sent. Null means the
/// server still runs it.
///
/// This reads the server's answers, not the composer, because the selection,
/// terminal and model on screen now belong to whatever the user is doing. The
/// turn's model is looked up in the server's own model list, so a model that
/// list does not carry is unverified rather than borrowing another's answer.
///
/// Every read is made with the auth snapshot taken before the first one, and
/// [requireCurrentOwner] runs after each, so a session that changes mid-way
/// stops the turn before it reads anything as the next account. A server that
/// cannot be reached throws [CodeInterpreterRecheckFailed], which the outbox
/// retries. An unreadable answer is neither permission nor refusal.
Future<CodeInterpreterBlock?> _recheckCodeInterpreterForCompletion(
  dynamic ref, {
  required ApiService api,
  required void Function() requireCurrentOwner,
  required String modelId,
  required String? terminalId,
}) async {
  requireCurrentOwner();
  final auth = api.captureAuthSnapshot();
  final user = ref.read(currentUserProvider2) as User?;
  final BackendConfig? config;
  Map<String, dynamic>? permissions;
  final List<Model> models;
  try {
    config = await api.getBackendConfig(authSnapshot: auth);
    requireCurrentOwner();
    if (user?.role != 'admin') {
      permissions = await api.getUserPermissions(authSnapshot: auth);
      requireCurrentOwner();
    }
    models = await api.getModels(includeHidden: true, authSnapshot: auth);
    requireCurrentOwner();
  } on OutboxDeferralException {
    rethrow;
  } catch (error) {
    // A read the session refused because it changed is a deferral, not a
    // server that failed to answer.
    requireCurrentOwner();
    throw CodeInterpreterRecheckFailed(error);
  }
  final serverId = api.serverConfig.id;
  return _evaluateCodeInterpreterSupport(
    config: config?.copyWith(serverId: serverId),
    serverId: serverId,
    user: user,
    permissions: permissions,
    model: models.where((model) => model.id == modelId).firstOrNull,
    terminalId: terminalId,
  );
}

/// Settles a queued turn whose interpreter support is gone. The placeholder
/// shows the reason and [SyncTerminalException] parks the op with the same
/// words, so the message is never sent without the interpreter it asked for.
///
/// Nothing was sent, so the placeholder is marked refused rather than
/// submitted: a retry of the same op runs this recheck again and sends the
/// turn, with the interpreter it asked for, once the server supports it.
Future<Never> _rejectUnsupportedCodeInterpreter(
  dynamic ref, {
  required OpenWebUiCompletionOwner owner,
  required String assistantMessageId,
  required CodeInterpreterBlock reason,
  required bool live,
}) async {
  final error = CodeInterpreterUnavailableException(reason);
  if (live) {
    (ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier)
        .failLastStreamingAssistant(
          error,
          assistantMessageId: assistantMessageId,
        );
  }
  try {
    // Under the chat lock, queued behind the live failure's own echo write, so
    // that echo cannot replace the marker.
    final locks = ref.read(chatLocksProvider) as ChatLocks;
    await locks.runExclusive(owner.chatId, () async {
      await owner.database?.messagesDao.markAssistantCompletionRefused(
        chatId: owner.chatId,
        messageId: assistantMessageId,
        error: chatMessageErrorFor(error, _openWebUiSource(ref)),
      );
    });
  } catch (cause, stackTrace) {
    DebugLogger.error(
      'code-interpreter-rejection-marker-failed',
      scope: 'chat/completion',
      error: cause,
      stackTrace: stackTrace,
    );
  }
  throw SyncTerminalException(message: error.toString());
}

// Vision capable models provider
final visionCapableModelsProvider =
    NotifierProvider<VisionCapableModelsNotifier, List<String>>(
      VisionCapableModelsNotifier.new,
    );

// File upload capable models provider
final fileUploadCapableModelsProvider =
    NotifierProvider<FileUploadCapableModelsNotifier, List<String>>(
      FileUploadCapableModelsNotifier.new,
    );

class AvailableToolsNotifier extends Notifier<List<String>> {
  @override
  List<String> build() => [];

  void set(List<String> tools) => state = List<String>.from(tools);
}

bool _webSearchForTurn(dynamic ref, Model? model) =>
    webSearchAvailableFor(ref.read, model) &&
    (ref.read(webSearchEnabledProvider.notifier) as WebSearchEnabledNotifier)
        .enabledForModel(model);

/// Web search for the chat on screen. Open WebUI 0.12.5 keeps a feature
/// the user turned on or off in a chat through a switch of model, and applies
/// the new model's default otherwise; a new chat starts from the defaults.
class WebSearchEnabledNotifier extends Notifier<bool> {
  /// The user's choice in this chat, or null while it follows the default.
  /// The notifier outlives a model switch, which rebuilds it.
  final _directPicks = <String, bool>{};
  bool? _serverPick;
  bool _pausedChoice = false;
  String? _directKey;
  bool _hasConflictingTools = false;
  bool _searchPickedLast = false;
  bool? _turnPick;
  Object? _session;

  @override
  bool build() {
    // Another chat or account starts from the default again.
    final session = ref.watch(chatPicksSessionProvider);
    final key = _directWebSearchKey(ref);
    if (_directKey != key) {
      _searchPickedLast = false;
      _turnPick = null;
    }
    _directKey = key;
    if (!identical(session, _session)) {
      _session = session;
      _searchPickedLast = false;
      _serverPick = null;
      _turnPick = null;
      _directPicks.clear();
    }
    final directPick = _directPicks[key];
    // Watched even while the user's choice holds, so a later reset follows
    // the model again.
    final fallback = webSearchDefault;
    final saved = key == null ? null : PreferencesStore.getBool(key);
    // Watch even while off so a later tap and subsequent tool changes
    // use the same compatibility rule without replacing the user's pick.
    final mode = key == null
        ? null
        : ref.watch(selectedDirectWebSearchModeProvider);
    _hasConflictingTools =
        mode == DirectWebSearchMode.providerHosted &&
        ref
            .watch(selectedToolIdsProvider)
            .any((id) => id.startsWith(kDirectMcpToolIdPrefix));
    final choice = key == null
        ? _serverPick ?? fallback
        : directPick ?? saved ?? fallback;
    if (!_hasConflictingTools) _searchPickedLast = false;
    _pausedChoice = _hasConflictingTools && !_searchPickedLast && choice;
    if (_pausedChoice) return false;
    if (saved != true || directPick != null) return choice;
    return mode == DirectWebSearchMode.onDevice ||
        mode == DirectWebSearchMode.providerHosted;
  }

  // A paused On and an explicit Off both send false. Let the composer
  // provider recompute and filter unchanged choices itself.
  @override
  bool updateShouldNotify(bool previous, bool next) => true;

  /// Regeneration can answer with a different model from the composer.
  bool enabledForModel(Model? model) {
    if (model == null) return false;
    if (_session == null || identical(model, ref.read(selectedModelProvider))) {
      return state;
    }
    final registry = ref.read(directModelRegistryProvider);
    final id = registry.deviceModelPreferenceId(model);
    final key = id == null
        ? null
        : '${PreferenceKeys.directWebSearchPrefix}$id';
    if (key == _directKey) return state;
    final defaults = _resolveChatFeatureDefaults(
      appSettings: ref.read(appSettingsProvider),
      userSettings: key == null
          ? ref.read(rawUserSettingsProvider).asData?.value
          : null,
      model: model,
    );
    if (key == null) return _serverPick ?? defaults.webSearchEnabled;
    final choice = _directPicks[key] ?? PreferencesStore.getBool(key);
    // A transient turn request can apply to another answering model.
    // A saved composer preference belongs only to its own model.
    if (choice == null && _turnPick != null) return _turnPick!;
    final enabled = choice ?? defaults.webSearchEnabled;
    if (!enabled) return false;
    final mode = directWebSearchModeFor(
      binding: registry.resolve(model)!,
      model: model,
    );
    return mode == DirectWebSearchMode.onDevice ||
        (mode == DirectWebSearchMode.providerHosted &&
            !ref
                .read(selectedToolIdsProvider)
                .any((id) => id.startsWith(kDirectMcpToolIdPrefix)));
  }

  /// A comparison belongs to Open WebUI even if the composer has since
  /// switched to a device model with its own Web Search choice.
  bool get enabledForComparison => state && _directKey == null;

  @protected
  bool get webSearchDefault =>
      ref.watch(_chatFeatureDefaultsProvider).webSearchEnabled;

  /// A failed save still applies to this chat. Let the composer report it.
  Future<bool> setFromComposer(bool value) async {
    final key = _directKey;
    _apply(value);
    if (key == null) return true;
    try {
      await PreferencesStore.putChecked(key, value);
      return true;
    } catch (_) {
      // A store exception may contain the preference key and model identity.
      DebugLogger.error(
        'Could not save the web search preference',
        scope: 'chat/preferences',
      );
      return false;
    }
  }

  void set(bool value) => _apply(value, turnPick: value);

  void _apply(bool value, {bool? turnPick}) {
    _turnPick = turnPick;
    final key = _directKey;
    if (key == null) {
      _serverPick = value;
    } else {
      _directPicks[key] = value;
    }
    // An explicit search tap rests the picked MCP tools without clearing them.
    _searchPickedLast = value && _hasConflictingTools;
    _pausedChoice = false;
    state = value;
  }

  void preferLocalTools() {
    if (_directKey == null) {
      set(false);
    } else {
      _searchPickedLast = false;
      ref.invalidateSelf();
    }
  }

  /// As [ImageGenerationEnabledNotifier.pick].
  bool? get pick => _directKey == null ? _serverPick : _directPicks[_directKey];

  /// As [ImageGenerationEnabledNotifier.restorePick].
  void restorePick(bool? pick) {
    if (pick != null) {
      _apply(pick);
      return;
    }
    final key = _directKey;
    if (key == null) {
      _serverPick = null;
    } else {
      _directPicks.remove(key);
    }
    _searchPickedLast = false;
    _turnPick = null;
    ref.invalidateSelf();
  }
}

/// Image generation for the chat on screen, kept as [WebSearchEnabledNotifier]
/// keeps web search.
class ImageGenerationEnabledNotifier extends Notifier<bool> {
  bool? _picked;
  Object? _session;

  @override
  bool build() {
    final session = ref.watch(chatPicksSessionProvider);
    if (!identical(session, _session)) {
      _session = session;
      _picked = null;
    }
    final fallback = ref
        .watch(_chatFeatureDefaultsProvider)
        .imageGenerationEnabled;
    return _picked ?? fallback;
  }

  void set(bool value) {
    _picked = value;
    state = value;
  }

  /// The user's own choice in this chat, or null while it follows the
  /// model's default: what a one-shot use puts back if its request does not
  /// start.
  bool? get pick => _picked;

  /// Puts back [pick] as read from [ImageGenerationEnabledNotifier.pick]: the
  /// user's choice, or the model's default when they had made none.
  void restorePick(bool? pick) {
    _picked = pick;
    state =
        pick ?? ref.read(_chatFeatureDefaultsProvider).imageGenerationEnabled;
  }
}

class CodeInterpreterEnabledNotifier extends Notifier<bool> {
  @override
  bool build() {
    // The choice belongs to the account and server it was made under, so it
    // ends with them: the next account chooses code execution for itself. The
    // session epoch also covers the same account signing back in on the same
    // API. The model and permissions are checked when a turn is admitted.
    ref
      ..watch(openWebUiAuthSessionEpochProvider)
      ..watch(currentUserProvider2.select((user) => user?.id))
      ..watch(apiServiceProvider);
    // A selected terminal replaces the interpreter, as in Open WebUI's own
    // composer.
    ref.listen<String?>(selectedTerminalIdProvider, (_, terminalId) {
      if (state &&
          _resolveTerminalIdForRequest(
                selectedTerminalId: terminalIdForChat(ref.read, terminalId),
              ) !=
              null &&
          modelSupportsTerminal(ref.read(selectedModelProvider))) {
        state = false;
      }
    });
    return false;
  }

  /// Chooses the interpreter, unless the server, the account, the model or a
  /// selected terminal does not allow it. Turning it off is always allowed.
  void set(bool value) {
    if (value && ref.read(codeInterpreterBlockProvider) != null) return;
    state = value;
  }

  void clear() => state = false;
}

bool? _readCapability(Object? capabilities, String capability) {
  if (capabilities is! Map) return null;
  final value = capabilities[capability];
  return value is bool ? value : null;
}

/// What an Open WebUI admin set for [capability], the only thing Open WebUI
/// itself reads it from.
bool? _adminModelCapability(Model model, String capability) {
  final info = model.metadata?['info'];
  final infoMeta = info is Map ? info['meta'] : null;
  final meta = model.metadata?['meta'];
  return _readCapability(
        infoMeta is Map ? infoMeta['capabilities'] : null,
        capability,
      ) ??
      _readCapability(meta is Map ? meta['capabilities'] : null, capability);
}

bool? _explicitModelCapability(Model model, String capability) =>
    _adminModelCapability(model, capability) ??
    _readCapability(model.metadata?['capabilities'], capability) ??
    _readCapability(model.capabilities, capability);

class VisionCapableModelsNotifier extends Notifier<List<String>> {
  @override
  List<String> build() {
    final selectedModel = ref.watch(selectedModelProvider);
    if (selectedModel == null) {
      return [];
    }

    final directIdentity =
        isLocallyMintedDirectModel(selectedModel) ||
        hasReservedDirectIdentity(selectedModel);
    if (directIdentity) {
      // DirectModelRegistry is mutable and its Provider retains object
      // identity. Discovery is the reactive mutation signal for model
      // replacement/removal, so watching the registry provider alone cannot
      // invalidate this capability result.
      ref.watch(directModelDiscoveryProvider);
    }
    return [if (modelTakesImages(ref.read, selectedModel)) selectedModel.id];
  }
}

/// Whether [model], of Open WebUI or a Direct connection, takes images.
bool modelTakesImages(
  T Function<T>(ProviderListenable<T> provider) read,
  Model model,
) {
  if (isLocallyMintedDirectModel(model) || hasReservedDirectIdentity(model)) {
    return model.isMultimodal == true &&
        read(directModelRegistryProvider).resolve(model) != null;
  }
  // Match OpenWebUI: a setting the admin left out is permissive, whatever the
  // provider says of the model, but an explicit false disables image input.
  return _adminModelCapability(model, 'vision') != false;
}

/// The ids of [models], of Open WebUI, that take no images, as the server
/// lists them now: the setting may have changed since they were chosen.
List<String> modelsRefusingImages(
  T Function<T>(ProviderListenable<T> provider) read,
  Iterable<Model> models,
) {
  final current = read(modelsProvider).asData?.value;
  return [
    for (final model in models)
      if (!modelTakesImages(
        read,
        current?.where((m) => m.id == model.id).firstOrNull ?? model,
      ))
        model.id,
  ];
}

/// Whether a picker marks [model] as one that takes images: what its Open
/// WebUI admin set, else what its provider says. Where neither says, an image
/// may still be sent ([modelTakesImages]), but nothing is claimed.
bool modelIsMarkedMultimodal(Model model) {
  if (isLocallyMintedDirectModel(model) || hasReservedDirectIdentity(model)) {
    return model.isMultimodal;
  }
  return _adminModelCapability(model, 'vision') ??
      (model.isMultimodal ||
          _explicitModelCapability(model, 'vision') == true);
}

class FileUploadCapableModelsNotifier extends Notifier<List<String>> {
  @override
  List<String> build() {
    final selectedModel = ref.watch(selectedModelProvider);
    if (selectedModel == null) {
      return [];
    }

    if (isLocallyMintedDirectModel(selectedModel) ||
        hasReservedDirectIdentity(selectedModel)) {
      ref.watch(directModelDiscoveryProvider);
    }
    return [if (modelTakesFiles(ref.read, selectedModel)) selectedModel.id];
  }
}

/// Whether [model], of Open WebUI, a Hermes or a Direct connection, takes
/// files.
bool modelTakesFiles(
  T Function<T>(ProviderListenable<T> provider) read,
  Model model,
) {
  if (isHermesModel(model)) return true;
  if (isLocallyMintedDirectModel(model) || hasReservedDirectIdentity(model)) {
    // Direct documents are extracted locally into bounded text and do not
    // depend on the remote model's image-input capability.
    return read(directModelRegistryProvider).resolve(model) != null;
  }
  // Match OpenWebUI's missing-is-allowed policy while honoring an explicit
  // per-model file-upload denial.
  return _explicitModelCapability(model, 'file_upload') != false;
}
