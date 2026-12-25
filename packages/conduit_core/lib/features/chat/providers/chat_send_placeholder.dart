part of 'chat_providers.dart';

/// Durable send (CDT-RFC-001 §7.2 write path; Group 1 of the task_queue
/// retirement). Replaces the legacy `taskQueueProvider.enqueueSendText` path.
///
/// Writes the user message + assistant placeholder rows AND the outbox op(s)
/// (createChat or updateChat, plus requestCompletion) in ONE transaction via the
/// `*WithOutbox` DAO methods, under `ChatLocks.runExclusive(chatId)`, so a send
/// composed offline survives a force-quit (NON-NEGOTIABLE 4). The optimistic UI
/// add is separate + instant. The SAME [assistantMessageId] is threaded into the
/// in-memory placeholder, the DB row, and `RequestCompletionPayload`
/// (NON-NEGOTIABLE 1, R8). Streaming is then driven by the requestCompletion op
/// via the drainer's runner — `drainNow()` fires immediately so an online send
/// streams with no perceptible delay.
///
/// Falls back to the legacy inline send ([_sendMessageInternal]) when there is
/// no active database (reviewer mode / no active server), preserving behavior.
/// The voice's own reply to the user's words in a realtime call.
final class ChatVoiceReply {
  const ChatVoiceReply({
    required this.text,
    required this.model,
    required this.voice,
  });

  final String text;

  /// The voice model, which the reply is stored under: Open WebUI tells a
  /// voice's own reply from a chat answer by it.
  final String model;

  /// The reply's `meta.voice`.
  final Map<String, Object?> voice;
}

/// What a realtime call adds to a turn it sends.
final class ChatSendVoiceContext {
  /// The user's words, for the chat's model to answer. [spokenContext] is
  /// the recent spoken conversation, for a backend that reads it with the
  /// turn (Hermes).
  const ChatSendVoiceContext.delegated({
    required this.userVoice,
    this.spokenContext,
  }) : reply = null;

  /// The user's words and the voice's own [reply] to them. The turn is stored
  /// like any other, and no model runs.
  const ChatSendVoiceContext.answered({
    required this.userVoice,
    required ChatVoiceReply this.reply,
  }) : spokenContext = null;

  /// The user message's `meta.voice`.
  final Map<String, Object?> userVoice;
  final ChatVoiceReply? reply;
  final String? spokenContext;
}

/// The user message of a voice turn, marked with where it was said.
ChatMessage _withUserVoice(ChatMessage user, ChatSendVoiceContext? voice) =>
    voice == null
    ? user
    : user.copyWith(
        metadata: <String, dynamic>{
          ...?user.metadata,
          kMessageVoiceMetadataKey: voice.userVoice,
        },
      );

/// The voice's reply as a finished answer, in place of a placeholder.
ChatMessage _voiceReplyMessage(ChatMessage placeholder, ChatVoiceReply reply) =>
    placeholder.copyWith(
      content: reply.text,
      model: reply.model,
      isStreaming: false,
      metadata: <String, dynamic>{
        ...?placeholder.metadata,
        'modelName': reply.model,
        kMessageVoiceMetadataKey: reply.voice,
      },
    );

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
  bool accepted = false;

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
  if (handle == null || !handle.ownsActiveChat(ref)) return;
  final notifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  notifier.failLastStreamingAssistant(
    error,
    assistantMessageId: handle.assistantMessageId,
    persistTurn: handle._storesFailure,
  );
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
}) => ChatSendPlaceholderHandle._(
  userMessageId: userMessageId,
  assistantMessageId: assistantMessageId,
  mutationOwner: captureChatMutationOwner(ref, owner),
);

/// Proof that one durable send is committed: its user and assistant rows and
/// its requestCompletion outbox operation were written in one transaction.
///
/// Unlike the optimistic placeholder, this certifies admission. A later drain
/// failure belongs to the admitted operation, which the outbox replays; it
/// does not undo the send. The operation is identified by the chat and the
/// assistant message id its payload carries, both minted once for this send.
final class ChatSendAdmissionReceipt {
  const ChatSendAdmissionReceipt._({
    required this.owner,
    required this.chatId,
    required this.userMessageId,
    required this.assistantMessageId,
  });

  /// The owner captured before the first asynchronous step of the send.
  final ChatMutationOwnerToken owner;

  /// The chat the rows were committed under: a local id for a chat the server
  /// has not made yet.
  final String chatId;
  final String userMessageId;
  final String assistantMessageId;
}

/// Raised before anything is written when a send that needs a committed
/// receipt would have gone through a path that has none (a temporary chat,
/// Direct, Hermes, or no durable database).
class ChatAdmissionNotDurableException implements Exception {
  const ChatAdmissionNotDurableException();

  @override
  String toString() =>
      'ChatAdmissionNotDurableException: this send would not be committed '
      'to the outbox';
}

/// What decides how a message sent now in [chat] goes out ([chatSendRoute]),
/// read from [ref] as [durableSend] reads it: a caller that must act at the
/// moment its send is admitted reads the route the send will take. [model]
/// reads another model's facts than the selection's, as a composer asks
/// before it sends; null reads the selection. [temporary] is what a send
/// was sent as ([ChatSendOwner]); null reads the switch.
ChatSendRouteFacts chatSendRouteFactsFor(
  dynamic ref, {
  required Conversation? chat,
  Model? model,
  bool? temporary,
}) {
  model ??= ref.read(selectedModelProvider) as Model?;
  return (
    temporaryChat: isUnstoredChat(chat),
    temporaryChatEnabled:
        temporary ?? ref.read(temporaryChatEnabledProvider) as bool,
    hasDatabase: _readAppDatabaseOrNull(ref) != null,
    reviewerMode: ref.read(reviewerModeProvider) as bool,
    modelSelected: model != null,
    hermesModel: model != null && isHermesModel(model),
    libreChatModel: model != null && isLibreChatModel(model),
    libreChatChat: isLibreChatConversation(chat),
    directBinding: model == null
        ? null
        : ref.read(directModelRegistryProvider).resolve(model)?.source,
  );
}

