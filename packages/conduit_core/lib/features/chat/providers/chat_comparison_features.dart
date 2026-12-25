part of 'chat_providers.dart';

/// [comparisonFeatures] of [models] for [chat], as the account in use has them;
/// for a new chat when null, whose own settings are [newChatParams], or those of
/// the app's new chat.
Future<ComparisonFeatures> comparisonFeaturesFor(
  ProviderContainer container,
  List<Model> models, {
  required Conversation? chat,
  Map<String, dynamic>? newChatParams,
}) async {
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
