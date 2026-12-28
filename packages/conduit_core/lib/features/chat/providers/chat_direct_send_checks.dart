part of 'chat_providers.dart';

/// Asks for OpenRouter's image models while Image Generation is on for one of
/// its models, so that a picture can be checked at Send without a wait. A host
/// that shows the app's own composer keeps this watched.
final openRouterImageListNeededProvider = Provider<void>((ref) {
  if (!ref.watch(imageGenerationEnabledProvider)) return;
  askOpenRouterImageList(ref.watch, ref.watch(selectedModelProvider));
});

/// Asks for the image models of [model]'s connection, when that is OpenRouter.
void askOpenRouterImageList(FeatureAvailabilityReader read, Model? model) {
  final binding = model == null
      ? null
      : read(directModelRegistryProvider).resolve(model);
  if (binding == null || binding.source != DirectModelSource.device) return;
  final profile = read(effectiveDirectConnectionProfilesProvider).value
      ?.where((profile) => profile.id == binding.profileId)
      .firstOrNull;
  if (profile != null) read(openRouterImageListsProvider).ask(profile);
}

/// The model that makes this turn's pictures, read once, so that what is
/// checked is what they go to; null for a turn that makes none on OpenRouter.
/// Refuses [question] where that model could not take all of it.
String? _imageModelFor(
  dynamic ref,
  _ResolvedDirectRoute route,
  ChatMessage question, {
  required bool enableImageGeneration,
}) {
  final profile = route.profile;
  if (!enableImageGeneration || !profile.supportsOpenRouterImageGeneration) {
    return null;
  }
  final imageModel = openRouterImageModel(
    (ref.read(
      appSettingsProvider,
    ) as AppSettings).openRouterImageGenerationModel,
  );
  final files = question.files ?? const <Map<String, dynamic>>[];
  Iterable<Map<String, dynamic>> from(String source) =>
      files.where((file) => file['source'] == source);
  final documents = from('direct_local');
  final pdfs = from('direct_openrouter_pdf');
  final pictures =
      directAttachmentsOf(question).length - documents.length - pdfs.length;
  final lists = ref.read(openRouterImageListsProvider) as OpenRouterImageLists;
  final refusal = openRouterImageRouteRefusal(
    words: question.content,
    pictures: pictures,
    pdf: pdfs.isEmpty ? null : directShownFileName(pdfs.first['name']) ?? '',
    prompt: withDirectDocuments(
      question.content,
      documents.map(untrustedDirectDocumentFromDescriptor).nonNulls,
    ),
    limit: lists.limitOf(profile, imageModel),
  );
  if (refusal != null) throw DirectFileRefusedException(refusal);
  if (pictures > 0) lists.ask(profile);
  return imageModel;
}

/// Refuses a question with a picture for a model that reads none, while
/// nothing of it shows. What only its server can tell of a file, and the
/// pictures earlier in the chat, are judged as the request is made
/// ([ensureDirectMessagesCompatibleWithModel]).
void _refusePicturesNotRead(
  Model model,
  Iterable<String>? attachments,
  List<FileUploadState> states,
) {
  if (model.isMultimodal) return;
  bool isPicture(String id) =>
      id.startsWith('data:image/') ||
      states.any((state) => state.fileId == id && state.isImage == true);
  if (attachments?.any(isPicture) ?? false) {
    throw const DirectFileRefusedException(
      FileRefusal(FileRefusalReason.modelReadsNoImages),
    );
  }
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