/// What the send reads beyond [ChatSendRouteFacts] to refuse a message in
/// [chat]: the chat kept on the device by a Direct connection, and a model
/// minted as a Direct one whose connection is gone (`isSendBlocked`: its
/// trusted origin, never its id).
({bool directLocalChat, bool directModelUnbound}) _chatSendRefusalInputs(
  dynamic ref,
  Conversation? chat,
  ChatSendRouteFacts facts,
  Model? model,
) {
  model ??= ref.read(selectedModelProvider) as Model?;
  return (
    directLocalChat: isDirectLocalConversation(chat),
    directModelUnbound:
        model != null &&
        hasReservedDirectIdentity(model) &&
        facts.directBinding == null,
  );
}

/// Why the send would refuse the next message in [chat] ([chatSendRefusal]),
/// read from [ref] as the send reads it; null when it would try it.
ChatSendRefusal? chatSendRefusalFor(
  dynamic ref, {
  required Conversation? chat,
  Model? model,
}) {
  final facts = chatSendRouteFactsFor(ref, chat: chat, model: model);
  final inputs = _chatSendRefusalInputs(ref, chat, facts, model);
  return chatSendRefusal(
    facts,
    newChat: chat == null,
    directLocalChat: inputs.directLocalChat,
    directModelUnbound: inputs.directModelUnbound,
  );
}

/// Where files attached now go for the next message in [chat]
/// ([attachmentRouteFor]), read from [ref] as the send reads it. [model] is
/// the model the message goes to when that is not the selection (an `@`
/// model, a pick still on its way); null reads the selection.
AttachmentRoute attachmentRouteForChat(
  dynamic ref, {
  required Conversation? chat,
  Model? model,
  bool channel = false,
  bool? hermesTakesFiles,
}) {
  final facts = chatSendRouteFactsFor(ref, chat: chat, model: model);
  final inputs = _chatSendRefusalInputs(ref, chat, facts, model);
  return attachmentRouteFor(
    facts,
    chatId: chat?.id,
    directLocalChat: inputs.directLocalChat,
    directModelUnbound: inputs.directModelUnbound,
    channel: channel,
    hermesTakesFiles: hermesTakesFiles,
  );
}

