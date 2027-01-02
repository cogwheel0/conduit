part of 'chat_providers.dart';

/// One send's optimistic turn, and how far the send has got.
final class ChatSendPlaceholderHandle {
  ChatSendPlaceholderHandle._({
    this.userMessageId,
    required this.assistantMessageId,
    required ChatMutationOwnerToken mutationOwner,
    String? regenerationAttemptId,
  }) : _ownerConversationId = mutationOwner.ownerConversationId,
       _usesOpenWebUiContext = mutationOwner.usesOpenWebUiContext,
       _openWebUiDatabase = mutationOwner.openWebUiDatabase,
       _openWebUiApi = mutationOwner.openWebUiApi,
       _openWebUiAuthSessionEpoch = mutationOwner.openWebUiAuthSessionEpoch,
       _draft = mutationOwner.draft,
       _regenerationAttemptId = regenerationAttemptId;

  /// The optimistic user row that owns this send.
  ///
  /// Regeneration creates only an assistant placeholder, so this is null for
  /// regeneration handles. Normal sends always expose it so the presentation
  /// layer can establish its turn anchor from the exact minted identity rather
  /// than rediscovering it later from streaming metadata.
  final String? userMessageId;
  final String assistantMessageId;
  String? _ownerConversationId;
  final bool _usesOpenWebUiContext;
  final AppDatabase? _openWebUiDatabase;
  final Object? _openWebUiApi;
  final Object? _openWebUiAuthSessionEpoch;
  final String? _regenerationAttemptId;

  /// The empty draft it was sent from, for a new chat's.
  final Object? _draft;

  /// Whether a Stop has reached it, while its request hasn't gone out.
  SendUnderWay? _sending;

  ApiService? _sendsOn;

  SendUnderWay? _beginSending(ApiService? api) =>
      _sending = (_sendsOn = api)?.beginSend(assistantMessageId, adopt: true);

  /// It went out, or never will.
  void _endSending() => _sendsOn?.endSend(assistantMessageId, only: _sending);

  /// The chat this send went into; null while a new chat's has made none.
  String? get chatId => switch (_ownerConversationId) {
    final owner? => ChatStorageIdentity.parse(owner).rawId,
    null => null,
  };

  void _bindConversation(Conversation conversation) {
    _ownerConversationId = chatMutationOwnerScopeForConversation(conversation);
  }

  void _bindOwnerScope(String ownerConversationId) {
    _ownerConversationId = ownerConversationId;
  }

  /// The turn is the chat's for good: its rows are committed on this device,
  /// or its server has accepted it. Whatever fails after is the answer's.
  bool get accepted => _accepted;
  bool _accepted = false;
  set accepted(bool value) {
    _accepted = value;
    if (!value) return;
    _take();
    _sent?.safe();
  }

  /// Its words as they are kept until it is safe.
  SentMessage? _sent;

  void _keptAs(SentMessage? sent) {
    _sent = sent?..known(messageId: userMessageId);
  }

  /// Takes what was sent along out of the message box, for a send that turns out
  /// to have been taken after it failed.
  void Function()? _emptyTray;

  /// The question as it goes out, with what its files are.
  ChatMessage? _question;

  /// Whether it failed and can't be sent again from its chat: the message box it
  /// was sent from shows it again.
  bool get backInBox => _backInBox;
  bool _backInBox = false;

  /// Whether the chat has it: for good, or as failed, to be sent again from there.
  /// Not one that was taken off the chat again.
  bool get isInChat => _accepted || _stands;
  bool _stands = false;

  /// Completes once the message will not be lost: [accepted], or handed to a
  /// Hermes or Direct run.
  Future<void> get whenTaken => _taken.future;
  bool get taken => _taken.isCompleted;
  final Completer<void> _taken = Completer<void>();
  bool _storing = false;
  bool _withdrawn = false;

  /// Completes once a Direct answer is stored on this device. The send itself
  /// lasts on, until the chat is on its server.
  Future<void> get whenAnswerStored => _answerStored.future;
  final Completer<void> _answerStored = Completer<void>();

