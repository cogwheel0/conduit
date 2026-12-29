part of 'chat_providers.dart';

/// Refuses a send in [chat] whose context its backend does not take
/// ([chatSendTakesContext]), before anything of it is stored or sent: the
/// context and the draft stay. [context] is what the send carries (a queued
/// batch's own); null is the composer's. [model] is the model the send goes
/// to; null is the selection. A caller that leaves its page to send (a
/// folder's new chat) asks before it goes.
void refuseContextNotTaken(
  dynamic ref, {
  required Conversation? chat,
  List<ChatContextAttachment>? context,
  Model? model,
}) {
  final List<ChatContextAttachment> carried =
      context ?? ref.read(contextAttachmentsProvider);
  if (carried.isEmpty) return;
  if (!chatSendTakesContext(
    chatSendRouteFactsFor(ref, chat: chat, model: model),
  )) {
    throw const ChatContextNotTakenException();
  }
}

/// Refuses a send whose files were held for [filesModelId] when it goes to
/// another [model], before anything of them is read, stored or sent.
void _refuseFilesHeldForAnotherModel(String? filesModelId, Model? model) {
  if (filesModelId == null) return;
  if (model?.id == filesModelId) return;
  throw ChatSendNotSent('These files were attached for another model.');
}

/// Refuses a send whose files would go from a Hermes model into a chat its
/// server keeps ([ensureHermesFilesStayInHermesChats]), before anything of
/// them is read, stored or sent. [states] are the files the send takes,
/// whichever store held them.
void _refuseHermesFilesOutsideHermesChats(
  dynamic ref, {
  required Conversation? chat,
  required List<String>? attachments,
  required List<FileUploadState> states,
  bool comparison = false,
  Model? model,
}) {
  ensureHermesFilesStayInHermesChats(
    toHermes: !comparison && model != null && isHermesModel(model),
    chatId: chat?.id,
    attachmentIds: attachments,
    states: states,
  );
  // Every model compared is the Open WebUI server's.
  if (comparison) _refuseDeviceDocuments(attachments, states);
}

/// Refuses a message to an Open WebUI server that names a document only
/// this device has, before anything of it is stored or sent.
void _refuseDeviceDocuments(
  List<String>? attachments,
  List<FileUploadState> states,
) => refuseOtherModelFiles(
  attachments,
  taken: (id) => !isDeviceDocumentId(id),
  states: states,
);