/// [onAdmissionCommitted] runs once, after the rows and outbox operation are
/// committed and before the outbox is drained. A caller that passes it needs
/// that certification, so a send that would take an inline path throws
/// [ChatAdmissionNotDurableException] instead of running without one. Only a
/// server found meanwhile to keep every chat temporary makes it run without.
///
/// [onCommitted] runs once the message is the send's for good: with
/// [onAdmissionCommitted] on the outbox route, and on any other once the
/// question and its answer's placeholder are in the chat. A refusal before
/// then leaves nothing in the chat; a failure after it is the answer's.
///
/// [onTurnStarted] runs once a Hermes or Direct turn is in the chat and
/// handed to its run. The send itself returns only when that run ends,
/// which an approval or a question can hold open for as long as the user
/// takes.
///
/// [contextAttachments] replaces the composer's context attachments for this
/// send and leaves the composer's own untouched.
Future<void> durableSend(
  dynamic ref,
  String message,
  List<String>? attachments, {
  List<String>? toolIds,
  List<ChatContextAttachment>? contextAttachments,
  String? pendingFolderIdOverride,
  bool isVoiceMode = false,
  ChatSendVoiceContext? voice,
  void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,
  void Function(ChatSendAdmissionReceipt receipt)? onAdmissionCommitted,
  void Function()? onCommitted,
  void Function()? onTurnStarted,

  /// The composer's files [attachments] were taken from, as the send took
  /// them. The send reads them here, not in the tray, which may have changed
  /// since. Null reads the tray.
  List<FileUploadState>? attachmentStates,

  /// The caller has run [prepareChatTurnBackend] for this turn already.
  bool backendPrepared = false,

  /// The Hermes connection [attachmentStates] were held for, by a host that
  /// holds files itself ([hermesConnectionIdentity]): the turn is refused on
  /// any other.
  String? filesHermesConnection,

  /// The model [attachmentStates] were judged for, by a host that holds
  /// files itself: they go to that model or nowhere, so the turn is refused
  /// when another is selected by the time the send reads its model.
  String? filesModelId,

  /// A new message, which Open WebUI 0.13.5 may hold under a reply still
  /// running when asked. False for an edit sent again.
  bool mayBeHeld = true,

  /// Runs with the context attachments the send takes from the composer's
  /// tray, as it takes them, before anything is written or shown; it may
  /// throw to refuse the send. Not run by a send that takes none from the
  /// tray: a stored one given [contextAttachments], or a LibreChat one.
  void Function(List<ChatContextAttachment> taken)? onContextTaken,

  /// Who asked for the send, named before the caller waited on anything: the
  /// notes and pages it takes from the tray are those there then, or it is
  /// refused. Null names them as the send begins, which is enough for a caller
  /// that did not wait.
  ChatSendOwner? askedBy,

  /// This message's files as [prepareHermesTurn] read them. A Hermes turn
  /// over another connection is refused; any other send ignores it.
  PreparedHermesTurn? preparedHermesTurn,
}) => _whileNewChatSettingsTaken(ref, () async {
  final asked = askedBy ?? captureChatSendOwner(ref);
  // A host that checks what is taken itself gives its own reason.
  final onTaken =
      onContextTaken ??
      (_) {
        if (chatSendTrayIsCurrent(ref, asked)) return;
        throw ChatSendNotSent('Not sent: what it takes along changed.');
      };
  // Before anything below is read, for a caller that has not asked itself.
  if (ref.read(selectedModelProvider) case final Model model) {
    final store = accountStoreForTurn(
      ref,
      model,
      conversation: ref.read(activeConversationProvider),
      temporary: asked.temporary,
    );
    if (store != null) await store;
  }
  // The files' states the Hermes check reads are the ones the send takes.
  final sentStates =
      attachmentStates ??
      ref.read(attachedFilesProvider) as List<FileUploadState>;
  // Set once the server is found to keep every chat temporary, which this
  // send was not asked as: it is one from then on.
  var enforcedLate = false;
  Future<void> inlineSend({ChatSendPlaceholderHandle? shown}) {
    if (onAdmissionCommitted != null && !enforcedLate) {
      throw const ChatAdmissionNotDurableException();
    }
    return _sendMessageInternal(
      ref,
      message,
      attachments,
      toolIds,
      isVoiceMode,
      pendingFolderIdOverride,
      (handle) {
        if (shown == null) onAssistantPlaceholderCreated?.call(handle);
        onCommitted?.call();
      },
      voice,
      onTurnStarted,
      sentStates,
      true,
      filesHermesConnection,
      onTaken,
      filesModelId,
      contextAttachments,
      preparedHermesTurn,
      enforcedLate ? _askedAsTemporary(asked) : asked,
      shown,
    );
  }

  final voiceReply = voice?.reply;

  _requireChatStillOpen(ref, asked.chat);
  final activeAtSendStart = ref.read(activeConversationProvider);
  _refuseHermesFilesOutsideHermesChats(
    ref,
    chat: activeAtSendStart as Conversation?,
    attachments: attachments,
    states: sentStates,
  );
  final sendMutationOwner = captureChatMutationOwner(ref, activeAtSendStart);
  // Named with the owner, before the first await: the account whose defaults
  // this turn may recall is the one that sent it, not whoever is signed in once
  // attachment preparation returns.
  final settingsOwnerKey = openWebUiSettingsOwnerKey(
    ref,
    sendMutationOwner.openWebUiApi,
  );
  // Settings chosen before this chat existed become its first stored params.
  final draftChatParams = activeAtSendStart == null
      ? Map<String, dynamic>.of(
          ref.read(pendingOpenWebUiChatSettingsProvider)
              as Map<String, dynamic>,
        )
      : const <String, dynamic>{};
  // A new chat is stored in the project the send began in, however long its
  // admission waits. The project the composer showed is kept apart, since an
  // explicit override can differ from it: it decides only whether the draft
  // still on screen is this one.
  final draftFolderId = activeAtSendStart == null
      ? ref.read(pendingFolderIdProvider) as String?
      : null;
  final storageFolderId = pendingFolderIdOverride ?? asked.folderId;

  // Before anything is written: a backend that cannot take the turn refuses
  // it here rather than as an error answer in the chat
  // ([prepareChatTurnBackend]). An edit has asked already, before its cut.
  if (!backendPrepared) {
    final prepared = prepareChatTurnBackend(
      ref,
      temporary: asked.temporary,
    );
    if (prepared != null) {
      await prepared;
      _requireChatStillOpen(ref, sendMutationOwner);
    }
  }
  _refuseFilesHeldForAnotherModel(ref, filesModelId);

  // The first rule of [chatSendRoute], taken before anything below is read.
  final temporaryChat = isUnstoredChat(activeAtSendStart);
  if (temporaryChat) {
    await inlineSend();
    return;
  }

  final db = _readAppDatabaseOrNull(ref);
  final turnModel = chatTurnModel(ref, activeAtSendStart);
  if (turnModel is Future) {
    await turnModel;
    _requireChatStillOpen(ref, sendMutationOwner);
  }
  final selectedModel = ref.read(selectedModelProvider);
  final trustedDirectBinding = selectedModel == null
      ? null
      : ref.read(directModelRegistryProvider).resolve(selectedModel);
  final hasDeviceDirectBinding =
      trustedDirectBinding?.source == DirectModelSource.device;

  if (!isModelCompatibleWithConversation(
    conversation: activeAtSendStart,
    hasTrustedDirectBinding: hasDeviceDirectBinding,
  )) {
    throw const ChatBackendNotReadyException(
      ChatBackendNotReady.directChatOtherModel,
    );
  }

  bool becomesTemporary() =>
      activeAtSendStart == null &&
      !asked.temporary &&
      !(selectedModel != null && isLibreChatModel(selectedModel)) &&
      _chatsAreKeptTemporary(ref, session: asked.authSessionEpoch);
  enforcedLate = becomesTemporary();
  final route = chatSendRoute(
    chatSendRouteFactsFor(
      ref,
      chat: activeAtSendStart,
      temporary: asked.temporary || enforcedLate,
    ),
  );

  // Hermes, LibreChat and Direct turns never touch Open WebUI's outbox.
  if (route == ChatSendRoute.hermes ||
      route == ChatSendRoute.libreChat ||
      route == ChatSendRoute.direct) {
    await inlineSend();
    return;
  }
  if (selectedModel != null && hasReservedDirectIdentity(selectedModel)) {
    throw StateError('The selected direct connection is no longer available.');
  }
  _refuseDeviceDocuments(attachments, sentStates);

  // No durable backend (reviewer mode, no active server, no model) OR a
  // temporary chat (never persisted): the inline send path.
  if (route != ChatSendRoute.outbox || db == null || selectedModel == null) {
    // Never a chat made on the server alone, for want of the account's store.
    if (selectedModel != null) {
      requireAccountStore(
        ref,
        selectedModel,
        conversation: activeAtSendStart,
        temporary: asked.temporary || enforcedLate,
      );
    }
    await inlineSend();
    return;
  }

  final filterIds = selectedFilterIdsForModel(ref, selectedModel);
  final now = ref.read(syncClockProvider).nowEpochSeconds();
  final selectedTerminalId = ref.read(selectedTerminalIdProvider);
  final terminalIdForCompletion = terminalIdForModelRequest(
    selectedModel,
    selectedTerminalId: selectedTerminalId,
  );
  final webSearchEnabled =
      ref.read(webSearchEnabledProvider) &&
      ref.read(webSearchAvailableProvider);
  final imageGenerationEnabled =
      ref.read(imageGenerationEnabledProvider) &&
      ref.read(imageGenerationAvailableProvider);
  final codeInterpreterEnabled = _admitCodeInterpreter(ref);

  final existingMessages = ref.read(chatMessagesProvider);
  final parentId = _resolveOpenWebUiParentIdForNewUserMessage(existingMessages);

  // Mint both ids ONCE (R8): the placeholder, the DB row, and the completion
  // payload all share `assistantMessageId`.
  final userMessageId = const Uuid().v4();
  final assistantMessageId = const Uuid().v4();

  // ---- optimistic UI (instant; NON-NEGOTIABLE 4) ----
  final sentContextAttachments =
      contextAttachments ??
      ref.read(contextAttachmentsProvider) as List<ChatContextAttachment>;
  if (contextAttachments == null) onTaken(sentContextAttachments);
  final contextFiles = _contextAttachmentsToFiles(sentContextAttachments);
  final attachmentIds = attachments;
  final userMessage = _withUserVoice(
    ChatMessage(
      id: userMessageId,
      role: 'user',
      content: message,
      timestamp: DateTime.now(),
      model: selectedModel.id,
      attachmentIds: attachmentIds,
      files: contextFiles.isEmpty ? null : contextFiles,
      metadata: {
        'parentId': parentId,
        'childrenIds': <String>[assistantMessageId],
        'models': <String>[selectedModel.id],
      },
    ),
    voice,
  );
  final placeholder = ChatMessage(
    id: assistantMessageId,
    role: 'assistant',
    content: '',
    timestamp: DateTime.now(),
    model: selectedModel.id,
    isStreaming: true,
    metadata: {
      'parentId': userMessageId,
      'childrenIds': const <String>[],
      if (selectedModel.name.trim().isNotEmpty)
        'modelName': selectedModel.name.trim(),
      if (voiceReply == null) ...tetherAnswerRecord(selectedModel),
    },
  );
  final assistantPlaceholder = voiceReply == null
      ? placeholder
      : _voiceReplyMessage(placeholder, voiceReply);
  ref.read(chatMessagesProvider.notifier).addMessages([
    userMessage,
    assistantPlaceholder,
  ]);
  final durableOptimisticMessages = List<ChatMessage>.unmodifiable(
    ref.read(chatMessagesProvider) as List<ChatMessage>,
  );
  final sendHandle = ChatSendPlaceholderHandle._(
    userMessageId: userMessageId,
    assistantMessageId: assistantMessageId,
    mutationOwner: sendMutationOwner,
  );
  // A Stop from here on, while admission reads settings, stays with the send
  // and is written into its operation ([RequestCompletionPayload.stopped]).
  final admissionApi = sendMutationOwner.openWebUiApi is ApiService
      ? sendMutationOwner.openWebUiApi as ApiService
      : null;
  admissionApi?.beginSend(assistantMessageId);
  onAssistantPlaceholderCreated?.call(sendHandle);

  final chatLocks = ref.read(chatLocksProvider);
  final attachmentList = attachments ?? const <String>[];
  final toolIdList = toolIds ?? const <String>[];
  final databaseLease = ref.read(databaseManagerProvider).tryAcquireLease(db);
  final capturedSyncEngine = ref.read(syncEngineProvider.notifier);
  final durableContextOwner = captureOpenWebUiCompletionOwner(
    ref,
    chatId: activeAtSendStart?.id ?? '',
    database: db,
    api: sendMutationOwner.openWebUiApi,
  );
  try {
    final durableAttachmentFiles = await _resolveDurableFilesFor(
      ref,
      attachmentList,
      sourceApi: sendMutationOwner.openWebUiApi,
      sourceAuthSnapshot: sendMutationOwner.openWebUiAuthSnapshot,
      attachmentStates: sentStates,
      requireSourceContext: () =>
          _requireChatMutationOpenWebUiAuthSession(ref, sendMutationOwner),
    );
    final durableFiles = <Map<String, dynamic>>[
      ...durableAttachmentFiles,
      ...contextFiles,
    ];
    // The completion runner builds the top-level request `files` from the
    // in-memory user message, so the resolved attachments must land there too,
    // not only on the durable rows (issue #729).
    if (durableAttachmentFiles.isNotEmpty) {
      ref
          .read(chatMessagesProvider.notifier)
          .updateMessageById(
            userMessageId,
            (ChatMessage m) => m.copyWith(files: durableFiles),
          );
    }

    // The settings are fixed here, at admission: a later edit to the chat, to
    // the picker, or to the account's global defaults cannot change this turn
    // when it is replayed. The account's defaults are read (or recalled when
    // offline) before the chat lock is taken, so a slow server never holds it.
    // They are read with the credentials captured for this send, so a session
    // change meanwhile cannot hand this turn another account's defaults; the
    // commit below stays with the database captured at send time, as before.
    final pickerReasoningEffort = reasoningEffortForModel(
      ref.read,
      selectedModel,
    );
    final admissionGlobals = await _captureAdmissionGlobalSettings(
      ref,
      owner: sendMutationOwner,
      ownerKey: settingsOwnerKey,
    );
    final rights = activeAtSendStart == null && !asked.temporary
        ? accountRightsForNewChat(ref, selectedModel, asked.authSessionEpoch)
        : null;
    if (rights != null) await rights;
    RequestCompletionPayload completionFor(
      Map<String, dynamic> chatParams, {
      required String? legacyChatSystem,
      bool queue = false,
    }) => RequestCompletionPayload(
      assistantMessageId: assistantMessageId,
      model: selectedModel.id,
      toolIds: toolIdList,
      filterIds: filterIds,
      terminalId: terminalIdForCompletion,
      enableWebSearch: webSearchEnabled,
      enableImageGeneration: imageGenerationEnabled,
      enableCodeInterpreter: codeInterpreterEnabled,
      isVoiceMode: isVoiceMode,
      chatSettings: _admissionSettingsSnapshot(
        chatParams,
        pickerReasoningEffort: pickerReasoningEffort,
        globals: admissionGlobals,
        legacyChatSystem: legacyChatSystem,
      ),
      stopped: admissionApi?.sendStopped(assistantMessageId) ?? false,
      queue: queue,
    );

    var activeConversation = activeAtSendStart;
    var presentingDraft = false;
    // The id the turn is stored under.
    final String storedChatId;
    // A new chat the voice's own reply starts runs no completion to title it.
    ({String id, String title})? voiceCreatedChat;

    if (activeConversation == null) {
      // ---- NEW local chat ----
      if (becomesTemporary()) {
        // The same message, on screen already, goes the other way instead.
        enforcedLate = true;
        discardUncommittedChatSend(ref, sendHandle);
        await databaseLease?.release();
        return await inlineSend(shown: sendHandle);
      }
      final pendingFolderId = storageFolderId;
      final localId = 'local:${const Uuid().v4()}';
      final title = _titleFromText(message);
      if (voiceReply != null) voiceCreatedChat = (id: localId, title: title);

      final blob = _buildDurableNewChatBlob(
        userMsgId: userMessageId,
        asstId: assistantMessageId,
        parentId: parentId,
        text: message,
        files: durableFiles,
        modelId: selectedModel.id,
        modelName: selectedModel.name,
        viaTether: isTetherModel(selectedModel),
        now: now,
        chatParams: draftChatParams,
        voice: voice,
      );
      final rows = ChatBlobMapper.blobToRows(
        chatId: localId,
        blob: blob,
        title: title,
        folderId: pendingFolderId,
        createdAt: now,
        updatedAt: now,
      );
      final contentHash = createChatContentHash(rows);

      // Set the active conversation to the local id BEFORE persisting so the
      // runner / remap consumer see a stable id.
      final localConversation = _newStoredConversation(
        id: localId,
        title: title,
        model: selectedModel.id,
        messages: durableOptimisticMessages,
        folderId: pendingFolderId,
        chatParams: draftChatParams,
      );
      sendHandle._bindConversation(localConversation);
      // Two empty composers look alike, so the composer is still this one only
      // while it shows the project the send began in and this turn's own rows.
      presentingDraft =
          chatMutationTokenStillActive(ref, sendMutationOwner) &&
          _draftIsInFolder(ref, draftFolderId) &&
          (ref.read(chatMessagesProvider) as List<ChatMessage>).any(
            (shown) => shown.id == userMessageId,
          );
      if (presentingDraft) {
        ref.read(activeConversationProvider.notifier).set(localConversation);
        ref.read(pendingFolderIdProvider.notifier).clear();
      } else {
        // The turn is still written below; its rows have no place on a draft
        // that moved on.
        final messagesNotifier = ref.read(chatMessagesProvider.notifier);
        messagesNotifier.removeMessageById(assistantMessageId);
        messagesNotifier.removeMessageById(userMessageId);
      }
      activeConversation = localConversation;

      await _whileStored(ref, localConversation, () async {
        await chatLocks.runExclusive(localId, () async {
          await db.chatsDao.insertLocalChatWithCreateOp(
            chat: rows.chat,
            messages: rows.messages,
            blobRows: rows,
            contentHash: contentHash,
            completion: voiceReply != null
                ? null
                : completionFor(draftChatParams, legacyChatSystem: null),
          );
        });
      });
      storedChatId = localId;
    } else {
      // ---- EXISTING chat ----
      final chatId = activeConversation.id;
      final userRow = MessageRowData(
        id: userMessageId,
        chatId: chatId,
        parentId: parentId,
        role: 'user',
        content: message,
        createdAt: now,
        orderIndex: 0,
        payload: <String, dynamic>{
          'id': userMessageId,
          'parentId': parentId,
          'childrenIds': <String>[assistantMessageId],
          'role': 'user',
          'content': message,
          'files': durableFiles,
          'models': <String>[selectedModel.id],
          'timestamp': now,
          if (voice != null) 'meta': {'voice': voice.userVoice},
        },
      );
      final asstRow = MessageRowData(
        id: assistantMessageId,
        chatId: chatId,
        parentId: userMessageId,
        role: 'assistant',
        content: voiceReply?.text ?? '',
        model: voiceReply?.model ?? selectedModel.id,
        createdAt: now,
        orderIndex: 1,
        payload: _durableAssistantPayload(
          id: assistantMessageId,
          parentId: userMessageId,
          modelId: selectedModel.id,
          modelName: selectedModel.name,
          timestamp: now,
          voiceReply: voiceReply,
          viaTether: isTetherModel(selectedModel),
        ),
      );

      // The server may make a chat still waiting for it at any moment: the
      // turn goes under the id the chat has once its lock is held.
      storedChatId = await persistWithResolvedDirectConversationOwner(
        locks: chatLocks,
        recordedChatId: chatId,
        resolveCurrentId: (id) async =>
            isTemporaryChat(id) ? await _resolveDurableChatOwner(db, id) : id,
        persist: (chatId) async {
          // Read under the chat lock, the same lock a settings edit holds, so an
          // edit is either wholly before or wholly after this admission.
          final storedChatParams =
              await db.chatsDao.getChatParams(chatId) ??
              activeConversation!.chatParams;
          await db.chatsDao.appendMessagesWithUpdateOp(
            chatId: chatId,
            messages: [userRow, asstRow],
            currentMessageId: assistantMessageId,
            updatedAt: now,
            enqueueCompletion: voiceReply == null,
            completion: voiceReply != null
                ? null
                : completionFor(
                    storedChatParams,
                    legacyChatSystem: activeConversation!.systemPrompt,
                    // A reply may be running here, which Open WebUI 0.13.5
                    // holds a message under only when asked.
                    queue:
                        mayBeHeld &&
                        parentId != null &&
                        (admissionApi?.queuesHeldMessages ?? false),
                  ),
          );
        },
      );
    }

    // The rows and the outbox operation are committed: the send is admitted,
    // whatever the drain below does. The placeholder above is only optimistic.
    sendHandle.accepted = true;
    if (onAdmissionCommitted != null) {
      onAdmissionCommitted(
        ChatSendAdmissionReceipt._(
          owner: sendMutationOwner,
          chatId: storedChatId,
          userMessageId: userMessageId,
          assistantMessageId: assistantMessageId,
        ),
      );
    }
    onCommitted?.call();

    // Context attachments (web page / YouTube transcript / KB doc) have now been
    // folded into the persisted user message + durable rows, so clear them —
    // otherwise they stay attached and are silently re-sent on the next message
    // (mirrors `_sendMessageInternal`). Ones the caller supplied never lived in
    // the composer, and a draft that moved on keeps its own. Only the ones
    // this message took: any attached since stay for the next.
    if (contextAttachments == null &&
        (activeAtSendStart != null || presentingDraft) &&
        // By the id the chat has now, where the server made it meanwhile.
        (sendHandle._owns(ref, activeConversation) ||
            sendHandle.ownsActiveChat(ref))) {
      ref
          .read(contextAttachmentsProvider.notifier)
          .removeTaken(sentContextAttachments);
    }

    // Begun before the drain, for which it waits: the call's scope may close
    // meanwhile, and [ref] with it. The exchange is saved by now, so the send
    // must not fail for that.
    final drained = Completer<void>();
    final created = voiceCreatedChat;
    final session = sendMutationOwner.openWebUiAuthSessionEpoch;
    if (created != null && session != null) {
      ref.read(voiceChatMetadataDetachedProvider)(
        _generateVoiceChatMetadata(
          ref,
          db: db,
          session: session,
          syncEngine: capturedSyncEngine,
          localChatId: created.id,
          userMessageId: userMessageId,
          modelId: selectedModel.id,
          content: message,
          initialTitle: created.title,
          drained: drained.future,
        ),
      );
    }

    // Drive only the database that owns this write. If the user switched
    // server or auth session while attachments/rows were being persisted, its
    // pending outbox remains durable and will drain when that context returns.
    try {
      if (openWebUiCompletionContextIsCurrent(ref, durableContextOwner)) {
        await capturedSyncEngine.drainNowForDatabase(db);
      }
    } finally {
      drained.complete();
    }
  } finally {
    await databaseLease?.release();
  }
});

