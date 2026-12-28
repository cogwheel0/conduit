part of 'chat_providers.dart';

/// Which model a chat uses now, from what is known now: nothing here is
/// remembered, so nothing can be out of date.
sealed class ChatModel {
  const ChatModel();
}

/// [model], or null where none is saved, picked or selected.
final class UsesModel extends ChatModel {
  const UsesModel(this.model);
  final Model? model;
}

/// Still loading, or only its backend can tell: [find] waits or asks, and the
/// question is put again after it. [shown], when it is the model in question,
/// may go on if it cannot be found out. A send asks [again] instead, where a
/// list could not be read.
final class FindingModel extends ChatModel {
  const FindingModel(
    this.find, {
    this.shown,
    this.loading = false,
    this.answerer = false,
    Future<void> Function()? again,
  }) : again = again ?? find;
  final Future<void> Function() find;
  final Future<void> Function() again;
  final Model? shown;

  /// Whether a list is on its way, rather than one question to be asked.
  final bool loading;

  /// Whether it is who answered the chat that is still to be read
  /// ([readChatConnectionNotes]): where it can't be, the chat is held back.
  final bool answerer;
}

/// Its model is gone, and the default is of another service: nothing is sent.
final class NoModel extends ChatModel {
  const NoModel();
}

/// `ref.read`, of any kind of ref.
typedef ChatModelRead = T Function<T>(ProviderListenable<T> provider);

/// The model picked by hand in [chat], else none. In a new chat, which has no
/// service to keep to yet, only a Direct connection's is held to: any other
/// gives way with its backend, as when Hermes is turned off.
Model? _pickIn(ChatModelRead read, Conversation? chat) {
  final pick = read(isManualModelSelectionProvider.notifier).pickIn(chat);
  return chat == null && directBindingOf(pick) == null ? null : pick;
}

/// A shared chat's is its owner's: nothing is sent there, and the next chat
/// keeps the model selected.
String _savedModelId(Conversation? chat) =>
    isSharedLinkChatId(chat?.id) ? '' : chat?.model?.trim() ?? '';

/// Whether the open chat's saved model, or a pick made in it (or in a new
/// chat), says what is selected, rather than an automatic choice.
bool chatOwnsSelection(ChatModelRead read) {
  final chat = read(activeConversationProvider);
  return _savedModelId(chat).isNotEmpty || _pickIn(read, chat) != null;
}

/// The model picked in [chat], else the one shown that was saved with it, as
/// it is listed now where that is shown.
Model? _knownIn(ChatModelRead read, Conversation? chat) {
  final pick = _pickIn(read, chat);
  final shown = read(selectedModelProvider);
  if (shown == null) return pick;
  if (pick != null) {
    return shown.id == pick.id &&
            ModelService.of(shown) == ModelService.of(pick)
        ? shown
        : pick;
  }
  // A connection kept in Open WebUI is stored by its provider's id, which
  // another may share: the one already shown is the one meant, unless the
  // chat's own is noted.
  final savedId = _savedModelId(chat);
  if (savedId.isEmpty || directBindingOf(shown)?.openWebUiModelId != savedId) {
    return null;
  }
  return switch (savedModelOwner(read, chat, savedId)) {
    null => null,
    (:final service, noted: true) when service != ModelService.of(shown) =>
      null,
    _ => shown,
  };
}

/// Whether [model] is the one the open chat was saved with or that was picked
/// in it, a new chat's too, or a chat that is open has none yet. A new chat
/// with no pick is on none: what is selected is still the last chat's.
bool openChatIsOn(ChatModelRead read, Model? model) {
  final chat = read(activeConversationProvider);
  final known =
      read(isManualModelSelectionProvider.notifier).pickIn(chat) ??
      _knownIn(read, chat);
  final id = known?.id ?? _savedModelId(chat);
  return id.isEmpty ? chat != null : id == model?.id;
}

/// Whether [chat]'s own model is gone, whatever takes its place.
bool chatModelIsGone(ChatModelRead read, Conversation? chat) =>
    chatModelNow(read, chat, standIn: (model: null)) is NoModel;

/// The model whose settings the form of the app's open [chat] is for (null: a
/// new chat): its own, never the one that takes its place once it is gone,
/// which other chats run on.
Model? chatSettingsModel(ChatModelRead read, Conversation? chat) =>
    switch (chatModelNow(read, chat, standIn: (model: null))) {
      UsesModel(:final model) => model,
      FindingModel(:final shown?) => shown,
      // Only its form, and only until it is read who answered the chat.
      FindingModel(answerer: true)
          when read(selectedModelProvider)?.id == _savedModelId(chat) =>
        read(selectedModelProvider),
      _ => _pickIn(read, chat) ?? goneModel(_savedModelId(chat), chat),
    };

/// Model [id], which nobody offers now, as [chat]'s settings go by it (null: a
/// new chat's). Only an Open WebUI one is known by its id alone: any other
/// says by itself what it is, and has none of those settings.
Model? goneModel(String id, Conversation? chat) =>
    ModelService.saved(id, chat).isOpenWebUi ? Model(id: id, name: id) : null;

/// The model [chat] uses (null: a new chat): the one picked in it, else the
/// one it was saved with, while its backend offers it. Once gone, the default
/// takes its place, but only one of the same service ([ModelService]): a chat
/// never changes service by itself. [standIn] is a default just resolved.
ChatModel chatModelNow(
  ChatModelRead read,
  Conversation? chat, {
  ({Model? model})? standIn,
}) => chatModelOf(
  read,
  chat,
  known: _knownIn(read, chat),
  selected: read(selectedModelProvider),
  standIn: standIn,
);

/// [chatModelNow] for a chat that need not be the app's open one: [known] is
/// the model picked in it.
ChatModel chatModelOf(
  ChatModelRead read,
  Conversation? chat, {
  required Model? known,
  required Model? selected,
  ({Model? model})? standIn,
}) {
  final savedId = _savedModelId(chat);
  if (known == null && savedId.isEmpty) return UsesModel(selected);
  final id = known?.id ?? savedId;
  final owner = known != null
      ? (service: ModelService.of(known), noted: false)
      : savedModelOwner(read, chat, savedId);
  // None shown takes its place: it may be another's of the same id.
  if (owner == null) {
    return FindingModel(() => readChatConnectionNotes(read), answerer: true);
  }
  final service = owner.service;
  final offered = offeredNow(
    read,
    id,
    service,
    chat: chat,
    known: known,
    shown: selected?.id == id ? selected : null,
    byWireId: !owner.noted || service.isDirect,
  );
  // A connection kept there before its server moved them to Tether is gone, and
  // so is its chat's model: the account's default is not it. Looked up only
  // now.
  if (offered == null &&
      known == null &&
      isKeptInOpenWebUi(chat) &&
      !accountMayKeepConnections(read)) {
    read(chatConnectionNotesProvider);
    final told = read(chatConnectionNotesProvider.notifier).of(chat!.id, id);
    if (told == null) {
      return FindingModel(() => readChatConnectionNotes(read), answerer: true);
    }
    if (told.note?.profileId != null) return const NoModel();
  }
  return offered ??
      _inPlaceOf(read, chat, id, service, selected: selected, standIn: standIn);
}

