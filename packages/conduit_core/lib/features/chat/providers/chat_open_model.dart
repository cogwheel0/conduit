part of 'chat_providers.dart';

/// Keeps the open chat on the model it was saved with, until the user picks
/// another by hand in it. An automatic choice (the default model, a new model
/// list) asks here before it selects anything, and a send waits here, so the
/// chat's own model wins whichever of them comes first.
///
/// A chat whose own model was a Direct connection's and is gone has none: no
/// other is selected for it, and its sends are refused until the model is
/// listed again or the user picks one.
final openChatModelProvider = Provider<OpenChatModel>(OpenChatModel.new);

final class _SavedChatModel {
  _SavedChatModel(this.owner, this.chatId, this.modelId);

  final ChatMutationOwnerToken owner;
  final String chatId;
  final String modelId;

  /// Under way while the model is looked for.
  Future<void>? lookup;

  /// What the last finished lookup found, once [answered]: null when the
  /// model is no longer offered.
  Model? found;
  bool answered = false;

  /// Whether the model is a Direct connection's ([isUserDirectModel]). One
  /// Open WebUI stores by its provider-facing id is known by the model found.
  late bool userDirect = isUserDirectModelId(modelId);

  bool get lost => userDirect && answered && found == null;
}

class OpenChatModel {
  OpenChatModel(this._ref);

  final Ref _ref;
  _SavedChatModel? _saved;

  /// Whether the selection was emptied for a chat whose model is gone.
  bool _emptied = false;

  bool get _picked => _ref.read(isManualModelSelectionProvider);

  /// The open chat's saved model as the chat was opened, or as it was first
  /// known. Later copies of the chat do not change it: another device's pick
  /// or a comparison's list applies when the chat is opened again.
  _SavedChatModel? _current() {
    final saved = _saved;
    if (saved != null && chatMutationTokenStillActive(_ref, saved.owner)) {
      return saved;
    }
    final chat = _ref.read(activeConversationProvider);
    final modelId = chat?.model?.trim() ?? '';
    return _saved = modelId.isEmpty
        ? null
        : _SavedChatModel(
            captureChatMutationOwner(_ref, chat),
            chat!.id,
            modelId,
          );
  }

  bool _runsOn(_SavedChatModel saved, Model? model) {
    if (model == null) return false;
    if (identical(model, saved.found)) return true;
    final registry = _ref.read(directModelRegistryProvider);
    final binding = registry.resolve(model);
    if (binding?.source == DirectModelSource.openWebUi &&
        binding?.openWebUiModelId == saved.modelId) {
      // Still the chat's once its connection stops listing it.
      saved
        ..found = model
        ..userDirect = true;
      return true;
    }
    return model.id == saved.modelId &&
        !registry.hasOpenWebUiWireModel(saved.modelId);
  }

  /// Which opened chat has a saved model, by identity: a choice that waited
  /// tells from it whether another chat was opened meanwhile. Null for none.
  Object? get openedChat => _current();

  /// Whether [model], if selected, stays: it is the open chat's own, or was
  /// picked by hand in it.
  bool keeps(Model? model) {
    final saved = _current();
    return model != null && saved != null && (_picked || _runsOn(saved, model));
  }

  /// What [current] stays, whichever list lacks it, when it is a Direct
  /// connection's model the user picked by hand (in a new chat too) or the
  /// open chat's own: the object [listed] now offers under its id, else
  /// [current] itself. A list may be older than the model. Where the model
  /// is gone, [current] resolves to no connection, so what is sent on it is
  /// refused rather than sent to another provider. Null for any other model.
  Model? held(Model? current, [Iterable<Model> listed = const <Model>[]]) {
    if (current == null ||
        !isUserDirectModel(current) ||
        !(_picked || keeps(current))) {
      return null;
    }
    final registry = _ref.read(directModelRegistryProvider);
    return listed
            .where(
              (model) =>
                  model.id == current.id && registry.resolve(model) != null,
            )
            .firstOrNull ??
        current;
  }

  /// Whether the open chat's own model is gone and nothing may stand in for
  /// it: nothing is selected, and its sends are refused.
  bool get refuses => !_picked && (_current()?.lost ?? false);

  /// Whether an automatic choice must leave [selected] alone: the open chat
  /// [keeps] it, its own model is not known yet, or none may stand in for it.
  bool decidesOver(Model? selected) {
    final saved = _current();
    return saved != null && (!saved.answered || refuses || keeps(selected));
  }

