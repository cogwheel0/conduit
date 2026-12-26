part of 'chat_providers.dart';

/// Metadata key of an edited Hermes user message: the text its session still
/// stores for the turn, until the edit's replacement is sent.
const String kHermesStoredUserContentKey = 'hermesStoredContent';

/// A Desktop Gateway session's place to cut before [replayedUserIndex], or
/// null when the turn goes to a new session instead: the REST transport
/// replays an explicit history, and a chat with no session has nothing to
/// cut. [rowId] is null when the replayed turn never reached the session
/// and nothing stored after it needs to go, which then only gets the prompt
/// again. [promptStored] says whether the session holds the replayed turn
/// itself.
///
/// [originalText] is the replayed prompt as the session stores it, when an
/// edit has already changed it on screen. [previousText] is the text shown
/// before that edit: a turn edited before is stored with that one once the
/// earlier edit went through, and with [originalText] when it did not.
///
/// [promptNeverSent] marks a replayed prompt that never reached the session
/// even where the chat no longer shows the note that says so (an edit drops
/// it with everything after the prompt).
@visibleForTesting
Future<({String sessionId, int? rowId, int? lastRowId, bool promptStored})?>
hermesDesktopRewindTarget({
  required HermesBackendService? service,
  required Conversation? conversation,
  required List<ChatMessage> messages,
  required int replayedUserIndex,
  String? originalText,
  String? previousText,
  bool promptNeverSent = false,
}) async {
  if (service is! HermesDesktopTurnService ||
      replayedUserIndex < 0 ||
      !isNativeHermesConversation(conversation)) {
    return null;
  }
  final sessionId = validateHermesOpaqueIdentifier(
    conversation!.metadata['hermesSessionId'],
  );
  if (sessionId == null) return null;
  // What the session holds now, never a longer read from before another app
  // shortened it: a cut at a row that is gone, or a turn that is gone
  // matched, would cut the wrong history.
  final transcript = await service.getCurrentSessionMessages(sessionId);
  // An edit stores its new text once its replacement is sent: until then
  // the session holds [originalText], after it what the chat shows. A text
  // the chat no longer shows (one kept from before an edit, which may not
  // have been cleared yet) counts only at the turn's place: out of place it
  // may be a later turn another app sent with it.
  final shown = messages[replayedUserIndex].content.trim();
  final neverSent =
      promptNeverSent || hermesUserTurnNeverSent(messages, replayedUserIndex);
  int? find(String? text) => neverSent
      ? null
      : hermesTranscriptUserRowIndex(
    transcript: transcript,
    messages: messages,
    index: replayedUserIndex,
    text: text,
    inPlaceOnly: text != null && text.trim() != shown,
  );
  // Each text the turn may be stored with is tried: two that match two
  // rows mean one of them is another turn (one sent later with the text
  // before the edit), and nothing says which.
  final found = <int>{
    for (final text in {?originalText, ?previousText}) ?find(text),
  };
  if (found.length > 1) {
    throw StateError(
      'This message could not be found in the Hermes chat. Reopen the chat '
      'and try again.',
    );
  }
  final row = found.isEmpty ? find(null) : found.single;
  // The last row the session held when the cut was chosen: a turn stored
  // after it refuses the cut rather than being cut too.
  int? lastRowId;
  for (final stored in transcript.reversed) {
    lastRowId = hermesTranscriptRowId(stored);
    if (lastRowId != null) break;
  }
  final rowId = row == null ? null : hermesTranscriptRowId(transcript[row]);
  if (rowId != null) {
    return (
      sessionId: sessionId,
      rowId: rowId,
      lastRowId: lastRowId,
      promptStored: true,
    );
  }
  final ordinal = hermesSentUserTurnsBefore(messages, replayedUserIndex);
  final userRows = <int>[
    for (var index = 0; index < transcript.length; index++)
      if (hermesTranscriptUserContent(transcript[index]) != null) index,
  ];
  var previous = replayedUserIndex - 1;
  while (previous >= 0 &&
      (messages[previous].role != 'user' ||
          hermesUserTurnNeverSent(messages, previous))) {
    previous--;
  }
  final previousRow = previous >= 0
      ? hermesTranscriptUserRowIndex(
          transcript: transcript,
          messages: messages,
          index: previous,
          // Every earlier turn in its place: a text found out
          // of place says nothing of the turns before it.
          inPlaceOnly: true,
        )
      : null;
  final previousUserPos = previousRow == null
      ? -1
      : userRows.indexOf(previousRow);
  final nextUserPos = previousUserPos >= 0 ? previousUserPos + 1 : ordinal;
  if (userRows.length > nextUserPos) {
    // A prompt kept off a model switch has no row of its own: what the
    // session stores after the turns kept before it goes, as it left the
    // chat, once those turns are certainly the session's own.
    // The cut can only begin at the session's first turn when the chat is
    // certainly showing it: a chat opened on its newest page shows turns the
    // session holds earlier, and counting turns cannot tell the two apart
    // while a prompt of this chat never reached the session.
    final firstShownUser = messages.indexWhere(
      (message) => message.role == 'user',
    );
    final startsAtSessionStart =
        firstShownUser >= 0 &&
        userRows.isNotEmpty &&
        hermesTranscriptUserRowIndex(
              transcript: transcript,
              messages: messages,
              index: firstShownUser,
            ) ==
            userRows.first;
    // The session holds more turns than the chat shows only when the chat
    // opened on its newest page. As many turns as rows, with this chat's own
    // unsent prompt among them, is a session that began here.
    final shownTurns = messages.where((message) => message.role == 'user').length;
    final openedOnTail =
        shownTurns < userRows.length ||
        (shownTurns == userRows.length && !startsAtSessionStart);
    final cut =
        neverSent &&
            ((ordinal == 0 && !openedOnTail) || previousUserPos >= 0)
        ? hermesTranscriptRowId(transcript[userRows[nextUserPos]])
        : null;
    // Otherwise the session holds this turn or a later one, and neither can
    // be told apart for certain: sending again uncut would leave them in
    // place.
    if (cut == null) {
      throw StateError(
        'This message could not be found in the Hermes chat. Reopen the chat '
        'and try again.',
      );
    }
    return (
      sessionId: sessionId,
      rowId: cut,
      lastRowId: lastRowId,
      promptStored: false,
    );
  }
  return (
    sessionId: sessionId,
    rowId: null,
    lastRowId: lastRowId,
    promptStored: false,
  );
}

