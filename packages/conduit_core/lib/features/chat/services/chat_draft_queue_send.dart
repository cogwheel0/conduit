part of 'chat_draft_queue.dart';

/// How a queue hands its batch over: the send every ordinary message uses
/// ([durableSend]), with [ref] the queue's own. [text] has the names picked in
/// it as markup: [queuedTextNow] is what goes. [attachmentStates] are the
/// batch's files, held by the queue, whose ids are [fileIds]: the send checks
/// and takes those, not the composer's. [onCommitted] runs once the send
/// has committed the batch ([durableSend]'s own): from then on the batch is
/// the send's, whatever becomes of its answer. [kept] is the batch as the disk has
/// it, where it is kept: it goes to [durableSend], or what waited is in the message
/// box again after the next start.
typedef ChatDraftQueueSend = Future<void> Function(
  dynamic ref,
  String text,
  List<String>? fileIds, {
  required List<FileUploadState> attachmentStates,
  List<String>? toolIds,
  List<ChatContextAttachment>? contextAttachments,
  void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,
  void Function()? onCommitted,
  EarlierMessagesYes? agreed,
  ChatSendOwner? askedBy,
  SentMessage? kept,
});

/// The send a queue's batch goes through. [durableSend] everywhere mobile
/// runs; a host that follows each turn it starts (the desktop daemon, which
/// projects a chat scope's turns onto its windows) overrides it in its chat
/// scopes, so a turn the queue starts is followed like any other.
final chatDraftQueueSendProvider = Provider<ChatDraftQueueSend>(
  (_) => _durableQueueSend,
);

/// What a queue's batch waits for before it is admitted, once the stop or the
/// stopped answers the chat owed are settled; null when it waits for nothing.
typedef ChatDraftQueueAdmissionWait = Future<void>? Function();

/// What a batch waits for before it is admitted: it runs after the batch's
/// answer has ended and before the batch is admitted, and is the chat's turn
/// gate ([untilChatQuietForTurn]) as the host's [chatTurnGateSettingsProvider]
/// tunes it. On the phone that is a delete, merge or Save Chat still out, and
/// otherwise nothing, so the batch goes the moment its answer ends. The
/// composer is free meanwhile, as while a Stop waits on the server: a message
/// sent then goes first, and the batch follows that answer. A wait that fails
/// admits nothing, and the drafts stay.
final chatDraftQueueAdmissionWaitProvider =
    Provider<ChatDraftQueueAdmissionWait>(_turnGateAdmissionWait);

ChatDraftQueueAdmissionWait _turnGateAdmissionWait(Ref ref) =>
    () => untilChatQuietForTurn(ref);

/// A batch's [text] as the model it goes to reads it, which may be another
/// than as it was queued ([mentionsGoAsMarkup]): the open chat's, as a turn
/// asked for now takes it, or the one the person [agreed] to.
String queuedTextNow(dynamic ref, String text, {EarlierMessagesYes? agreed}) {
  final chat = ref.read(activeConversationProvider) as Conversation?;
  final model = turnModelNow(ref, agreed, TurnModel.chosenNow(ref, chat));
  // Not found yet, as the send goes on to do: the chat's own says whose it is.
  final saved = chat?.model?.trim() ?? '';
  final asMarkup = model == null && saved.isNotEmpty
      ? ModelService.saved(saved, chat).isOpenWebUi
      : mentionsGoAsMarkup(model ?? ref.read(selectedModelProvider) as Model?);
  return asMarkup ? text : shownQuestionText(text);
}

Future<void> _durableQueueSend(
  dynamic ref,
  String text,
  List<String>? fileIds, {
  required List<FileUploadState> attachmentStates,
  List<String>? toolIds,
  List<ChatContextAttachment>? contextAttachments,
  void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,
  void Function()? onCommitted,
  EarlierMessagesYes? agreed,
  ChatSendOwner? askedBy,
  SentMessage? kept,
}) => durableSend(
  ref,
  queuedTextNow(ref, text, agreed: agreed),
  fileIds,
  attachmentStates: attachmentStates,
  toolIds: toolIds,
  contextAttachments: contextAttachments,
  onAssistantPlaceholderCreated: onAssistantPlaceholderCreated,
  onCommitted: onCommitted,
  agreed: agreed,
  askedBy: askedBy,
  sent: kept,
);