Map<String, dynamic> _buildDurableNewChatBlob({
  required String userMsgId,
  required String asstId,
  required String? parentId,
  required String text,
  required List<Map<String, dynamic>> files,
  required String modelId,
  required String modelName,
  required bool viaTether,
  required int now,
  Map<String, dynamic> chatParams = const <String, dynamic>{},
  ChatSendVoiceContext? voice,
}) {
  return <String, dynamic>{
    'title': _titleFromText(text),
    'models': <String>[modelId],
    if (chatParams.isNotEmpty) 'params': chatParams,
    'history': <String, dynamic>{
      'currentId': asstId,
      'messages': <String, dynamic>{
        userMsgId: <String, dynamic>{
          'id': userMsgId,
          'parentId': parentId,
          'childrenIds': <String>[asstId],
          'role': 'user',
          'content': text,
          'files': files,
          'models': <String>[modelId],
          'timestamp': now,
          if (voice != null) 'meta': {'voice': voice.userVoice},
        },
        asstId: _durableAssistantPayload(
          id: asstId,
          parentId: userMsgId,
          modelId: modelId,
          modelName: modelName,
          timestamp: now,
          voiceReply: voice?.reply,
          viaTether: viaTether,
        ),
      },
    },
  };
}

/// A new answer's row: empty until its model fills it, or, for [voiceReply],
/// the voice's finished reply stored under the voice model as Open WebUI's
/// web client stores it. [viaTether] records that one of the user's devices
/// offers [modelId].
Map<String, dynamic> _durableAssistantPayload({
  required String id,
  required String parentId,
  required String modelId,
  required String modelName,
  required int timestamp,
  ChatVoiceReply? voiceReply,
  bool viaTether = false,
}) {
  final trimmedModelName = voiceReply?.model ?? modelName.trim();
  return <String, dynamic>{
    'id': id,
    'parentId': parentId,
    'childrenIds': <String>[],
    'role': 'assistant',
    'content': voiceReply?.text ?? '',
    'model': voiceReply?.model ?? modelId,
    if (trimmedModelName.isNotEmpty) 'modelName': trimmedModelName,
    'timestamp': timestamp,
    if (voiceReply != null) ...{
      'done': true,
      'modelIdx': 0,
      'meta': {'voice': voiceReply.voice},
    } else if (viaTether)
      'metadata': <String, dynamic>{kCompletionViaTetherKey: true},
  };
}

