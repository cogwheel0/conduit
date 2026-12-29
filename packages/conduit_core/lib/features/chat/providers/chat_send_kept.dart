part of 'chat_providers.dart';

/// Keeps [message], which is sent from the chat on show, until it is safe
/// ([SentMessages]). [fromBox] says that it takes what is attached in the message
/// box. [model] is the one it goes to, if that is known. Null where this chat keeps
/// no drafts.
SentMessage? _keepSent(
  dynamic ref,
  String message, {
  required bool fromBox,
  required Model? model,
  StoredComposerModel? waitsFor,
  bool edits = false,
}) {
  try {
    final messages = ref.read(sentMessagesProvider) as SentMessages;
    final active = ref.read(activeConversationProvider) as Conversation?;
    final folderId = ref.read(newChatDraftFolderProvider) as String?;
    final temporary = openChatIsTemporary(ref.read);
    final windows = ref.read(windowsKeepDraftsProvider) as bool;
    final from = windows && active == null && !temporary
        ? newChatDraftOfAnyModel(ref.read, folderId: folderId)
        : resolveComposerDraftContext(
            ref.read,
            active: active,
            selected: ref.read(selectedModelProvider) as Model?,
            pendingFolderId: folderId,
            temporaryEnabled: temporary,
          );
    return messages.keep(
      edits ? _onItsOwnConnection(ref, from, active) : from,
      message,
      model: switch ((model, active == null ? waitsFor : null)) {
        (_, final waited?) => waited,
        (final model?, _) => storedModel(
          ref.read,
          model,
          usual: !(ref.read(isManualModelSelectionProvider) as bool),
        ),
        _ => StoredComposerModel.undecided,
      },
      plain: windows,
      withItems: fromBox,
      boxHasIt: fromBox && !windows,
    );
  } catch (error) {
    // Its drafts' storage can't be opened: the message goes out all the same.
    DebugLogger.warning(
      'sent-words-not-kept',
      scope: 'chat/drafts',
      data: {'errorType': error.runtimeType.toString()},
    );
    return null;
  }
}

/// [_keepSent] for a message that goes to the model of [turn].
SentMessage? _keepSentWith(
  dynamic ref,
  String message,
  TurnModel turn, {
  required bool fromBox,
}) => _keepSent(
  ref,
  message,
  fromBox: fromBox,
  model: turn.now(ref),
  waitsFor: turn.waitsFor,
);

/// Keeps [words], to which a message of the chat on show was edited, until the edit
/// is safe: who sent it says so, or that it was refused. Null where this chat keeps
/// no drafts.
SentMessage? keepEditedMessage(dynamic ref, String words) =>
    _keepSent(ref, words, fromBox: false, model: null, edits: true);

/// The draft at [from], of a Hermes [chat], as it is read when that is opened from its
/// own connection. The one in use can be another.
ComposerDraftContext _onItsOwnConnection(
  dynamic ref,
  ComposerDraftContext from,
  Conversation? chat,
) => switch (chat?.metadata[kHermesConnectionIdentityMetadataKey]) {
  final String identity
      when from.store != null && isNativeHermesConversation(chat) =>
    (
      owner: from.owner,
      scope: hermesChatDrafts(
        ref.read,
        (ref.read(hermesConfigProvider.notifier) as HermesConfigController)
            .draftOwnerOf(identity),
      ).scope,
      chatId: from.chatId,
      store: from.store,
      temporary: from.temporary,
    ),
  _ => from,
};

/// Runs [send] while [sent] is kept for it, and tells it what became of the
/// message. With [own] nobody else does.
Future<void> _whileKept(
  dynamic ref,
  SentMessage? sent, {
  required bool own,
  required void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,
  required Future<void> Function(
    void Function(ChatSendPlaceholderHandle handle)
    onAssistantPlaceholderCreated,
  )
  send,
}) async {
  ChatSendPlaceholderHandle? handle;
  // Asked now: a page can be gone once its send is over.
  final shownIn = sent == null || !own ? null : _shownIn(ref);
  try {
    await send((placed) {
      handle = placed;
      if (sent != null) placed._keptAs(sent);
      onAssistantPlaceholderCreated?.call(placed);
    });
  } finally {
    if (own && sent != null) {
      final placed = handle;
      // Not placed in the chat, it is still where it was sent from. So is one
      // that the message box lets go of once it is taken; a Hermes or Direct run
      // can have taken it, and nobody that run's.
      if (placed == null || sent.boxHasIt && !placed.taken || placed.accepted) {
        sent.refused();
      } else {
        standsFailed(sent, shownIn!);
      }
    }
  }
}

/// [sent] stands in the chat on show, and unless it is safe nobody took it.
void standsUntaken(dynamic ref, SentMessage sent) =>
    standsFailed(sent, _shownIn(ref));

ProviderContainer _shownIn(dynamic ref) => ref is ProviderContainer
    ? ref
    : (ref.read(sentMessagesProvider) as SentMessages).container;

/// [sent] failed, and is seen so in the chat that [shownIn] has on show: it is kept
/// until that chat is left or closed ([SentMessages.chatClosed]), which puts its
/// words back into the draft. Taken out of the chat by the user, it is gone; one
/// that failed before it stood there is not sent.
void standsFailed(SentMessage sent, ProviderContainer shownIn) {
  if (!sent.stands(shownIn)) return;
  late final String? chatId;
  late final ProviderSubscription<List<ChatMessage>> watch;
  bool isIn(List<ChatMessage> shown) =>
      shown.any((message) => message.id == sent.messageId);
  void look(List<ChatMessage> shown) {
    if (isIn(shown)) return;
    watch.close();
    if (!sent.standsIn(shownIn)) return;
    final open = shownIn.read(activeConversationProvider);
    // LibreChat has no Delete for a message: read again, the chat is without one
    // that its server never had.
    final deleted =
        chatId != null && open?.id == chatId && !isLibreChatConversation(open!);
    deleted ? sent.safe().ignore() : sent.notSent();
  }

  try {
    if (!isIn(shownIn.read(chatMessagesProvider))) return sent.notSent();
    chatId = shownIn.read(activeConversationProvider)?.id;
    watch = shownIn.listen(chatMessagesProvider, (_, shown) => look(shown));
  } on StateError {
    // Closed as it failed.
    return sent.notSent();
  }
}