Future<void> _regenerateHermesMessage(
  dynamic ref, {
  required Model selectedModel,
  required String input,
  required HermesConfigController configController,
  required int configAdmission,
  required HermesBackendService? serviceGeneration,
  String? originalUserContent,
  String? previousUserContent,
  bool promptNeverSent = false,
  void Function()? requireWanted,
}) async {
  final reasoningEffort = ref.read(configuredReasoningEffortProvider);
  final activeAtStart = ref.read(activeConversationProvider) as Conversation?;
  final mutationOwner = captureChatMutationOwner(ref, activeAtStart);
  final existingMessages = List<ChatMessage>.from(
    ref.read(chatMessagesProvider) as List<ChatMessage>,
    growable: false,
  );
  final previousAssistant = existingMessages.lastOrNull?.role == 'assistant'
      ? existingMessages.last
      : null;

  // Regeneration branches from the history before the replayed user turn. Do
  // not chain previous_response_id to the answer being replaced.
  var replayedUserIndex = -1;
  for (var index = existingMessages.length - 1; index >= 0; index--) {
    if (existingMessages[index].role == 'user') {
      replayedUserIndex = index;
      break;
    }
  }
  final continuityMessages = replayedUserIndex < 0
      ? const <ChatMessage>[]
      : existingMessages.sublist(0, replayedUserIndex);
  final replayedUser = replayedUserIndex < 0
      ? null
      : existingMessages[replayedUserIndex];
  final trustedReplayDocumentPrompt = _trustedHermesReplayDocumentPrompt(
    replayedUser,
  );

  final hasPreviousResponse =
      _lastHermesMetadataId(
        continuityMessages,
        'hermesResponseId',
        allowNativeHermesMetadata: true,
      ) !=
      null;
  final replayedFiles = replayedUser?.files ?? const <Map<String, dynamic>>[];
  final replayedAttachments = replayedUser?.attachmentIds ?? const <String>[];
  final assistantMessageId = previousAssistant?.id ?? const Uuid().v4();
  // A prompt kept off a model switch stays unsent until Hermes takes it: a
  // replay that ends before then leaves it as it was.
  final keptUnsent =
      promptNeverSent ||
      (replayedUserIndex >= 0 &&
          hermesUserTurnNeverSent(existingMessages, replayedUserIndex));
  final notifier = ref.read(chatMessagesProvider.notifier);
  ChatMessage assistantMessage({
    required bool isStreaming,
    ChatMessageError? error,
  }) => ChatMessage(
    id: assistantMessageId,
    role: 'assistant',
    content: '',
    timestamp: DateTime.now(),
    model: selectedModel.id,
    isStreaming: isStreaming,
    error: error,
    versions: previousAssistant == null
        ? const <ChatMessageVersion>[]
        : _buildReplayVersions(previousAssistant),
    metadata: {
      'modelName': selectedModel.name,
      'transport': kHermesTransport,
      if (keptUnsent) kHermesModelSwitchKeptKey: true,
    },
  );
  void installAssistant(ChatMessage message) {
    if (previousAssistant == null) {
      notifier.addMessage(message);
    } else {
      notifier.updateLastMessageWithFunction((_) => message);
    }
  }

  if (replayedFiles.any(
    (file) =>
        file['source'] == 'hermes_desktop_file' ||
        file['source'] == 'hermes_responses_file',
  )) {
    const error = HermesAttachmentsUnsupportedException(
      FileRefusal(FileRefusalReason.notRegenerated),
    );
    installAssistant(
      assistantMessage(isStreaming: false, error: chatMessageErrorFor(error)),
    );
    throw error;
  }
  final useResponses =
      previousAssistant?.metadata?['hermesTransportMode'] ==
          kHermesResponsesMode ||
      hasPreviousResponse ||
      _persistedHermesReplayRequiresResponses(
        replayedFiles,
        replayedAttachments,
      );
  final inputImagesSupported = await _hermesInputImagesSupported(ref);
  bool overtaken() =>
      !chatMutationTokenStillActive(ref, mutationOwner) ||
      !configController.sessionActionAdmissionIsCurrent(configAdmission) ||
      !identical(ref.read(hermesApiServiceProvider), serviceGeneration);
  if (overtaken()) return;
  // A Desktop Gateway session keeps its own transcript: the replayed turn is
  // cut from it and sent again into that session, so every Hermes surface
  // sees the same history.
  final texts = hermesRewindCandidateTexts(
    replayed: replayedUser,
    originalUserContent: originalUserContent,
    previousUserContent: previousUserContent,
  );
  // The session of another connection is not this one's to cut.
  final rewind = _leavesHermesConnection(ref, activeAtStart)
      ? null
      : await hermesDesktopRewindTarget(
          service: serviceGeneration,
          conversation: activeAtStart,
          messages: existingMessages,
          replayedUserIndex: replayedUserIndex,
          originalText: texts.originalText,
          previousText: texts.previousText,
          promptNeverSent: promptNeverSent,
        );
  if (overtaken()) return;
  requireWanted?.call();

  // Historical regeneration leaves the selected assistant at the tail. Reuse
  // that message rather than retaining an archived record plus a second
  // placeholder; its previous content remains available through [versions].
  final assistant = assistantMessage(isStreaming: true);
  installAssistant(assistant);
  await _dispatchHermesRunFromChat(
    ref,
    assistantMessageId: assistantMessageId,
    assistantSeed: assistant,
    input: replayedUser?.content ?? input,
    existingMessages: continuityMessages,
    forceNewSession: rewind == null,
    truncateBeforeRowId: rewind?.rowId,
    truncateSeenThroughRowId: rewind?.lastRowId,
    replaysStoredPrompt: rewind?.promptStored ?? false,
    // Regeneration branches from [continuityMessages]. Chaining the response
    // being replaced would restore the wrong tail and the wrong server session.
    previousResponseIdOverride: null,
    responseInput: useResponses
        ? replayedUser == null
              ? HermesChatInput.text(input)
              : _hermesInputFromPersistedMessage(
                  replayedUser,
                  inputImagesSupported: inputImagesSupported,
                  // The message keeps the limits its send had; the smaller
                  // replay budget is for the history before it.
                  replayImageBudget:
                      serviceGeneration is HermesDesktopTurnService
                      ? _HermesReplayImageBudget(
                          maxImages: kHermesMaxInlineImages,
                          maxDecodedBytes: kHermesMaxDecodedImageBytes,
                        )
                      : _HermesReplayImageBudget(
                          maxImages: kHermesApiServerMaxImages,
                          maxDecodedBytes: kHermesApiServerMaxImageBytes,
                        ),
                )
        : null,
    localDocumentPromptText: trustedReplayDocumentPrompt?.promptText,
    localDocumentEnvelopes:
        trustedReplayDocumentPrompt?.documentEnvelopes ?? const <String>[],
    reasoningEffort: reasoningEffort,
    responseHistory: useResponses
        ? _hermesVisibleHistory(
            continuityMessages,
            inputImagesSupported: inputImagesSupported,
          )
        : null,
  );
}