/// What [chat] uses where its own model [id] of [service] is not offered: the
/// default ([standIn], once resolved), if it is of the same service.
ChatModel _inPlaceOf(
  ChatModelRead read,
  Conversation? chat,
  String id,
  ModelService service, {
  required Model? selected,
  ({Model? model})? standIn,
}) {
  // Nothing leaves the device in reviewer mode, whose list is a demo's.
  if (read(reviewerModeProvider)) return UsesModel(selected);
  final Model? instead;
  if (standIn != null) {
    instead = standIn.model;
  } else {
    final fallback = read(defaultModelProvider);
    if (fallback.isLoading) {
      return FindingModel(() => read(defaultModelProvider.future));
    }
    instead = fallback.value;
  }
  return instead != null &&
          instead.id != id &&
          ModelService.of(instead) == service &&
          // Its session is on another gateway, which is another service.
          !(service.isHermes &&
              chat != null &&
              _hermesSessionIsElsewhere((read: read), chat))
      ? UsesModel(instead)
      : const NoModel();
}

/// Whether the account's server may keep Direct connections. One from 0.13.4 on
/// keeps none: an id in its chats is the account's own, and nobody is noted or
/// asked for. So long as its version is not known, it may.
bool accountMayKeepConnections(ChatModelRead read) =>
    !read(openWebUiDirectConnectionsMovedToTetherProvider);

/// Whose model [id] is that [chat] names, the one it is saved with or an
/// answer's: the one answer for all that turn such an id into a model. An Open
/// WebUI chat stores one of a connection kept there by its provider's id,
/// which the server or another connection may offer too: this device's note
/// says whose it was ([noted]). Without one, as in a chat from before or from
/// another device, the id says it. Null while the notes are not read:
/// [readChatConnectionNotes].
({ModelService service, bool noted})? savedModelOwner(
  ChatModelRead read,
  Conversation? chat,
  String id,
) {
  final byId = (service: ModelService.saved(id, chat), noted: false);
  if (chat == null ||
      id.isEmpty ||
      !byId.service.isOpenWebUi ||
      !isKeptInOpenWebUi(chat) ||
      !accountMayKeepConnections(read)) {
    return byId;
  }
  read(chatConnectionNotesProvider);
  final told = read(chatConnectionNotesProvider.notifier).of(chat.id, id);
  if (told == null) return null;
  final note = told.note;
  return note == null
      ? byId
      : (service: _serviceOfNote(read, note), noted: true);
}

ModelService _serviceOfNote(ChatModelRead read, ChatConnectionNote note) {
  final profileId = note.profileId;
  if (profileId == null) return ModelService.openWebUi;
  final records =
      read(openWebUiDirectConnectionsProvider).value?.records ?? const [];
  if (records.any((record) => record.profile.id == profileId)) {
    return ModelService.direct(profileId);
  }
  // Its key was edited, which gives it another id. Two at that address: none
  // is known to be it.
  final there = [
    for (final record in records)
      if (ChatConnectionNote.hashAddress(record.profile.baseUrl) ==
          note.address)
        record.profile.id,
  ];
  return ModelService.direct(there.length == 1 ? there.single : profileId);
}

/// Whether [service] offers model [id] now; null when it is gone. [known] is
/// the model itself, unless only its saved id is.
ChatModel? offeredNow(
  ChatModelRead read,
  String id,
  ModelService service, {
  Conversation? chat,
  Model? known,
  Model? shown,
  bool byWireId = true,
}) {
  final agentTerminal = parseTerminalAgentModelId(id)?.terminalId;
  if (agentTerminal != null) {
    final selected = read(selectedTerminalIdProvider);
    final key = _agentKey(read, chat, id);
    final last = read(_modelAnswersProvider)[key];
    // Left or gone since: only a pick by hand goes back to it.
    final left = last != null && last.answer == null;
    if (known != null || shown != null && !left) {
      return selected == agentTerminal ? UsesModel(known ?? shown) : null;
    }
    // Asked once per opening: finding it selects its terminal, which the
    // user may leave after.
    final opening = read(chatPicksSessionProvider);
    return switch (_answer(read, key, () async {
      final agent = await resolveTerminalAgentModel(
        (read: read),
        id,
        chatId: chat?.id,
      );
      if (agent != null &&
          identical(read(chatPicksSessionProvider), opening) &&
          read(activeConversationProvider)?.id == chat?.id &&
          _pickIn(read, chat) == null &&
          !read(terminalChoiceProvider)
              .isByHand(read(selectedTerminalIdProvider))) {
        read(selectedTerminalIdProvider.notifier).set(agentTerminal);
      }
      return agent;
    })) {
      UsesModel() when read(selectedTerminalIdProvider) != agentTerminal =>
        null,
      final answer => answer,
    };
  }

  final registry = read(directModelRegistryProvider);
  // Its connection says whether a Direct model is offered, never a list: a
  // list may be older than the model, or hold a server's of the same id.
  if (known ?? shown case final model?
      when service.isDirect &&
          ModelService.of(model) == service &&
          registry.resolve(model) != null) {
    return UsesModel(model);
  }
  final list = read(modelsProvider);
  final listed = list.value ?? const <Model>[];
  final wire = known == null && byWireId
      ? registry.resolveOpenWebUiWireModel(
          service.isDirect
              ? listed.where((m) => ModelService.of(m) == service)
              : listed,
          id,
        )
      : null;
  if (wire != null) return UsesModel(wire);
  if (service.isDirect) {
    final discovery = read(directModelDiscoveryProvider);
    final model = [...?discovery.value?.models, ...listed]
        .where(
          (m) =>
              m.id == id &&
              ModelService.of(m) == service &&
              registry.resolve(m) != null,
        )
        .firstOrNull;
    if (model != null) return UsesModel(model);
    if (discovery.isLoading || (discovery.value?.isRefreshing ?? false)) {
      return FindingModel(read(_directConnectionsReadProvider), loading: true);
    }
    // A server may name a model of its own that way.
    if (known != null || chat != null) return null;
  }
  final model = listed
      .where((m) => m.id == id && !isLocallyMintedDirectModel(m))
      .firstOrNull;
  if (model != null) return UsesModel(model);
  final catalog =
      service.isLibreChat ||
          read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
      ? read(libreChatModelCatalogProvider)
      : null;
  final unread = catalog != null && libreChatCatalogUnread(catalog);
  // LibreChat's catalog could not be read: nobody can say what is gone, and
  // nobody waits for its next tries. No turn goes to a model it didn't confirm,
  // shown or not.
  if (service.isLibreChat && unread && catalog.hasError) {
    return FindingModel(
      () => Future<void>.error(catalog.error!, catalog.stackTrace),
      again: read(libreChatCatalogForSendProvider),
    );
  }
  // The list does not wait for the gateway's models or LibreChat's catalog.
  final Future<void> Function()? loading;
  if (service.isHermes) {
    loading = _hermesLoading(read);
  } else if (unread && !catalog.hasError) {
    loading = read(libreChatCatalogForSendProvider);
  } else {
    loading = null;
  }
  if (loading != null) {
    return FindingModel(
      loading,
      shown: service.isLibreChat ? null : shown,
      loading: true,
    );
  }
  if (list.isLoading || !list.hasValue) {
    return FindingModel(
      () async => await read(modelsProvider.future),
      shown: shown,
    );
  }
  final api = read(apiServiceProvider);
  if (api == null || service.isHermes || service.isLibreChat) return null;
  // Hidden from the picker, or gone.
  return _answer(
    read,
    id,
    () async {
      Model? among(List<Model> all) => all.where((m) => m.id == id).firstOrNull;
      final models = read(modelsProvider.notifier);
      final justRead = await models.serverModelsJustRead();
      if (justRead != null) {
        final model = among(justRead);
        // One shown there but not listed: the list is newer than that answer.
        if (model != null && model.isHidden) return model;
      }
      // It may have been added since. Asked once for each list just read.
      final answers = read(_modelAnswersProvider);
      final past = (id, 'past the list');
      final readAt = justRead == null ? null : read(serverModelsReadAtProvider);
      if (answers[past] case (:final listed?, answer: final Future<Model?> told)
          when listed == readAt) {
        return told;
      }
      final asked = api.getModels(includeHidden: true).then(among);
      answers[past] = (listed: readAt, answer: asked);
      try {
        return await asked;
      } catch (_) {
        if (identical(answers[past]?.answer, asked)) answers.remove(past);
        rethrow;
      }
    },
    listed: (listed, read(serverModelsReadAtProvider)),
    shown: shown,
  );
}

