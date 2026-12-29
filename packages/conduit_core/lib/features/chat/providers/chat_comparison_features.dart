part of 'chat_providers.dart';

/// Whether the account in use can compare at all, whatever the models.
final _comparisonAccountAvailable = Provider.autoDispose<bool>(
  (ref) =>
      ref.watch(apiServiceProvider) != null &&
      ref.watch(appDatabaseProvider) != null &&
      ref.watch(isAuthenticatedProvider2) &&
      ref.watch(openWebUiComparisonSwitchedOnProvider) &&
      !ref.watch(reviewerModeProvider),
);

/// A folder draft can use a different model from the open chat.
final _comparisonModelAvailable = Provider.autoDispose.family<bool, Model>(
  (ref, model) =>
      ref.watch(_comparisonAccountAvailable) &&
      _comparisonTakes(ref.watch, model),
);

/// Whether a comparison is not for [chat], or the new one when null, which is
/// [temporary] or as the app's switch has it: its answers are kept side by side
/// in a stored chat.
bool _comparisonWouldBeTemporary(
  T Function<T>(ProviderListenable<T>) read,
  Conversation? chat, {
  bool? temporary,
}) => chat == null
    ? temporary ?? _newChatIsTemporary(read)
    : isTemporaryChat(chat.id);

final comparisonRuntimeAvailableProvider = Provider<bool>(
  (ref) => _comparisonAvailable(
    ref.watch,
    model: ref.watch(selectedModelProvider),
    chat: ref.watch(activeConversationProvider),
  ),
);

bool _comparisonAvailable(
  T Function<T>(ProviderListenable<T>) read, {
  required Model? model,
  required Conversation? chat,
  bool? temporary,
}) =>
    model != null &&
    _comparisonSuits(read, chat, temporary: temporary) &&
    read(_comparisonModelAvailable(model));

bool _comparisonSuits(
  T Function<T>(ProviderListenable<T>) read,
  Conversation? chat, {
  bool? temporary,
}) =>
    !_comparisonWouldBeTemporary(read, chat, temporary: temporary) &&
    (chat == null ||
        conversationUsesOpenWebUiStorage(chat) &&
            !isChatOfAnotherThan(
              read(currentUserProvider2.select((user) => user?.id)),
              chat,
            ));

/// Whether [chat], or the new one when null, can hold a comparison: what is in
/// the way otherwise is the models ([comparisonLeavesOut]).
bool comparisonAvailableIn(
  T Function<T>(ProviderListenable<T>) read,
  Conversation? chat,
) => _comparisonSuits(read, chat) && read(_comparisonAccountAvailable);

/// [comparisonCommandAvailableProvider] for [chat] with [model], whatever the
/// app shows; for a new chat when null, [temporary] or not.
bool comparisonCommandAvailableFor(
  T Function<T>(ProviderListenable<T>) read, {
  required Model? model,
  required Conversation? chat,
  bool? temporary,
}) =>
    read(appSettingsProvider).advancedFeaturesEnabled &&
    comparisonAnswersFor(read, model: model, chat: chat, temporary: temporary);

/// Whether models already chosen beside [model] may answer in [chat], or a new
/// one when null, also with the command switched off.
bool comparisonAnswersFor(
  T Function<T>(ProviderListenable<T>) read, {
  required Model? model,
  required Conversation? chat,
  bool? temporary,
}) =>
    !conversationUsesTerminalAgent(model, chat) &&
    _comparisonAvailable(read, model: model, chat: chat, temporary: temporary);

/// Advanced gates only the manual command: a pair saved before still compares.
final comparisonCommandAvailableProvider = Provider<bool>((ref) {
  if (!ref.watch(
    appSettingsProvider.select((settings) => settings.advancedFeaturesEnabled),
  )) {
    return false;
  }
  // Open WebUI answers a coding agent only in a chat it has to itself.
  if (ref.watch(activeChatUsesTerminalAgentProvider)) return false;
  return ref.watch(comparisonRuntimeAvailableProvider);
});

/// [comparisonFeatures] of [models] for [chat], as the account in use has them;
/// for a new chat when null, whose own settings are [newChatParams], or those of
/// the app's new chat. None of a selection the send refuses for its models.
Future<ComparisonFeatures> comparisonFeaturesFor(
  ProviderContainer container,
  List<Model> models, {
  required Conversation? chat,
  Map<String, dynamic>? newChatParams,
}) async {
  if (comparisonLeavesOut(container.read, models).isNotEmpty) {
    return noComparisonFeatures;
  }
  final owner = captureChatMutationOwner(container, chat);
  final db = _readAppDatabaseOrNull(container);
  final Map<String, dynamic> chatParams = chat == null
      ? newChatParams ?? container.read(pendingOpenWebUiChatSettingsProvider)
      : await db?.chatsDao.getChatParams(chat.id) ?? chat.chatParams;
  final globals = await _captureAdmissionGlobalSettings(
    container,
    owner: owner,
    ownerKey: openWebUiSettingsOwnerKey(container, owner.openWebUiApi),
  );
  final api = owner.openWebUiApi;
  // The config kept can be another server's until this one has answered.
  final config = container.read(backendConfigProvider).value;
  return comparisonFeatures(
    models,
    searches: (model) => webSearchAvailableFor(container.read, model),
    draws: (model) => imageGenerationAvailableFor(container.read, model),
    chatParams: chatParams,
    globalParams: globals?.params,
    serverVersion: api is ApiService && config?.serverId == api.serverConfig.id
        ? config?.version
        : null,
  );
}

/// Whether a comparison can hold [model]: one of the account's own.
bool _comparisonTakes(
  T Function<T>(ProviderListenable<T>) read,
  Model model,
) =>
    !isHermesModel(model) &&
    !isLibreChatModel(model) &&
    !hasReservedDirectIdentity(model) &&
    read(directModelRegistryProvider).resolve(model) == null;

/// Whether Compare Models offers [model]: one a comparison can hold, that the
/// pickers show.
bool comparisonOffers(
  T Function<T>(ProviderListenable<T>) read,
  Model model,
) =>
    !model.isHidden &&
    !isTerminalAgentModel(model) &&
    _comparisonTakes(read, model);

/// The ids of those of [models] that a comparison can't hold: another
/// backend's, or one the server lists no more, once its list is read. The
/// pickers' list leaves out the hidden ones, which a chat can be saved with.
List<String> comparisonLeavesOut(
  T Function<T>(ProviderListenable<T>) read,
  List<Model> models,
) {
  final listed = read(modelsProvider).asData?.value;
  final told = read(modelsProvider.notifier).allModels;
  bool isGone(Model model) =>
      listed != null &&
      (told != null || !model.isHidden) &&
      ![...listed, ...?told].any((candidate) => candidate.id == model.id);
  return [
    for (final model in models)
      if (!_comparisonTakes(read, model) || isGone(model)) model.id,
  ];
}

/// [TurnModel.chosenNow] for [question] answered again on [modelId], which the
/// caller names (Regenerate With): in a comparison it goes before the column's
/// own, this once.
TurnModel turnModelNamed(
  dynamic ref,
  Conversation chat, {
  required String modelId,
  required ChatMessage question,
}) =>
    TurnModel.chosenNow(ref, chat)
      .._pick = (chatId: chat.id, modelId: modelId, promptIds: {question.id});
