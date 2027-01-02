part of 'models_service.dart';

/// The model a turn that names none runs with: the account's selection, or
/// else its default.
///
/// The default is the one the server's user settings name, or the one last
/// used on this device. Resolving it also selects it, as the mobile chat
/// screen does when it opens. Nothing in the daemon resolved it before, so a
/// fresh sign-in reported no selection, and the first turn ran on whichever
/// model the server happened to list first.
///
/// [forChat] names the chat it is for (null in it: a new one): the selection
/// does not count there while it is what another chat, open in the app, uses.
Future<core.Model?> currentModel(
  ProviderContainer container, {
  (String?,)? forChat,
}) async {
  core.Model? selection() {
    final open = container.read(activeConversationProvider);
    return forChat != null &&
            open != null &&
            open.id != forChat.$1 &&
            chatOwnsSelection(container.read)
        ? null
        : container.read(selectedModelProvider);
  }

  if (selection() case final selected?) return selected;
  final resolved = await _accountDefault(container);
  return resolved == null ? null : selection() ?? resolved;
}

/// The account's default, or null when it has none or it could not be read.
Future<core.Model?> _accountDefault(ProviderContainer container) async {
  try {
    return await readSettled(
      container,
      defaultModelProvider.future,
    ).timeout(_defaultModelWait);
  } on Object catch (error) {
    DebugLogger.warning(
      'default-model-unresolved',
      scope: 'daemon/models',
      data: <String, Object?>{'error': '$error'},
    );
    return null;
  }
}

/// What a turn that names no model takes where [currentModel] has none, such
/// as when the default could not be worked out in time: the one of [listed]
/// the windows show then. LibreChat's catalog is waited for first.
Future<core.Model?> fallbackModel(
  ProviderContainer container,
  List<core.Model> listed,
) async {
  if (container.read(primaryAccountKindProvider) ==
      PrimaryAccountKind.libreChat) {
    try {
      await container.read(libreChatCatalogForSendProvider)();
      listed = await readSettled(container, modelsProvider.future);
    } on Object {
      // Those listed already may still have one.
    }
  }
  return automaticModel(container.read, listed);
}

/// Whether [model] is the own one of the account in charge: no Direct connection's,
/// whether it is kept on this device or in the account, nor Apple's or Hermes's.
bool isAccountsOwn(ChatModelRead read, core.Model model) =>
    switch (read(primaryAccountKindProvider)) {
      PrimaryAccountKind.libreChat => ModelService.of(model).isLibreChat,
      _ => ModelService.of(model).isOpenWebUi,
    };

/// The model a new chat in one of the account's folders starts on, where the folder
/// has none of its own: the Default Model, else the one picked last, else the default
/// that the server names. The one picked last may have been in another chat, with
/// another service: that one is no choice for a chat of the account's. Null while no
/// model of the account's is known.
Future<core.Model?> folderChatsModel(ProviderContainer container) async {
  final read = container.read;
  List<core.Model> listed;
  try {
    listed = await readSettled(
      container,
      modelsProvider.future,
    ).timeout(_defaultModelWait);
  } on Object {
    // The list kept from before, as the windows show it.
    listed = read(modelsProvider).value ?? const [];
  }
  bool isAccounts(core.Model? model) =>
      model != null &&
      isAccountsOwn(read, model) &&
      !isTerminalAgentModel(model) &&
      listed.any((one) => one.id == model.id);
  final accounts = [
    for (final model in listed)
      if (!model.isHidden && isAccounts(model)) model,
  ];
  final last = read(selectedModelProvider);
  return newChatsDefault(read, listed) ??
      (isAccounts(last) ? last : null) ??
      await _serversDefault(container, listed, of: accounts) ??
      accounts.firstOrNull;
}

/// The default that the account's server names, or named last. The server is asked with
/// [of], the account's own: where it names none, the first of them is the answer. Not
/// [defaultModelProvider]'s, which is the model picked by hand while there is one.
Future<core.Model?> _serversDefault(
  ProviderContainer container,
  List<core.Model> listed, {
  required List<core.Model> of,
}) async {
  if (knownDefaultModel(container.read) case final known?) return known;
  final api = container.read(apiServiceProvider);
  if (api == null || of.isEmpty) return null;
  try {
    final id = await askDefaultModel(
      api,
      listed: of,
      known: false,
    ).timeout(_defaultModelWait);
    return id == null
        ? null
        : container
                  .read(directModelRegistryProvider)
                  .resolveOpenWebUiWireModel(listed, id) ??
              listed
                  .where((model) => model.id == id && !model.isHidden)
                  .firstOrNull;
  } on Object catch (error) {
    DebugLogger.warning(
      'folder-default-unread',
      scope: 'daemon/models',
      data: <String, Object?>{'error': error.runtimeType.toString()},
    );
    return null;
  }
}