Future<void> _regenerateDirectMessage(
  dynamic ref, {
  required _ResolvedDirectRoute route,
}) async {
  final reasoningEffort = ref.read(configuredReasoningEffortProvider);
  // Of the model that answers, which need not be the composer's.
  final enableWebSearch =
      ref.read(webSearchEnabledProvider) &&
      webSearchAvailableFor(ref.read, route.model);
  final enableImageGeneration =
      ref.read(imageGenerationEnabledProvider) &&
      imageGenerationAvailableFor(ref.read, route.model);
  final localMcpToolIds =
      (ref.read(selectedToolIdsProvider) as Iterable<String>)
          .where((id) => id.startsWith(kDirectMcpToolIdPrefix))
          .toList(growable: false);
  final shown = ref.read(activeConversationProvider) as Conversation?;
  if (shown == null) throw StateError('No active conversation');
  final active = _askedNext(shown, route);
  final directMutationOwner = captureChatMutationOwner(ref, active);
  final Object? sourceApi = directMutationOwner.usesOpenWebUiContext
      ? directMutationOwner.openWebUiApi
      : ref.read(apiServiceProvider);
  final sourceAuthSnapshot = sourceApi is ApiService
      ? sourceApi.captureAuthSnapshot()
      : null;
  final Object? sourceAuthSessionEpoch = sourceApi == null
      ? null
      : _readOpenWebUiAuthSessionEpoch(ref);
  Stream<RemapEvent>? remapEvents;
  SyncEngine? openWebUiSyncEngine;
  if (directMutationOwner.usesOpenWebUiContext) {
    try {
      final engine = ref.read(syncEngineProvider.notifier);
      openWebUiSyncEngine = engine;
      remapEvents = engine.remapEvents;
    } catch (_) {}
  }
  final existing = List<ChatMessage>.from(
    ref.read(chatMessagesProvider) as List<ChatMessage>,
    growable: false,
  );
  var userIndex = -1;
  for (var index = existing.length - 1; index >= 0; index--) {
    if (existing[index].role == 'user') {
      userIndex = index;
      break;
    }
  }
  if (userIndex < 0) return;

  // Before the answer there is replaced: refused, it stays.
  final imageModel = _imageModelFor(
    ref,
    route,
    existing[userIndex],
    enableImageGeneration: enableImageGeneration,
  );

  final visiblePreviousAssistant = existing.lastOrNull?.role == 'assistant'
      ? existing.last
      : null;
  final previousAssistant = visiblePreviousAssistant == null
      ? null
      : _directRegenerationCompletedBase(visiblePreviousAssistant);
  final assistantId = previousAssistant?.id ?? const Uuid().v4();
  final metadata =
      <String, dynamic>{
          ...?previousAssistant?.metadata,
          'parentId': existing[userIndex].id,
          'childrenIds': const <String>[],
          'transport': kDirectTransport,
          'modelName': route.model.name,
        }
        ..remove('archivedVariant')
        ..remove(kDirectMcpApprovalMetadataKey);
  final assistant = ChatMessage(
    id: assistantId,
    role: 'assistant',
    content: '',
    timestamp: DateTime.now(),
    model: route.model.id,
    isStreaming: true,
    versions: previousAssistant == null
        ? const <ChatMessageVersion>[]
        : _buildReplayVersions(previousAssistant),
    metadata: metadata,
  );
  final notifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  if (previousAssistant == null) {
    notifier.addMessage(assistant);
  } else {
    notifier.updateLastMessageWithFunction((_) => assistant);
  }
  final DirectRunRegistry registry = ref.read(directRunRegistryProvider);
  final stopIndex = ref.read(_directRunStopIndexProvider);
  final initialRunKey = _directRunKeyForConversation(ref, active, assistant.id);
  final reservation = registry.reserve(initialRunKey, route.binding.profileId);
  stopIndex.track(initialRunKey);
  final takeBackMark = identical(active, shown)
      ? null
      : _showAskedNext(ref, from: shown, to: active);
  final preflightCancelToken = CancelToken();
  ChatDatabaseLocation? location;
  DatabaseLifetimeLease? databaseLease;
  String? persistenceOwnerId;
  Object? ownerAuthSessionEpoch(ChatDatabaseLocation? ownerLocation) =>
      ownerLocation?.storage == ChatStorageKind.openWebUi
      ? directMutationOwner.openWebUiAuthSessionEpoch
      : null;
  SyncEngine? ownerSyncEngine(ChatDatabaseLocation? ownerLocation) =>
      ownerLocation?.storage == ChatStorageKind.openWebUi
      ? openWebUiSyncEngine
      : null;
  try {
    final stored = chatStorageKindOf(active) != null;
    final temporary = isTemporaryChat(active.id) && !stored;
    if (!temporary) {
      final ChatDatabaseRepository repository = ref.read(
        chatDatabaseRepositoryProvider,
      );
      final preferredStorage =
          chatStorageKindOf(active) ?? ChatStorageKind.openWebUi;
      ChatDatabaseLocation? initiallyOwnedLocation;
      try {
        initiallyOwnedLocation = repository.locationFor(preferredStorage);
      } on StateError {
        // Resolve below preserves the historical unavailable-storage behavior.
      }
      if (initiallyOwnedLocation != null) {
        persistenceOwnerId = _directPersistenceOwnerIdForLocation(
          ref,
          initiallyOwnedLocation,
        );
        databaseLease = _tryAcquireDirectDatabaseLease(
          ref,
          initiallyOwnedLocation,
        );
      }
      location = await repository.resolveChat(
        active.id,
        preferred: preferredStorage,
      );
      if (location != null) {
        _requireDirectLocationAuthSession(
          ref,
          location: location,
          capturedEpoch: directMutationOwner.openWebUiAuthSessionEpoch,
        );
      }
      if (registry.isCancelled(reservation)) {
        throw const _DirectRunStoppedDuringPreflight();
      }
      final resolvedLocation = location;
      if (resolvedLocation == null) {
        throw StateError('Conversation storage is unavailable');
      }
      if (!identical(
        initiallyOwnedLocation?.database,
        resolvedLocation.database,
      )) {
        // Acquire the actual resolved owner before yielding to release a stale
        // candidate, so no server switch can close it in between.
        final resolvedLease = _tryAcquireDirectDatabaseLease(
          ref,
          resolvedLocation,
        );
        await databaseLease?.release();
        databaseLease = resolvedLease;
        persistenceOwnerId = _directPersistenceOwnerIdForLocation(
          ref,
          resolvedLocation,
        );
      }
      registry.bindPersistenceIdentity(
        reservation,
        persistenceOwnerId!,
        authSessionEpoch: ownerAuthSessionEpoch(resolvedLocation),
      );
      final row = _directMessageRow(
        chatId: active.id,
        message: assistant,
        parentId: existing[userIndex].id,
        childrenIds: const <String>[],
        orderIndex: existing.length,
      );
      final locks = ref.read(chatLocksProvider) as ChatLocks;
      await locks.runExclusive(active.id, () async {
        if (!registry.isLatest(reservation)) return;
        _requireDirectLocationAuthSession(
          ref,
          location: resolvedLocation,
          capturedEpoch: directMutationOwner.openWebUiAuthSessionEpoch,
        );
        await repository.persistDirectMessages(
          resolvedLocation,
          chatId: active.id,
          messages: <MessageRowData>[row],
          currentMessageId: assistant.id,
          updatedAt: ref.read(syncClockProvider).nowEpochSeconds(),
        );
        _requireDirectLocationAuthSession(
          ref,
          location: resolvedLocation,
          capturedEpoch: directMutationOwner.openWebUiAuthSessionEpoch,
        );
      });
      if (!registry.isLatest(reservation)) return;
    }
    final replayAnnotationEnvelope =
        previousAssistant?.metadata?[kOpenRouterFileAnnotationsMetadataKey];
    final requestMessages = withDirectConversationSystemPrompt(
      messages: <ChatMessage>[
        ...existing.sublist(0, userIndex + 1),
        if (replayAnnotationEnvelope != null)
          ChatMessage(
            id: 'direct-openrouter-regeneration-annotations',
            role: 'assistant',
            content: '',
            timestamp: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
            metadata: <String, dynamic>{
              'transport': kDirectTransport,
              kOpenRouterFileAnnotationsMetadataKey: replayAnnotationEnvelope,
            },
          ),
      ],
      systemPrompt: active.systemPrompt,
    );
    await _dispatchDirectRunFromChat(
      ref,
      route: route,
      assistantMessageId: assistant.id,
      assistantSeed: assistant,
      requestMessages: requestMessages,
      owner: _DirectConversationOwner(
        conversationId: active.id,
        location: location,
        persistenceOwnerId: persistenceOwnerId,
        sourceApi: sourceApi,
        sourceAuthSnapshot: sourceAuthSnapshot,
        sourceAuthSessionEpoch: sourceAuthSessionEpoch,
        remapEvents: remapEvents,
        openWebUiAuthSessionEpoch: ownerAuthSessionEpoch(location),
        openWebUiSyncEngine: ownerSyncEngine(location),
        unstoredOwnerScope: _directRunOwnerScopeForConversation(ref, active),
      ),
      reservation: reservation,
      preflightCancelToken: preflightCancelToken,
      enableWebSearch: enableWebSearch,
      enableImageGeneration: enableImageGeneration,
      imageGenerationModel: imageModel,
      reasoningEffort: reasoningEffort,
      localMcpToolIds: localMcpToolIds,
    );
  } on _DirectOpenWebUiAuthSessionChanged catch (error) {
    registry.discardFinalizedOutput(reservation);
    final owner = _DirectConversationOwner(
      conversationId: active.id,
      location: location,
      persistenceOwnerId: persistenceOwnerId,
      sourceApi: sourceApi,
      sourceAuthSnapshot: sourceAuthSnapshot,
      sourceAuthSessionEpoch: sourceAuthSessionEpoch,
      remapEvents: remapEvents,
      openWebUiAuthSessionEpoch: ownerAuthSessionEpoch(location),
      openWebUiSyncEngine: ownerSyncEngine(location),
      unstoredOwnerScope: _directRunOwnerScopeForConversation(ref, active),
    );
    try {
      await _settleDirectAssistantAfterAuthSessionChange(
        ref,
        owner: owner,
        assistantMessageId: assistant.id,
        isCurrentGeneration: () => registry.isLatest(reservation),
        partial: error.partial,
      );
    } catch (settlementError, stackTrace) {
      DebugLogger.error(
        'auth-change-placeholder-settlement-failed',
        scope: 'direct-connections/chat',
        error: settlementError,
        stackTrace: stackTrace,
        data: {'conversationId': owner.conversationId},
      );
    }
    return;
  } on _DirectRunStoppedDuringPreflight {
    if (!registry.isLatest(reservation)) return;
    final owner = _DirectConversationOwner(
      conversationId: active.id,
      location: location,
      persistenceOwnerId: persistenceOwnerId,
      sourceApi: sourceApi,
      sourceAuthSnapshot: sourceAuthSnapshot,
      sourceAuthSessionEpoch: sourceAuthSessionEpoch,
      remapEvents: remapEvents,
      openWebUiAuthSessionEpoch: ownerAuthSessionEpoch(location),
      openWebUiSyncEngine: ownerSyncEngine(location),
      unstoredOwnerScope: _directRunOwnerScopeForConversation(ref, active),
    );
    final ownerIsActive = _isDirectConversationOwnerActive(ref, owner);
    final stopped =
        (ownerIsActive
            ? (ref.read(chatMessagesProvider) as List<ChatMessage>)
                  .where((message) => message.id == assistant.id)
                  .firstOrNull
            : null) ??
        assistant;
    // Regeneration replaces the previous answer with a same-id placeholder
    // before attachment/message preflight. If that preflight is cancelled,
    // restore the completed answer rather than making the empty replacement
    // the default visible and durable version.
    final stoppedSnapshot =
        previousAssistant?.copyWith(isStreaming: false) ??
        stopped.copyWith(isStreaming: false);
    if (ownerIsActive) {
      notifier.updateMessageById(assistant.id, (_) => stoppedSnapshot);
    }
    if (location != null) {
      await _persistCompletedDirectAssistant(
        ref,
        owner: owner,
        assistant: stoppedSnapshot,
        isCurrentGeneration: () => registry.isLatest(reservation),
      );
      if (registry.isLatest(reservation) &&
          _isDirectConversationOwnerActive(ref, owner)) {
        notifier.updateMessageById(assistant.id, (_) => stoppedSnapshot);
      }
    }
    if (ownerIsActive) takeBackMark?.call();
  } catch (error) {
    DebugLogger.error(
      'regenerate-failed',
      scope: 'direct-connections/chat',
      data: {'errorType': error.runtimeType.toString()},
    );
    if (registry.isOutputFinalized(reservation)) rethrow;
    // Superseded work has no error surface to report. Propagating it would let
    // an outer id-only recovery handler attach the stale failure to the newer
    // same-id assistant generation.
    if (!registry.isLatest(reservation)) return;
    final owner = _DirectConversationOwner(
      conversationId: active.id,
      location: location,
      persistenceOwnerId: persistenceOwnerId,
      sourceApi: sourceApi,
      sourceAuthSnapshot: sourceAuthSnapshot,
      sourceAuthSessionEpoch: sourceAuthSessionEpoch,
      remapEvents: remapEvents,
      openWebUiAuthSessionEpoch: ownerAuthSessionEpoch(location),
      openWebUiSyncEngine: ownerSyncEngine(location),
      unstoredOwnerScope: _directRunOwnerScopeForConversation(ref, active),
    );
    final ownerIsActive = _isDirectConversationOwnerActive(ref, owner);
    final failed =
        (ownerIsActive
            ? (ref.read(chatMessagesProvider) as List<ChatMessage>)
                  .where((message) => message.id == assistant.id)
                  .firstOrNull
            : null) ??
        assistant;
    final failedSnapshot = failed.copyWith(
      isStreaming: false,
      error: chatMessageErrorFor(error, AnswerSource.direct(route.profile)),
    );
    if (ownerIsActive) {
      notifier.failLastStreamingAssistant(
        error,
        assistantMessageId: assistant.id,
      );
      // `failLastStreamingAssistant` releases streaming bookkeeping and may
      // synchronously enable a database-watch adoption. Reinstall the exact
      // failure snapshot and persist that same value so the earlier
      // error-free placeholder can never win this race.
      notifier.updateMessageById(assistant.id, (_) => failedSnapshot);
    }
    if (location != null) {
      await _persistCompletedDirectAssistant(
        ref,
        owner: owner,
        assistant: failedSnapshot,
        isCurrentGeneration: () => registry.isLatest(reservation),
      );
      if (registry.isLatest(reservation) &&
          _isDirectConversationOwnerActive(ref, owner)) {
        notifier.updateMessageById(assistant.id, (_) => failedSnapshot);
      }
    }
    await _announceDirectRunCompletion(
      ref,
      registry,
      reservation,
      owner: owner,
      message: failedSnapshot,
    );
    rethrow;
  } finally {
    await databaseLease?.release();
    stopIndex.untrack(initialRunKey);
    registry.releaseReservation(reservation);
  }
}