/// What the Hermes models wait for: the gateway's list, or, looking turned off
/// at first, the saved secrets.
Future<void> Function()? _hermesLoading(ChatModelRead read) {
  if (read(hermesConfigProvider).isUsable) {
    return read(hermesDesktopModelsProvider).isLoading
        ? () async => await read(hermesDesktopModelsProvider.future)
        : null;
  }
  return read(hermesSecretsLoadingProvider)
      ? read(hermesConfigProvider.notifier).waitForSecretsHydration
      : null;
}

/// Completes once the Direct connections have been read: the first time, and
/// again behind the models restored from the last run.
final _directConnectionsReadProvider = Provider<Future<void> Function()>((ref) {
  // Through the container: Riverpod pauses the listeners of a provider
  // nothing listens to.
  final container = ref.container;
  return () async {
    await container.read(directModelDiscoveryProvider.future);
    final done = Completer<void>();
    final reading = container.listen(directModelDiscoveryProvider, (_, next) {
      if (done.isCompleted) return;
      if (next.hasError ||
          !(next.isLoading || (next.value?.isRefreshing ?? false))) {
        done.complete();
      }
    }, fireImmediately: true);
    try {
      await done.future;
    } finally {
      reading.close();
    }
  };
});

/// What backends answered, by the question put to them: a [Model], null for
/// none, or a future while they are asked. It stands while the lists it was
/// asked past ([_answer]) do. Another server or account starts over.
final _modelAnswersProvider =
    Provider<Map<Object, ({Object? listed, Object? answer})>>((ref) {
      ref.watch(apiServiceProvider);
      return {};
    });

ChatModel? _answer(
  ChatModelRead read,
  Object question,
  Future<Model?> Function() ask, {
  Object? listed,
  Model? shown,
}) {
  final answers = read(_modelAnswersProvider);
  final last = answers[question];
  final known = last != null && last.listed == listed ? last : null;
  if (known != null && known.answer == null) return null;
  if (known?.answer case final Model model) return UsesModel(model);
  return FindingModel(() {
    if (known?.answer case final Future<void> running) return running;
    late final Future<void> asking;
    // Asked again since, about a newer list, or the agent's terminal left: that
    // one's answer counts.
    bool isLatest() => identical(answers[question]?.answer, asking);
    asking = () async {
      try {
        final answer = await ask();
        if (isLatest()) answers[question] = (listed: listed, answer: answer);
      } catch (_) {
        // Nobody can say: what was known past an older list still stands.
        if (isLatest()) {
          if (last == null || last.answer is Future) {
            answers.remove(question);
          } else {
            answers[question] = (listed: listed, answer: last.answer);
          }
        }
        rethrow;
      }
    }();
    answers[question] = (listed: listed, answer: asking);
    return asking;
  }, shown: shown);
}

Object _agentKey(ChatModelRead read, Conversation? chat, String id) =>
    (read(chatPicksSessionProvider), chat?.id, id);

/// Notes that the terminal under the open chat's coding agent was left or is
/// gone: a pick of the agent ends, and this opening of the chat does not go
/// back to one it was saved with.
void agentTerminalLeft(ChatModelRead read) {
  final chat = read(activeConversationProvider);
  if (chat == null) return;
  read(isManualModelSelectionProvider.notifier).set(false);
  read(_modelAnswersProvider)[_agentKey(read, chat, _savedModelId(chat))] = (
    listed: null,
    answer: null,
  );
}

/// How often a model is looked for again when what was waited for changed
/// nothing.
const maxModelQuestions = 8;

/// The model a turn is asked of: what was picked, saved or shown in its chat as
/// it was asked for. Whatever is picked later is the next turn's. Nothing on a
/// turn's way reads the selection but this, as it is made.
///
/// Only what was not known then is found out later ([find]). Whether its
/// backend still offers the model is looked at each time: one that was removed
/// since is asked nothing, and nothing takes its place.
final class TurnModel {
  TurnModel._(this._chat);

  /// For a turn in [chat], the open one, or a new chat (null).
  factory TurnModel.chosenNow(dynamic ref, Conversation? chat) =>
      TurnModel._(chat)
        .._connection = _readHermesConnectionId(ref)
        .._choose(ref);

  final Conversation? _chat;

  String? _connection;

  /// The pick a comparison's column may be on.
  ChatModelPick? get pick => _pick;
  ChatModelPick? _pick;
  Model? _known;
  Model? _selected;