@visibleForTesting
Map<String, dynamic> debugBuildDurableAssistantPayloadForTesting({
  required String id,
  required String parentId,
  required String modelId,
  required String modelName,
  required int timestamp,
}) {
  return _durableAssistantPayload(
    id: id,
    parentId: parentId,
    modelId: modelId,
    modelName: modelName,
    timestamp: timestamp,
  );
}

/// What a sent file's descriptor says about it beyond its id, as Open WebUI's
/// own client writes a user message's `files`: the type it is shown as, and
/// the name and size every client shows the stored copy by.
final class _AttachmentFacts {
  const _AttachmentFacts({this.contentType, this.name, this.size});

  final String? contentType;
  final String? name;
  final int? size;

  bool get complete =>
      (contentType?.isNotEmpty ?? false) &&
      (name?.isNotEmpty ?? false) &&
      size != null;

  /// These facts, with what they lack taken from [other].
  _AttachmentFacts fill(_AttachmentFacts other) => _AttachmentFacts(
    contentType: (contentType?.isNotEmpty ?? false)
        ? contentType
        : other.contentType,
    name: (name?.isNotEmpty ?? false) ? name : other.name,
    size: size ?? other.size,
  );
}

typedef _AttachmentFactsMap = Map<String, _AttachmentFacts>;