/// Replays an edited user turn in a Hermes session while retaining Conduit's
/// persisted local image/document descriptors. Reopened local documents no
/// longer have a source filesystem attachment, so sending their old opaque id
/// through the normal composer pipeline would either fail or silently drop the
/// reference text.
Future<void> regenerateEditedHermesUserMessage(
  dynamic ref, {
  required String messageId,
  required String content,
  void Function()? requireWanted,
}) async {
  final active = ref.read(activeConversationProvider) as Conversation?;
  if (!isNativeHermesConversation(active)) {
    throw StateError('The active conversation is not a Hermes session.');
  }
  final activeConversationId = conversationScopedId(active!);
  final messages = List<ChatMessage>.from(
    ref.read(chatMessagesProvider) as List<ChatMessage>,
    growable: false,
  );
  final index = messages.indexWhere(
    (message) => message.id == messageId && message.role == 'user',
  );
  if (index < 0) throw StateError('The Hermes user message was not found.');

  final original = messages[index];
  // A prompt kept off a model switch has no stored text: the edit drops the
  // note that says so, and the cut falls after the turns before it.
  final neverSent = hermesUserTurnNeverSent(messages, index);
  // The text the session stores for this turn, kept until it is replaced:
  // a retry after a replacement that failed before its cut finds the turn
  // by it.
  final storedContent = switch (original.metadata?[
    kHermesStoredUserContentKey
  ]) {
    final String stored => stored,
    _ => original.content,
  };
  final edited = original.copyWith(
    content: content,
    // The text Hermes stored for the prompt as read is the old prompt's: a
    // replayed history gives the model the edited words. The row it was
    // read from stays, and is where the edit cuts.
    metadata: <String, dynamic>{
      ...?original.metadata,
      'childrenIds': const <String>[],
      if (!neverSent) kHermesStoredUserContentKey: storedContent,
    }..remove(kHermesStoredPromptMeta),
  );
  final notifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  notifier.setMessages([...messages.sublist(0, index), edited]);
  // As the page keeps them: with the replies of runs it still holds.
  final optimisticMessages = ref.read(chatMessagesProvider)
      as List<ChatMessage>;
  try {
    await regenerateMessage(
      ref,
      content,
      null,
      // A Desktop session finds the turn to cut by the text it stored: the
      // one before any edit, or the one shown now once an edit went through.
      hermesOriginalUserContent: neverSent ? null : storedContent,
      hermesPreviousUserContent: neverSent ? null : original.content,
      hermesPromptNeverSent: neverSent,
      requireWanted: requireWanted,
    );
    requireEditTaken(ref, optimisticMessages);
    await forgetReplacedHermesStoredContent(ref, messageId: messageId);
  } catch (_) {
    // Editing is a branch operation, but the original branch must remain
    // intact when the replacement cannot even be started. Restore only while
    // our exact optimistic list still owns this storage-scoped conversation;
    // a chat switch or independent same-chat mutation wins the race.
    final current = ref.read(activeConversationProvider) as Conversation?;
    if (current != null &&
        conversationMatchesScopedId(current, activeConversationId) &&
        identical(ref.read(chatMessagesProvider), optimisticMessages)) {
      notifier.setMessages(messages);
    }
    rethrow;
  }
}

/// The texts the session may store the replayed turn [replayed] with, for
/// [hermesDesktopRewindTarget]. An edit passes both its own. Otherwise (a
/// regenerate) the text before an edit comes from the turn's metadata,
/// which an edit may not have cleared yet: the text shown is then tried
/// too. A text the chat no longer shows counts only at the turn's place, so
/// a later turn another app sent with the old text is never the one cut.
@visibleForTesting
({String? originalText, String? previousText}) hermesRewindCandidateTexts({
  required ChatMessage? replayed,
  String? originalUserContent,
  String? previousUserContent,
}) {
  final stored = switch (replayed?.metadata?[kHermesStoredUserContentKey]) {
    final String text => text,
    _ => null,
  };
  return (
    originalText: originalUserContent ?? stored,
    previousText:
        previousUserContent ??
        (originalUserContent == null && stored != null
            ? replayed?.content
            : null),
  );
}

/// Drops the text a Desktop turn was stored with before an edit
/// ([kHermesStoredUserContentKey]) once the session stores the edited text:
/// from then on it names nothing of this turn, and another app may send the
/// same text as a later one, which an edit would then cut instead. Kept when
/// the session still holds the old text at the turn's place (even if a later
/// turn holds the edited one) or cannot be read.
@visibleForTesting
Future<void> forgetReplacedHermesStoredContent(
  dynamic ref, {
  required String messageId,
}) async {
  final service = ref.read(hermesApiServiceProvider);
  final active = ref.read(activeConversationProvider) as Conversation?;
  if (service is! HermesDesktopTurnService ||
      !isNativeHermesConversation(active)) {
    return;
  }
  final sessionId = validateHermesOpaqueIdentifier(
    active!.metadata['hermesSessionId'],
  );
  if (sessionId == null) return;
  final List<Map<String, dynamic>> transcript;
  try {
    transcript = await service.getCurrentSessionMessages(sessionId);
  } catch (_) {
    return;
  }
  final current = ref.read(activeConversationProvider) as Conversation?;
  if (current == null || !isSameStoredConversation(current, active)) return;
  final messages = ref.read(chatMessagesProvider) as List<ChatMessage>;
  final index = messages.indexWhere(
    (message) => message.id == messageId && message.role == 'user',
  );
  if (index < 0 ||
      messages[index].metadata?[kHermesStoredUserContentKey] == null ||
      hermesTranscriptUserRowIndex(
            transcript: transcript,
            // What the message shows now decides, not the row it was read
            // from, which may still hold the text before the edit.
            messages: [
              for (final (place, message) in messages.indexed)
                place == index
                    ? message.copyWith(
                        metadata: {...?message.metadata}
                          ..remove(kHermesRowIdMeta),
                      )
                    : message,
            ],
            index: index,
            // The edited text is stored at the turn's own place. Out of
            // place, the same text is a turn another app sent.
            inPlaceOnly: true,
          ) ==
          null) {
    return;
  }
  (ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier)
      .updateMessageById(messageId, (message) {
        final metadata = Map<String, dynamic>.from(message.metadata ?? const {})
          ..remove(kHermesStoredUserContentKey);
        return message.copyWith(metadata: metadata);
      });
}

// Regenerate a message without duplicating its user prompt. Image replay uses
// a request-scoped force flag so it never mutates the persisted composer
// preference while provider preflight is in flight.
/// The model and column a regeneration belongs to when the answer being
/// regenerated is one of several models' answers to one prompt.
///
/// The answer keeps its column (`modelIdx`); a duplicate-model chat is told
/// apart by the column alone, and is asked of that column's model. Open
/// WebUI 0.12.5 regenerates with the model picked now instead of the one that
/// wrote the answer: so once the user picked a model ([picked]) after the turn
/// was sent, that model answers in the column. A single-model turn returns
/// null and regenerates with the picker's model as before.
///
/// [answerId] names the answer shown when it is one of the last message's
/// stored alternatives (another column's answer): that column is the one
/// regenerated.
({String modelId, int slot})? _comparisonRegenerationTarget(
  List<ChatMessage> messages, {
  ChatModelPick? picked,
  String? answerId,
}) {
  if (messages.isEmpty || messages.last.role != 'assistant') return null;
  final tail = messages.last;
  final shown = tail.versions.where((v) => v.id == answerId).firstOrNull;
  final modelId = (shown == null ? tail.model : shown.model)?.trim() ?? '';
  if (modelId.isEmpty) return null;
  for (var index = messages.length - 2; index >= 0; index--) {
    final candidate = messages[index];
    if (candidate.role != 'user') continue;
    final models = candidate.metadata?['models'];
    if (models is List && models.length > 1) {
      // A pick made once the chat held this turn's prompt applies; one made
      // before it was sent, or edited, does not. Regenerating, deleting or
      // cutting back other turns leaves the prompt's id as it was.
      final pickedSince =
          picked != null && picked.promptIds.contains(candidate.id);
      return (
        modelId: pickedSince ? picked.modelId : modelId,
        slot: shown == null ? tail.modelSlot : shown.modelIdx ?? 0,
      );
    }
    return null;
  }
  return null;
}