bool _sameInputs(_ModelInputs a, _ModelInputs b) =>
    identical(a.pick, b.pick) &&
    identical(a.selected, b.selected) &&
    identical(a.listed, b.listed) &&
    identical(a.chat, b.chat) &&
    a.defaultId == b.defaultId &&
    a.terminal == b.terminal &&
    identical(a.terminals, b.terminals);

extension on ModelsService {
  /// The id of what New Chat starts on, or null when it cannot be read.
  String? _defaultIdOrNull() {
    try {
      return newChatsDefault(
        _container.read,
        _container.read(modelsProvider).value ?? const [],
      )?.id;
    } on Object {
      return null;
    }
  }

  /// [plain] with mobile's picker layout: the pinned models, the default,
  /// and what goes under "More Models".
  ModelList _arranged(List<core.Model> models, ModelList plain) {
    final pinned = _container.read(effectivePinnedModelIdsProvider);
    final defaultId = newChatsDefault(_container.read, models)?.id;
    final layout = buildModelSelectorLayout(
      models: models,
      pinnedModelIds: pinned,
      defaultModelId: defaultId,
      selectedModelId: plain.selectedId,
      // A terminal's coding agents come last, under their own heading, and
      // lead the list only when pinned or selected, as mobile lays them out.
      sectionOf: (model) =>
          libreChatModelSection(model) ??
          (isTerminalAgentModel(model) ? _agentsSection : null),
      fillsFallback: (model) => !isTerminalAgentModel(model),
    );
    final pinnedSet = pinned.toSet();
    return plain.copyWith(
      models: <ModelSummary>[
        for (final model in plain.models)
          model.copyWith(pinned: pinnedSet.contains(model.id)),
      ],
      agents: <ModelSummary>[
        for (final model in plain.agents)
          model.copyWith(pinned: pinnedSet.contains(model.id)),
      ],
      featuredIds: <String>[for (final model in layout.featured) model.id],
      moreSections: <ModelSection>[
        if (layout.more.isNotEmpty)
          ModelSection(ids: <String>[for (final m in layout.more) m.id]),
        for (final section in layout.sections)
          if (section.label != _agentsSection.label)
            ModelSection(
              label: section.label,
              ids: <String>[for (final m in section.models) m.id],
            ),
      ],
      canPin: _container.read(canTogglePinnedModelsProvider),
      defaultId: defaultId,
    );
  }

  /// The chat of a Hermes session on another connection than the one in use, as
  /// far as its name goes: nothing of it is read for that.
  Conversation? _hermesChatElsewhere(String? chatId) {
    final session = chatId == null ? null : hermesSessionOf(_now(chatId)!);
    final connection = session == null ? null : _hermesElsewhere?.call(session);
    if (connection == null) return null;
    final now = DateTime.now();
    return markNativeHermesConversation(
      Conversation(
        id: chatId!,
        title: '',
        createdAt: now,
        updatedAt: now,
        metadata: {kHermesConnectionIdentityMetadataKey: connection},
      ),
    );
  }

  /// The picks of the account in charge, for the core
  /// ([ChatPicksElsewhere.now]).
  core.Model? Function(String chatId) _picksNow() {
    final picks = _picksOf(AccountScope.capture(_container));
    return (chatId) => picks[_now(chatId)]?.model;
  }

  /// [model] as [chatId]'s pick for [account], at a new revision.
  void _pick(AccountScope account, String? chatId, core.Model model) {
    _picksOf(account)[_now(chatId)] = _Pick(model, ++_revision);
    notePickedOnHermes(_container.read, model);
    if (chatId == null || chatId == ModelsService._temporaryNewChat) return;
    _notePick(account, chatId, model);
  }

  /// Has the core note [model], the pick of [chatId], over a restart
  /// ([noteModelPicked]).
  void _notePick(AccountScope account, String chatId, core.Model model) {
    unawaited(
      _conversation(chatId, account).then((chat) {
        if (identical(_picksOf(account)[_now(chatId)]?.model, model)) {
          noteModelPicked(_container, chat, model);
        }
      }).catchError((Object _) {}),
    );
  }

