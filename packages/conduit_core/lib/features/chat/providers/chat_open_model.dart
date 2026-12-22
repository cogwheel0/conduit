part of 'chat_providers.dart';

/// Which model the open chat uses, and whether it may send: its own (the one
/// it was saved with) until the user picks another by hand in it. Automatic
/// choices (the default model, a new model list) ask here before they select
/// anything, and sends wait here, so the chat's own model wins whichever of
/// them comes first.
///
/// Its own model counts while its backend offers it: listed, or hidden from
/// the picker. A list still on its way does not count against it. Once gone,
/// the automatic choice decides, except for a Direct connection's model: any
/// other would send the chat to another provider, so nothing is selected for
/// it and its sends are refused until the model is back or the user picks.
final openChatModelProvider = Provider<OpenChatModel>(OpenChatModel.new);

final class _OwnModel {
  _OwnModel(this.owner, this.chatId, this.savedId);

  final ChatMutationOwnerToken owner;
  final String chatId;

  /// As the chat stores it: Open WebUI stores a Direct model by its
  /// provider-facing id, so [model], once found, has another.
  final String savedId;

  late String id = savedId;
  late bool userDirect = isUserDirectModelId(savedId);
  Model? model;
  bool gone = false;

  /// The list it was last looked past, and the lookup under way.
  List<Model>? lookedPast;
  Future<void>? lookup;

  bool get isAgent => isTerminalAgentModelId(savedId);
}

class OpenChatModel {
  OpenChatModel(this._ref);

  final Ref _ref;
  _OwnModel? _own;

  /// Whether the selection was emptied for a chat whose model is gone.
  bool _emptied = false;

  bool get _picked => _ref.read(isManualModelSelectionProvider);

  /// The saved model as the chat was opened, or as it was first known. Later
  /// copies of the chat do not change it: another device's pick, or a
  /// comparison's list, applies when the chat is opened again.
  _OwnModel? _current() {
    final own = _own;
    if (own != null && chatMutationTokenStillActive(_ref, own.owner)) {
      return own;
    }
    final chat = _ref.read(activeConversationProvider);
    final id = chat?.model?.trim() ?? '';
    return _own = id.isEmpty
        ? null
        : _OwnModel(captureChatMutationOwner(_ref, chat), chat!.id, id);
  }

  /// The chat as it is open now, by identity; null without a saved model.
  Object? get openedChat => _current();

  /// Whether the open chat, not an automatic choice, says what is selected.
  bool get decides {
    final own = _current();
    return own != null && (_picked || !own.gone || own.userDirect);
  }

  /// Whether the open chat's own model is a Direct connection's and gone.
  bool get refuses {
    final own = _current();
    return own != null && own.gone && own.userDirect && !_picked;
  }

  bool _isOwn(_OwnModel own, Model? model) {
    if (model == null) return false;
    if (own.model != null) return model.id == own.id;
    final registry = _ref.read(directModelRegistryProvider);
    return registry.resolve(model)?.openWebUiModelId == own.savedId ||
        (model.id == own.savedId &&
            !registry.hasOpenWebUiWireModel(own.savedId));
  }

  Model _found(_OwnModel own, Model model) {
    own
      ..model = model
      ..id = model.id
      ..userDirect = isUserDirectModel(model)
      ..gone = false;
    return model;
  }

  /// The model that is to be selected, given what the backends [listed]: the
  /// open chat's own, or the one picked in it. Also a Direct model picked by
  /// hand in a new chat. As listed, so a model read again brings what is new
  /// about it; a Direct one the list lacks stays as it is (the list may be
  /// older than the model, and a gone one resolves to no connection, so a
  /// send on it is refused). Null when [listed] settles nothing.
  Model? among(Iterable<Model> listed, Model? selected) {
    final own = _current();
    final registry = _ref.read(directModelRegistryProvider);
    Model? usable(String id) => listed
        .where(
          (model) =>
              model.id == id &&
              (!isLocallyMintedDirectModel(model) ||
                  registry.resolve(model) != null),
        )
        .firstOrNull;
    if (own != null && !_picked) {
      final model =
          registry.resolveOpenWebUiWireModel(listed, own.savedId) ??
          usable(own.id);
      if (model != null) return _found(own, model);
      return own.userDirect && _isOwn(own, selected) ? selected : null;
    }
    if (selected == null || !_picked) return null;
    final direct = isUserDirectModel(selected);
    if (own == null && !direct) return null;
    return usable(selected.id) ?? (direct ? selected : null);
  }