/// The model regenerating [answer], the answer to [question], runs on when
/// the caller names none: for one of a comparison's answers, its column's
/// own model (or the one picked in the chat since that turn was sent,
/// [picked]), as [_comparisonRegenerationTarget] keeps it; null for an
/// answer of a single-model turn, which runs on the model selected now.
///
/// [answerId] names another column's answer kept among [answer]'s
/// alternatives, as [_comparisonRegenerationTarget] takes it.
String? comparisonColumnModelId({
  required ChatMessage question,
  required ChatMessage answer,
  ChatModelPick? picked,
  String? answerId,
}) => _comparisonRegenerationTarget(
  <ChatMessage>[question, answer],
  picked: picked,
  answerId: answerId,
)?.modelId;

/// The listed model of [id], else the one in the composer when it is that
/// one, else one known by its id alone: a comparison's column model the list
/// no longer holds is still asked by its id. Never a direct model by its id
/// alone, which the server would be asked for as its own: null then.
Model? _listedModel(dynamic ref, String id) {
  final listed =
      (ref.read(modelsProvider) as AsyncValue<List<Model>>).asData?.value ??
      const <Model>[];
  final selected = ref.read(selectedModelProvider) as Model?;
  return listed.where((model) => model.id == id).firstOrNull ??
      (selected?.id == id ? selected : null) ??
      (DirectModelId.decode(id) == null ? Model(id: id, name: id) : null);
}

/// One answer of a multi-model turn (only an Open WebUI chat holds one)
/// regenerates on its own column's model, or the one picked since that turn
/// was sent, whatever the picker holds now: that column's target in
/// [conversation], whose transcript ends with [messages] (the open chat's
/// when null); null otherwise.
({String modelId, int slot})? _comparisonTargetIn(
  dynamic ref,
  Conversation? conversation, {
  List<ChatMessage>? messages,
  String? answerId,
}) {
  if (ref.read(reviewerModeProvider) == true ||
      conversation == null ||
      !conversationUsesOpenWebUiStorage(conversation)) {
    return null;
  }
  return _comparisonRegenerationTarget(
    messages ?? ref.read(chatMessagesProvider) as List<ChatMessage>,
    picked: switch (ref.read(chatModelPickProvider) as ChatModelPick?) {
      final pick? when pick.chatId == conversation.id => pick,
      _ => null,
    },
    answerId: answerId,
  );
}

/// The model regenerating [answer], the answer to [question], in the open
/// chat runs on, as [regenerateMessage] picks it: a comparison column's
/// ([_comparisonTargetIn]), else the one selected now. A column whose model
/// can no longer be found ([_listedModel]) throws [whyModelIsGone].
Model? regenerationModelFor(
  dynamic ref, {
  required ChatMessage question,
  required ChatMessage answer,
  String? answerId,
}) {
  final target = _comparisonTargetIn(
    ref,
    ref.read(activeConversationProvider) as Conversation?,
    messages: <ChatMessage>[question, answer],
    answerId: answerId,
  );
  if (target == null) return ref.read(selectedModelProvider) as Model?;
  return _listedModel(ref, target.modelId) ??
      (throw ChatBackendNotReadyException(
        whyModelIsGone(ref, target.modelId),
      ));
}

/// [_comparisonRegenerationTarget], for tests.
@visibleForTesting
({String modelId, int slot})? debugComparisonRegenerationTarget(
  List<ChatMessage> messages, {
  ChatModelPick? picked,
}) => _comparisonRegenerationTarget(messages, picked: picked);

/// Whether [model] can write another answer in [conversation] (null: a new
/// chat): a regenerate runs on the chat's own backend, so a Hermes model
/// answers again only in a Hermes chat, and a LibreChat model only in a
/// LibreChat chat. An Open WebUI chat would ask its server for either by an
/// id it does not know.
bool modelCanRegenerateIn(Conversation? conversation, Model model) {
  if (conversation == null) return true;
  if (isNativeHermesConversation(conversation)) return !isLibreChatModel(model);
  if (isLibreChatConversation(conversation)) return isLibreChatModel(model);
  return !isHermesModel(model) && !isLibreChatModel(model);
}

/// Refuses to answer [question] (null: the last) again on an Open WebUI server
/// when it has a document only this device has: the server's model cannot read
/// it.
void _refuseRegeneratingDeviceDocuments(dynamic ref, [ChatMessage? question]) {
  question ??= (ref.read(chatMessagesProvider) as List<ChatMessage>)
      .where((message) => message.role == 'user')
      .lastOrNull;
  if (question == null) return;
  if (!messageFileIds(question).any(isDeviceDocumentId)) return;
  throw const DirectFileRefusedException(
    FileRefusal(FileRefusalReason.notRegenerated),
  );
}