  void _noteAnswerStored() {
    if (!_answerStored.isCompleted) _answerStored.complete();
  }

  void _take() {
    if (!_taken.isCompleted) _taken.complete();
  }

  /// Takes the message back, for a host that tells it as not sent: it is not
  /// stored or handed to a run after this. False once either has begun.
  bool withdraw() => !taken && !_storing && (_withdrawn = true);
  bool get withdrawn => _withdrawn;

  void _refuseIfWithdrawn() {
    if (_withdrawn) throw ChatSendNotSent('Not sent: it was taken back.');
  }

  /// Right before the message is stored, or handed to a run that stores it.
  void _beginStoring() {
    _refuseIfWithdrawn();
    _storing = true;
  }

  void Function() _runStarting(void Function()? onTurnStarted) => () {
    _take();
    onTurnStarted?.call();
  };

  /// The caller takes the turn off the page again should it fail before it is
  /// [accepted]: its failure is not stored then, as another send's is.
  bool takenBackUnlessAccepted = false;

  bool get _storesFailure => accepted || !takenBackUnlessAccepted;

  /// What failed the send, also one that ends in its answer's error rather
  /// than throwing it, whichever chat is open by then.
  Object? failure;

  void _followOpenWebUiRemap(
    ActiveConversationInPlaceRemap? remap,
    Conversation? active,
  ) {
    if (remap == null ||
        remap.namespace != ActiveConversationRemapNamespace.openWebUi ||
        !remap.matchesOpenWebUiContext(
          database: _openWebUiDatabase,
          api: _openWebUiApi,
          authSessionEpoch: _openWebUiAuthSessionEpoch,
        ) ||
        active == null ||
        active.id != remap.toId) {
      return;
    }
    final owner = _ownerConversationId;
    if (owner == null) return;
    final identity = ChatStorageIdentity.parse(owner);
    if (identity.storage != ChatStorageKind.openWebUi ||
        identity.rawId != remap.fromId) {
      return;
    }
    final rebound = ChatStorageIdentity(
      rawId: remap.toId,
      storage: ChatStorageKind.openWebUi,
    ).scopedId;
    if (chatMutationOwnerScopeForConversation(active) == rebound) {
      _ownerConversationId = rebound;
    }
  }

  /// Whether the chat this send went into is the one on screen now, in the
  /// account that sent it. A new chat's local id may have been remapped in
  /// place to its server id since, which still counts; a different chat that
  /// merely shows the same text does not.
  bool ownsActiveChat(dynamic ref) {
    if (!_accountIsCurrent(ref)) return false;
    final active = ref.read(activeConversationProvider) as Conversation?;
    _followOpenWebUiRemap(
      ref.read(activeConversationInPlaceRemapProvider),
      active,
    );
    return _owns(ref, active);
  }

  /// Whether the chat open now is the one this send went into, whichever
  /// account is signed in since: false for a new chat's send that has made
  /// no chat yet, whatever is open. A send names its chat here before it
  /// opens it.
  bool wentIntoOpenChat(dynamic ref) {
    final active = ref.read(activeConversationProvider) as Conversation?;
    _followOpenWebUiRemap(
      ref.read(activeConversationInPlaceRemapProvider),
      active,
    );
    return active != null &&
        chatMutationOwnerScopeForConversation(active) == _ownerConversationId;
  }

  /// The account this send went out for is still the one [ref] reads: not
  /// once its scope is gone, of which nothing else can be read then.
  bool _accountIsCurrent(dynamic ref) =>
      !_usesOpenWebUiContext ||
      identical(_readAppDatabaseOrNull(ref), _openWebUiDatabase) &&
          identical(_readApiServiceOrNull(ref), _openWebUiApi) &&
          identical(
            _readOpenWebUiAuthSessionEpoch(ref),
            _openWebUiAuthSessionEpoch,
          );