  /// Found, and whether it was on the server's list then.
  Model? _model;
  bool _listed = false;

  /// The connection of a Direct model still to be found.
  DirectConnectionProfile? _profile;

  void _choose(dynamic ref) {
    final ChatModelRead read = ref.read;
    _pick = read(chatModelPickProvider);
    _known = _knownIn(read, _chat);
    _selected = read(selectedModelProvider);
    _model = null;
    if (chatModelOf(read, _chat, known: _known, selected: _selected)
        case UsesModel(:final model?)) {
      _settle(ref, model);
    } else {
      _profile = _profileNow(read);
    }
  }

  void _settle(dynamic ref, Model model) {
    _model = model;
    _listed =
        directBindingOf(model) == null &&
        !isTerminalAgentModelId(model.id) &&
        _listedNow(ref, model.id) != null;
  }

  DirectConnectionProfile? _profileNow(ChatModelRead read) {
    final id = DirectModelId.decode(_known?.id ?? _savedModelId(_chat));
    return id == null
        ? null
        : read(directConnectionProfilesProvider).value
              ?.where((profile) => profile.id == id.profileId)
              .firstOrNull;
  }

  /// Whether the connection to find the model on is asked elsewhere now.
  bool _connectionChanged(ChatModelRead read) {
    final then = _profile;
    if (then == null) return false;
    final now = _profileNow(read);
    return now == null || !asksDirectConnectionTheSame(then, now);
  }

  /// Model [id] on the list there is. A turn does not load one to see that.
  static Model? _listedNow(dynamic ref, String id) =>
      ref.exists(modelsProvider) as bool
      ? (ref.read(modelsProvider) as AsyncValue<List<Model>>).value
            ?.where((model) => model.id == id)
            .firstOrNull
      : null;

  /// Nothing was chosen yet: a new chat's first model is waited for.
  bool get _isOpen =>
      _model == null &&
      _known == null &&
      _selected == null &&
      _savedModelId(_chat).isEmpty;

  /// Another Hermes connection, once the person agreed to switch to it on the
  /// way, has models of its own: the chat's there is taken.
  void afterHermesOffer(dynamic ref) {
    if (_readHermesConnectionId(ref) != _connection) _choose(ref);
    _connection = _readHermesConnectionId(ref);
  }

  ChatModel _now(dynamic ref) {
    final ChatModelRead read = ref.read;
    final model = _model;
    if (model == null) {
      if (_isOpen) _choose(ref);
      if (_connectionChanged(read)) return const NoModel();
      return _model == null
          ? chatModelOf(read, _chat, known: _known, selected: _selected)
          : UsesModel(_model);
    }
    // Its terminal can be left since, which is the next turn's.
    if (isTerminalAgentModelId(model.id) || read(reviewerModeProvider)) {
      return UsesModel(model);
    }
    if (directBindingOf(model) != null) {
      return read(directModelRegistryProvider).resolve(model) == null
          ? const NoModel()
          : UsesModel(model);
    }
    // Neither listed nor picked or saved: the one selected, as it is.
    if (!_listed && _known == null && _savedModelId(_chat).isEmpty ||
        read(modelsProvider).isLoading ||
        _listedNow(ref, model.id) != null) {
      return UsesModel(model);
    }
    // Hidden from the picker since, or gone.
    return offeredNow(
          read,
          model.id,
          ModelService.of(model),
          chat: _chat,
          known: model,
          shown: model,
        ) ??
        const NoModel();
  }

  /// The model as far as it is known now; null while it is not, or when it is
  /// gone.
  Model? now(dynamic ref) => switch (_now(ref)) {
    UsesModel(:final model) => model,
    FindingModel(:final shown) => _model ?? shown,
    NoModel() => null,
  };

  /// The model, asked until it is known, as [chatTurnModel] does and throws.
  FutureOr<Model?> find(
    dynamic ref, {
    required ChatMutationOwnerToken askedAs,
    bool Function()? wanted,
  }) {
    final ChatModelRead read = ref.read;
    return _askChatModel(
      ref,
      _chat,
      () {
        _requireChatStillOpen(ref, askedAs);
        if (!(wanted?.call() ?? true)) {
          throw ChatSendNotSent('No longer wanted.');
        }
        return _now(ref);
      },
      (model) {
        // The picker shows it, unless the person has picked for the next turn.
        final shown = read(selectedModelProvider);
        if (identical(shown, _selected) && !identical(shown, model)) {
          read(selectedModelProvider.notifier).show(model);
          _selected = model;
        }
        if (model != null) _settle(ref, model);
        return model;
      },
    );
  }
}

/// Waits until it is read who answered with model [id] in [chat], the open one,
/// which [_listedModel] asks for; it says so where that can't be read. Null
/// when it is known already. Throws [ChatSendNotSent] once [chat] was left.
Future<void>? waitForAnswerer(dynamic ref, Conversation? chat, String? id) {
  final ChatModelRead read = ref.read;
  if (id == null || savedModelOwner(read, chat, id) != null) return null;
  final owner = captureChatMutationOwner(ref, chat);
  return readChatConnectionNotes(read)
      .catchError((Object _) {})
      .then((_) => _requireChatStillOpen(ref, owner));
}

/// The listed model of [id], else [turn]'s when it is that
/// one, else one known by its id alone: a comparison's column model the list
/// no longer holds is still asked by its id. Never a direct model by its id
/// alone, which the server would be asked for as its own: null then. One that a
/// connection answered in the open chat is that connection's
/// ([savedModelOwner]).
Model? _listedModel(dynamic ref, String id, TurnModel turn) {
  final ChatModelRead read = ref.read;
  final chat = read(activeConversationProvider);
  switch (savedModelOwner(read, chat, id)) {
    case null:
      throw const ChatBackendNotReadyException(
        ChatBackendNotReady.modelsUnread,
      );
    case (:final service, noted: true) when service.isDirect:
      return switch (offeredNow(read, id, service, chat: chat)) {
        UsesModel(:final model) => model,
        _ => null,
      };
    case _:
  }
  final listed =
      (ref.read(modelsProvider) as AsyncValue<List<Model>>).asData?.value ??
      const <Model>[];
  final selected = turn.now(ref);
  return listed.where((model) => model.id == id).firstOrNull ??
      (selected?.id == id ? selected : null) ??
      (DirectModelId.decode(id) == null ? Model(id: id, name: id) : null);
}

/// Refuses to go on once [owner]'s chat is no longer the open one.
void _requireChatStillOpen(dynamic ref, ChatMutationOwnerToken owner) {
  if (chatMutationTokenStillActive(ref, owner)) return;
  throw ChatSendNotSent(
    'The conversation changed while preparing the message.',
  );
}

