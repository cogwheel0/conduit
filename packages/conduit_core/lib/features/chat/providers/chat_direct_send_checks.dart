part of 'chat_providers.dart';

/// The model that makes this turn's pictures, read once: what it can take is
/// asked of the model they then go to. Null for a turn that makes none there.
String? _turnImageModel(
  dynamic ref,
  _ResolvedDirectRoute route, {
  required bool enableImageGeneration,
}) => enableImageGeneration && route.profile.supportsOpenRouterImageGeneration
    ? openRouterImageModel(
        (ref.read(
          appSettingsProvider,
        ) as AppSettings).openRouterImageGenerationModel,
      )
    : null;

/// Refuses [question] where [imageModel] could not take all of it
/// ([ensureOpenRouterImageRouteTakes]), before anything shows or is stored.
/// [annotations] is the answer before it, with its PDFs as they were read.
Future<void> _requireImageRouteTakes(
  dynamic ref, {
  required _ResolvedDirectRoute route,
  required String imageModel,
  required ChatMessage question,
  ChatMessage? annotations,
  Map<String, DirectFilePart> ephemeralFilePartsByAttachmentId = const {},
  Future<void>? stopped,
}) async {
  final hasDocuments = (question.files ?? const <Map<String, dynamic>>[]).any(
    (file) => file['source'] == 'direct_local',
  );
  await ensureOpenRouterImageRouteTakes(
    adapter: ref
        .read(directProviderAdapterRegistryProvider)
        .require(route.binding.adapterKey),
    profile: route.profile,
    imageModel: imageModel,
    messages: await buildDirectChatMessages(
      messages: [question, ?annotations],
      // Only counted here: the send fetches them.
      resolveImage: (id, _) async =>
          'data:image/png;base64,${base64Encode(utf8.encode(id))}',
      directDocumentVerificationKey: hasDocuments || annotations != null
          ? await ref.read(directDeviceTrustKeyProvider.future)
          : null,
      openRouterProfile: route.profile,
      ephemeralFilePartsByAttachmentId: ephemeralFilePartsByAttachmentId,
      maxImages: effectiveDirectMaxImagesPerRequest(
        adapterKey: route.binding.adapterKey,
        configured: ref.read(directMaxImagesPerRequestProvider),
      ),
    ),
    hasDocuments: hasDocuments,
    stopped: stopped,
  );
}

/// [_turnImageModel] for a message about to be sent with [attachments],
/// refused where that model could not take them.
Future<String?> _checkedSendImageModel(
  dynamic ref,
  _ResolvedDirectRoute route, {
  required bool enableImageGeneration,
  required String words,
  required List<String>? attachments,
  required _PreparedDirectDocuments documents,
  required Future<void>? stopped,
}) async {
  final imageModel = _turnImageModel(
    ref,
    route,
    enableImageGeneration: enableImageGeneration,
  );
  if (imageModel == null || attachments == null || attachments.isEmpty) {
    return imageModel;
  }
  await _requireImageRouteTakes(
    ref,
    route: route,
    imageModel: imageModel,
    question: ChatMessage(
      id: '',
      role: 'user',
      content: words,
      timestamp: DateTime.now(),
      attachmentIds: attachments,
      files: documents.files,
    ),
    ephemeralFilePartsByAttachmentId:
        documents.ephemeralFilePartsByAttachmentId,
    stopped: stopped,
  );
  return imageModel;
}

/// Takes a turn that was only shown out of the transcript again, with the
/// link its parent has to it.
void _takeBackShownTurn(
  ChatMessagesNotifier messagesNotifier, {
  required String? parentId,
  required String userMessageId,
  required String assistantMessageId,
}) {
  if (parentId != null) {
    messagesNotifier.updateMessageById(parentId, (parent) {
      final childrenIds = message_tree
          .chatMessageChildrenIds(parent)
          .where((id) => id != userMessageId)
          .toList(growable: false);
      return parent.copyWith(
        metadata: <String, dynamic>{
          ...?parent.metadata,
          'childrenIds': childrenIds,
        },
      );
    });
  }
  messagesNotifier.removeMessageById(assistantMessageId);
  messagesNotifier.removeMessageById(userMessageId);
}