  bool _owns(dynamic ref, Conversation? conversation) {
    if (!_accountIsCurrent(ref)) return false;
    final owner = _ownerConversationId;
    if (owner == null) return conversation == null;
    return conversation != null &&
        chatMutationOwnerScopeForConversation(conversation) == owner;
  }
}

/// Recovers only the optimistic assistant created by one send. Conversation
/// scope is part of the handle so a late failure cannot target a colliding
/// message id in another backend or database.
void recoverFailedChatSend(
  dynamic ref,
  Object error,
  ChatSendPlaceholderHandle? handle,
) {
  handle?.failure ??= error;
  if (handle == null ||
      !handle.ownsActiveChat(ref) && !_standsInChatOfDraft(ref, handle)) {
    return;
  }
  final notifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  notifier.failLastStreamingAssistant(
    error,
    assistantMessageId: handle.assistantMessageId,
    persistTurn: handle._storesFailure,
  );
}

/// Whether [handle]'s new chat never came to be, as another message sent from the same
/// empty draft made the open one: its rows stand there all the same.
bool _standsInChatOfDraft(dynamic ref, ChatSendPlaceholderHandle handle) {
  final session =
      ref.read(chatPicksSessionProvider.notifier) as ChatPicksSession;
  return handle.chatId == null &&
      handle._draft != null &&
      session.draftIsOpenChat &&
      identical(session.conversation, handle._draft) &&
      identical(_readApiServiceOrNull(ref), handle._openWebUiApi);
}

/// Removes the optimistic rows of a send that never committed, for a caller
/// that keeps the content to send again. Marking the assistant failed instead
/// would leave a turn on screen that the retry then sends a second time.
void discardUncommittedChatSend(
  dynamic ref,
  ChatSendPlaceholderHandle? handle,
) {
  if (handle == null) return;
  final active = ref.read(activeConversationProvider) as Conversation?;
  handle._followOpenWebUiRemap(
    ref.read(activeConversationInPlaceRemapProvider),
    active,
  );
  if (!handle._owns(ref, active)) return;
  final notifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  notifier.removeMessageById(handle.assistantMessageId);
  final userMessageId = handle.userMessageId;
  if (userMessageId != null) notifier.removeMessageById(userMessageId);
}

@visibleForTesting
ChatSendPlaceholderHandle chatSendPlaceholderHandleForTest({
  required dynamic ref,
  required String assistantMessageId,
  String? userMessageId,
  required Conversation? owner,
  bool storing = false,
}) => ChatSendPlaceholderHandle._(
  userMessageId: userMessageId,
  assistantMessageId: assistantMessageId,
  mutationOwner: captureChatMutationOwner(ref, owner),
).._storing = storing;

/// Whether the message of [handle] is over by a Stop, before its request went out:
/// its chat, [owner]'s, was left since, or another message was sent from the same empty
/// draft. That one makes the chat then, which it would take for another's otherwise,
/// or has made it.
bool _endsStopped(
  dynamic ref,
  ChatSendPlaceholderHandle handle,
  ChatMutationOwnerToken owner,
) {
  if (handle._sending?.stopped != true) return false;
  final isLast =
      (ref.read(chatMessagesProvider) as List<ChatMessage>).lastOrNull?.id ==
      handle.assistantMessageId;
  if (chatMutationTokenStillActive(ref, owner) &&
      (isLast || ref.read(activeConversationProvider) != null)) {
    return false;
  }
  handle
    ..failure ??= ChatCompletionStopped(RequestOptions())
    .._endSending();
  return true;
}

/// [turn], for the chat that is made for it, as the page shows it by now: an answer
/// that was stopped before there was a chat would run again in it.
List<ChatMessage> _asShown(dynamic ref, List<ChatMessage> turn) {
  final shown = {
    for (final message in ref.read(chatMessagesProvider) as List<ChatMessage>)
      message.id: message,
  };
  return [for (final message in turn) shown[message.id] ?? message];
}