Future<void> regenerateMessage(
  dynamic ref,
  String userMessageContent,
  List<String>? attachments, {
  bool forceImageGeneration = false,
  bool Function()? ownsPreparationState,
  String? hermesOriginalUserContent,
  String? hermesPreviousUserContent,
  bool hermesPromptNeverSent = false,
  void Function()? requireWanted,
  String? comparisonAnswerId,
  void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,

  /// The yes the chat was taken along with, before the transcript was cut.
  EarlierMessagesYes? agreed,
}) async {
  final conversationAtRegenerationStart =
      ref.read(activeConversationProvider) as Conversation?;
  final regenerationMutationOwner = captureChatMutationOwner(
    ref,
    conversationAtRegenerationStart,
  );
  bool ownsCurrentPreparationState() {
    try {
      return ownsPreparationState?.call() ?? true;
    } catch (_) {
      return false;
    }
  }

  final reviewerMode = ref.read(reviewerModeProvider);
  final api = ref.read(apiServiceProvider);
  // Decided first, so the transport, the checks below and the model the
  // answer names all follow it, on every host.
  final comparisonTarget = _comparisonTargetIn(
    ref,
    conversationAtRegenerationStart,
    answerId: comparisonAnswerId,
  );
  final selectedModelCandidate = comparisonTarget == null
      ? turnModelNow(ref, agreed)
      : _listedModel(ref, comparisonTarget.modelId);
  final choices = agreed?._takenChoices;
  // Admitted with the account and model this regeneration started under. The
  // request below drops it if a terminal turns out to be part of it.
  final codeInterpreterAtRegenerationStart =
      choices?.codeInterpreter ??
      ref.read(codeInterpreterEnabledProvider) == true &&
          selectedModelCandidate != null &&
          _codeInterpreterBlockForModel(ref, selectedModelCandidate) == null;
  final usesHermesAtRegenerationStart =
      !reviewerMode &&
      selectedModelCandidate != null &&
      usesHermesTransportForRegeneration(
        selectedModel: selectedModelCandidate,
        activeConversation: conversationAtRegenerationStart,
      );
  final HermesConfigController? hermesConfigController =
      usesHermesAtRegenerationStart
      ? ref.read(hermesConfigProvider.notifier)
      : null;
  final int? hermesConfigAdmission = hermesConfigController
      ?.captureSessionActionAdmission();
  if (usesHermesAtRegenerationStart && hermesConfigAdmission == null) return;
  final HermesBackendService? hermesServiceGeneration =
      usesHermesAtRegenerationStart ? ref.read(hermesApiServiceProvider) : null;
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
  if (!ownsCurrentPreparationState()) {
    return;
  }
  if (!chatMutationTokenStillActive(ref, regenerationMutationOwner)) {
    throw StateError('The conversation changed while preparing regeneration.');
  }
  if (usesHermesAtRegenerationStart &&
      (!hermesConfigController!.sessionActionAdmissionIsCurrent(
            hermesConfigAdmission!,
          ) ||
          !identical(
            ref.read(hermesApiServiceProvider),
            hermesServiceGeneration,
          ))) {
    return;
  }

  // Standalone transports do not require an OpenWebUI API. Reserved direct
  // identities still fail closed unless this exact model object has a current
  // registry binding.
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
  Model selectedModel = selectedModelCandidate!;
  var serverModelId = openWebUiDirectRoute == null
      ? selectedModel.id
      : _openWebUiDirectWireModelId(openWebUiDirectRoute);

  var activeConversation = ref.read(activeConversationProvider);
  if (!isModelCompatibleWithConversation(
    conversation: activeConversation,
    hasTrustedDirectBinding: directRoute != null,
  )) {
    throw const ChatBackendNotReadyException(
      ChatBackendNotReady.directChatOtherModel,
    );
  }
  if (earlierMessagesNotSent(ref, model: selectedModel) case final earlier?) {
    throw EarlierMessagesNotSent(earlier);
  }
  if (!reviewerMode &&
      !modelCanRegenerateIn(activeConversation, selectedModel)) {
    throw const ChatBackendNotReadyException(
      ChatBackendNotReady.modelCannotAnswer,
    );
  }
  if (!reviewerMode &&
      usesHermesTransportForRegeneration(
        selectedModel: selectedModel,
        activeConversation: activeConversation,
      )) {
    await _regenerateHermesMessage(
      ref,
      selectedModel: selectedModel,
      input: userMessageContent,
      configController: hermesConfigController!,
      configAdmission: hermesConfigAdmission!,
      serviceGeneration: hermesServiceGeneration,
      originalUserContent: hermesOriginalUserContent,
      previousUserContent: hermesPreviousUserContent,
      promptNeverSent: hermesPromptNeverSent,
      requireWanted: requireWanted,
    );
    return;
  }
  if (!reviewerMode &&
      usesLibreChatTransportForRegeneration(
        activeConversation,
        selectedModel,
      )) {
    if (!isLibreChatModel(selectedModel)) {
      throw StateError(
        'A LibreChat chat continues only with a LibreChat model.',
      );
    }
    await _regenerateLibreChatMessage(ref, model: selectedModel);
    return;
  }
  if (activeConversation == null) {
    throw Exception('No active conversation');
  }
  if (!reviewerMode && directRoute != null) {
    await _regenerateDirectMessage(ref, route: directRoute);
    return;
  }
  _refuseRegeneratingDeviceDocuments(ref);
  if (!reviewerMode) await _requireServerHasChat(ref, regenerationMutationOwner);
  if (!ownsCurrentPreparationState()) return;
  activeConversation = ref.read(activeConversationProvider);
  final regenerationOwner = captureOpenWebUiCompletionOwner(
    ref,
    chatId: activeConversation.id,
    api: api,
  );
  ChatSendPlaceholderHandle? regenerationPlaceholder;
  var regenerationPlaceholderWasEstablished = false;
  ChatCompletionSession? submittedSession;
  void stopSubmittedTasks(ChatCompletionSession? session) => unawaited(
    _stopRequestTasksQuietly(
      api,
      administrator: _maySingleTasksBeStopped(ref),
      taskIds: [?session?.taskId],
      session: regenerationOwner.authSnapshot,
    ),
  );
  void requireRegenerationOwner() {
    final activeChatId = activeOpenWebUiChatIdForMutation(
      ref,
      regenerationOwner,
    );
    if (activeChatId == null) {
      throw StateError('The conversation changed while regenerating.');
    }
    regenerationOwner.chatId = activeChatId;
  }

  // In reviewer mode, simulate response
  if (reviewerMode) {
    final assistantMessage = ChatMessage(
      id: const Uuid().v4(),
      role: 'assistant',
      content: '',
      timestamp: DateTime.now(),
      model: selectedModel.id,
      isStreaming: true,
      metadata: {'modelName': selectedModel.name},
    );
    ref.read(chatMessagesProvider.notifier).addMessage(assistantMessage);

    // Helpers defined above

    // Use canned response for regeneration
    final responseText = ReviewerModeService.generateResponse(
      userMessage: userMessageContent,
    );

    // Simulate streaming response
    final words = responseText.split(' ');
    for (final word in words) {
      await Future.delayed(const Duration(milliseconds: 40));
      if (!chatMutationTokenStillActive(ref, regenerationMutationOwner)) {
        return;
      }
      ref.read(chatMessagesProvider.notifier).appendToLastMessage('$word ');
    }

    if (!chatMutationTokenStillActive(ref, regenerationMutationOwner)) return;
    ref.read(chatMessagesProvider.notifier).finishStreaming();
    await _saveConversationLocally(ref);
    return;
  }

  // For real API, proceed with regeneration using existing conversation messages
  try {
    // Picked once: the settings are read for these, and one picked during the
    // waits below could be gone from the server.
    final selectedToolIds =
        choices?.toolIds ?? ref.read(selectedToolIdsProvider) as List<String>;
    final terminalIdForApi = terminalIdForModelRequest(
      selectedModel,
      selectedTerminalId: choices != null
          ? choices.terminalId
          : ref.read(selectedTerminalIdProvider) as String?,
    );
    final turnUserSettings =
        agreed?._takenSettings ??
        await _TurnUserSettings.read(
      ref,
      first: () => api!.getUserSettings(),
      toolIds: selectedToolIds,
      terminalId: terminalIdForApi,
      refusesLater: true,
    );
    final userSettingsData = turnUserSettings.values;
    final userSystemPrompt = _extractSystemPromptFromSettings(userSettingsData);
    if (!ownsCurrentPreparationState()) return;
    requireRegenerationOwner();

    // The chat's own settings, read through the owner captured above so a
    // regenerated (or historical) turn is sent like the original was.
    final turnSettings = await _resolveOpenWebUiTurnSettings(
      regenerationOwner,
      conversation: activeConversation,
      pickerReasoningEffort: choices != null
          ? choices.reasoningEffort
          : reasoningEffortForModel(ref.read, selectedModel),
    );
    if (!ownsCurrentPreparationState()) return;
    requireRegenerationOwner();

    // Include selected tool ids so provider-native tool calling is triggered
    final toolIdsForApi = _extractToolIdsForApi(selectedToolIds);
    // Include selected filter ids (toggle filters enabled by user)
    final selectedFilterIds =
        choices?.filterIds ?? selectedFilterIdsForModel(ref, selectedModel);
    // Get conversation history for context, skipping archived variants that are
    // kept locally only for the version switcher.
    final List<ChatMessage> messages = ref.read(chatMessagesProvider);
    final List<Map<String, dynamic>> conversationMessages =
        <Map<String, dynamic>>[];
    final isTemporary = isTemporaryChat(activeConversation.id);
    var lastUserIndex = -1;
    for (var index = messages.length - 1; index >= 0; index--) {
      if (messages[index].role == 'user') {
        lastUserIndex = index;
        break;
      }
    }

    for (int i = 0; i < messages.length; i++) {
      final msg = messages[i];
      if (_isArchivedAssistantVariant(msg)) {
        continue;
      }
      if (_shouldIncludeConversationHistoryMessage(msg)) {
        final cleaned = outboundProviderReplayText(msg);

        // Prefer provided attachments for the last user message; otherwise use message attachments
        final bool isLastUser = i == lastUserIndex && msg.role == 'user';
        final List<String> messageAttachments =
            (isLastUser && (attachments != null && attachments.isNotEmpty))
            ? List<String>.from(attachments)
            : (msg.attachmentIds ?? const <String>[]);

        // Only a temporary chat's request keeps its history
        // ([_buildChatCompletionMessages]), so only there are images fetched.
        if (messageAttachments.isNotEmpty && isTemporary) {
          final messageMap = await _buildMessagePayloadWithAttachments(
            api: api,
            role: msg.role,
            cleanedText: cleaned,
            attachmentIds: messageAttachments,
          );
          if (!ownsCurrentPreparationState()) return;
          requireRegenerationOwner();
          if (msg.files != null && msg.files!.isNotEmpty) {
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
          conversationMessages.add({...messageMap, ..._summaryPlaceFor(ref, msg)});
        } else {
          conversationMessages.add({
            'role': msg.role,
            'content': cleaned,
            if (msg.files != null) 'files': msg.files,
            if (msg.output != null) 'output': msg.output,
            ..._summaryPlaceFor(ref, msg),
          });
        }
      }
    }

    _insertOpenWebUiSystemMessage(
      conversationMessages,
      chatParams: turnSettings.chatParams,
      legacyChatSystem: activeConversation.systemPrompt,
      globalSystem: userSystemPrompt,
    );
    final requestMessages = _buildChatCompletionMessages(
      conversationMessages: conversationMessages,
      isTemporary: isTemporary,
    );
    if (!ownsCurrentPreparationState()) return;
    requireRegenerationOwner();

    // Pre-seed assistant skeleton and persist chain; always use a new id so
    // server history can branch like OpenWebUI.
    final assistantMessageId = const Uuid().v4();
    final regenerationAttemptId = const Uuid().v4();
    final regenerationPlaceholderForAttempt = ChatSendPlaceholderHandle._(
      assistantMessageId: assistantMessageId,
      mutationOwner: regenerationMutationOwner,
      regenerationAttemptId: regenerationAttemptId,
    );
    regenerationPlaceholder = regenerationPlaceholderForAttempt;
    onAssistantPlaceholderCreated?.call(regenerationPlaceholderForAttempt);
    bool ownsLiveRegenerationPlaceholder() {
      try {
        final activeChatId = activeOpenWebUiChatIdForMutation(
          ref,
          regenerationOwner,
        );
        if (activeChatId == null) return false;
        // Keep the request destination synchronized with an in-place local ->
        // remote OpenWebUI id remap that lands during any preflight await.
        regenerationOwner.chatId = activeChatId;
        return _tailOwnedOpenWebUiRegenerationPlaceholder(
              ref,
              regenerationPlaceholderForAttempt,
            ) !=
            null;
      } catch (_) {
        return false;
      }
    }

    // A new attempt for the same answer: a Stop of an earlier one is over.
    api?.beginSend(assistantMessageId);
    await _preseedAssistantAndPersist(
      ref,
      existingAssistantId: assistantMessageId,
      modelId: selectedModel.id,
      modelName: selectedModel.name,
      placeholderMetadata: <String, dynamic>{
        _openWebUiRegenerationAttemptMetadataKey: regenerationAttemptId,
        if (comparisonTarget != null)
          kMessageModelIdxMetadataKey: comparisonTarget.slot,
        ...tetherAnswerRecord(selectedModel),
      },
    );
    regenerationPlaceholderWasEstablished = true;
    final viaTether = _answerRecordsViaTether(
      ref.read(chatMessagesProvider) as List<ChatMessage>,
      assistantMessageId,
    );
    if (!ownsLiveRegenerationPlaceholder()) {
      _clearOpenWebUiRegenerationAttemptMarker(
        ref,
        regenerationPlaceholderForAttempt,
      );
      return;
    }

    // Attach previous assistant as a version snapshot to the new assistant
    try {
      final msgs = ref.read(chatMessagesProvider);
      if (msgs.length >= 2) {
        final prev = msgs[msgs.length - 2];
        final last = msgs.last;
        if (prev.role == 'assistant' && last.id == assistantMessageId) {
          (ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier)
              .updateLastMessageWithFunction(
                (ChatMessage m) =>
                    m.copyWith(versions: _buildReplayVersions(prev)),
              );
        }
      }
    } catch (_) {}

    // The composer's switches, as far as the model that answers has them.
    final webSearchEnabled =
        choices?.webSearch ??
        ref.read(webSearchEnabledProvider) &&
            webSearchAvailableFor(ref.read, selectedModel);
    final imageGenerationEnabled = forceImageGeneration
        ? imageRetryAvailableFor(ref.read, selectedModel)
        : choices?.imageGeneration ??
              ref.read(imageGenerationEnabledProvider) &&
                  imageGenerationAvailableFor(ref.read, selectedModel);

    final modelItem = _buildLocalModelItem(
      selectedModel,
      trustedDirectBinding: openWebUiDirectRoute?.binding,
      wireModelId: serverModelId,
    );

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
      throw const TemporaryChatNeedsConnectionException();
    }
    if (isTemporary && socketSessionId != null) {
      regenerationOwner.chatId = await _temporaryChatIdForSession(
        ref,
        api: api!,
        chatId: regenerationOwner.chatId,
        sessionId: socketSessionId,
        unknownToServer: false,
      );
    }
    if (!ownsLiveRegenerationPlaceholder()) {
      _clearOpenWebUiRegenerationAttemptMarker(
        ref,
        regenerationPlaceholderForAttempt,
      );
      return;
    }

    turnUserSettings.require();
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
    if (!ownsLiveRegenerationPlaceholder()) {
      _clearOpenWebUiRegenerationAttemptMarker(
        ref,
        regenerationPlaceholderForAttempt,
      );
      return;
    }
    final codeInterpreterEnabled =
        codeInterpreterAtRegenerationStart && terminalIdForApi == null;

    // Background tasks should follow backend-synced user settings instead of
    // forcing local defaults.
    bool shouldGenerateTitle = false;
    if (!isTemporary) {
      try {
        final conv = ref.read(activeConversationProvider);
        final nonSystemCount = conversationMessages
            .where((m) => (m['role']?.toString() ?? '') != 'system')
            .length;
        shouldGenerateTitle =
            (conv == null) ||
            ((conv.title == 'New Chat' || (conv.title.isEmpty)) &&
                nonSystemCount == 1);
      } catch (_) {}
    }

    Map<String, dynamic> bgTasks() => turnUserSettings.backgroundTasks(
      shouldGenerateTitle: shouldGenerateTitle,
      webSearchEnabled: webSearchEnabled,
      imageGenerationEnabled: imageGenerationEnabled,
    );

    final bool isBackgroundToolsFlowPre =
        toolIdsForApi.isNotEmpty ||
        terminalIdForApi != null ||
        (toolServers != null && toolServers.isNotEmpty);
    final bool isBackgroundWebSearchPre = webSearchEnabled;

    // Find the last user message ID for proper parent linking
    String? lastUserMessageId;
    for (int i = messages.length - 1; i >= 0; i--) {
      if (messages[i].role == 'user') {
        lastUserMessageId = messages[i].id;
        break;
      }
    }

    // Build template variables (same as _sendMessageInternal)
    Map<String, dynamic>? promptVars2;
    Map<String, dynamic>? parentMsgMap;
    try {
      promptVars2 = await _buildOpenWebUiPromptVariablesForRequest(
        ref,
        now: DateTime.now(),
        turn: turnUserSettings,
        prompts: _openWebUiRequestPrompts(
          requestMessages,
          models: <Model?>[selectedModel],
        ),
      );
    } catch (_) {}

    try {
      parentMsgMap = _buildOpenWebUiUserMessage(
        messages: messages,
        userMessageId: lastUserMessageId,
        modelId: serverModelId,
        assistantChildMessageId: assistantMessageId,
        useModelIdForModels: openWebUiDirectRoute != null,
      );
    } catch (_) {}
    // Open WebUI holds a regeneration under a reply still running as it holds
    // a new message, and answers the held copy under new ids: an answer the
    // question has would be left behind. Such a regeneration names the
    // answer it asks for, which the server never holds; one whose question
    // has none yet waits as a send does if held. Null when it has one.
    final questionId = parentMsgMap?['id']?.toString() ?? lastUserMessageId;
    final earlierHolds = isTemporary
        ? const <String>{}
        : await _heldQuestionEarlierHolds(
            ref,
            regenerationOwner,
            questionId: questionId,
            placeholderId: assistantMessageId,
          );
    if (!ownsLiveRegenerationPlaceholder()) {
      _clearOpenWebUiRegenerationAttemptMarker(
        ref,
        regenerationPlaceholderForAttempt,
      );
      return;
    }

    // Start buffering socket events before sending to avoid timing races.
    // Include session/message aliases because some early taskSocket events are
    // emitted before the handler attaches and may not carry chat_id yet.
    final regenSocketService = socketService;
    final bufferedChatId = regenerationOwner.chatId;
    regenSocketService?.startBuffering(
      bufferedChatId,
      sessionId: socketSessionId,
      messageId: assistantMessageId,
    );

    try {
      if (!ownsLiveRegenerationPlaceholder()) {
        _clearOpenWebUiRegenerationAttemptMarker(
          ref,
          regenerationPlaceholderForAttempt,
        );
        return;
      }
      _admitPersonalToolServers(
        regenSocketService,
        sessionId: socketSessionId,
        chatId: regenerationOwner.chatId,
        messageId: assistantMessageId,
        admitted: admittedToolServers,
      );
      // Use transport-aware session dispatch
      final ChatCompletionSession session;
      regenerationPlaceholderForAttempt._beginStoring();
      try {
        session = await api!.sendMessageSession(
          messages: requestMessages,
          model: serverModelId,
          conversationId: regenerationOwner.chatId,
          folderId: folderId,
          terminalId: terminalIdForApi,
          toolIds: toolIdsForApi.isNotEmpty ? toolIdsForApi : null,
          filterIds: selectedFilterIds.isNotEmpty ? selectedFilterIds : null,
          enableWebSearch: webSearchEnabled,
          enableImageGeneration: imageGenerationEnabled,
          enableCodeInterpreter: codeInterpreterEnabled,
          modelItem: modelItem,
          sessionIdOverride: socketSessionId,
          toolServers: toolServers,
          backgroundTasks: bgTasks,
          responseMessageId: assistantMessageId,
          userSettings: userSettingsData,
          chatParams: turnSettings.chatParams,
          reasoningEffort: turnSettings.reasoningEffort,
          parentId: parentMsgMap?['parentId']?.toString(),
          userMessage: parentMsgMap,
          variables: promptVars2,
          files: _extractTopLevelRequestFiles(parentMsgMap),
          // Only this one answer is asked for again, in its own column.
          messageIds: comparisonTarget == null
              ? null
              : [
                  ChatCompletionTarget(
                    modelId: serverModelId,
                    messageId: assistantMessageId,
                    modelIdx: comparisonTarget.slot,
                  ),
                ],
          viaTether: viaTether,
          regenerationMessageId: earlierHolds == null
              ? assistantMessageId
              : null,
          authSnapshot: regenerationOwner.authSnapshot,
        );
      } on ChatCompletionHeld {
        // Regenerated under a reply still running (on another device): the
        // server holds the question, and answers it once that reply ends
        // only while nothing answers it. One with an answer of its own, held
        // by a server not known to read what it names, fails as any
        // regeneration does, and keeps that answer here.
        if (earlierHolds == null) rethrow;
        regenerationPlaceholderForAttempt.accepted = true;
        await settleHeldOpenWebUiCompletion(
          ref,
          api: api,
          owner: regenerationOwner,
          questionId: questionId,
          assistantMessageIds: [assistantMessageId],
          earlierHoldIds: earlierHolds,
        );
        return;
      }
      submittedSession = session;
      regenerationPlaceholderForAttempt.accepted = true;

      // Stop/replacement can race the completion POST itself. The request may
      // now own a remote task, but it must never attach that task to a row the
      // user already stopped or another mutation replaced.
      if (_openWebUiRegenerationPlaceholderOwnerIsActive(
            ref,
            regenerationPlaceholderForAttempt,
          ) &&
          !ownsLiveRegenerationPlaceholder()) {
        await _abortQuietly(session);
        stopSubmittedTasks(session);
        _clearOpenWebUiRegenerationAttemptMarker(
          ref,
          regenerationPlaceholderForAttempt,
        );
        return;
      }

      regenerationOwner.chatId = await resolveOpenWebUiCompletionChatId(
        ref,
        owner: regenerationOwner,
        assistantMessageId: assistantMessageId,
      );
      final activeOwnerChatId = activeOpenWebUiChatIdForMutation(
        ref,
        regenerationOwner,
      );
      if (activeOwnerChatId == null) {
        DebugLogger.log(
          'regeneration-owner-changed-after-submit',
          scope: 'chat/completion',
          data: {
            'chatId': regenerationOwner.chatId,
            'assistantMessageId': assistantMessageId,
          },
        );
        if (isTemporary) {
          await _abortQuietly(session);
        } else {
          await _finishSubmittedOpenWebUiCompletionHeadlessly(
            ref,
            session: session,
            owner: regenerationOwner,
            assistantMessageId: assistantMessageId,
            // Regeneration is an inline request, not a replayable outbox op.
            requireDurableSubmittedMarker: false,
            viaTether: viaTether,
          );
        }
        return;
      }
      regenerationOwner.chatId = activeOwnerChatId;
      if (!ownsLiveRegenerationPlaceholder()) {
        await _abortQuietly(session);
        stopSubmittedTasks(session);
        _clearOpenWebUiRegenerationAttemptMarker(
          ref,
          regenerationPlaceholderForAttempt,
        );
        return;
      }

      final modelUsesReasoning = _modelUsesReasoning(selectedModel.id);

      final bool isBackgroundFlow =
          isBackgroundToolsFlowPre ||
          isBackgroundWebSearchPre ||
          imageGenerationEnabled ||
          codeInterpreterEnabled ||
          turnUserSettings.asksForTasks;

      final attached = await dispatchChatTransport(
        ref: ref,
        session: session,
        assistantMessageId: assistantMessageId,
        modelId: serverModelId,
        modelItem: modelItem,
        activeConversationId: regenerationOwner.chatId,
        api: api!,
        socketService: socketService,
        workerManager: ref.read(workerManagerProvider),
        webSearchEnabled: webSearchEnabled,
        imageGenerationEnabled: imageGenerationEnabled,
        isBackgroundFlow: isBackgroundFlow,
        modelUsesReasoning: modelUsesReasoning,
        toolsEnabled:
            toolIdsForApi.isNotEmpty ||
            terminalIdForApi != null ||
            (toolServers != null && toolServers.isNotEmpty) ||
            imageGenerationEnabled ||
            codeInterpreterEnabled,
        isTemporary: isTemporary,
        filterIds: selectedFilterIds.isNotEmpty ? selectedFilterIds : null,
        ownsActiveConversation: () =>
            activeOpenWebUiChatIdForMutation(ref, regenerationOwner) != null,
        ownsPendingPlaceholder: ownsLiveRegenerationPlaceholder,
        viaTether: viaTether,
      );
      if (!attached) {
        final ownerIsStillActive =
            activeOpenWebUiChatIdForMutation(ref, regenerationOwner) != null;
        if (ownerIsStillActive && !ownsLiveRegenerationPlaceholder()) {
          await _abortQuietly(session);
          stopSubmittedTasks(session);
          _clearOpenWebUiRegenerationAttemptMarker(
            ref,
            regenerationPlaceholderForAttempt,
          );
        } else if (isTemporary) {
          await _abortQuietly(session);
        } else {
          await _finishSubmittedOpenWebUiCompletionHeadlessly(
            ref,
            session: session,
            owner: regenerationOwner,
            assistantMessageId: assistantMessageId,
            requireDurableSubmittedMarker: false,
            viaTether: viaTether,
          );
        }
      } else {
        _clearOpenWebUiRegenerationAttemptMarker(
          ref,
          regenerationPlaceholderForAttempt,
        );
      }
    } finally {
      regenSocketService?.stopBuffering(
        bufferedChatId,
        sessionId: socketSessionId,
        messageId: assistantMessageId,
      );
    }
    return;
  } catch (error, stackTrace) {
    final session = submittedSession;
    if (session != null) {
      await _abortQuietly(session);
    }
    stopSubmittedTasks(session);
    final placeholder = regenerationPlaceholder;
    if (regenerationPlaceholderWasEstablished &&
        placeholder != null &&
        _openWebUiRegenerationPlaceholderOwnerIsActive(ref, placeholder) &&
        _ownedMarkedOpenWebUiRegenerationPlaceholder(ref, placeholder) ==
            null) {
      // Stop or exact replacement revoked this attempt while an awaited
      // preflight/request was failing. That stale failure has no UI owner and
      // must not escape into the historical rollback path.
      _clearOpenWebUiRegenerationAttemptMarker(ref, placeholder);
      return;
    }
    _settleFailedOpenWebUiRegeneration(
      ref: ref,
      api: api,
      error: error,
      placeholder: regenerationPlaceholder,
      submittedTaskId: session?.taskId,
      authSnapshot: regenerationOwner.authSnapshot,
    );
    Error.throwWithStackTrace(error, stackTrace);
  }
}