Future<List<Map<String, dynamic>>> _resolveDurableFilesFor(
  dynamic ref,
  List<String> attachments, {
  required Object? sourceApi,
  ApiAuthSnapshot? sourceAuthSnapshot,
  CancelToken? cancelToken,
  _AttachmentFactsMap? capturedFacts,
  List<FileUploadState>? attachmentStates,
  void Function()? requireSourceContext,
}) async {
  if (attachments.isEmpty) return const [];

  final facts = capturedFacts == null
      ? _durableAttachmentFactsFromState(
          ref,
          attachments,
          states: attachmentStates,
        )
      : Map<String, _AttachmentFacts>.from(capturedFacts);
  // The server's record of a file has what the composer and the cached list
  // do not: the type of a document, and the name of one attached from
  // elsewhere.
  final missingIds = attachments
      .where((id) => !id.startsWith('data:image/'))
      .where((id) => !(facts[id]?.complete ?? false))
      .toSet();

  final dynamic api = sourceApi;
  if (api != null && missingIds.isNotEmpty) {
    requireSourceContext?.call();
    final fetched = await Future.wait(
      missingIds.map((id) async {
        try {
          requireSourceContext?.call();
          final raw = api is ApiService
              ? await api.getFileInfo(
                  id,
                  authSnapshot: sourceAuthSnapshot,
                  cancelToken: cancelToken,
                )
              : await api.getFileInfo(id);
          requireSourceContext?.call();
          if (raw is! Map) return null;
          return MapEntry(id, _attachmentFactsFromFileInfo(raw));
        } on _DirectOpenWebUiAuthSessionChanged {
          rethrow;
        } catch (_) {
          return null;
        }
      }),
    );
    requireSourceContext?.call();
    for (final entry in fetched) {
      if (entry == null) continue;
      facts[entry.key] = facts[entry.key]?.fill(entry.value) ?? entry.value;
    }
  }

  return _durableFilesFor(attachments, facts: facts);
}