  /// Notes that the settled lists of the app's own transports, which hide
  /// nothing, lack [selected]. Whether it was the open chat's model, whose
  /// place an automatic choice then takes.
  bool lost(Model? selected) {
    final own = _current();
    if (_picked) return selected != null;
    if (own == null || !_isOwn(own, selected)) return false;
    return own.gone = true;
  }

  /// Lets go of [agent], a coding agent whose terminal was left or is gone.
  void release(Model agent) {
    final own = _current();
    if (own != null && own.savedId == agent.id) own.gone = true;
    _ref.read(isManualModelSelectionProvider.notifier).set(false);
  }

  /// Another chat was opened, or none is open now.
  void chatOpened() {
    _own = null;
    if (_emptied) {
      _emptied = false;
      unawaited(Future<void>(_fillEmptied));
    }
    final own = _current();
    if (own == null) return;
    final selected = _ref.read(selectedModelProvider);
    if (_isOwn(own, selected)) {
      _found(own, selected!);
      return;
    }
    // A pick made before this chat was opened is not a pick in it.
    final pickedBefore = _picked;
    _ref.read(isManualModelSelectionProvider.notifier).set(false);
    _lookUp(own, pickedBefore: pickedBefore).ignore();
  }

  /// Selects the default after a chat that had none selected, unless what
  /// came next chose for itself.
  void _fillEmptied() {
    if (!_ref.mounted ||
        _ref.read(selectedModelProvider) != null ||
        _ref.read(pendingFolderIdProvider) != null ||
        _picked ||
        refuses) {
      return;
    }
    _selectDefault().ignore();
  }

  Future<void> _selectDefault() {
    _ref.invalidate(defaultModelProvider);
    return _ref.read(defaultModelProvider.future);
  }

  /// Makes sure of the selection: the open chat's own model, checked against
  /// the current list, unless one was picked in it. Throws when the model
  /// could not be looked for. Null when there is nothing to wait for.
  Future<void>? settle() {
    final own = _current();
    final registry = _ref.read(directModelRegistryProvider);
    var selected = _ref.read(selectedModelProvider);
    if (selected != null &&
        isUserDirectModel(selected) &&
        registry.resolve(selected) == null) {
      // Its connection was read again: the same model is another object.
      final listed = _ref.read(directModelDiscoveryProvider).value?.models;
      _select(among(listed ?? const <Model>[], selected));
      selected = _ref.read<Model?>(selectedModelProvider);
    }
    if (own == null || _picked) return null;
    if (own.lookup case final lookup?) return lookup;
    final isSelected = _isOwn(own, selected);
    // A Direct model's connection, not a list, says whether it is offered.
    if (isSelected && registry.resolve(selected!) != null) return null;
    // An agent is in no list, and is asked for once: selecting it selects its
    // terminal, which the user may have left since.
    if (own.isAgent && (isSelected || own.gone || own.model != null)) {
      return null;
    }
    final list = _ref.read(modelsProvider);
    final listed = list.isLoading ? null : list.value;
    if (isSelected && (listed == null || _awaitsGateway(own))) return null;
    if (listed != null) {
      if (identical(listed, own.lookedPast) && (isSelected || own.gone)) {
        return null;
      }
      if (isSelected && among(listed, null) != null) return null;
    }
    return _lookUp(own);
  }

  /// Whether the Desktop gateway's list, which joins the others late, is
  /// still on its way.
  bool _awaitsGateway(_OwnModel own) =>
      own.savedId.startsWith(kHermesModelIdPrefix) &&
      _ref.read(hermesDesktopModelsProvider).isLoading;