const String _openWebUiRegenerationAttemptMetadataKey =
    'conduitOpenWebUiRegenerationAttemptId';

bool _openWebUiRegenerationPlaceholderOwnerIsActive(
  dynamic ref,
  ChatSendPlaceholderHandle placeholder,
) {
  try {
    final active = ref.read(activeConversationProvider) as Conversation?;
    placeholder._followOpenWebUiRemap(
      ref.read(activeConversationInPlaceRemapProvider),
      active,
    );
    return placeholder._owns(ref, active);
  } catch (_) {
    return false;
  }
}

/// Finds the still-streaming row minted by this exact regeneration attempt,
/// regardless of its list position. Failure settlement uses this predicate so
/// a late setup error can mark its own non-tail row without touching a newer
/// assistant.
ChatMessage? _ownedMarkedOpenWebUiRegenerationPlaceholder(
  dynamic ref,
  ChatSendPlaceholderHandle placeholder,
) {
  if (!_openWebUiRegenerationPlaceholderOwnerIsActive(ref, placeholder)) {
    return null;
  }
  final attemptId = placeholder._regenerationAttemptId;
  if (attemptId == null || attemptId.isEmpty) return null;
  try {
    final messages = ref.read(chatMessagesProvider) as List<ChatMessage>;
    return messages
        .where(
          (message) =>
              message.id == placeholder.assistantMessageId &&
              message.role == 'assistant' &&
              message.isStreaming &&
              message.metadata?[_openWebUiRegenerationAttemptMetadataKey] ==
                  attemptId,
        )
        .firstOrNull;
  } catch (_) {
    return null;
  }
}