/// What the files [attachments] name are, read from [states] (the files a
/// send took), or else from the tray and the queued drafts.
_AttachmentFactsMap _durableAttachmentFactsFromState(
  dynamic ref,
  List<String> attachments, {
  List<FileUploadState>? states,
}) {
  // A data-URL image is named only by the file it came from.
  final ids = attachments.toSet();
  if (ids.isEmpty) return <String, _AttachmentFacts>{};

  final facts = <String, _AttachmentFacts>{};

  try {
    // Files of drafts queued behind a response are no longer in the tray.
    for (final file
        in states ??
            [
              ...ref.read(attachedFilesProvider) as List<FileUploadState>,
              for (final held in ref.read(
                queuedDraftAttachmentsProvider,
              ) as List<QueuedDraftAttachment>)
                held.upload,
            ]) {
      final fileId = file.fileId;
      if (fileId == null || !ids.contains(fileId)) continue;
      // An image's type from its name; a document's is the server's.
      final contentType = file.isImage == true
          ? _getMimeTypeFromFileName(file.fileName)
          : null;
      final name = file.fileName.trim();
      facts[fileId] = _AttachmentFacts(
        contentType: (contentType?.isNotEmpty ?? false) ? contentType : null,
        name: name.isEmpty ? null : name,
        size: file.fileSize > 0 ? file.fileSize : null,
      );
    }
  } catch (_) {}

  try {
    final cachedFiles =
        (ref.read(userFilesProvider) as AsyncValue<List<FileInfo>>).asData?.value;
    if (cachedFiles != null) {
      for (final FileInfo file in cachedFiles) {
        if (!ids.contains(file.id)) continue;
        final contentType = file.mimeType.trim();
        final name = file.displayName.trim();
        final cached = _AttachmentFacts(
          contentType: contentType.isEmpty ? null : contentType,
          name: name.isEmpty ? null : name,
          size: file.size > 0 ? file.size : null,
        );
        facts[file.id] = facts[file.id]?.fill(cached) ?? cached;
      }
    }
  } catch (_) {}

  return facts;
}

String _contentTypeFromFileInfo(Map<dynamic, dynamic> fileInfo) {
  final meta = fileInfo['meta'] ?? fileInfo['metadata'];
  Object? contentType;
  if (meta is Map) {
    contentType = meta['content_type'] ?? meta['mimeType'] ?? meta['mime_type'];
  }
  contentType ??=
      fileInfo['content_type'] ?? fileInfo['mimeType'] ?? fileInfo['mime_type'];
  return contentType?.toString().trim() ?? '';
}

