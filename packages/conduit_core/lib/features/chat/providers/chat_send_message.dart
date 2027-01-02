part of 'chat_providers.dart';

Future<void> _sendMessageInternal(
  dynamic ref,
  String message,
  List<String>? attachments, [
  List<String>? toolIds,
  bool isVoiceMode = false,
  String? pendingFolderIdOverride,
  void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,
  ChatSendVoiceContext? voice,
  void Function()? onTurnStarted,
  List<FileUploadState>? attachmentStates,
  bool backendPrepared = false,
  String? filesHermesConnection,
  void Function(List<ChatContextAttachment> taken)? onContextTaken,
  String? filesModelId,
  List<ChatContextAttachment>? ownContext,
  PreparedHermesTurn? preparedTurn,
  ChatSendOwner? askedBy,

  /// This message as the caller has shown it: it goes on under the same ids.
  ChatSendPlaceholderHandle? shown,
  EarlierMessagesYes? agreed,
  TurnOnItsWay? ahead,
]) async {
  final asked = askedBy ?? captureChatSendOwner(ref);
  // Everything below is captured from the chat on show: it must still be the
  // one this was asked for in.
  _requireChatStillOpen(ref, asked.chat);
  _refuseFilesHeldForAnotherModel(
    filesModelId,
    turnModelNow(ref, agreed, asked.model),
  );
  // Before anything below is captured: switching connections replaces the
  // Hermes runtime and the selected model. Thrown refusals keep the
  // composer's text, as for any send that did not go.
  if (!backendPrepared &&
      _hermesConnectionSwitchOffered(
        ref,
        ref.read(activeConversationProvider),
      )) {
    final owner = captureChatMutationOwner(
      ref,
      ref.read(activeConversationProvider),
    );
    final preparing = prepareChatTurnBackend(
      ref,
      temporary: asked.temporary,
      question: asked.question,
      model: asked.model,
    );
    if (preparing != null) {
      await preparing;
      _requireChatStillOpen(ref, owner);
    }
    _refuseFilesHeldForAnotherModel(filesModelId, asked.model.now(ref));
  }
  final libreChatActive = ref.read(activeConversationProvider) as Conversation?;
  final owner = captureChatMutationOwner(ref, libreChatActive);
  final turnModel = agreed != null
      ? turnModelNow(ref, agreed)
      : asked.model.find(ref, askedAs: owner);
  final libreChatSelected = turnModel is Future<Model?>
      ? await turnModel
      : turnModel;
  if (turnModel is Future) _requireChatStillOpen(ref, owner);
  if (libreChatSelected != null && isLibreChatModel(libreChatSelected)) {
    // An existing chat still opening is not a new chat yet: sending now
    // would start one on the server, as below for the other backends.
    if (libreChatActive == null &&
        ref.read(isLoadingConversationProvider) == true) {
      throw StateError('Conversation is still loading');
    }
    refuseContextNotTaken(
      ref,
      chat: libreChatActive,
      context: ownContext,
      model: libreChatSelected,
    );
    return _sendLibreChatMessage(
      ref,
      message,
      attachments,
      model: libreChatSelected,
      toolIds: toolIds,
      voice: voice,
      onAssistantPlaceholderCreated: onAssistantPlaceholderCreated,
      temporary: asked.temporary,
      states: attachmentStates ?? ref.read(attachedFilesProvider),
      ahead: ahead,
    );
  }
  if (isLibreChatConversation(libreChatActive)) {
    throw const ChatBackendNotReadyException(
      ChatBackendNotReady.modelCannotAnswer,
    );
  }
  final conversationAtSendStart =
      ref.read(activeConversationProvider) as Conversation?;
  // The files' states the Hermes check reads are the ones the send takes.
  final sentStates =
      attachmentStates ??
      ref.read(attachedFilesProvider) as List<FileUploadState>;
  _refuseHermesFilesOutsideHermesChats(
    ref,
    chat: conversationAtSendStart,
    attachments: attachments,
    states: sentStates,
    model: libreChatSelected,
  );
  final sendMutationOwner = captureChatMutationOwner(
    ref,
    conversationAtSendStart,
  );
  // Settings chosen before this chat existed seed it; an existing chat reads
  // its own stored params further down, under its captured owner.
  final draftChatParamsAtSendStart = conversationAtSendStart == null
      ? Map<String, dynamic>.of(
          ref.read(pendingOpenWebUiChatSettingsProvider)
              as Map<String, dynamic>,
        )
      : const <String, dynamic>{};
  final startsTemporary = conversationAtSendStart == null && asked.temporary;
  final newChatFolderId = pendingFolderIdOverride ?? asked.folderId;
  final reviewerMode = ref.read(reviewerModeProvider);
  final api = ref.read(apiServiceProvider);
  final Object? directSourceApi = sendMutationOwner.usesOpenWebUiContext
      ? sendMutationOwner.openWebUiApi
      : api;
  final directSourceAuthSnapshot = directSourceApi is ApiService
      ? directSourceApi.captureAuthSnapshot()
      : null;
  final Object? directSourceAuthSessionEpoch = directSourceApi == null
      ? null
      : _readOpenWebUiAuthSessionEpoch(ref);
  final selectedModelCandidate = libreChatSelected;
  final choices = agreed?._takenChoices;
  final reasoningEffortAtSendStart = choices != null
      ? choices.reasoningEffort
      : _reasoningEffortOf(ref, selectedModelCandidate);
  final webSearchAtSendStart =
      choices?.webSearch ??
      ref.read(webSearchEnabledProvider) &&
          webSearchAvailableFor(ref.read, selectedModelCandidate);
  final imageGenerationAtSendStart =
      choices?.imageGeneration ??
      ref.read(imageGenerationEnabledProvider) &&
          imageGenerationAvailableFor(ref.read, selectedModelCandidate);
  // Admitted with the account and model this send started under. The request
  // below drops it if a terminal turns out to be part of the same request.
  final codeInterpreterAtSendStart =
      choices?.codeInterpreter ??
      _admitCodeInterpreter(ref, selectedModelCandidate);
  final localMcpToolIdsAtSendStart = (toolIds ?? const <String>[])
      .where((id) => id.startsWith(kDirectMcpToolIdPrefix))
      .toList(growable: false);
  final usesHermes =
      selectedModelCandidate != null && isHermesModel(selectedModelCandidate);
  final HermesConfigController? hermesConfigController = usesHermes
      ? ref.read(hermesConfigProvider.notifier)
      : null;
  final int? hermesConfigAdmission = hermesConfigController
      ?.captureSessionActionAdmission();
  if (usesHermes && hermesConfigAdmission == null) return;
  final HermesBackendService? hermesServiceGeneration = usesHermes
      ? ref.read(hermesApiServiceProvider)
      : null;
  // Files held for one Hermes connection go to it alone. Every later wait
  // ends the send if the connection changes from this one.
  if (filesHermesConnection != null &&
      (hermesServiceGeneration == null ||
          hermesConnectionIdentity(hermesServiceGeneration.config) !=
              filesHermesConnection)) {
    throw _hermesFilesOfAnotherConnection;
  }
  final resolvedDirectRoute = await _resolveDirectRoute(
    ref,
    selectedModelCandidate,
  );
  final directRoute =
      resolvedDirectRoute?.binding.source == DirectModelSource.device
      ? resolvedDirectRoute
      : null;
  final openWebUiDirectRoute =
      resolvedDirectRoute?.binding.source == DirectModelSource.openWebUi
      ? resolvedDirectRoute
      : null;
  if (!chatMutationTokenStillActive(ref, sendMutationOwner)) {
    throw ChatSendNotSent(
      'The conversation changed while preparing the message.',
    );
  }
  if (resolvedDirectRoute != null &&
      choices == null &&
      !_directRouteIsCurrent(ref, resolvedDirectRoute)) {
    throw StateError(
      'The selected direct connection changed while preparing the message.',
    );
  }
  if (usesHermes &&
      (!hermesConfigController!.sessionActionAdmissionIsCurrent(
            hermesConfigAdmission!,
          ) ||
          !identical(
            ref.read(hermesApiServiceProvider),
            hermesServiceGeneration,
          ))) {
    return;
  }

  // App-owned transports do not require an OpenWebUI API. A reserved direct
  // identity without a current trusted registry binding remains blocked.
  if (isSendBlocked(
    reviewerMode: reviewerMode,
    api: api,
    selectedModel: selectedModelCandidate,
    hasTrustedDirectBinding: resolvedDirectRoute != null,
  )) {
    throw Exception('No API service or model selected');
  }
  if (!reviewerMode && openWebUiDirectRoute != null && api == null) {
    throw Exception('Open WebUI direct connections require a server session.');
  }
  final Model selectedModel = selectedModelCandidate!;
  final serverModelId = openWebUiDirectRoute == null
      ? selectedModel.id
      : _openWebUiDirectWireModelId(openWebUiDirectRoute);

  final isLoadingConversation = ref.read(isLoadingConversationProvider);
  final currentConversation = ref.read(activeConversationProvider);
  final directSendConversationId = currentConversation == null
      ? null
      : _directRunOwnerScopeForConversation(ref, currentConversation);
  final directAttachmentFacts = _durableAttachmentFactsFromState(
    ref,
    attachments ?? const <String>[],
    states: sentStates,
  );
  final directAttachmentNames = <String>[
    for (final attachment in attachments ?? const <String>[])
      ?directAttachmentFacts[attachment]?.name,
  ];
  Stream<RemapEvent>? directRemapEvents;
  SyncEngine? directOpenWebUiSyncEngine;
  if (sendMutationOwner.usesOpenWebUiContext) {
    try {
      final engine = ref.read(syncEngineProvider.notifier);
      directOpenWebUiSyncEngine = engine;
      directRemapEvents = engine.remapEvents;
    } catch (_) {}
  }
  // Guard against a race where the user opens an existing chat and sends
  // before its history loads, which would otherwise create a new chat.
  if (isLoadingConversation && currentConversation == null) {
    throw StateError('Conversation is still loading');
  }
  if (!isModelCompatibleWithConversation(
    conversation: currentConversation,
    hasTrustedDirectBinding: directRoute != null,
  )) {
    throw const ChatBackendNotReadyException(
      ChatBackendNotReady.directChatOtherModel,
    );
  }
  requireEarlierMessagesSent(ref, agreed, selectedModelCandidate);

  if (!usesHermes && directRoute == null) {
    _refuseDeviceDocuments(attachments, sentStates);
  }
  final contextAttachments = ownContext ?? ref.read(contextAttachmentsProvider);
  if (ownContext == null) onContextTaken?.call(contextAttachments);
  // They leave the box of the chat they were in, whichever is open by then. A
  // caller's own are in none.
  void removeSentContextAttachments() {
    if (contextAttachments.isEmpty) return;
    ref
        .read(contextAttachmentsProvider.notifier)
        .removeTaken(contextAttachments);
  }

  if (directRoute != null && contextAttachments.isNotEmpty) {
    throw const ChatContextNotTakenException();
  }
  // Nothing refuses it any more, and nothing of it is written yet: the same
  // send goes on in the chat that took this one's place.
  if (takeAgreedEarlierMessages(ref, agreed, asked.model)) {
    return _sendMessageInternal(
      ref,
      message,
      attachments,
      toolIds,
      isVoiceMode,
      pendingFolderIdOverride,
      onAssistantPlaceholderCreated,
      voice,
      onTurnStarted,
      attachmentStates,
      backendPrepared,
      filesHermesConnection,
      null,
      filesModelId,
      // Read, and asked about, above: not read again.
      contextAttachments,
      preparedTurn,
      captureChatSendOwner(ref, model: asked.model),
      shown,
      agreed,
      ahead,
    );
  }
  final contextFiles = _contextAttachmentsToFiles(contextAttachments);
  // Files read ahead of the send are not read again; its context was not
  // this send's to take then, so it is checked here.
  final reusesPreparedTurn = usesHermes && preparedTurn != null;
  if (reusesPreparedTurn) {
    if (!identical(preparedTurn.service, hermesServiceGeneration)) {
      throw _hermesFilesOfAnotherConnection;
    }
    ensureHermesSendSupportsAttachments(
      selectedModel: selectedModel,
      attachments: attachments,
      contextAttachments: contextAttachments,
    );
  }
  final PreparedHermesTurn? preparedHermesTurn = reusesPreparedTurn
      ? preparedTurn
      : usesHermes
      ? await _prepareHermesTurn(
          ref,
          selectedModel: selectedModel,
          text: message,
          attachmentIds: attachments,
          attachmentStates: sentStates,
          contextAttachments: contextAttachments,
        )
      : null;
  final _PreparedDirectDocuments? preparedDirectDocuments = directRoute != null
      ? await _prepareDirectDocuments(
          ref,
          attachmentIds: attachments,
          attachmentStates: sentStates,
          supportsOpenRouterPdfInputs:
              directRoute.profile.supportsOpenRouterPdfInputs,
        )
      : null;
  if (!chatMutationTokenStillActive(ref, sendMutationOwner)) {
    throw ChatSendNotSent(
      'The conversation changed while preparing the message.',
    );
  }
  if (resolvedDirectRoute != null &&
      choices == null &&
      !_directRouteIsCurrent(ref, resolvedDirectRoute)) {
    throw StateError(
      'The selected direct connection changed while preparing the message.',
    );
  }
  if (usesHermes &&
      (!hermesConfigController!.sessionActionAdmissionIsCurrent(
            hermesConfigAdmission!,
          ) ||
          !identical(
            ref.read(hermesApiServiceProvider),
            hermesServiceGeneration,
          ))) {
    return;
  }

  // All attachments are now server file IDs (images uploaded like OpenWebUI)
  // Legacy base64 support kept for backwards compatibility
  final legacyBase64Images = <Map<String, dynamic>>[];
  final serverFileIds = <String>[];

  if (attachments != null && preparedHermesTurn == null) {
    final trayNames = <String, String>{
      for (final file in sentStates) ?file.fileId: file.fileName,
    };
    for (final attachment in attachments) {
      if (attachment.startsWith('data:image/')) {
        // Legacy base64 format - keep for backwards compatibility
        legacyBase64Images.add({
          'type': 'image',
          'url': attachment,
          'name': ?trayNames[attachment],
        });
      } else if (!(preparedDirectDocuments?.attachmentIds.contains(
            attachment,
          ) ??
          false)) {
        // Server file ID (both images and documents)
        serverFileIds.add(attachment);
      }
    }
  }

  // Build initial user files with legacy base64 and context (server files added later)
  final List<Map<String, dynamic>>? initialUserFiles =
      preparedHermesTurn != null
      ? (preparedHermesTurn.files.isEmpty ? null : preparedHermesTurn.files)
      : (legacyBase64Images.isNotEmpty ||
            contextFiles.isNotEmpty ||
            (preparedDirectDocuments?.files.isNotEmpty ?? false))
      ? [
          ...legacyBase64Images,
          ...contextFiles,
          ...?preparedDirectDocuments?.files,
        ]
      : null;

  final existingMessages = ref.read(chatMessagesProvider);
  final openWebUiParentId = _resolveOpenWebUiParentIdForNewUserMessage(
    existingMessages,
  );

  // Create OpenWebUI-shaped user/assistant messages. Files will be updated
  // after fetching server info.
  final userMessageId =
      shown?.userMessageId ?? ahead?.userMessageId ?? const Uuid().v4();
  final String assistantMessageId =
      shown?.assistantMessageId ??
      ahead?.assistantMessageId ??
      const Uuid().v4();
  var userMessage = _withUserVoice(
    ChatMessage(
      id: userMessageId,
      role: 'user',
      content: message,
      timestamp: DateTime.now(),
      model: selectedModel.id,
      attachmentIds: attachments,
      files: initialUserFiles,
      metadata: {
        'parentId': openWebUiParentId,
        'childrenIds': <String>[assistantMessageId],
        'models': <String>[selectedModel.id],
      },
    ),
    voice,
  );

  final directImageModel = directRoute == null || voice?.reply != null
      ? null
      : _imageModelFor(
          ref,
          directRoute,
          userMessage,
          enableImageGeneration: imageGenerationAtSendStart,
        );
  if (directRoute != null && voice?.reply == null) {
    _refusePicturesNotRead(directRoute.model, attachments, sentStates);
  }

  // Add assistant placeholder immediately to show typing indicator right away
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
      if (isHermesModel(selectedModel)) 'transport': kHermesTransport,
      if (directRoute != null) 'transport': kDirectTransport,
      if (selectedModel.name.trim().isNotEmpty)
        'modelName': selectedModel.name.trim(),
      ...tetherAnswerRecord(selectedModel),
    },
  );
  final voiceReply = voice?.reply;
  final assistantPlaceholder = voiceReply == null
      ? placeholder
      : _voiceReplyMessage(placeholder, voiceReply);
  final messagesNotifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  if ((directRoute != null || isHermesModel(selectedModel)) &&
      openWebUiParentId != null) {
    messagesNotifier.updateMessageById(openWebUiParentId, (parent) {
      final childrenIds = message_tree
          .chatMessageChildrenIds(parent)
          .toList(growable: true);
      if (childrenIds.contains(userMessageId)) return parent;
      childrenIds.add(userMessageId);
      return parent.copyWith(
        metadata: <String, dynamic>{
          ...?parent.metadata,
          'childrenIds': childrenIds,
        },
      );
    });
  }
  messagesNotifier
    ..answersAskedHere.add(placeholder)
    ..addMessages([userMessage, assistantPlaceholder]);
  if (!reviewerMode && !usesHermes && directRoute == null) {
    _markThroughAccount(ref, openWebUiDirectRoute, turn: assistantMessageId);
  }
  final optimisticTurnMessages = List<ChatMessage>.from(
    ref.read(chatMessagesProvider) as List<ChatMessage>,
    growable: false,
  );
  final sendHandle =
      shown ??
      ChatSendPlaceholderHandle._(
        userMessageId: userMessageId,
        assistantMessageId: assistantMessageId,
        mutationOwner: sendMutationOwner,
      );
  onAssistantPlaceholderCreated?.call(sendHandle);
  final toldMark = directRoute == null
      ? null
      : _ToldMark(ref, directRoute, isFirst: existingMessages.isEmpty);
  if (voiceReply != null) {
    // The voice already answered: the turn is stored as it was said, and no
    // model runs. Chats this path holds only in memory keep it there.
    if (directRoute != null) {
      _DirectConversationOwner? owner;
      try {
        owner = await _persistDirectTurnStart(
          ref,
          route: directRoute,
          expectedConversation: currentConversation,
          expectedConversationId: directSendConversationId,
          draft: sendMutationOwner.draft,
          userMessage: userMessage,
          assistantMessage: assistantPlaceholder,
          allMessages: optimisticTurnMessages,
          bindOwner: (resolvedOwner) {
            // Kept here: the helper's post-commit auth fence may throw
            // instead of returning the owner, whose lease must still go.
            owner = resolvedOwner;
            sendHandle.accepted = true;
            return true;
          },
          beforeStoring: sendHandle._beginStoring,
          sourceApi: directSourceApi,
          sourceAuthSnapshot: directSourceAuthSnapshot,
          sourceAuthSessionEpoch: directSourceAuthSessionEpoch,
          remapEvents: directRemapEvents,
          openWebUiAuthSessionEpoch:
              sendMutationOwner.openWebUiAuthSessionEpoch,
          openWebUiSyncEngine: directOpenWebUiSyncEngine,
          pendingFolderId: newChatFolderId,
          startsTemporary: startsTemporary,
          told: toldMark!,
          attachmentNames: directAttachmentNames,
        );
        toldMark.left();
      } finally {
        await owner?.releaseDatabaseLease();
      }
    }
    return;
  }
  final DirectRunRegistry? directRegistry = directRoute == null
      ? null
      : ref.read(directRunRegistryProvider);
  if (directRoute != null && !_directRouteIsCurrent(ref, directRoute)) {
    // No durable owner or run reservation exists yet. Roll back the complete
    // optimistic turn (including its parent edge) instead of leaving an empty,
    // apparently completed assistant behind.
    _takeBackShownTurn(
      messagesNotifier,
      parentId: openWebUiParentId,
      userMessageId: userMessageId,
      assistantMessageId: assistantMessageId,
    );
    throw StateError(
      'The selected direct connection changed while preparing the message.',
    );
  }
  final noteOnDevice =
      directRoute == null && !usesHermes ||
          !isKeptInOpenWebUi(currentConversation) ||
          _isAnotherPersonsChat(ref, currentConversation)
      ? null
      : answererToNote(ref, [selectedModel]);
  final notesDatabase = noteOnDevice == null
      ? null
      : ref.read(appDatabaseProvider) as AppDatabase?;
  final directStopIndex = directRoute == null
      ? null
      : ref.read(_directRunStopIndexProvider);
  var directIndexedRunKey = directRoute == null
      ? null
      : _directRunKeyForOwner(
          directSendConversationId ??
              _pendingDirectRunOwner(assistantMessageId),
          assistantMessageId,
        );
  final DirectRunReservation? directReservation = directRegistry?.reserve(
    directIndexedRunKey!,
    directRoute!.binding.profileId,
  );
  if (directIndexedRunKey != null) {
    directStopIndex!.track(directIndexedRunKey);
  }
  final directPreflightCancelToken = directRoute == null ? null : CancelToken();

  // Hermes agent: route to Conduit's Hermes transport instead of the OpenWebUI
  // chat-completions pipeline. Native Hermes chats use server-side session
  // memory; Hermes segments in stored OpenWebUI chats also persist their local
  // message tree and sync it through the ordinary OpenWebUI chat outbox.
  if (usesHermes) {
    _markHermesAskedNext(ref, currentConversation);
    final hermesOwner = _HermesConversationOwner.fromMutationOwner(
      currentConversation,
      sendMutationOwner,
    );
    final hermesRegistry = ref.read(hermesRunRegistryProvider);
    var pendingRunKey = hermesOwner.runKey(assistantMessageId);
    var pendingRunHandedOff = false;
    final pendingCancelToken = hermesRegistry.registerPending(
      pendingRunKey,
      onCancelled: () {
        if (pendingRunHandedOff || !hermesOwner.isActive(ref)) return;
        messagesNotifier.finishStreamingMessage(
          assistantMessageId,
          ownerConversationId: hermesOwner.notifierConversationId,
          requireConversationOwner: true,
        );
      },
    );
    final configController = hermesConfigController!;
    final configAdmission = hermesConfigAdmission!;
    final serviceGeneration = hermesServiceGeneration;
    _HermesCommittedTurnStart? committedTurnStart;
    DatabaseLifetimeLease? hermesDatabaseLease;
    Future<void>? committedTurnSettlement;
    var databaseLeaseHandedOff = false;

    Future<void> cancelPendingRun() async {
      final cancellation = hermesRegistry.cancelOwned(
        pendingRunKey,
        cancelToken: pendingCancelToken,
      );
      if (cancellation != null) await cancellation.catchError((_) {});
    }

    bool pendingRunIsCurrent() =>
        !pendingCancelToken.isCancelled &&
        hermesRegistry.owns(pendingRunKey, cancelToken: pendingCancelToken) &&
        configController.sessionActionAdmissionIsCurrent(configAdmission) &&
        identical(ref.read(hermesApiServiceProvider), serviceGeneration);

    Future<void> settleCommittedTurnStart() {
      final committed = committedTurnStart;
      if (committed == null) return Future<void>.value();
      return committedTurnSettlement ??= (() {
        final visible = (ref.read(chatMessagesProvider) as List<ChatMessage>)
            .where((entry) => entry.id == assistantMessageId)
            .firstOrNull;
        return committed.settle(
          (visible ?? assistantPlaceholder).copyWith(isStreaming: false),
        );
      })();
    }

    Future<void> cancelPendingRunAndSettleCommittedTurn() async {
      await cancelPendingRun();
      await settleCommittedTurnStart();
    }

    try {
      if (!pendingRunIsCurrent()) {
        await cancelPendingRun();
        return;
      }
      if (hermesOwner.usesOpenWebUiBackend &&
          currentConversation != null &&
          !isUnstoredChat(currentConversation)) {
        committedTurnStart = await _persistHermesOpenWebUiTurnStart(
          ref,
          owner: hermesOwner,
          userMessage: userMessage,
          assistantMessage: assistantPlaceholder,
          allMessages: optimisticTurnMessages,
          sendHandle: sendHandle,
        );
        hermesDatabaseLease = committedTurnStart?.databaseLease;
        noteOnDevice?.call(currentConversation, notesDatabase);
        if (!pendingRunIsCurrent()) {
          await cancelPendingRunAndSettleCommittedTurn();
          return;
        }
      }
      final reboundRunKey = hermesOwner.runKey(assistantMessageId);
      if (reboundRunKey != pendingRunKey) {
        final rebound = hermesRegistry.rebindIfVacant(
          pendingRunKey,
          reboundRunKey,
          cancelToken: pendingCancelToken,
        );
        if (!rebound) {
          await cancelPendingRunAndSettleCommittedTurn();
          return;
        }
        pendingRunKey = reboundRunKey;
      }
      if (!pendingRunIsCurrent()) {
        await cancelPendingRunAndSettleCommittedTurn();
        return;
      }
      final nativeHermesOwner = isNativeHermesConversation(currentConversation);
      final mixedSessionProvenance = hermesOwner.usesOpenWebUiBackend
          ? _captureHermesMixedSessionProvenance(
              ref,
              owner: hermesOwner,
              databaseManager:
                  ref.read(databaseManagerProvider) as DatabaseManager,
            )
          : null;
      final continuesResponses =
          _lastHermesMetadataId(
                existingMessages,
                'hermesResponseId',
                allowNativeHermesMetadata: nativeHermesOwner,
                mixedProvenance: mixedSessionProvenance,
              ) !=
              null ||
          existingMessages.any(
            (item) =>
                item.metadata?['hermesTransportMode'] == kHermesResponsesMode &&
                (nativeHermesOwner ||
                    (mixedSessionProvenance != null &&
                        _mixedHermesMessageHasLocalProvenance(
                          item,
                          mixedSessionProvenance,
                        ))),
          );
      final useResponses =
          (attachments?.isNotEmpty ?? false) || continuesResponses;
      final inputImagesSupported = useResponses
          ? await _hermesInputImagesSupported(ref)
          : false;
      if (!pendingRunIsCurrent()) {
        await cancelPendingRunAndSettleCommittedTurn();
        return;
      }
      pendingRunHandedOff = true;
      databaseLeaseHandedOff = true;
      // The turn is in the chat and goes to its run, which this send waits
      // out to the end, approvals and questions included. Its words leave
      // the composer once it passed its preflight: a new session that could
      // not be made leaves them there.
      await _dispatchHermesRunFromChat(
        ref,
        assistantMessageId: assistantMessageId,
        assistantSeed: assistantPlaceholder,
        input: message,
        existingMessages: existingMessages,
        question: asked.question,
        turnMessages: optimisticTurnMessages,
        responseInput: useResponses ? preparedHermesTurn!.input : null,
        localDocumentPromptText: useResponses
            ? preparedHermesTurn!.localDocumentPromptText
            : null,
        localDocumentEnvelopes: useResponses
            ? preparedHermesTurn!.localDocumentEnvelopes
            : const <String>[],
        responseHistory: useResponses
            ? _hermesVisibleHistory(
                existingMessages,
                inputImagesSupported: inputImagesSupported,
              )
            : null,
        sendHandle: sendHandle,
        capturedOwner: hermesOwner,
        databaseLease: hermesDatabaseLease,
        preRegisteredCancelToken: pendingCancelToken,
        reasoningEffort: reasoningEffortAtSendStart,
        model: selectedModelCandidate,
        voiceContext: voice?.spokenContext,
        voiceCall: isVoiceMode || voice != null,
        onRunStarting: sendHandle._runStarting(onTurnStarted),
      );
    } catch (error) {
      final visible = hermesOwner.isActive(ref)
          ? (ref.read(chatMessagesProvider) as List<ChatMessage>)
                .where((entry) => entry.id == assistantMessageId)
                .firstOrNull
          : null;
      final failed = hermesFailedMessage(
        (visible ?? assistantPlaceholder).copyWith(isStreaming: false),
        chatMessageErrorFor(error, _hermesSource(ref)),
        surface: hermesSignedOut(error) ? hermesApiErrorSurface(error) : null,
      );
      if (hermesOwner.isActive(ref)) {
        messagesNotifier.updateMessageById(assistantMessageId, (_) => failed);
      }
      if (!pendingRunHandedOff && committedTurnStart != null) {
        committedTurnSettlement ??= committedTurnStart.settle(
          failed.copyWith(isStreaming: false),
        );
        await committedTurnSettlement;
      }
      rethrow;
    } finally {
      if (!pendingRunHandedOff) {
        hermesRegistry.complete(pendingRunKey, cancelToken: pendingCancelToken);
      }
      if (!databaseLeaseHandedOff) {
        await hermesDatabaseLease?.release();
      }
    }
    try {
      removeSentContextAttachments();
    } catch (_) {}
    return;
  }

  if (directRoute != null) {
    final registry = directRegistry!;
    final reservation = directReservation!;
    final preflightCancelToken = directPreflightCancelToken!;
    final told = toldMark!;
    var saidStarted = false;
    void sayStarted() {
      if (saidStarted) return;
      saidStarted = true;
      onTurnStarted?.call();
    }

    _DirectConversationOwner? owner;
    try {
      // Commit the optimistic turn before attachment/network preflight. Once
      // this returns, navigation may hide the turn but cannot silently discard
      // it: the captured conversation and database remain its durable owner.
      owner = await _persistDirectTurnStart(
        ref,
        route: directRoute,
        expectedConversation: currentConversation,
        expectedConversationId: directSendConversationId,
        draft: sendMutationOwner.draft,
        userMessage: userMessage,
        assistantMessage: assistantPlaceholder,
        allMessages: optimisticTurnMessages,
        bindOwner: (resolvedOwner) {
          // Its rows are committed by now, or its chat holds them in memory.
          sendHandle.accepted = true;
          noteOnDevice?.call(currentConversation!, notesDatabase);
          resolvedOwner.onAnswerStored = sendHandle._noteAnswerStored;
          final nextKey = _directRunKeyForOwner(
            resolvedOwner.scopedConversationId,
            assistantMessageId,
          );
          final rebound = registry.rebindIfVacant(reservation, nextKey);
          if (rebound) {
            // Retain cleanup ownership synchronously. The helper performs a
            // post-commit auth fence after this callback and may throw instead
            // of returning the owner through the awaited assignment.
            owner = resolvedOwner;
            directStopIndex!.rebind(directIndexedRunKey!, nextKey);
            directIndexedRunKey = nextKey;
            sendHandle._bindOwnerScope(resolvedOwner.mutationOwnerScope);
          }
          return rebound;
        },
        beforeStoring: sendHandle._beginStoring,
        sourceApi: directSourceApi,
        sourceAuthSnapshot: directSourceAuthSnapshot,
        sourceAuthSessionEpoch: directSourceAuthSessionEpoch,
        remapEvents: directRemapEvents,
        openWebUiAuthSessionEpoch: sendMutationOwner.openWebUiAuthSessionEpoch,
        openWebUiSyncEngine: directOpenWebUiSyncEngine,
        pendingFolderId: newChatFolderId,
        startsTemporary: startsTemporary,
        told: told,
        attachmentNames: directAttachmentNames,
      );
      final runOwner = owner;
      if (runOwner == null) return;
      final ownerLocation = runOwner.location;
      if (ownerLocation != null) {
        registry.bindPersistenceIdentity(
          reservation,
          runOwner.persistenceOwnerId!,
          authSessionEpoch: runOwner.openWebUiAuthSessionEpoch,
        );
      }

      // A server file id is acceptable only when it resolves to an image. This
      // check prevents documents from being silently omitted by the normalized
      // direct request builder.
      for (final attachment in attachments ?? const <String>[]) {
        if (attachment.startsWith('data:image/') ||
            (preparedDirectDocuments?.attachmentIds.contains(attachment) ??
                false)) {
          continue;
        }
        final name = directShownFileName(
          directAttachmentFacts[attachment]?.name,
        );
        final resolved = await _awaitDirectPreflightOrCancellation(
          registry: registry,
          reservation: reservation,
          cancelToken: preflightCancelToken,
          operation: () => _resolveDirectImageFromOpenWebUi(
            directSourceApi,
            attachment,
            kDirectMaxDecodedImageBytes,
            sourceAuthSnapshot: directSourceAuthSnapshot,
            cancelToken: preflightCancelToken,
            requireSourceContext: () => _requireDirectOwnerSourceAuthSession(
              ref,
              runOwner,
              name: name,
            ),
            name: name,
          ),
        );
        if (resolved == null) {
          throw DirectFileRefusedException(
            FileRefusal(FileRefusalReason.fileUnreadable, name: name),
          );
        }
      }

      final durableFiles = await _awaitDirectPreflightOrCancellation(
        registry: registry,
        reservation: reservation,
        cancelToken: preflightCancelToken,
        operation: () => _resolveDurableFilesFor(
          ref,
          <String>[
            for (final attachment in attachments ?? const <String>[])
              if (!(preparedDirectDocuments?.attachmentIds.contains(
                    attachment,
                  ) ??
                  false))
                attachment,
          ],
          sourceApi: directSourceApi,
          sourceAuthSnapshot: directSourceAuthSnapshot,
          cancelToken: preflightCancelToken,
          capturedFacts: directAttachmentFacts,
          requireSourceContext: () =>
              _requireDirectOwnerSourceAuthSession(ref, runOwner),
        ),
      );
      if (durableFiles.isNotEmpty) {
        userMessage = userMessage.copyWith(
          files: <Map<String, dynamic>>[
            ...?preparedDirectDocuments?.files,
            ...durableFiles,
          ],
        );
        if (_isDirectConversationOwnerActive(ref, runOwner)) {
          final notifier =
              ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
          notifier.updateMessageById(userMessage.id, (_) => userMessage);
        }
        await _persistDirectUserMessageUpdate(
          ref,
          owner: runOwner,
          userMessage: userMessage,
          isCurrentGeneration: () => registry.isLatest(reservation),
        );
      }

      final requestMessages = withDirectConversationSystemPrompt(
        messages: <ChatMessage>[...existingMessages, userMessage],
        systemPrompt: currentConversation?.systemPrompt,
      );
      // The turn is in the chat and goes to its run, which this send waits
      // out to the end, tool approvals included. Signal turn start only after
      // dispatch preflight checks pass and the run is registered.
      await _dispatchDirectRunFromChat(
        ref,
        route: directRoute,
        assistantMessageId: assistantMessageId,
        assistantSeed: assistantPlaceholder,
        requestMessages: requestMessages,
        owner: runOwner,
        reservation: reservation,
        preflightCancelToken: preflightCancelToken,
        enableWebSearch: webSearchAtSendStart,
        enableImageGeneration: imageGenerationAtSendStart,
        imageGenerationModel: directImageModel,
        reasoningEffort: reasoningEffortAtSendStart,
        localMcpToolIds: localMcpToolIdsAtSendStart,
        told: told,
        ephemeralFilePartsByAttachmentId:
            preparedDirectDocuments?.ephemeralFilePartsByAttachmentId ??
            const <String, DirectFilePart>{},
        sendHandle: sendHandle,
        onRunStarting: sendHandle._runStarting(sayStarted),
      );
      removeSentContextAttachments();
      return;
    } catch (error) {
      if (error is _DirectOpenWebUiAuthSessionChanged) {
        registry.discardFinalizedOutput(reservation);
        final authChangedOwner = owner;
        if (authChangedOwner != null) {
          try {
            await _settleDirectAssistantAfterAuthSessionChange(
              ref,
              owner: authChangedOwner,
              assistantMessageId: assistantMessageId,
              isCurrentGeneration: () => registry.isLatest(reservation),
              partial: error.partial,
            );
          } catch (settlementError, stackTrace) {
            DebugLogger.error(
              'auth-change-placeholder-settlement-failed',
              scope: 'direct-connections/chat',
              error: settlementError,
              stackTrace: stackTrace,
              data: {'conversationId': authChangedOwner.conversationId},
            );
          }
        }
        return;
      }
      if (error is _DirectRunStoppedDuringPreflight) {
        if (!registry.isLatest(reservation)) return;
        final notifier =
            ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
        final stoppedOwner = owner;
        final ownerIsActive = stoppedOwner != null
            ? _isDirectConversationOwnerActive(ref, stoppedOwner)
            : _isDirectSendConversationOwnerActive(
                ref,
                directSendConversationId,
              );
        final stopped =
            (ownerIsActive
                ? (ref.read(chatMessagesProvider) as List<ChatMessage>)
                      .where((entry) => entry.id == assistantMessageId)
                      .firstOrNull
                : null) ??
            assistantPlaceholder;
        final stoppedSnapshot = stopped.copyWith(isStreaming: false);
        if (ownerIsActive) {
          notifier.updateMessageById(
            assistantMessageId,
            (_) => stoppedSnapshot,
          );
        }
        if (stoppedOwner != null) {
          await _persistCompletedDirectAssistant(
            ref,
            owner: stoppedOwner,
            assistant: stoppedSnapshot,
            isCurrentGeneration: () => registry.isLatest(reservation),
          );
          if (sendHandle.accepted) sayStarted();
          if (registry.isLatest(reservation) &&
              _isDirectConversationOwnerActive(ref, stoppedOwner)) {
            notifier.updateMessageById(
              assistantMessageId,
              (_) => stoppedSnapshot,
            );
          }
        }
        return;
      }
      DebugLogger.error(
        'send-failed',
        scope: 'direct-connections/chat',
        data: {'errorType': error.runtimeType.toString()},
      );
      if (registry.isOutputFinalized(reservation)) rethrow;
      if (!registry.isLatest(reservation)) return;
      final notifier =
          ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
      final unavailableOwner = error is _DirectConversationOwnerUnavailable
          ? error
          : null;
      final turnStartDatabaseUnavailable =
          error is _DirectTurnStartDatabaseUnavailable;
      final failedOwner = owner;
      final ownerIsActive = failedOwner != null
          ? _isDirectConversationOwnerActive(ref, failedOwner)
          : _isDirectSendConversationOwnerActive(ref, directSendConversationId);
      final failed =
          (ownerIsActive
              ? (ref.read(chatMessagesProvider) as List<ChatMessage>)
                    .where((entry) => entry.id == assistantMessageId)
                    .firstOrNull
              : null) ??
          assistantPlaceholder;
      final failedSnapshot = failed.copyWith(
        isStreaming: false,
        error: chatMessageErrorFor(
          error,
          AnswerSource.direct(directRoute.profile),
        ),
      );
      if (ownerIsActive) {
        if (unavailableOwner?.placeholderWasDurablyDeleted == true) {
          notifier.removeMessageById(assistantMessageId);
        } else if (turnStartDatabaseUnavailable) {
          // No direct rows committed, and the managed executor is already
          // closing. Settle only the optimistic UI; the database watch will
          // restore the last durable turn without issuing a generic echo write.
          notifier.completeStoppedDirectStreamingUi(assistantMessageId);
          notifier.updateMessageById(assistantMessageId, (_) => failedSnapshot);
        } else {
          notifier.failLastStreamingAssistant(
            error,
            assistantMessageId: assistantMessageId,
            persistTurn: sendHandle._storesFailure,
          );
          // Persist the same deterministic snapshot that is projected to the
          // UI. Completing streaming can wake the placeholder database watch,
          // so a post-cleanup reread is not an authoritative failure value.
          notifier.updateMessageById(assistantMessageId, (_) => failedSnapshot);
        }
      }
      if (failedOwner != null && unavailableOwner == null) {
        await _persistCompletedDirectAssistant(
          ref,
          owner: failedOwner,
          assistant: failedSnapshot,
          isCurrentGeneration: () => registry.isLatest(reservation),
        );
        if (registry.isLatest(reservation) &&
            _isDirectConversationOwnerActive(ref, failedOwner)) {
          notifier.updateMessageById(assistantMessageId, (_) => failedSnapshot);
        }
        await _announceDirectRunCompletion(
          ref,
          registry,
          reservation,
          owner: failedOwner,
          message: failedSnapshot,
        );
        // The chat has the message, with its Retry: a composer that kept the
        // words as well would send them twice.
        if (sendHandle.accepted) sayStarted();
      }
      rethrow;
    } finally {
      await owner?.releaseDatabaseLease();
      directStopIndex!.untrack(directIndexedRunKey!);
      registry.releaseReservation(reservation);
    }
  }

  // A Stop from here on stays with this send, which then asks for nothing. One that
  // admission passed on may have been stopped there.
  final sending = reviewerMode ? null : sendHandle._beginSending(api);

  // Now do async work in parallel: user settings + server file info
  String? userSystemPrompt;
  _TurnUserSettings? turnUserSettings;
  Map<String, dynamic>? userSettingsData;
  // Picked once: the settings are read for it.
  final selectedTerminalId = choices != null
      ? choices.terminalId
      : selectedTerminalIdForChat(ref.read);
  final serverFiles = <Map<String, dynamic>>[];

  if (!reviewerMode && api != null) {
    // Fetch user settings and server file info in parallel
    final turnTerminalId = terminalIdForModelRequest(
      selectedModel,
      selectedTerminalId: selectedTerminalId,
    );
    final folderSent = _untilFolderChangeSent(
      ref,
      chatId: conversationAtSendStart?.id,
      folderId: conversationAtSendStart == null
          ? newChatFolderId
          : conversationAtSendStart.folderId,
    );
    final read = agreed?._takenSettings;
    final settingsFuture = read != null
        ? Future.value(read)
        : _TurnUserSettings.read(
            ref,
            first: () => api.getUserSettings(),
            toolIds: toolIds ?? const <String>[],
            terminalId: turnTerminalId,
            refusesLater: true,
          );
    final fileInfoFutures = serverFileIds.map((fileId) async {
      try {
        final fileInfo = await api.getFileInfo(fileId);
        final fileName = fileInfo['filename'] ?? fileInfo['name'] ?? 'file';
        final fileSize = fileInfo['size'] ?? fileInfo['meta']?['size'];
        final contentType = openWebUiFileContentType(fileInfo);
        final collectionName =
            fileInfo['meta']?['collection_name'] ?? fileInfo['collection_name'];

        // Determine type: 'image' for image content types, 'file' for others
        final isImage = contentType.startsWith('image/');
        final filePayload = <String, dynamic>{
          'type': isImage ? 'image' : 'file',
          'id': fileId,
          'name': fileName,
          // OpenWebUI now stores just the file ID, not the full URL path
          // The frontend resolves it when displaying
          'url': fileId,
        };
        if (fileSize != null) {
          filePayload['size'] = fileSize;
        }
        if (collectionName != null) {
          filePayload['collection_name'] = collectionName;
        }
        if (contentType.isNotEmpty) {
          filePayload['content_type'] = contentType;
        }
        return filePayload;
      } catch (_) {
        return <String, dynamic>{
          'type': 'file',
          'id': fileId,
          'name': 'file',
          'url': fileId,
        };
      }
    });

    // Wait for all async work to complete in parallel
    final fileInfoResults = await Future.wait(fileInfoFutures);
    turnUserSettings = await settingsFuture;
    await folderSent;
    userSettingsData = turnUserSettings.values;

    if (userSettingsData != null) {
      userSystemPrompt = _extractSystemPromptFromSettings(userSettingsData);
    }
    serverFiles.addAll(fileInfoResults);

    // Update user message with server file info if needed
    if (serverFiles.isNotEmpty || legacyBase64Images.isNotEmpty) {
      final allFiles = [...legacyBase64Images, ...serverFiles, ...contextFiles];
      userMessage = userMessage.copyWith(files: allFiles);
      sendHandle._question = userMessage;
      ref
          .read(chatMessagesProvider.notifier)
          .updateMessageById(
            userMessageId,
            (ChatMessage m) => m.copyWith(files: allFiles),
          );
    }
  }

  // Left meanwhile, its chat is not the one read here: a temporary message
  // would start a stored chat, or go into the one opened since.
  if (_endsStopped(ref, sendHandle, sendMutationOwner)) return;
  _requireChatStillOpen(ref, sendMutationOwner);

  // Check if we need to create a new conversation first
  var activeConversation = ref.read(activeConversationProvider);
  // A temporary chat named in this send: the server has never seen it.
  var mintedTemporaryChat = false;

  if (activeConversation == null) {
    final pendingFolderId = _folderIdNow(ref, newChatFolderId);
    // Messages that were stopped before there was a chat for them.
    final earlier = (ref.read(chatMessagesProvider) as List<ChatMessage>)
        .takeWhile((message) => message.id != userMessageId)
        .toList();
    if (startsTemporary || _chatsAreKeptTemporary(ref)) {
      // Temporary chat: use local ID, skip server creation entirely. The id
      // names the socket session the request below is sent from, so on Open
      // WebUI 0.13, which refuses a new temporary chat from any other, the
      // socket is connected first; an older server is not waited for. A
      // session that changes before the request renames the chat then.
      final socket = _readOpenWebUiSocketForApi(ref, api);
      final socketSessionId = ref.read(temporaryChatNeedsSocketProvider)
          ? await _ensureConnectedSocketSessionId(socket)
          : _connectedSocketSessionId(socket);
      if (_endsStopped(ref, sendHandle, sendMutationOwner)) return;
      // The user may have opened another chat while the socket connected.
      if (!chatMutationTokenStillActive(ref, sendMutationOwner)) {
        throw ChatSendNotSent(
          'The conversation changed while preparing the message.',
        );
      }
      mintedTemporaryChat = true;
      final minted = Conversation(
        id: newTemporaryChatId(socketSessionId),
        title: kNewChatTitle,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
        model: selectedModel.id,
        messages: _asShown(ref, [...earlier, userMessage, assistantPlaceholder]),
        // Not listed there: this chat is in no list. Its requests name the
        // folder, and Save Chat files it there, as in Open WebUI.
        folderId: pendingFolderId,
        chatParams: draftChatParamsAtSendStart,
      );
      // All that is said in it is for the one asked first.
      final localConversation = openWebUiDirectRoute == null
          ? minted
          : asToldThroughAccount(minted, (
              to: connectionTold(openWebUiDirectRoute.profile),
              turn: null,
            ));

      sendHandle._bindConversation(localConversation);
      ref.read(activeConversationProvider.notifier).set(localConversation);
      activeConversation = localConversation;
      ref.read(pendingFolderIdProvider.notifier).clear();
    } else {
      // Create new conversation with user message AND assistant placeholder
      // so the listener doesn't remove the placeholder when setting active
      final localConversation = Conversation(
        id: const Uuid().v4(),
        title: kNewChatTitle,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
        model: selectedModel.id,
        messages: _asShown(ref, [...earlier, userMessage, assistantPlaceholder]),
        folderId: pendingFolderId,
        chatParams: draftChatParamsAtSendStart,
      );

      // Set as active conversation locally
      sendHandle._bindConversation(localConversation);
      ref.read(activeConversationProvider.notifier).set(localConversation);
      activeConversation = localConversation;

      if (!reviewerMode) {
        // Try to create on server - use lightweight message without large
        // base64 image data to avoid timeout (images sent in chat request).
        // Files it names by id go along: a newer server answers from the
        // message saved here and ignores the request's own copy of it.
        try {
          final lightweightMessage = userMessage.copyWith(
            attachmentIds: null,
            files: [
              for (final file in userMessage.files ?? const [])
                if (!'${file['url']}'.startsWith('data:')) file,
            ],
            model: serverModelId,
            metadata: <String, dynamic>{
              ...?userMessage.metadata,
              'models': <String>[serverModelId],
            },
          );
          final serverConversation = await api.createConversation(
            title: kNewChatTitle,
            messages: [...earlier, lightweightMessage],
            model: serverModelId,
            folderId: pendingFolderId,
            chatParams: draftChatParamsAtSendStart.isEmpty
                ? null
                : draftChatParamsAtSendStart,
          );

          // Clear the pending folder ID after successful creation
          ref.read(pendingFolderIdProvider.notifier).clear();

          // Keep local messages (user + assistant placeholder) instead of server
          // messages, since we're in the middle of sending and streaming
          final currentMessages = ref.read(chatMessagesProvider);
          final updatedConversation = localConversation.copyWith(
            id: serverConversation.id,
            messages: currentMessages,
            folderId: serverConversation.folderId,
          );
          sendHandle._bindConversation(updatedConversation);
          ref
              .read(activeConversationProvider.notifier)
              .set(updatedConversation);
          activeConversation = updatedConversation;

          ref
              .read(conversationsProvider.notifier)
              .upsertConversation(
                updatedConversation.copyWith(updatedAt: DateTime.now()),
                trustFolderConversation:
                    updatedConversation.folderId != null &&
                    updatedConversation.folderId!.isNotEmpty,
              );

          // CDT-RFC-001 Phase 1 (E4): materialize the chats row so the
          // stream-completion echo and pause checkpoint have a parent row.
          schedulePullChatNow(ref, serverConversation.id);

          // Invalidate conversations provider to refresh the list
          // Adding a small delay to prevent rapid invalidations that could cause duplicates
          Future.delayed(const Duration(milliseconds: 100), () {
            try {
              // Guard against using ref after provider disposal
              // Only Ref has .mounted; WidgetRef/ProviderContainer don't support
              // this check, so we proceed and let the underlying read operations
              // handle any disposal gracefully.
              final isMounted = ref is Ref ? ref.mounted : true;
              if (isMounted) {
                refreshConversationsCache(
                  ref,
                  includeFolders: pendingFolderId != null,
                );
              }
            } catch (_) {
              // If ref is disposed or invalid, skip
            }
          });
        } catch (e) {
          // Clear the pending folder ID on failure to prevent stale state
          ref.read(pendingFolderIdProvider.notifier).clear();
        }
      } else {
        // Clear the pending folder ID even in reviewer mode
        ref.read(pendingFolderIdProvider.notifier).clear();
      }
    }
  }

  // Reviewer mode: simulate a response locally and return
  if (reviewerMode) {
    // Check if there are attachments
    String? filename;
    if (attachments != null && attachments.isNotEmpty) {
      // Get the first attachment filename for the response
      // In reviewer mode, we just simulate having a file
      filename = "demo_file.txt";
    }

    // Check if this is voice input
    // In reviewer mode, we don't have actual voice input state
    final isVoiceInput = false;

    // Generate appropriate canned response
    final responseText = ReviewerModeService.generateResponse(
      userMessage: message,
      filename: filename,
      isVoiceInput: isVoiceInput,
    );

    await _writeDemoAnswer(ref, responseText, assistantMessageId);
    return;
  }

  final isTemporary = isTemporaryChat(activeConversation?.id);

  // Get conversation history for context
  final List<ChatMessage> messages = ref.read(chatMessagesProvider);
  final history = <(ChatMessage, Map<String, dynamic>)>[];

  for (final msg in messages) {
    // Skip in-progress assistant placeholders, but include assistant replies
    // that already settled their response content in the responseDone gap.
    if (_shouldIncludeConversationHistoryMessage(msg)) {
      // Prepare cleaned text content (strip tool details etc.)
      final cleaned = outboundProviderReplayText(msg);

      // Only a temporary chat's request keeps its history
      // ([_buildChatCompletionMessages]), so only there are images fetched.
      final List<String> ids = msg.attachmentIds ?? const <String>[];
      if (ids.isNotEmpty && isTemporary) {
        final messageMap = await _buildMessagePayloadWithAttachments(
          api: api!,
          role: msg.role,
          cleanedText: cleaned,
          attachmentIds: ids,
        );
        if (msg.files != null && msg.files!.isNotEmpty) {
          // Safe cast - messageMap['files'] may be List<dynamic> after storage
          final rawFiles = messageMap['files'];
          final existingFiles = rawFiles is List
              ? rawFiles.whereType<Map<String, dynamic>>().toList()
              : <Map<String, dynamic>>[];
          messageMap['files'] = <Map<String, dynamic>>[
            ...existingFiles,
            ...msg.files!,
          ];
        }
        if (msg.output != null && msg.output!.isNotEmpty) {
          messageMap['output'] = msg.output;
        }
        history.add((msg, messageMap));
      } else {
        // Regular text-only message
        final Map<String, dynamic> messageMap = {
          'role': msg.role,
          'content': cleaned,
          if (msg.output != null) 'output': msg.output,
        };
        if (msg.files != null && msg.files!.isNotEmpty) {
          messageMap['files'] = msg.files;
        }
        history.add((msg, messageMap));
      }
    }
  }

  final selectedToolIds = toolIds ?? const <String>[];
  final toolIdsForApi = _extractToolIdsForApi(selectedToolIds);

  // Check feature toggles for API (gated by server availability)
  final webSearchEnabled =
      choices?.webSearch ??
      ref.read(webSearchEnabledProvider) &&
          webSearchAvailableFor(ref.read, selectedModel);
  final imageGenerationEnabled =
      choices?.imageGeneration ??
      ref.read(imageGenerationEnabledProvider) &&
          imageGenerationAvailableFor(ref.read, selectedModel);

  final selectedFilterIds =
      choices?.filterIds ?? selectedFilterIdsForModel(ref, selectedModel);
  final List<String>? filterIdsForApi = selectedFilterIds.isNotEmpty
      ? selectedFilterIds
      : null;

  String? chatIdForBuffer;
  String? sessionIdForBuffer;
  String? messageIdForBuffer;
  try {
    // The chat is as a Stop finds it later, too: with this message in it.
    sending?.requireNotStopped();
    final modelItem = _buildLocalModelItem(
      selectedModel,
      trustedDirectBinding: openWebUiDirectRoute?.binding,
      wireModelId: serverModelId,
    );
    final submittedConversation = activeConversation;
    final submittedOwner = submittedConversation == null
        ? null
        : captureOpenWebUiCompletionOwner(
            ref,
            chatId: submittedConversation.id,
            api: api,
          );
    final noteAnswerer = answererToNote(
      ref,
      [if (!_isAnotherPersonsChat(ref, submittedConversation)) selectedModel],
      address: openWebUiDirectRoute?.profile.baseUrl,
    );
    void taken() {
      sendHandle.accepted = true;
      if (submittedConversation == null || submittedOwner == null) return;
      noteAnswerer(
        submittedConversation.copyWith(id: submittedOwner.chatId),
        submittedOwner.database,
      );
    }

    bool ownsOpenWebUiPreflight() => submittedOwner == null
        ? chatMutationTokenStillActive(ref, sendMutationOwner)
        : activeOpenWebUiChatIdForMutation(ref, submittedOwner) != null;

    void requireOpenWebUiPreflightOwner() {
      sending?.requireNotStopped();
      if (!ownsOpenWebUiPreflight()) {
        throw ChatSendNotSent(
          'The conversation changed while preparing the message.',
        );
      }
    }

    // The chat's own settings, read through the owner captured above (a chat
    // that does not exist yet carries the draft it was created with).
    final pickerReasoningEffort = choices != null
        ? choices.reasoningEffort
        : reasoningEffortForModel(ref.read, selectedModel);
    final turnSettings = submittedOwner == null
        ? _OpenWebUiTurnSettings(
            chatParams:
                activeConversation?.chatParams ?? const <String, dynamic>{},
            reasoningEffort: pickerReasoningEffort,
          )
        : await _resolveOpenWebUiTurnSettings(
            submittedOwner,
            conversation: submittedConversation,
            pickerReasoningEffort: pickerReasoningEffort,
          );
    requireOpenWebUiPreflightOwner();
    final legacySystem = activeConversation?.systemPrompt;
    List<Map<String, dynamic>> requestMessages() => _requestMessagesNow(
      ref,
      history,
      chatParams: turnSettings.chatParams,
      legacyChatSystem: legacySystem,
      globalSystem: userSystemPrompt,
      isTemporary: isTemporary,
    );

    /// A temporary chat is renamed in place for the session it is sent from.
    void followRenamedChat() {
      final renewed = ref.read(activeConversationProvider) as Conversation?;
      if (renewed == null ||
          renewed.id != submittedOwner?.chatId ||
          renewed.id == activeConversation?.id) {
        return;
      }
      activeConversation = renewed;
      sendHandle._bindConversation(renewed);
    }

    // Reconnect before choosing session_id so eligible sends stay on the
    // task/socket transport instead of falling back to fragile HTTP streaming.
    final socketService = _readOpenWebUiSocketForApi(ref, api);
    final socketSessionId = await _ensureConnectedSocketSessionId(
      socketService,
    );
    if (openWebUiDirectRoute != null && socketSessionId == null) {
      throw StateError(
        'Open WebUI direct connections require an active server socket.',
      );
    }
    if (isTemporary &&
        socketSessionId == null &&
        ref.read(temporaryChatNeedsSocketProvider)) {
      throw await _withoutLiveUpdates(api);
    }
    requireOpenWebUiPreflightOwner();
    if (isTemporary && socketSessionId != null && submittedOwner != null) {
      final renewedId = await _temporaryChatIdForSession(
        ref,
        api: api,
        chatId: submittedOwner.chatId,
        sessionId: socketSessionId,
        unknownToServer: mintedTemporaryChat,
      );
      submittedOwner.chatId = renewedId;
      followRenamedChat();
      requireOpenWebUiPreflightOwner();
    }

    final terminalIdForApi = terminalIdForModelRequest(
      selectedModel,
      selectedTerminalId: selectedTerminalId,
    );
    turnUserSettings?.require();
    final admittedToolServers = <PersonalToolAdmission>[];
    final toolServers = await _resolveToolServersForRequest(
      ref,
      api: api,
      turn: turnUserSettings,
      selectedToolIds: selectedToolIds,
      inOpenChat: true,
      admitted: admittedToolServers,
    );
    final folderId = await _temporaryChatFolderId(ref, activeConversation);
    requireOpenWebUiPreflightOwner();
    final codeInterpreterEnabled =
        codeInterpreterAtSendStart && terminalIdForApi == null;

    // Background tasks should follow backend-synced user settings instead of
    // forcing local defaults. Enable title/tags generation only on the first
    // user turn of a new chat.
    bool shouldGenerateTitle = false;
    if (!isTemporary) {
      try {
        final conv = ref.read(activeConversationProvider);
        final nonSystemCount = history
            .where((sent) => sent.$1.role != 'system')
            .length;
        shouldGenerateTitle =
            (conv == null) ||
            (awaitsGeneratedTitle(conv.title) && nonSystemCount == 1);
      } catch (_) {}
    }

    Map<String, dynamic> bgTasks() =>
        turnUserSettings?.backgroundTasks(
          shouldGenerateTitle: shouldGenerateTitle,
        ) ??
        const <String, dynamic>{};

    // Determine if we need background task flow (tools/tool servers or web search)
    final bool isBackgroundToolsFlowPre =
        toolIdsForApi.isNotEmpty ||
        terminalIdForApi != null ||
        (toolServers != null && toolServers.isNotEmpty);
    final bool isBackgroundWebSearchPre = webSearchEnabled;

    // Find the last user message ID for proper parent linking
    final lastUserMessageId = _lastUserMessageId(messages);

    // Use transport-aware session dispatch
    // Build template variables for prompt substitution (matches OpenWebUI's
    // getPromptVariables). The backend replaces {{USER_NAME}} etc. in system
    // prompts and tool descriptions.
    Map<String, dynamic>? promptVariables;
    Map<String, dynamic>? userMessageMap;
    try {
      promptVariables = await _buildOpenWebUiPromptVariablesForRequest(
        ref,
        now: DateTime.now(),
        turn: turnUserSettings,
        prompts: _openWebUiRequestPrompts(
          requestMessages(),
          models: <Model?>[selectedModel],
        ),
      );
    } catch (e) {
      DebugLogger.error(
        'Failed to build prompt variables: $e',
        scope: 'chat/providers',
        error: e,
      );
    }
    requireOpenWebUiPreflightOwner();

    try {
      userMessageMap = _buildOpenWebUiUserMessage(
        messages: messages,
        userMessageId: lastUserMessageId,
        modelId: serverModelId,
        assistantChildMessageId: assistantMessageId,
        useModelIdForModels: openWebUiDirectRoute != null,
      );
    } catch (_) {}

    void stopBuffering() {
      if (chatIdForBuffer case final chatId?) {
        socketService?.stopBuffering(
          chatId,
          sessionId: sessionIdForBuffer,
          messageId: messageIdForBuffer,
        );
      }
    }

    // Start buffering socket events for this chat BEFORE sending the HTTP
    // request. The backend may emit events (especially for fast pipe models)
    // before dispatchChatTransport registers the streaming handler.
    void startBuffering(String? session) {
      stopBuffering();
      chatIdForBuffer = activeConversation?.id;
      sessionIdForBuffer = session;
      messageIdForBuffer = assistantMessageId;
      if (chatIdForBuffer case final chatId?) {
        socketService?.startBuffering(
          chatId,
          sessionId: session,
          messageId: assistantMessageId,
        );
      }
    }

    startBuffering(socketSessionId);

    // Clear context attachments after successfully initiating the message send.
    // This prevents stale attachments from being included in subsequent messages.
    void clearSentContextAttachments() {
      try {
        removeSentContextAttachments();
      } catch (_) {}
    }

    try {
      requireOpenWebUiPreflightOwner();
      final ChatCompletionSession session;
      sendHandle
        .._emptyTray = clearSentContextAttachments
        .._beginStoring();
      Future<ChatCompletionSession> post(String? from) {
        if (from != sessionIdForBuffer ||
            submittedOwner?.chatId != chatIdForBuffer) {
          followRenamedChat();
          startBuffering(from);
        }
        _admitPersonalToolServers(
          socketService,
          sessionId: from,
          chatId: submittedOwner?.chatId,
          messageId: assistantMessageId,
          admitted: admittedToolServers,
        );
        return api.sendMessageSession(
          messages: requestMessages(),
          model: serverModelId,
          conversationId: submittedOwner?.chatId,
          folderId: folderId,
          terminalId: terminalIdForApi,
          toolIds: toolIdsForApi.isNotEmpty ? toolIdsForApi : null,
          filterIds: filterIdsForApi,
          enableWebSearch: webSearchEnabled,
          enableImageGeneration: imageGenerationEnabled,
          enableCodeInterpreter: codeInterpreterEnabled,
          isVoiceMode: isVoiceMode,
          modelItem: modelItem,
          sessionIdOverride: from,
          toolServers: toolServers,
          backgroundTasks: bgTasks,
          responseMessageId: assistantMessageId,
          userSettings: userSettingsData,
          chatParams: turnSettings.chatParams,
          reasoningEffort: turnSettings.reasoningEffort,
          parentId: userMessageMap?['parentId']?.toString(),
          userMessage: userMessageMap,
          variables: promptVariables,
          files: _extractTopLevelRequestFiles(userMessageMap),
          viaTether: answerViaTether(placeholder),
          authSnapshot: submittedOwner?.authSnapshot,
        );
      }

      try {
        session = isTemporary && submittedOwner != null
            ? await _postInTemporaryChat(
                ref,
                api: api,
                socket: socketService,
                owner: submittedOwner,
                session: socketSessionId,
                messageId: assistantMessageId,
                isFirst: mintedTemporaryChat || _hasNoAnswer(messages),
                require: requireOpenWebUiPreflightOwner,
                post: post,
              )
            : await post(socketSessionId);
        taken();
      } on ChatCompletionHeld {
        taken();
        // Only a saved chat is held, so it has an owner.
        await settleHeldOpenWebUiCompletion(
          ref,
          api: api,
          owner: submittedOwner!,
          questionId: userMessageMap?['id']?.toString(),
          assistantMessageIds: [assistantMessageId],
        );
        clearSentContextAttachments();
        return;
      }

      if (submittedOwner != null) {
        submittedOwner.chatId = await resolveOpenWebUiCompletionChatId(
          ref,
          owner: submittedOwner,
          assistantMessageId: assistantMessageId,
        );
      }
      final activeOwnerChatId = submittedOwner == null
          ? null
          : activeOpenWebUiChatIdForMutation(ref, submittedOwner);
      final ownerStillActive = activeOwnerChatId != null;
      if (activeOwnerChatId != null) {
        submittedOwner!.chatId = activeOwnerChatId;
        final active = ref.read(activeConversationProvider) as Conversation?;
        if (active != null) sendHandle._bindConversation(active);
      }
      if (!ownerStillActive) {
        DebugLogger.log(
          'send-owner-changed-after-submit',
          scope: 'chat/completion',
          data: {
            'chatId': submittedOwner?.chatId,
            'assistantMessageId': assistantMessageId,
          },
        );
        if (submittedOwner == null || isTemporary) {
          // Temporary chats have no durable server resource to recover into.
          await _abortQuietly(session);
        } else {
          await _finishSubmittedOpenWebUiCompletionHeadlessly(
            ref,
            session: session,
            owner: submittedOwner,
            assistantMessageId: assistantMessageId,
            // Inline sends have no requestCompletion outbox op that could
            // replay this POST when a legacy placeholder row is absent.
            requireDurableSubmittedMarker: false,
            viaTether: answerViaTether(placeholder),
          );
        }
      } else {
        final modelUsesReasoning2 = _modelUsesReasoning(selectedModel.id);

        final bool isBackgroundFlow =
            isBackgroundToolsFlowPre ||
            isBackgroundWebSearchPre ||
            imageGenerationEnabled ||
            codeInterpreterEnabled ||
            (turnUserSettings?.asksForTasks ?? false);

        final attached = await dispatchChatTransport(
          ref: ref,
          session: session,
          assistantMessageId: assistantMessageId,
          modelId: serverModelId,
          modelItem: modelItem,
          activeConversationId: submittedOwner?.chatId,
          api: api,
          socketService: socketService,
          workerManager: ref.read(workerManagerProvider),
          webSearchEnabled: webSearchEnabled,
          imageGenerationEnabled: imageGenerationEnabled,
          isBackgroundFlow: isBackgroundFlow,
          modelUsesReasoning: modelUsesReasoning2,
          toolsEnabled:
              toolIdsForApi.isNotEmpty ||
              terminalIdForApi != null ||
              (toolServers != null && toolServers.isNotEmpty) ||
              imageGenerationEnabled ||
              codeInterpreterEnabled,
          isTemporary: isTemporary,
          filterIds: filterIdsForApi,
          ownsActiveConversation: () =>
              activeOpenWebUiChatIdForMutation(ref, submittedOwner!) != null,
          viaTether: answerViaTether(placeholder),
        );
        if (!attached) {
          if (isTemporary) {
            await _abortQuietly(session);
          } else {
            await _finishSubmittedOpenWebUiCompletionHeadlessly(
              ref,
              session: session,
              owner: submittedOwner!,
              assistantMessageId: assistantMessageId,
              requireDurableSubmittedMarker: false,
              viaTether: answerViaTether(placeholder),
            );
          }
        }
      }
    } finally {
      stopBuffering();
    }

    clearSentContextAttachments();
    return;
  } catch (e, st) {
    sendHandle._endSending();
    // Clean up buffering on error
    DebugLogger.error(
      '_sendMessageInternal failed: $e',
      scope: 'chat/providers',
      error: e,
      stackTrace: st,
    );
    // The placeholder ends in place with the error, as every failed send's
    // does ([recoverFailedChatSend]): by the chat it was made in, not by the
    // check that may just have failed, or it waits for an answer for ever.
    recoverFailedChatSend(ref, e, sendHandle);
    // A 401 or 403 here may be a model provider rejecting its API key, which
    // Open WebUI passes through, or the session ending.
    _checkSessionAfterRefusedCompletion(ref, e);
    // Nothing went out, and its chat is not on show: the words are still the
    // caller's to keep. In the open chat they stand with the error.
    if (e is ChatSendNotSent && !sendHandle.ownsActiveChat(ref)) rethrow;
  }
}

/// Asks the session endpoint after a completion the server refused with 401
/// or 403. A model provider's own refusal of its API key comes through as
/// one, as does the session ending; as everywhere else, the auth interceptor
/// reports the session endpoint's refusal as the session ending, and a
/// provider's refusal only marks the reply.
void _checkSessionAfterRefusedCompletion(dynamic ref, Object error) {
  if (error is! ChatCompletionHttpException || !error.mayRejectSession) return;
  final ApiService? api = ref.read(apiServiceProvider) as ApiService?;
  if (api == null) return;
  unawaited(
    api.getCurrentUser().then<void>(
      (_) {},
      onError: (Object error) => DebugLogger.log(
        'session-check-after-refused-completion',
        scope: 'chat/providers',
        data: {'errorType': error.runtimeType.toString()},
      ),
    ),
  );
}

// Save current conversation to OpenWebUI server
// Removed server persistence; only local caching is used in mobile app.