  /// The coding agents the selected terminal offers [conversation] (null
  /// for a new chat): none where no agent can answer, or when the terminal
  /// was not reached in time. [asked] tells whether a terminal was asked at
  /// all (the chat can have an agent). Asked and answered for [account]
  /// and for the terminal selected when it was asked: both are checked
  /// right before the terminal is asked (the core reads the account's API
  /// then) and when the answer is back, so no caller goes on (to Switch's
  /// own-terminal lookup, say) for another account, and no list offers one
  /// terminal's agents beside another's selection.
  Future<({List<core.Model> agents, bool asked})> _agents(
    Conversation? conversation,
    AccountScope account, {
    bool temporary = false,
  }) async {
    const none = (agents: <core.Model>[], asked: false);
    final terminal = _terminalOf(conversation);
    try {
      final scope = await terminalAgentScopeFor(
        _container,
        conversation,
        terminal: (id: terminal),
        temporary: temporary,
      );
      account.require('the coding agents are asked for');
      if (_terminalOf(conversation) != terminal) return none;
      if (scope == null) return none;
      final agents = await terminalAgentModelsIn(_container, scope);
      account.require('the coding agents are answered');
      if (_terminalOf(conversation) != terminal) return none;
      return (agents: agents, asked: true);
    } on RpcError {
      rethrow;
    } on Object catch (error) {
      DebugLogger.warning(
        'agents-unlisted',
        scope: 'daemon/models',
        data: <String, Object?>{'error': error.runtimeType.toString()},
      );
      return none;
    }
  }

  /// The terminal [conversation] was put on, where that says it, else the one
  /// selected.
  String? _terminalOf(Conversation? conversation) {
    final own = terminalSaidBy(
      _container.read(chatTerminalPicksProvider),
      conversation,
    );
    return own != null ? own.id : _container.read(selectedTerminalIdProvider);
  }

  /// Whether the app has a chat open, and not [chatId] (null: a new one): its
  /// selection is that chat's.
  bool _appChatIsAnother(String? chatId) {
    final open = _container.read(activeConversationProvider);
    return open != null && open.id != _now(chatId);
  }

  /// The model of [chatId] (null: New Chat), which has its own, by the core's
  /// rule, with [pick] made in it. Once gone, the account's selection may
  /// stand in for it, else the default, where the rule takes either. With
  /// none a turn is refused, for the reason told here and nowhere else; only
  /// one that Open WebUI or a connection cannot be asked about now still
  /// names its own, as a message written offline does. The list ([wait]
  /// false) does not wait for one on its way.
  Future<({core.Model? model, String? runs, RpcError? refusal})> _ownModel(
    String? chatId,
    Conversation? chat,
    _ModelInputs read,
    core.Model? pick,
    AccountScope account,
    bool wait,
  ) async {
    final id = pick?.id ?? chat!.model!.trim();
    final listed = read.listed ?? const <core.Model>[];
    // Looked for only once the chat's own model is gone, and each only once
    // the one before does not fit.
    final standIns = [
      () => currentModel(_container, forChat: (chatId,)),
      () => _accountDefault(_container),
      () => _regularDefault(listed, wait),
    ];
    core.Model? standIn;
    var whoIsUnread = false;
    for (var left = maxModelQuestions; left > 0; left--) {
      switch (chatModelOf(
        _container.read,
        chat,
        known: pick,
        selected: read.selected,
        standIn: (model: standIn),
      )) {
        case UsesModel(:final model):
          return (model: model, runs: model?.id, refusal: null);
        case NoModel() when standIns.isNotEmpty:
          final model = await standIns.removeAt(0)();
          standIn =
              model != null &&
                  !isTerminalAgentModel(model) &&
                  await _stillOffered(model, listed, account, wait)
              ? model
              : null;
        case NoModel():
          return (
            model: null,
            runs: null,
            refusal: backendRefusal(
              _backendOff(pick, chat) ?? whyModelIsGone(_container, id),
              model: id,
            ),
          );
        case FindingModel(:final loading) when loading && !wait:
          left = 0;
        case FindingModel(:final find, :final again, :final answerer):
          whoIsUnread = answerer;
          try {
            await (wait ? again : find)();
          } on Object catch (error) {
            DebugLogger.warning(
              'saved-model-unresolved',
              scope: 'daemon/models',
              data: <String, Object?>{'error': error.runtimeType.toString()},
            );
            left = 0;
          }
          // The caller refuses an answer for an account that was left.
          if (!account.isCurrent) left = 0;
      }
    }
    final reason =
        _backendOff(pick, chat) ??
        (_serviceOf(pick, chat).isLibreChat || whoIsUnread
            ? ChatBackendNotReady.modelsUnread
            : null);
    return (
      model: null,
      runs: reason == null ? id : null,
      refusal: reason == null ? null : backendRefusal(reason, model: id),
    );
  }