/// Dispatch callbacks in the shared OpenWebUI transport are tail-based.
/// Therefore transport admission is stricter than failure settlement: the
/// exact marked row must also be the current list tail.
ChatMessage? _tailOwnedOpenWebUiRegenerationPlaceholder(
  dynamic ref,
  ChatSendPlaceholderHandle placeholder,
) {
  final owned = _ownedMarkedOpenWebUiRegenerationPlaceholder(ref, placeholder);
  if (owned == null) return null;
  try {
    final messages = ref.read(chatMessagesProvider) as List<ChatMessage>;
    return identical(messages.lastOrNull, owned) ? owned : null;
  } catch (_) {
    return null;
  }
}

void _clearOpenWebUiRegenerationAttemptMarker(
  dynamic ref,
  ChatSendPlaceholderHandle placeholder,
) {
  final attemptId = placeholder._regenerationAttemptId;
  if (attemptId == null || attemptId.isEmpty) return;
  _clearOpenWebUiRegenerationAttemptMarkerById(
    ref,
    assistantMessageId: placeholder.assistantMessageId,
    attemptId: attemptId,
  );
}

void _clearOpenWebUiRegenerationAttemptMarkerById(
  dynamic ref, {
  required String assistantMessageId,
  required String attemptId,
}) {
  try {
    (ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier)
        .updateMessageById(assistantMessageId, (message) {
          if (message.metadata?[_openWebUiRegenerationAttemptMetadataKey] !=
              attemptId) {
            return message;
          }
          final metadata = Map<String, dynamic>.from(message.metadata!);
          metadata.remove(_openWebUiRegenerationAttemptMetadataKey);
          return message.copyWith(metadata: metadata.isEmpty ? null : metadata);
        });
  } catch (_) {
    // Attempt metadata is advisory cleanup. Disposal/navigation must not turn
    // a successfully stopped or attached transport into a send failure.
  }
}

/// Settles only the OpenWebUI placeholder minted by one regeneration attempt.
///
/// A later turn may already be streaming in the same conversation when this
/// failure arrives. The owner-bound handle and message id prevent that late
/// failure from stopping, finalizing, or attaching an error to the newer turn.
void _settleFailedOpenWebUiRegeneration({
  required dynamic ref,
  required ApiService? api,
  required Object error,
  required ChatSendPlaceholderHandle? placeholder,
  required String? submittedTaskId,
  required ApiAuthSnapshot? authSnapshot,
}) {
  if (placeholder == null) return;
  final ownedAssistant = _ownedMarkedOpenWebUiRegenerationPlaceholder(
    ref,
    placeholder,
  );
  if (ownedAssistant == null) return;

  // Never use the chat-wide task fallback here: a newer generation can be
  // active in this same conversation. Cancel only handles uniquely bound to
  // this assistant/session and leave an unaddressable remote task alone.
  final metadata = ownedAssistant.metadata;
  if (metadata?['transport'] == 'httpStream' ||
      metadata?['hasActiveAbortHandle'] == true) {
    api?.cancelStreamingMessage(ownedAssistant.id);
  }
  final metadataTaskId = metadata?['taskId']?.toString();
  if (metadataTaskId != null && metadataTaskId != submittedTaskId) {
    unawaited(
      _stopRequestTasksQuietly(
        api,
        administrator: _maySingleTasksBeStopped(ref),
        taskIds: [metadataTaskId],
        session: authSnapshot,
      ),
    );
  }
  (ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier)
      .failLastStreamingAssistant(
        error,
        assistantMessageId: placeholder.assistantMessageId,
      );
  _clearOpenWebUiRegenerationAttemptMarker(ref, placeholder);
}