/// The folder [chat]'s requests name: a temporary one's own. The server reads
/// a stored chat's from the chat, and has none for a temporary one.
Future<String?> _temporaryChatFolderId(dynamic ref, Conversation? chat) async =>
    isUnstoredChat(chat)
    ? (await folderOfAccount(ref, chat?.folderId)).id
    : null;

/// The id [folderId] has now ([SyncEngine.folderIdNow]).
String? _folderIdNow(dynamic ref, String? folderId) => folderId == null
    ? null
    : (ref.read(syncEngineProvider.notifier) as SyncEngine).folderIdNow(
        folderId,
      );

/// Whether the new chat on show is still that of folder [draftFolderId]'s page
/// ([newChatDraftFolderProvider]), wherever its chat goes: by the ids
/// both have now, as whoever put the draft's folder back may hold the old one.
bool _draftIsInFolder(dynamic ref, String? draftFolderId) =>
    _folderIdNow(ref, ref.read(newChatDraftFolderProvider) as String?) ==
    _folderIdNow(ref, draftFolderId);

/// [folderId] while the account in charge has that folder, else null. A
/// temporary chat can outlast its folder, and one on a device's own model the
/// account it was started under. Not [known] when the account's folders cannot
/// be read: then nobody can say whose the folder is, or that it is gone.
Future<({String? id, bool known})> folderOfAccount(
  dynamic ref,
  String? folderId,
) async {
  folderId = _folderIdNow(ref, folderId);
  if (folderId == null || folderId.isEmpty) return (id: null, known: true);
  try {
    final folders = await ref.read(foldersProvider.future) as List<Folder>;
    if (folders.any((folder) => folder.id == folderId)) {
      return (id: folderId, known: true);
    }
    // The list is empty after a failed read too, and without the account's
    // store. The store itself says whether the folder is gone.
    final store = _readAppDatabaseOrNull(ref);
    if (store == null) return (id: null, known: false);
    // One deleted here is still in it until the server has deleted it too.
    final stored = await store.foldersDao.getFolder(folderId);
    final there = stored != null && !stored.deleted;
    return (id: there ? folderId : null, known: true);
  } catch (_) {
    return (id: null, known: false);
  }
}

/// What [chatModelNow] says of the open chat, and past which lists: another
/// value once [chatTurnModel] may find a model it did not. A list on its way
/// counts as one that failed, or each try would call for the next.
final openChatModelStandingProvider = Provider.autoDispose<Object>((ref) {
  final chat = ref.watch(activeConversationProvider);
  // A pick is read from its notifier.
  ref.watch(isManualModelSelectionProvider);
  // Not loaded for this: an answer that hangs on the list reads it.
  var readsList = false;
  T read<T>(ProviderListenable<T> provider) {
    readsList |= identical(provider, modelsProvider);
    return ref.watch(provider);
  }

  final Object? answer = switch (chatModelNow(read, chat)) {
    UsesModel(:final model) => (id: model?.id),
    FindingModel(:final answerer) => answerer,
    NoModel() => null,
  };
  return (
    answer,
    readsList ? ref.watch(modelsProvider).value : null,
    ref.watch(serverModelsReadAtProvider),
  );
});

/// The model [chat] sends with, asked until it is known: a model, or null as
/// for [UsesModel]. What sends asks here with the chat it is for, last before
/// it reads the selection, and again after each wait of its own. Throws
/// [ChatSendNotSent] once [chat] is no longer the open one, and
/// [ChatBackendNotReadyException] when it may not send, or its model could
/// not be found out. A future only when there was something to wait for.
/// [askedAs] is who asked, where that was before a wait of the caller's own.
/// Once it is no longer [wanted] it throws as for a chat that was left, and
/// the selection stays as it is.
FutureOr<Model?> chatTurnModel(
  dynamic ref,
  Conversation? chat, {
  ChatMutationOwnerToken? askedAs,
  bool Function()? wanted,
}) {
  final owner = askedAs ?? captureChatMutationOwner(ref, chat);
  final ChatModelRead read = ref.read;
  return _askChatModel(
    ref,
    chat,
    () {
      _requireChatStillOpen(ref, owner);
      if (!(wanted?.call() ?? true)) {
        throw ChatSendNotSent('No longer wanted.');
      }
      return chatModelNow(read, chat);
    },
    (model) {
      if (!identical(read(selectedModelProvider), model)) {
        read(selectedModelProvider.notifier).show(model);
      }
      return model;
    },
  );
}

/// The model of [chat], the open one, for a turn asked for in it now that
/// goes on in it should the app leave: [chatModelNow]'s answer as it is now,
/// whichever chat is open by then. Only what is not known yet is asked for
/// later, with what is picked, saved or shown there now. Throws as
/// [chatTurnModel] does, but for the leaving.
FutureOr<Model?> Function() chatModelOnceLeft(dynamic ref, Conversation chat) {
  final ChatModelRead read = ref.read;
  final known = _knownIn(read, chat);
  final selected = read(selectedModelProvider);
  final savedId = _savedModelId(chat);
  final now = chatModelNow(read, chat);
  final ChatModel Function() answer;
  if (now is! FindingModel) {
    answer = () => now;
  } else if (known == null && isTerminalAgentModelId(savedId)) {
    final service = ModelService.saved(savedId, chat);
    final shown = selected?.id == savedId ? selected : null;
    // Its terminal is asked whether it still offers it, and not selected,
    // which only the open chat does. Null in it: left before, or gone.
    var asked =
        offeredNow(read, savedId, service, chat: chat, shown: shown) == null
        ? (agent: null as Model?)
        : null;
    answer = () => switch (asked) {
      null => FindingModel(() async {
        asked = (
          agent: await resolveTerminalAgentModel(
            (read: read),
            savedId,
            chatId: chat.id,
          ),
        );
      }),
      (agent: final agent?) => UsesModel(agent),
      _ => _inPlaceOf(read, chat, savedId, service, selected: selected),
    };
  } else {
    answer = () => chatModelOf(read, chat, known: known, selected: selected);
  }
  return () => _askChatModel(ref, chat, answer, (model) => model);
}

/// Asks [now] until it says which model [chat] sends with, and has it [use]d.
FutureOr<Model?> _askChatModel(
  dynamic ref,
  Conversation? chat,
  ChatModel Function() now,
  Model? Function(Model? model) use,
) {
  FutureOr<Model?> ask(int left) {
    switch (now()) {
      case UsesModel(:final model):
        return use(model);
      case FindingModel(:final shown?) when left == 0:
        return use(shown);
      case FindingModel(:final again) when left > 0:
        return () async {
          var next = left - 1;
          try {
            await again();
          } catch (_) {
            // What was chosen meanwhile still counts, but nothing more is
            // waited for.
            next = 0;
          }
          return await ask(next);
        }();
      case final none:
        final reason = _whyNoModel(ref, chat);
        throw ChatBackendNotReadyException(
          none is FindingModel &&
                  reason == ChatBackendNotReady.modelUnavailable &&
                  (isLibreChatConversation(chat) || none.answerer)
              ? ChatBackendNotReady.modelsUnread
              : reason,
        );
    }
  }

  return ask(maxModelQuestions);
}