  /// A coding agent selected in another chat is never a fallback.
  Future<core.Model?> _regularDefault(
    List<core.Model> models,
    bool waitForLibreChat,
  ) async {
    final id = _defaultIdOrNull();
    final primary = _container.read(primaryAccountKindProvider);
    core.Model? among(List<core.Model> models) {
      final regular = models.where((m) => !isTerminalAgentModel(m));
      return regular.where((m) => m.id == id).firstOrNull ??
          automaticModel(_container.read, regular);
    }

    final now = among(models);
    if (!waitForLibreChat ||
        now != null ||
        primary != PrimaryAccountKind.libreChat) {
      return now;
    }
    // Sends reconsider the default once the catalog arrives.
    try {
      await _container.read(libreChatCatalogForSendProvider)();
    } on Object {
      // Those listed already may still have one.
    }
    try {
      return among(await _models());
    } on Object {
      return null;
    }
  }

  /// What [chat] answers on: [pick]'s service, when one was made in it.
  ModelService _serviceOf(core.Model? pick, Conversation? chat) => pick != null
      ? ModelService.of(pick)
      : ModelService.saved(chat?.model?.trim() ?? '', chat);

  /// How the gateway or account [chat] answers on is off or signed out: its
  /// models are not listed then, and not gone.
  ChatBackendNotReady? _backendOff(core.Model? pick, Conversation? chat) {
    final service = _serviceOf(pick, chat);
    if (service.isLibreChat) {
      return _container.read(libreChatSessionHandleProvider) == null
          ? ChatBackendNotReady.libreChatSignedOut
          : null;
    }
    if (service.isHermes) {
      return chatBackendNotReady(_container, hermesSyntheticModel());
    }
    return service.isDirect || openWebUiSignedIn(_container)
        ? null
        : ChatBackendNotReady.openWebUiSignedOut;
  }
}

/// A turn on its way ([ModelsService.sending]): the account and chat it
/// was sent from, New Chat's pick then, and the newest revision then.
final class ModelSend {
  ModelSend._(
    this._account,
    this._fromChat,
    this._slotKey,
    this._slot,
    this._revision,
  );

  final AccountScope _account;
  final String? _fromChat;

  /// Where the pick it may take is kept ([ModelsService._slotOf]).
  final String? _slotKey;
  _Pick? _slot;

  /// What the turn says of its box ([SendTurn.picked]).
  String? _saidPicked;

  /// Its own box's pick, where that is not the one kept there.
  core.Model? _picked;
  final int _revision;

  /// The coding agent found gone for it, New Chat's or its own box's: the turn
  /// doesn't run on that one, and leaves it to no chat.
  String? _gone;

  /// From a temporary new chat, which runs no coding agent.
  bool get _isTemporary => _slotKey == ModelsService._temporaryNewChat;
}

/// The model a turn on its way runs with.
extension ModelsOfTurns on ModelsService {
  /// The model the turn of [send] runs with: the one it [named], else its
  /// box's pick, where another's took its place, else [modelFor]'s. A box that
  /// says none was picked may only not have it listed, so the one kept is not
  /// passed over.
  ///
  /// Refused where that is a coding agent found gone for this turn: the box
  /// shows it, and nobody chose another.
  Future<String> modelOf(ModelSend send, [String? named]) async {
    final own = send._isTemporary && isTerminalAgentModel(send._picked)
        ? null
        : send._picked?.id;
    final model = named ?? own;
    if (send._gone != null && (model ?? send._saidPicked) == send._gone) {
      throw backendRefusal(
        ChatBackendNotReady.modelUnavailable,
        model: send._gone!,
      );
    }
    return model ??
        await modelFor(send._fromChat, temporary: send._isTemporary);
  }
}

/// One chat's pick, and the revision it was written at.
final class _Pick {
  _Pick(this.model, this.revision, {this.idOnly = false});

  /// Null once the pick is gone (New Chat's, taken by its first send): the
  /// record stays for its revision.
  final core.Model? model;
  final int revision;

  /// Whether [model] is known by its id alone (a coding agent a first send
  /// named), not as a terminal offered it: it has none of its controls.
  final bool idOnly;

  /// Set once [model], New Chat's coding agent, was found gone
  /// ([ModelsService._checkNewChat]): a send that took this pick before then
  /// ran without it, and leaves it to no chat.
  bool gone = false;
}