/// What Open WebUI's record of a file (`GET /api/v1/files/{id}`) says of it:
/// the original name under `meta.name` (`filename` on older servers), and
/// its type and size.
_AttachmentFacts _attachmentFactsFromFileInfo(Map<dynamic, dynamic> fileInfo) {
  final meta = fileInfo['meta'] ?? fileInfo['metadata'];
  final contentType = _contentTypeFromFileInfo(fileInfo);
  final name =
      ((meta is Map ? meta['name'] : null) ??
              fileInfo['filename'] ??
              fileInfo['name'])
          ?.toString()
          .trim();
  final size = (meta is Map ? meta['size'] : null) ?? fileInfo['size'];
  return _AttachmentFacts(
    contentType: contentType.isEmpty ? null : contentType,
    name: (name?.isEmpty ?? true) ? null : name,
    size: size is num && size > 0 ? size.toInt() : null,
  );
}

List<Map<String, dynamic>> _durableFilesFor(
  List<String> attachments, {
  _AttachmentFactsMap facts = const {},
}) {
  return [
    for (final id in attachments)
      if (id.startsWith('data:image/'))
        <String, dynamic>{'type': 'image', 'url': id, 'name': ?facts[id]?.name}
      else
        _durableFileFor(id, facts[id] ?? const _AttachmentFacts()),
  ];
}

Map<String, dynamic> _durableFileFor(String id, _AttachmentFacts facts) {
  final normalizedContentType = facts.contentType?.trim() ?? '';
  final file = <String, dynamic>{
    'type': normalizedContentType.startsWith('image/') ? 'image' : 'file',
    'id': id,
    'url': id,
    'name': ?facts.name,
    'size': ?facts.size,
  };
  if (normalizedContentType.isNotEmpty) {
    file['content_type'] = normalizedContentType;
  }
  return file;
}

@visibleForTesting
List<Map<String, dynamic>> buildDurableFilesForTest(
  List<String> attachments, {
  Map<String, String> contentTypes = const {},
  Map<String, String> names = const {},
  Map<String, int> sizes = const {},
}) {
  return _durableFilesFor(
    attachments,
    facts: {
      for (final id in {...contentTypes.keys, ...names.keys, ...sizes.keys})
        id: _AttachmentFacts(
          contentType: contentTypes[id],
          name: names[id],
          size: sizes[id],
        ),
    },
  );
}

/// [_resolveDurableFilesFor] over the composer's state in [ref] and the
/// files API of [sourceApi].
@visibleForTesting
Future<List<Map<String, dynamic>>> resolveDurableFilesForTest(
  dynamic ref,
  List<String> attachments, {
  required Object? sourceApi,
}) => _resolveDurableFilesFor(ref, attachments, sourceApi: sourceApi);

String _titleFromText(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return 'New Chat';
  return trimmed.length <= 50 ? trimmed : trimmed.substring(0, 50);
}

/// What names a chat begun with [turn]: its words, or its files' names when
/// it was sent without any.
String _titleSourceOf(ChatMessage? turn) {
  if (turn == null) return '';
  if (turn.content.trim().isNotEmpty) return turn.content;
  return [
    for (final file in turn.files ?? const <Map<String, dynamic>>[])
      if (file['name'] case final String name when name.trim().isNotEmpty)
        name.trim(),
  ].join(', ');
}

// Send message function for widgets
Future<void> sendMessage(
  dynamic ref,
  String message,
  List<String>? attachments, [
  List<String>? toolIds,
  bool isVoiceMode = false,
]) async {
  await _sendMessageInternal(ref, message, attachments, toolIds, isVoiceMode);
}

Future<void> sendMessageWithContainer(
  ProviderContainer container,
  String message,
  List<String>? attachments, [
  List<String>? toolIds,
  bool isVoiceMode = false,
]) async {
  await _sendMessageInternal(
    container,
    message,
    attachments,
    toolIds,
    isVoiceMode,
  );
}

// Internal send message implementation
/// Bridges the chat send pipeline to the direct Hermes runs transport, wiring
/// the chat notifier callbacks and resolving multi-turn / memory continuity.
/// Derives a short session title from the first user message.
///
/// A turn sent without words is named by its files, read from the last user
/// message of [messages].
String _deriveHermesSessionTitle(String input, Iterable<ChatMessage> messages) {
  final source = input.trim().isNotEmpty
      ? input
      : _titleSourceOf(
          messages.where((message) => message.role == 'user').lastOrNull,
        );
  final trimmed = source.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (trimmed.isEmpty) return 'New Hermes chat';
  return trimmed.length <= 60 ? trimmed : '${trimmed.substring(0, 60)}…';
}

/// Refuses a send in [chat] whose context its backend does not take
/// ([chatSendTakesContext]), before anything of it is stored or sent: the
/// context and the draft stay. [context] is what the send carries (a queued
/// batch's own); null is the composer's. A caller that leaves its page to
/// send (a folder's new chat) asks before it goes.
void refuseContextNotTaken(
  dynamic ref, {
  required Conversation? chat,
  List<ChatContextAttachment>? context,
}) {
  final List<ChatContextAttachment> carried =
      context ?? ref.read(contextAttachmentsProvider);
  if (carried.isEmpty) return;
  if (!chatSendTakesContext(chatSendRouteFactsFor(ref, chat: chat))) {
    throw const ChatContextNotTakenException();
  }
}

/// Refuses a send whose files were held for [filesModelId] while another
/// model is selected, before anything of them is read, stored or sent.
void _refuseFilesHeldForAnotherModel(dynamic ref, String? filesModelId) {
  if (filesModelId == null) return;
  final model = ref.read(selectedModelProvider) as Model?;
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
}) {
  final model = ref.read(selectedModelProvider) as Model?;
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
