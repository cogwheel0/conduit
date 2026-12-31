part of 'chat_providers.dart';

/// A question and its waiting answer from the press of Send until they are in the
/// chat: while its model is found and its files are read. A refusal leaves nothing
/// of them there.
final class TurnOnItsWay {
  TurnOnItsWay._(this._notifier, this._owner, this.turn);

  final TurnOnItsWayNotifier _notifier;
  final ChatMutationOwnerToken _owner;

  /// The two messages, under the ids they keep.
  final List<ChatMessage> turn;
  String get userMessageId => turn.first.id;
  String get assistantMessageId => turn.last.id;

  /// It is in the chat, or was refused.
  void over() => _notifier._over(this);
}

final turnOnItsWayProvider =
    NotifierProvider<TurnOnItsWayNotifier, TurnOnItsWay?>(
      TurnOnItsWayNotifier.new,
    );

final class TurnOnItsWayNotifier extends Notifier<TurnOnItsWay?> {
  @override
  TurnOnItsWay? build() => null;

  void _show(TurnOnItsWay turn) => state = turn;

  void _over(TurnOnItsWay turn) {
    if (ref.mounted && identical(state, turn)) state = null;
  }
}

/// The open chat's messages as a page shows them: with a turn on its way.
final shownChatMessagesProvider = Provider<List<ChatMessage>>((ref) {
  final messages = ref.watch(chatMessagesProvider);
  final coming = ref.watch(turnOnItsWayProvider);
  if (coming == null) return messages;
  ref
    ..watch(activeConversationProvider)
    ..watch(chatPicksSessionProvider)
    // Another account's page never shows it.
    ..watch(openWebUiAuthSessionEpochProvider)
    ..watch(apiServiceProvider);
  final id = coming.userMessageId;
  if (!chatMutationTokenStillActive(ref, coming._owner) ||
      messages.any((message) => message.id == id)) {
    return messages;
  }
  return [...messages, ...coming.turn];
});

/// Shows [message] in the open chat as Send is pressed, for a host that gives it to
/// [durableSend] and says when it is [TurnOnItsWay.over]. Null where the person may
/// have to be asked something first, or the chat's owner decides on the message.
TurnOnItsWay? showTurnOnItsWay(
  dynamic ref, {
  required String message,
  required ChatSendOwner owner,
  required List<FileUploadState> files,
  List<ChatContextAttachment>? contextAttachments,
}) {
  final chat = ref.read(activeConversationProvider) as Conversation?;
  final model = owner.model.now(ref);
  if (!chatMutationTokenStillActive(ref, owner.chat) ||
      _hermesConnectionSwitchOffered(ref, chat) ||
      chat != null && _isAnotherPersonsChat(ref, chat) ||
      chat != null &&
          isUnstoredChat(chat) &&
          (model == null || earlierMessagesNotSent(ref, model: model) != null)) {
    return null;
  }
  final sent = [
    for (final file in files)
      if (file.status == FileUploadStatus.completed && file.fileId != null)
        file,
  ];
  final ids = [for (final file in sent) file.fileId!];
  final context =
      contextAttachments ??
      ref.read(contextAttachmentsProvider) as List<ChatContextAttachment>;
  final shown = [
    // Beside others a bubble shows its files alone, not its attachments.
    if (context.isNotEmpty || ids.any(isDeviceDocumentId))
      for (final id in ids)
        if (id.startsWith('data:image/')) {'type': 'image', 'url': id},
    ..._contextAttachmentsToFiles(context),
    for (final file in sent)
      if (isDeviceDocumentId(file.fileId!))
        {
          'type': 'file',
          'url': file.fileId,
          'name': file.fileName,
          'size': file.fileSize,
        },
  ];
  final now = DateTime.now();
  final question = ChatMessage(
    id: const Uuid().v4(),
    role: 'user',
    content: message,
    timestamp: now,
    model: model?.id,
    attachmentIds: ids.isEmpty ? null : ids,
    files: shown.isEmpty ? null : shown,
  );
  final notifier =
      ref.read(turnOnItsWayProvider.notifier) as TurnOnItsWayNotifier;
  final turn = TurnOnItsWay._(notifier, owner.chat, [
    question,
    ChatMessage(
      id: const Uuid().v4(),
      role: 'assistant',
      content: '',
      timestamp: now,
      model: model?.id,
      isStreaming: true,
      metadata: {
        'parentId': question.id,
        if (model != null && isHermesModel(model))
          'transport': kHermesTransport,
        if (model != null && model.name.trim().isNotEmpty)
          'modelName': model.name.trim(),
      },
    ),
  ]);
  notifier._show(turn);
  return turn;
}