/// The missing model's backend being off or signed out, where that is why.
ChatBackendNotReady _whyNoModel(dynamic ref, Conversation? chat) {
  final own = isNativeHermesConversation(chat) || isLibreChatConversation(chat);
  final pick = own ? null : _pickIn(ref.read, chat);
  final gone = pick ?? Model(id: _savedModelId(chat), name: '');
  if (own ||
      pick != null ||
      gone.id.isNotEmpty && ModelService.saved(gone.id, chat).isOpenWebUi) {
    final off = chatBackendNotReady(
      ref,
      gone,
      conversation: chat,
      openChatDecides: pick == null,
    );
    if (off != null && off != ChatBackendNotReady.directChatOtherModel) {
      return off;
    }
  }
  return whyModelIsGone(ref, gone.id);
}

/// Notes that chat [chat], of the account whose store is [database], is
/// answered as [answererToNote] was told.
typedef NoteAnswerer = void Function(Conversation chat, AppDatabase? database);

/// Notes who answers a chat once a turn of [models] in it was taken: a refused
/// one leaves what was noted. Each is its connection's kept in Open WebUI, at
/// [address] where the caller knows it, or the account's own; one whose id
/// says whose it is needs no note. Asked for before anything is waited for: an
/// edited connection has another id after it, and [ref] may be gone. A
/// temporary chat leaves nothing here.
NoteAnswerer answererToNote(
  dynamic ref,
  Iterable<Model?> models, {
  String? address,
}) {
  final ChatModelRead read = ref.read;
  if (!accountMayKeepConnections(read)) return (_, _) {};
  final notes = [
    for (final model in models)
      ?switch (directBindingOf(model)) {
        null when model != null && ModelService.of(model).isOpenWebUi =>
          ChatConnectionNote.account(model.id),
        final binding? when binding.openWebUiModelId != null =>
          ChatConnectionNote(
            modelId: binding.openWebUiModelId!,
            profileId: binding.profileId,
            address: ChatConnectionNote.hashAddress(
              address ?? _addressOf(read, binding.profileId) ?? '',
            ),
          ),
        _ => null,
      },
  ];
  if (notes.isEmpty) return (_, _) {};
  final notifier = read(chatConnectionNotesProvider.notifier);
  return (chat, database) {
    if (isUnstoredChat(chat)) return;
    unawaited(notifier.put(database, chat.id, notes));
  };
}

String? _addressOf(ChatModelRead read, String profileId) =>
    read(openWebUiDirectConnectionsProvider).value?.records
        .where((record) => record.profile.id == profileId)
        .firstOrNull
        ?.profile
        .baseUrl;

/// Has the selection show what the open chat uses. A gone model keeps its
/// name while it is shown; none takes its place. [relisted] says the lists
/// were just read again.
void showChatModel(
  Ref ref, {
  ({Model? model})? standIn,
  bool relisted = false,
  int left = maxModelQuestions,
}) {
  // Through the container: the lists and the selection ask here themselves,
  // and Riverpod refuses a provider reading itself.
  final read = ref.container.read;
  final chat = read(activeConversationProvider);
  final shown = read(selectedModelProvider);
  switch (chatModelNow(read, chat, standIn: standIn)) {
    case UsesModel(:final model):
      // Read again, a Direct model is listed with what is new about it.
      final registry = read(directModelRegistryProvider);
      final now = !relisted || model == null || registry.resolve(model) == null
          ? model
          : read(modelsProvider).value
                    ?.where(
                      (m) => m.id == model.id && registry.resolve(m) != null,
                    )
                    .firstOrNull ??
                model;
      if (!identical(now, shown)) {
        read(selectedModelProvider.notifier).show(now);
      }
    case FindingModel(:final find) when left > 0:
      unawaited(
        find().then((_) {
          if (!ref.mounted || !chatOwnsSelection(read)) return;
          showChatModel(ref, left: left - 1);
        }, onError: (Object _) {}),
      );
    case FindingModel():
      break;
    case NoModel():
      final own =
          _pickIn(read, chat)?.id == shown?.id ||
          shown?.id == _savedModelId(chat) ||
          directBindingOf(shown)?.openWebUiModelId == _savedModelId(chat);
      if (shown != null && !own) {
        read(selectedModelProvider.notifier).show(null);
      }
  }
}

/// What a send or an edit keeps to before it writes or cuts anything. Where
/// the mixed chat's switch offer applies
/// ([_offerHermesConnectionSwitchForMixedChat]) it runs first: another
/// gateway may still offer the chat's model. Then the chat's model is asked
/// for ([chatTurnModel]), then whether its backend can take the turn
/// ([requireChatBackendReady]), and the chat's model once more. Throws
/// [ChatBackendNotReadyException] for a backend that cannot take the turn,
/// [EarlierMessagesNotSent] where the person has to be asked first and [agreed]
/// is no yes to it, and
/// [StateError] when the chat, an account or the model changed while it
/// waited, or it is no longer [wanted]: then no gateway is switched to and the
/// selection stays. [temporary] is what the message was sent as
/// ([ChatSendOwner]); null reads the switch. [question] is the send's own, to
/// be dispatched with it.
///
/// Null when nothing had to be waited for, so the caller goes on in the same
/// turn of the event loop.
Future<void>? prepareChatTurnBackend(
  dynamic ref, {
  bool? temporary,
  bool Function()? wanted,
  EarlierMessagesYes? agreed,
  HermesHistoryQuestion? question,

  /// The turn's; null takes the one chosen now.
  TurnModel? model,
}) {
  final chat = ref.read(activeConversationProvider) as Conversation?;
  final owner = captureChatMutationOwner(ref, chat);
  final turn = model ?? TurnModel.chosenNow(ref, chat);
  FutureOr<Model?> ask() => agreed != null
      ? turnModelNow(ref, agreed)
      : turn.find(ref, askedAs: owner, wanted: wanted);
  final offer = _hermesConnectionSwitchOffered(ref, chat)
      ? _offerHermesConnectionSwitchForMixedChat(
          ref,
          wanted: wanted,
          question: question,
        )
      : null;
  final asked = offer is Future<void>
      ? offer.then((_) {
          turn.afterHermesOffer(ref);
          return ask();
        })
      : ask();
  final ready = asked is Future<Model?>
      ? asked.then<void>(
          (model) => _requireAnsweringBackendReady(ref, temporary, model),
        )
      : _requireAnsweringBackendReady(ref, temporary, asked);
  if (ready == null) {
    requireEarlierMessagesSent(ref, agreed, turnModelNow(ref, agreed, turn));
    return null;
  }
  return ready
      .then((_) => ask())
      .then((model) => requireEarlierMessagesSent(ref, agreed, model));
}