  /// Another chat was opened, or none is open now.
  void chatOpened() {
    _saved = null;
    if (_emptied) {
      _emptied = false;
      unawaited(Future<void>(_restoreDefault));
    }
    final saved = _current();
    if (saved == null || _runsOn(saved, _ref.read(selectedModelProvider))) {
      return;
    }
    // A pick made before this chat was opened is not a pick in it.
    final pickedBefore = _picked;
    _ref.read(isManualModelSelectionProvider.notifier).set(false);
    unawaited(
      _lookUp(saved, pickedBefore: pickedBefore).catchError((Object error) {
        DebugLogger.warning(
          'saved-model-lookup-failed',
          scope: 'chat/model',
          data: {'error': error.runtimeType.toString()},
        );
      }),
    );
  }

  /// Selects the default again after a chat that had none selected, unless
  /// what came next chose for itself.
  void _restoreDefault() {
    if (!_ref.mounted ||
        _ref.read(selectedModelProvider) != null ||
        _ref.read(pendingFolderIdProvider) != null ||
        _picked ||
        refuses) {
      return;
    }
    _ref.invalidate(defaultModelProvider);
    _ref.read(defaultModelProvider.future).ignore();
  }

  /// Selects the open chat's saved model where the selection is another the
  /// user did not pick in it. A model no longer offered leaves the selection
  /// as it is, or empties it when it was a Direct connection's ([refuses]);
  /// one that could not be looked for throws. Null when there is
  /// nothing to wait for.
  Future<void>? settle() {
    final saved = _current();
    // A Direct model whose connection was read again is another object.
    final selected = _ref.read(selectedModelProvider);
    if (selected != null &&
        isUserDirectModel(selected) &&
        _ref.read(directModelRegistryProvider).resolve(selected) == null) {
      final listed =
          _ref.read(directModelDiscoveryProvider).value?.models ??
          const <Model>[];
      final now = held(selected, listed);
      if (now != null && !identical(now, selected)) {
        _ref.read(selectedModelProvider.notifier).set(now);
      }
    }
    if (saved == null ||
        _picked ||
        _runsOn(saved, _ref.read(selectedModelProvider))) {
      return null;
    }
    // A coding agent is asked for once: selecting it selects its terminal,
    // which the user may have left since.
    if (saved.answered && isTerminalAgentModelId(saved.modelId)) return null;
    return saved.lookup ?? _lookUp(saved);
  }

  Future<void> _lookUp(_SavedChatModel saved, {bool pickedBefore = false}) =>
      saved.lookup = _select(
        saved,
        pickedBefore: pickedBefore,
      ).whenComplete(() => saved.lookup = null);

  Future<void> _select(
    _SavedChatModel saved, {
    required bool pickedBefore,
  }) async {
    bool wanted() =>
        _ref.mounted &&
        identical(_saved, saved) &&
        chatMutationTokenStillActive(_ref, saved.owner) &&
        !_picked;
    final agent = isTerminalAgentModelId(saved.modelId);
    final model = agent
        ? await resolveTerminalAgentModel(
            _ref,
            saved.modelId,
            chatId: saved.chatId,
          )
        : await modelSavedWithChat(_ref.read, saved.modelId, isCurrent: wanted);
    if (!wanted()) return;
    saved
      ..found = model
      ..answered = true;
    if (saved.lost) {
      if (_ref.read(selectedModelProvider) != null) {
        _ref.read(selectedModelProvider.notifier).clear();
      }
      _emptied = true;
      return;
    }
    if (model == null) {
      if (pickedBefore) {
        _ref.read(isManualModelSelectionProvider.notifier).set(true);
      }
      return;
    }
    if (agent) {
      _ref
          .read(selectedTerminalIdProvider.notifier)
          .set(terminalAgentTerminalId(model));
    }
    if (!identical(_ref.read(selectedModelProvider), model)) {
      _ref.read(selectedModelProvider.notifier).set(model, allowHidden: true);
    }
  }
}

/// Waits until the open chat's own model is selected ([OpenChatModel.settle]),
/// before a turn reads the selection. Throws [ChatBackendNotReadyException]
/// when that model could not be looked for or is a Direct connection's and
/// gone, rather than let the turn go to another, and [ChatSendNotSent] when
/// the chat was left meanwhile. Null when there is nothing to wait for.
Future<void>? settleOpenChatModel(dynamic ref) {
  final openChat = ref.read(openChatModelProvider) as OpenChatModel;
  final settling = openChat.settle();
  if (settling == null) return null;
  final chat = captureChatMutationOwner(
    ref,
    ref.read(activeConversationProvider) as Conversation?,
  );
  return () async {
    var failed = false;
    try {
      await settling;
    } catch (_) {
      failed = true;
    }
    if (!chatMutationTokenStillActive(ref, chat)) {
      throw ChatSendNotSent(
        'The conversation changed while preparing the message.',
      );
    }
    // A model picked by hand meanwhile needs no lookup.
    if (openChat.refuses ||
        failed && ref.read(isManualModelSelectionProvider) != true) {
      throw const ChatBackendNotReadyException(
        ChatBackendNotReady.modelUnavailable,
      );
    }
  }();
}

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