  Future<void> _lookUp(_OwnModel own, {bool pickedBefore = false}) =>
      own.lookup = _look(
        own,
        pickedBefore: pickedBefore,
      ).whenComplete(() => own.lookup = null);

  Future<void> _look(_OwnModel own, {required bool pickedBefore}) async {
    bool wanted() =>
        _ref.mounted &&
        identical(_own, own) &&
        chatMutationTokenStillActive(_ref, own.owner) &&
        !_picked;
    final model = own.isAgent
        ? await resolveTerminalAgentModel(_ref, own.savedId, chatId: own.chatId)
        : await modelSavedWithChat(_ref.read, own.savedId, isCurrent: wanted);
    if (!wanted()) return;
    own.lookedPast = _ref.read(modelsProvider).value;
    if (model != null) {
      _found(own, model);
      if (own.isAgent) {
        _ref
            .read(selectedTerminalIdProvider.notifier)
            .set(terminalAgentTerminalId(model));
      }
      _select(model);
      return;
    }
    own.gone = true;
    if (own.userDirect) {
      if (!_isOwn(own, _ref.read(selectedModelProvider))) {
        _ref.read(selectedModelProvider.notifier).clear();
        _emptied = true;
      }
    } else if (pickedBefore) {
      _ref.read(isManualModelSelectionProvider.notifier).set(true);
    }
  }

  void _select(Model? model) {
    if (model == null || identical(_ref.read(selectedModelProvider), model)) {
      return;
    }
    _ref.read(selectedModelProvider.notifier).set(model, allowHidden: true);
  }

  /// Waits until the open chat may send with what is selected. A chat left
  /// and opened again meanwhile is waited for as it is open now.
  Future<void>? _ready() {
    bool replaces() {
      final own = _current();
      return own != null &&
          own.gone &&
          !_picked &&
          _isOwn(own, _ref.read(selectedModelProvider));
    }

    if (settle() == null && !refuses && !replaces()) return null;
    final chat = captureChatMutationOwner(
      _ref,
      _ref.read(activeConversationProvider),
    );
    return () async {
      while (true) {
        final opened = openedChat;
        var failed = false;
        try {
          await settle();
        } catch (_) {
          failed = true;
        }
        if (!_ref.mounted || !chatMutationTokenStillActive(_ref, chat)) {
          throw ChatSendNotSent(
            'The conversation changed while preparing the message.',
          );
        }
        if (!identical(opened, openedChat)) continue;
        final own = _current();
        // Not found out: only what is the chat's already may go on.
        if (refuses ||
            failed &&
                !_picked &&
                own != null &&
                !_isOwn(own, _ref.read(selectedModelProvider))) {
          throw const ChatBackendNotReadyException(
            ChatBackendNotReady.modelUnavailable,
          );
        }
        if (replaces()) {
          try {
            await _selectDefault();
          } catch (_) {}
        }
        return;
      }
    }();
  }
}

/// Waits until the open chat's model is selected, before a turn or a file
/// reads the selection. Throws [ChatBackendNotReadyException] when the chat
/// has no model to send with, or it could not be looked for, and
/// [ChatSendNotSent] when the chat was left meanwhile. Null when there is
/// nothing to wait for.
Future<void>? settleOpenChatModel(dynamic ref) =>
    (ref.read(openChatModelProvider) as OpenChatModel)._ready();

/// What a send or an edit keeps to before it writes or cuts anything. The
/// open chat's own model is selected first ([settleOpenChatModel]). Where
/// the mixed chat's switch offer applies
/// ([_offerHermesConnectionSwitchForMixedChat]) it runs next; then the model
/// that will answer, on the connection the offer ended on, is asked
/// ([requireChatBackendReady]). Throws [ChatBackendNotReadyException] for a
/// backend that cannot take the turn, and [StateError] when the chat, an
/// account or the model changed while it waited.
///
/// Null when nothing had to be waited for, so the caller goes on in the same
/// turn of the event loop.
Future<void>? prepareChatTurnBackend(dynamic ref) {
  final settling = settleOpenChatModel(ref);
  if (settling == null) return _prepareAnsweringBackend(ref);
  return settling.then((_) => _prepareAnsweringBackend(ref));
}