/// The saved connection a Hermes session's own chat with [identity] is on.
HermesConnectionProfile? _nativeHermesOwner(dynamic ref, String identity) {
  final controller =
      ref.read(hermesConfigProvider.notifier) as HermesConfigController;
  return controller.sessionOwners.ownerOf(identity, controller.connections);
}

/// The saved connection a Hermes session's own [chat] is on, when that is not
/// the one in use; null too once it is no longer saved. Its own metadata says
/// so: only this app marks a chat native.
HermesConnectionProfile? _nativeHermesOwnerElsewhere(
  dynamic ref,
  Conversation chat,
) {
  final identity = chat.metadata[kHermesConnectionIdentityMetadataKey];
  if (identity is! String) return null;
  final owner = _nativeHermesOwner(ref, identity);
  final active = (ref.read(hermesConfigProvider) as HermesConfig).connectionId;
  return owner?.id == active ? null : owner;
}

/// Whether a send in [chat] on a Hermes model, whether or not this connection
/// offers it, will be offered a switch of connection
/// ([_offerHermesConnectionSwitchForMixedChat]): it answers on the one the
/// offer ends on, not on the active one.
bool _hermesConnectionSwitchOffered(dynamic ref, Conversation? chat) {
  final ChatModelRead read = ref.read;
  final savedId = _savedModelId(chat);
  final model =
      _knownIn(read, chat) ??
      (savedId.isEmpty ? read(selectedModelProvider) : null);
  final onHermes =
      isNativeHermesConversation(chat) ||
      (model == null
          ? ModelService.saved(savedId, chat).isHermes
          : isHermesModel(model));
  return onHermes &&
      (_hermesSessionIsElsewhere(ref) || _hermesConnectionRemoved(ref, chat));
}

/// Whether the session of [chat] (the open chat when not given) is on another
/// saved connection than the active one.
bool _hermesSessionIsElsewhere(dynamic ref, [Conversation? chat]) {
  try {
    return _hermesConnectionOwningMixedChatSession(ref, chat) != null;
  } catch (_) {
    return false;
  }
}

/// Before an answer in the open chat, a Hermes session's own, is written
/// again: the offer a message there gets ([prepareChatTurnBackend]). Null when
/// there is nothing to offer; another chat's answer is its own server's.
Future<void>? offerHermesConnectionForChat(
  dynamic ref, {
  required HermesHistoryQuestion question,
}) {
  final chat = ref.read(activeConversationProvider) as Conversation?;
  if (!isNativeHermesConversation(chat) ||
      !_hermesConnectionSwitchOffered(ref, chat)) {
    return null;
  }
  final offer = _offerHermesConnectionSwitchForMixedChat(
    ref,
    question: question,
  );
  return offer is Future<void> ? offer : null;
}

/// Whether the open chat's Hermes session is on another saved connection than
/// the one in use, for a call, which sends no message that would ask first.
/// So when it cannot be told.
bool openChatIsOnAnotherHermesConnection(dynamic ref) {
  final chat = ref.read(activeConversationProvider) as Conversation?;
  try {
    if (isNativeHermesConversation(chat)) {
      final identity = chat!.metadata[kHermesConnectionIdentityMetadataKey];
      // A chat that is only a draft has no session yet, which can be anywhere.
      if (identity is! String) return chat.metadata['hermesSessionId'] is String;
      return _nativeHermesOwner(ref, identity)?.id !=
          ref.read(hermesConfigProvider).connectionId;
    }
    return _hermesConnectionOwningMixedChatSession(ref) != null;
  } catch (_) {
    return true;
  }
}

/// Whether [chat], a Hermes session's own, is on a connection that is no longer
/// saved, or was moved to another server, while another can go on with it.
bool _hermesConnectionRemoved(dynamic ref, Conversation? chat) {
  if (chat == null || !isNativeHermesConversation(chat)) return false;
  final identity = chat.metadata[kHermesConnectionIdentityMetadataKey];
  return identity is String &&
      _nativeHermesOwner(ref, identity) == null &&
      (ref.read(hermesConfigProvider) as HermesConfig).connectionId != null;
}

/// Whether [chat]'s Hermes session is on another connection than the one in
/// use, saved or not any more; false when it can't be told.
bool _leavesHermesConnection(dynamic ref, Conversation? chat) {
  if (chat == null) return false;
  if (!isNativeHermesConversation(chat)) {
    return _hermesSessionIsElsewhere(ref, chat);
  }
  final identity = chat.metadata[kHermesConnectionIdentityMetadataKey];
  return identity is String &&
      _nativeHermesOwner(ref, identity)?.id !=
          (ref.read(hermesConfigProvider) as HermesConfig).connectionId;
}

/// Whether [chat]'s Hermes session is on another gateway than the one in use;
/// false when it can't be told.
bool hermesChatIsElsewhere(ChatModelRead read, Conversation? chat) =>
    _leavesHermesConnection((read: read), chat);

/// [history]'s words alone, which is all a session's create takes.
List<Map<String, String>> _hermesHistoryAsText(
  List<Map<String, dynamic>> history,
) => [
  for (final message in history)
    if (switch (message['content']) {
          final String text => text,
          final List<dynamic> parts => [
            for (final part in parts)
              if (part is Map && part['text'] is String) part['text'],
          ].join('\n'),
          _ => '',
        }
        case final text when text.trim().isNotEmpty)
      {'role': '${message['role']}', 'content': text},
];

/// Before a Hermes send, offers to switch to the saved connection that owns
/// the chat's session. Declining, or an unknown connection, leaves the send to
/// start a new session on the active connection. Where its connection was
/// removed, it asks before the chat goes on with another. Nothing is sent
/// ([ChatSendNotSent]) on a no to that, or when a switch agreed to can't be
/// made.
///
/// Must run before the send registers its run: switching cancels every live
/// Hermes run. Completes synchronously when there is nothing to offer.
///
/// A [question] answered already is not asked again: it goes as it was
/// answered, or is refused where another switch would be offered by now.
FutureOr<void> _offerHermesConnectionSwitchForMixedChat(
  dynamic ref, {
  bool Function()? wanted,
  HermesHistoryQuestion? question,
}) {
  final target = _hermesConnectionToOffer(ref);
  if (target == null &&
          !_hermesConnectionRemoved(
            ref,
            ref.read(activeConversationProvider) as Conversation?,
          ) ||
      !(wanted?.call() ?? true)) {
    return null;
  }
  if (question?._refusal case final refusal?) return Future.error(refusal);
  if (question != null && question._answered) {
    final inUse = (ref.read(hermesConfigProvider) as HermesConfig).connectionId;
    final now = (
      _namedHermesConnection(ref, target?.id),
      _namedHermesConnection(ref, inUse),
    );
    if (question._stays == now) return null;
    return Future.error(
      ChatSendNotSent('Not sent: the Hermes connection changed. Try again.'),
    );
  }
  final asking = _promptHermesConnectionSwitch(
    ref,
    target,
    wanted: wanted,
    question: question,
  );
  return asking.onError<ChatSendNotSent>((refusal, stackTrace) {
    question?._refusal = refusal;
    Error.throwWithStackTrace(refusal, stackTrace);
  });
}

