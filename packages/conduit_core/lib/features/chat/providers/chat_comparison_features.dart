part of 'chat_providers.dart';

/// [comparisonFeatures] of [models] for [chat], as the account in use has them;
/// for a new chat when null, whose own settings are [newChatParams], or those of
/// the app's new chat. None of a selection the send refuses for its models.
Future<ComparisonFeatures> comparisonFeaturesFor(
  ProviderContainer container,
  List<Model> models, {
  required Conversation? chat,
  Map<String, dynamic>? newChatParams,
}) async {
  if (models.any((model) => !_comparisonTakes(container.read, model)) ||
      _comparisonUnlisted(container.read, models).isNotEmpty) {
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

/// Those of [models] the server lists no more; none while its list is unread.
List<String> _comparisonUnlisted(
  T Function<T>(ProviderListenable<T>) read,
  List<Model> models,
) {
  final listed = read(modelsProvider).asData?.value;
  return [
    if (listed != null)
      for (final model in models)
        if (!listed.any((candidate) => candidate.id == model.id)) model.id,
  ];
}
