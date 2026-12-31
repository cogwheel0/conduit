part of 'chat_providers.dart';

/// Notes that chat [chat], of the account whose store is [database], is
/// answered as [answererToNote] was told.
typedef NoteAnswerer = void Function(Conversation chat, AppDatabase? database);

/// Notes who answers a chat once a turn of [models] in it was taken: a refused
/// one leaves what was noted. Each is its connection's kept in Open WebUI, at
/// [address] where the caller knows it, or the account's own; one whose id
/// says whose it is needs no note. The one model of a message or a pick is also
/// what the chat is on from now on ([ChatConnectionNote.onDevice]), unless it
/// is [onlyAnswerer]: of an answer written again, or of a chat saved as its
/// own. Asked for before anything is waited for: an
/// edited connection has another id after it, and [ref] may be gone. A
/// temporary chat leaves nothing here.
NoteAnswerer answererToNote(
  dynamic ref,
  Iterable<Model?> models, {
  String? address,
  bool onlyAnswerer = false,
}) {
  final ChatModelRead read = ref.read;
  final keptThere = accountMayKeepConnections(read) ? models : <Model?>[];
  final notes = [
    if (!onlyAnswerer && models.length == 1)
      ?_noteOnDevice(read, models.single),
    for (final model in keptThere)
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

/// Notes that [chat] is on [model], just picked in it: on this device, where
/// that is not one of its server's, and else that it is on none any more.
void noteModelPicked(dynamic ref, Conversation? chat, Model model) {
  final ChatModelRead read = ref.read;
  if (!isKeptInOpenWebUi(chat) || _isAnotherPersonsChat(ref, chat)) return;
  final note = _noteOnDevice(read, model);
  if (note == null) return;
  unawaited(
    read(chatConnectionNotesProvider.notifier)
        .put(read(appDatabaseProvider), chat!.id, [note]),
  );
}

ChatConnectionNote? _noteOnDevice(ChatModelRead read, Model? model) {
  if (model == null) return null;
  if (isHermesModel(model)) {
    final connection = read(hermesConfigProvider).connectionId;
    return connection == null
        ? null
        : ChatConnectionNote.onDevice(model.id, connection: connection);
  }
  return switch (directBindingOf(model)) {
    DirectModelBinding(source: DirectModelSource.device) =>
      ChatConnectionNote.onDevice(model.id),
    null when !ModelService.of(model).isOpenWebUi => null,
    _ => const ChatConnectionNote.account(ChatConnectionNote.ownModel),
  };
}

/// The Direct or Hermes model this device noted that [chat] is on
/// ([ChatConnectionNote.onDevice]). Null while the notes are not read, with no
/// `note` where there is none.
({ChatConnectionNote? note})? _notedOnDevice(
  ChatModelRead read,
  Conversation? chat,
) {
  if (chat == null || !isKeptInOpenWebUi(chat)) return (note: null);
  final notes = read(chatConnectionNotesProvider);
  final told = read(chatConnectionNotesProvider.notifier)
      .of(chat.id, ChatConnectionNote.ownModel);
  if (told != null) return told.note?.profileId == null ? (note: null) : told;
  // A chat its server has no model of is on the one selected, as ever, and
  // where nothing else hangs on them, notes that can't be read hold no chat
  // back.
  return _savedModelId(chat).isEmpty ||
          notes.hasError && !notes.isLoading && !accountMayKeepConnections(read)
      ? (note: null)
      : null;
}

/// The model this device noted that [chat] is on, which its server is not told
/// of. Null where there is none, and where its connection was removed, is off
/// or is signed out: the chat is on its server's until it is back. While the
/// connection is there, no other takes the model's place.
ChatModel? _notedIn(ChatModelRead read, Conversation? chat) {
  final noted = _notedOnDevice(read, chat);
  if (noted == null) {
    final shown = read(selectedModelProvider);
    return FindingModel(
      () => readChatConnectionNotes(read),
      answerer: true,
      shown:
          shown?.id == _savedModelId(chat) && !accountMayKeepConnections(read)
          ? shown
          : null,
    );
  }
  final id = noted.note?.profileId;
  if (id == null) return null;
  final direct = DirectModelId.decode(id);
  if (direct == null) {
    final config = read(hermesConfigProvider);
    final connection = noted.note!.address;
    if (!config.enabled ||
        !read(hermesConnectionsProvider).any((c) => c.id == connection)) {
      return null;
    }
    if (!config.isUsable) {
      final loading = _hermesLoading(read);
      return loading == null ? null : FindingModel(loading, loading: true);
    }
    // Another connection is in use: its agent stands here until a send has
    // asked whether to switch.
    if (config.connectionId != connection) {
      return UsesModel(hermesChatModelNow(read));
    }
    return offeredNow(read, id, const ModelService.stored('hermes')) ??
        const NoModel();
  }
  final profiles = read(directConnectionProfilesProvider);
  final bool there;
  switch (direct.profileId) {
    // Its own are no saved connections.
    case kAppleOnDeviceProfileId:
      there =
          read(applePccPlatformSupportedProvider) &&
          read(appleOnDeviceEnabledProvider);
    case kApplePccProfileId:
      there =
          read(applePrivateCloudComputeSupportedProvider) &&
          read(applePccEnabledProvider);
    case _ when !profiles.hasValue && !profiles.hasError:
      return FindingModel(
        () async => await read(directConnectionProfilesProvider.future),
        loading: true,
      );
    // Not read, they say of none that it is gone.
    case final id:
      there =
          !profiles.hasValue ||
          profiles.requireValue.any((p) => p.id == id && p.enabled);
  }
  if (!there) return null;
  final shown = read(selectedModelProvider);
  return offeredNow(
        read,
        id,
        ModelService.direct(direct.profileId),
        chat: chat,
        shown: shown?.id == id ? shown : null,
        byWireId: false,
      ) ??
      const NoModel();
}

/// What a header or a message box may say of the open chat's model: the one
/// selected, unless it is [pending], for that may be another chat's then. [own]
/// is the chat's own by what this device knows of it, in place of the selected.
typedef OpenChatModelShown = ({bool pending, String? own});

final openChatModelShownProvider = Provider.autoDispose<OpenChatModelShown>((
  ref,
) {
  const selectedOne = (pending: false, own: null);
  const pending = (pending: true, own: null);
  if (ref.watch(isLoadingConversationProvider)) return pending;
  final chat = ref.watch(activeConversationProvider);
  // A pick is read from its notifier.
  ref.watch(isManualModelSelectionProvider);
  final selected = ref.watch(selectedModelProvider);
  if (chat == null) return selectedOne;
  bool isSelected(Model? model) =>
      model?.id == selected?.id &&
      (model == null || ModelService.of(model) == ModelService.of(selected!));
  switch (chatModelNow(ref.watch, chat)) {
    // The selection follows a moment later.
    case UsesModel(:final model):
      return isSelected(model) ? selectedOne : pending;
    case FindingModel(:final shown?, answerer: false) when isSelected(shown):
      return selectedOne;
    case FindingModel(answerer: false, loading: false)
        when _listsAreCutOff(ref.watch, chat):
      final own = _ownModelName(chat);
      return own == null ? pending : (pending: false, own: own);
    case FindingModel():
      return pending;
    case NoModel():
      return selectedOne;
  }
});

/// Whether no list that could name [chat]'s model is on its way.
bool _listsAreCutOff(ChatModelRead read, Conversation chat) {
  bool failed(AsyncValue<Object?> list) => list.hasError && !list.isLoading;
  return !read(isOnlineProvider) ||
      failed(read(modelsProvider)) ||
      isLibreChatConversation(chat) &&
          failed(read(libreChatModelCatalogProvider));
}

/// The name of [chat]'s saved model as its answers show it, else its id. A
/// LibreChat id is the app's own, so there only an answer names it.
String? _ownModelName(Conversation chat) {
  final libreChat = isLibreChatConversation(chat);
  final id = _savedModelId(chat);
  final answer = chat.messages.reversed
      .where((m) => m.role == 'assistant' && (libreChat || m.model == id))
      .firstOrNull;
  return chatModelPresentation(
    rawModel: libreChat ? answer?.model : id,
    fallbackModelName: answer == null ? null : _messageModelName(answer),
    models: null,
  ).displayName;
}

String? _addressOf(ChatModelRead read, String profileId) =>
    read(openWebUiDirectConnectionsProvider).value?.records
        .where((record) => record.profile.id == profileId)
        .firstOrNull
        ?.profile
        .baseUrl;