_NamedHermesConnection _namedHermesConnection(dynamic ref, String? id) {
  final controller =
      ref.read(hermesConfigProvider.notifier) as HermesConfigController;
  final saved = controller.connections
      .where((connection) => connection.id == id)
      .firstOrNull;
  return (
    saved?.name,
    saved == null ? null : HermesConfigController.connectionIdentityFor(saved),
  );
}

HermesConnectionProfile? _hermesConnectionToOffer(dynamic ref) {
  try {
    return _hermesConnectionOwningMixedChatSession(ref);
  } catch (_) {
    // Provenance lookup needs the OpenWebUI account owner; without it the
    // session could not be reused anyway.
    return null;
  }
}

@visibleForTesting
Future<void> offerHermesConnectionSwitchForMixedChatForTest(
  dynamic ref, {
  HermesHistoryQuestion? question,
}) async => _offerHermesConnectionSwitchForMixedChat(ref, question: question);

/// Asks, and switches on a yes; with no [target], the chat's own connection
/// was removed, and it asks whether to go on with the one in use. The answer
/// is about the connections as they were when it was asked: one edited, or
/// another one in use since, is asked about again.
Future<void> _promptHermesConnectionSwitch(
  dynamic ref,
  HermesConnectionProfile? target, {
  bool Function()? wanted,
  HermesHistoryQuestion? question,
}) async {
  final conversationId =
      (ref.read(activeConversationProvider) as Conversation?)?.id;
  final prompt =
      ref.read(hermesConnectionSwitchPromptProvider)
          as HermesConnectionSwitchPrompt;
  final controller =
      ref.read(hermesConfigProvider.notifier) as HermesConfigController;
  bool stillAsked() =>
      (wanted?.call() ?? true) &&
      (ref.read(activeConversationProvider) as Conversation?)?.id ==
          conversationId;
  String? inUse() => (ref.read(hermesConfigProvider) as HermesConfig).connectionId;
  _NamedHermesConnection named(String? id) => _namedHermesConnection(ref, id);

  const changed = 'The Hermes connection could not be switched. Try again.';
  while (true) {
    final offered = target;
    final from = inUse();
    final (to, kept) = (named(offered?.id), named(from));
    bool asNamed() =>
        inUse() == from &&
        named(from) == kept &&
        named(offered?.id) == to;
    final withoutHistory = await _newHermesSessionStartsBare(ref, question);
    if (!stillAsked()) return;
    bool accepted;
    try {
      accepted = await prompt(
        offered?.name ?? kept.$1 ?? '',
        removed: offered == null,
        withoutHistory: withoutHistory,
        chatId: conversationId,
      );
    } catch (_) {
      accepted = false;
    }
    if (!stillAsked()) return;
    if (offered == null && !accepted) {
      throw ChatSendNotSent('Not sent: the chat stays where it was.');
    }
    if (asNamed()) {
      if (!accepted || offered == null) {
        question
          ?.._answered = true
          .._stays = (to, kept);
        return;
      }
      try {
        await controller.setActiveConnection(
          offered.id,
          wanted: () => stillAsked() && asNamed(),
        );
      } catch (error) {
        DebugLogger.warning(
          'mixed-chat-connection-switch-failed',
          scope: 'hermes/connections',
          data: {'errorType': error.runtimeType.toString()},
        );
        throw ChatSendNotSent(changed);
      }
      if (!stillAsked()) return;
      if (inUse() == offered.id) {
        question?._answered = true;
        return;
      }
      if (asNamed()) throw ChatSendNotSent(changed);
    }
    final again = _hermesConnectionToOffer(ref);
    if (again != null ||
        _hermesConnectionRemoved(
          ref,
          ref.read(activeConversationProvider) as Conversation?,
        )) {
      target = again;
      continue;
    }
    // In use by now, or gone with a no: the send goes on where it is. Gone
    // with a yes, there is nothing left of what was agreed to.
    if (accepted && offered != null && inUse() != offered.id) throw ChatSendNotSent(changed);
    question?._answered = true;
    return;
  }
}

/// Whether a new session on the connection in use starts without what was said
/// in the open chat, which its gateway can't be given. [question] keeps it.
Future<bool> _newHermesSessionStartsBare(
  dynamic ref,
  HermesHistoryQuestion? question,
) async {
  question
    ?.._asked = true
    .._settled = false
    .._goesAlong = null;
  final service = ref.read(hermesApiServiceProvider);
  if (service is! HermesSessionHistoryService ||
      (ref.read(chatMessagesProvider) as List<ChatMessage>).isEmpty) {
    return false;
  }
  final takes = await service.takesSessionHistory();
  question?._goesAlong = takes;
  return !takes;
}

/// Whether a new session on [service] is given the messages so far. Refused
/// when the send's [question] did not say just that: the next try asks again.
Future<bool> _hermesHistoryGoesAlong(
  HermesSessionHistoryService service,
  HermesHistoryQuestion question,
) async {
  if (question._goesAlong case final settled? when question._settled) {
    return settled;
  }
  final takes = await service.takesSessionHistory();
  if (question._asked && question._goesAlong != takes) {
    throw HermesHistoryChanged();
  }
  return takes;
}

/// Asks [_hermesHistoryGoesAlong] for an answer that takes the place of
/// something in [chat], before anything there gives way: refused, all of it
/// stays. [history] is what the new session would be given.
Future<void> _settleHermesHistory(
  dynamic ref,
  Conversation? chat,
  HermesBackendService? service,
  HermesHistoryQuestion question,
  List<ChatMessage> history,
) async {
  if (service is! HermesSessionHistoryService ||
      !_leavesHermesConnection(ref, chat) ||
      _hermesVisibleHistory(
        history,
        inputImagesSupported: false,
      ).history.isEmpty) {
    return;
  }
  final goesAlong = await _hermesHistoryGoesAlong(service, question);
  question
    .._goesAlong = goesAlong
    .._settled = true;
}
