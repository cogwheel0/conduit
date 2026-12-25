part of 'chat_providers.dart';

/// [comparisonFeatures] of [models] for [chat], or a new chat when null, as the
/// account in use has them.
Future<ComparisonFeatures> comparisonFeaturesFor(
  ProviderContainer container,
  List<Model> models, {
  required Conversation? chat,
}) async {
  final owner = captureChatMutationOwner(container, chat);
  final db = _readAppDatabaseOrNull(container);
  final chatParams = chat == null
      ? container.read(pendingOpenWebUiChatSettingsProvider)
      : await db?.chatsDao.getChatParams(chat.id) ?? chat.chatParams;
  final globals = await _captureAdmissionGlobalSettings(
    container,
    owner: owner,
    ownerKey: openWebUiSettingsOwnerKey(container, owner.openWebUiApi),
  );
  return comparisonFeatures(
    models,
    searches: (model) => webSearchAvailableFor(container.read, model),
    draws: (model) => imageGenerationAvailableFor(container.read, model),
    chatParams: chatParams,
    globalParams: globals?.params,
    serverVersion: container.read(backendConfigProvider).value?.version,
  );
}
