part of 'chat_providers.dart';

/// Drives the EXISTING streaming pipeline for a turn whose rows already exist
/// (the user message + assistant placeholder are in the DB and loaded into
/// `chatMessagesProvider`). The SHARED streaming tail used by both the queued
/// completion runner (Wiring D) and — over time — the interactive send paths,
/// so there is exactly ONE `sendMessageSession`/`dispatchChatTransport`
/// dispatch path.
///
/// It rebuilds `requestMessages` LIVE from `chatMessagesProvider` rows (never
/// snapshots), passes [assistantMessageId] as `responseMessageId` (load-bearing
/// for the R8 one-row-per-turn guarantee), and does NOT mint a new assistant id
/// nor re-add the user message. Caller has already ensured the placeholder is
/// the last message and marked streaming (via [_preseedAssistantAndPersist]).
Future<void> runQueuedCompletion(
  dynamic ref, {
  required String chatId,
  required String assistantMessageId,
  required String model,
  List<String> toolIds = const <String>[],
  List<String> filterIds = const <String>[],
  String? terminalId,
  bool enableWebSearch = false,
  bool enableImageGeneration = false,
  bool enableCodeInterpreter = false,
  bool isVoiceMode = false,
  String? sessionIdOverride,
  OpenWebUiCompletionOwner? completionOwner,
  OpenWebUiChatSettingsSnapshot? chatSettings,
  bool askToQueue = false,
}) async {
  final api = ref.read(apiServiceProvider);
  if (api == null) {
    throw StateError('runQueuedCompletion requires an API service');
  }
  api.beginSend(assistantMessageId, adopt: true);
  final selectedModel = ref.read(selectedModelProvider);
  // Empty model => fall back to the selected default model (mirrors the
  // migrator's empty-model contract). A still-empty model is a hard error.
  final effectiveModelId = model.isNotEmpty ? model : (selectedModel?.id ?? '');
  final effectiveModelName = selectedModel?.id == effectiveModelId
      ? selectedModel?.name
      : null;
  if (effectiveModelId.isEmpty) {
    throw StateError('runQueuedCompletion has no model to send');
  }

  final owner =
      completionOwner ??
      captureOpenWebUiCompletionOwner(ref, chatId: chatId, api: api);
  void requireActiveOwner() {
    final activeChatId = activeOpenWebUiChatIdForMutation(ref, owner);
    if (activeChatId == null) {
      throw _QueuedCompletionDeferred(
        'runQueuedCompletion: chat $chatId is not active',
      );
    }
    owner.chatId = activeChatId;
  }

  // The caller (runner) activates the chat before driving; a mismatch means
  // the active chat changed under us — let the op retry on a later drain.
  requireActiveOwner();
  final activeConversation = ref.read(activeConversationProvider);

  final turnUserSettings = await _TurnUserSettings.read(
    ref,
    first: () => api.getUserSettings(),
    toolIds: toolIds,
    terminalId: terminalId,
    stored: true,
    stillOwned: requireActiveOwner,
  );
  final userSettingsData = turnUserSettings.values;
  final userSystemPrompt = _extractSystemPromptFromSettings(userSettingsData);
  requireActiveOwner();

  // A turn admitted with the interpreter is sent only while the server still
  // runs it for this account; otherwise it is settled with the reason.
  if (enableCodeInterpreter) {
    final unsupported = await _recheckCodeInterpreterForCompletion(
      ref,
      api: api,
      requireCurrentOwner: requireActiveOwner,
      modelId: effectiveModelId,
      terminalId: terminalId,
    );
    if (unsupported != null) {
      await _rejectUnsupportedCodeInterpreter(
        ref,
        owner: owner,
        assistantMessageId: assistantMessageId,
        reason: unsupported,
        live: true,
      );
    }
  }

  // The admission snapshot, when the op carries one, is the whole truth for
  // the chat's own settings and, from version 2, for the global defaults and
  // system message too; an older op reads the chat's stored params and the
  // current globals.
  final turnSettings = await _resolveOpenWebUiTurnSettings(
    owner,
    conversation: activeConversation,
    snapshot: chatSettings,
    pickerReasoningEffort:
        selectedModel != null && selectedModel.id == effectiveModelId
        ? reasoningEffortForModel(ref.read, selectedModel)
        : null,
  );
  requireActiveOwner();

  final toolIdsForApi = _extractToolIdsForApi(toolIds);
  final selectedFilterIds = filterIds;

  // Rebuild the conversation history LIVE from the loaded rows (§3.iii).
  final List<ChatMessage> messages = messagesThroughAnswers(
    ref.read(chatMessagesProvider),
    {assistantMessageId},
  );
  final isTemporary = isTemporaryChat(activeConversation.id);
  final requestMessages = await _buildCompletionRequestMessages(
    api: api,
    messages: messages,
    chatParams: turnSettings.chatParams,
    baseline: turnSettings.baseline,
    conversationSystemPrompt: activeConversation.systemPrompt,
    userSystemPrompt: userSystemPrompt,
    isTemporary: isTemporary,
  );
  requireActiveOwner();

  if (api.sendStopped(assistantMessageId)) {
    await settleStoppedOpenWebUiCompletion(
      ref,
      api: api,
      owner: owner,
      assistantMessageIds: [assistantMessageId],
    );
    return;
  }

  // Recorded on the answer's row when the turn was admitted with its model
  // picked; the model list may not have that device now.
  final viaTether = await _storedAnswerViaTether(owner, assistantMessageId);
  requireActiveOwner();

  // Ensure the (already-existing) assistant placeholder is loaded + streaming.
  await _preseedAssistantAndPersist(
    ref,
    existingAssistantId: assistantMessageId,
    modelId: effectiveModelId,
    modelName: effectiveModelName,
    placeholderMetadata: <String, dynamic>{
      if (viaTether) kCompletionViaTetherKey: true,
    },
  );
  requireActiveOwner();

  final Map<String, dynamic> modelItem =
      (selectedModel != null && selectedModel.id == effectiveModelId)
      ? _buildLocalModelItem(selectedModel)
      : <String, dynamic>{'id': effectiveModelId, 'name': effectiveModelId};
  final socketService = _readOpenWebUiSocketForApi(ref, api);
  final socketSessionId =
      sessionIdOverride ?? await _ensureConnectedSocketSessionId(socketService);
  requireActiveOwner();

  final admittedToolServers = <PersonalToolAdmission>[];
  final toolServers = await _resolveToolServersForRequest(
    ref,
    api: api,
    turn: turnUserSettings,
    selectedToolIds: toolIds,
    inOpenChat: true,
    admitted: admittedToolServers,
  );
  var titleGiven = false;
  requireActiveOwner();

  Map<String, dynamic> bgTasks() => turnUserSettings.backgroundTasks(
    titleGiven: titleGiven,
    shouldGenerateTitle: _shouldGenerateQueuedTitle(
      messages,
      assistantMessageId: assistantMessageId,
      isTemporary: isTemporary,
    ),
    webSearchEnabled: enableWebSearch,
    imageGenerationEnabled: enableImageGeneration,
  );

  final bool isBackgroundToolsFlowPre =
      toolIdsForApi.isNotEmpty ||
      terminalId != null ||
      (toolServers != null && toolServers.isNotEmpty);

  final lastUserMessageId = _lastUserMessageId(messages);

  Map<String, dynamic>? promptVars2;
  Map<String, dynamic>? parentMsgMap;
  try {
    promptVars2 = await _buildOpenWebUiPromptVariablesForRequest(
      ref,
      now: DateTime.now(),
      turn: turnUserSettings,
      prompts: _openWebUiRequestPrompts(
        requestMessages,
        // The model the request goes to, which the picker may not show.
        models: <Model?>[
          _openWebUiRequestModel(
            ref,
            effectiveModelId,
            selected: selectedModel,
          ),
        ],
      ),
    );
  } catch (_) {}
  try {
    parentMsgMap = _buildOpenWebUiUserMessage(
      messages: messages,
      userMessageId: lastUserMessageId,
      modelId: effectiveModelId,
      assistantChildMessageId: assistantMessageId,
    );
  } catch (_) {}
  requireActiveOwner();

  final bufferedChatId = owner.chatId;
  socketService?.startBuffering(
    bufferedChatId,
    sessionId: socketSessionId,
    messageId: assistantMessageId,
  );

  try {
    _admitPersonalToolServers(
      socketService,
      sessionId: socketSessionId,
      chatId: owner.chatId,
      messageId: assistantMessageId,
      admitted: admittedToolServers,
    );
    if (api.sendStopped(assistantMessageId)) {
      await settleStoppedOpenWebUiCompletion(
        ref,
        api: api,
        owner: owner,
        assistantMessageIds: [assistantMessageId],
      );
      return;
    }
    final queue = await _takeQueueAsk(
      owner,
      assistantMessageId,
      askToQueue,
      socketSessionId,
      // Loaded again above.
      onDeleted: () => ref
          .read(chatMessagesProvider.notifier)
          .removeMessageById(assistantMessageId),
    );
    titleGiven = await _named(owner, assistantMessageId);
    final ChatCompletionSession session;
    try {
      session = await api.sendMessageSession(
        messages: requestMessages,
        model: effectiveModelId,
        conversationId: owner.chatId,
        terminalId: terminalId,
        toolIds: toolIdsForApi.isNotEmpty ? toolIdsForApi : null,
        filterIds: selectedFilterIds.isNotEmpty ? selectedFilterIds : null,
        enableWebSearch: enableWebSearch,
        enableImageGeneration: enableImageGeneration,
        enableCodeInterpreter: enableCodeInterpreter,
        isVoiceMode: isVoiceMode,
        modelItem: modelItem,
        sessionIdOverride: socketSessionId,
        toolServers: toolServers,
        backgroundTasks: bgTasks,
        responseMessageId: assistantMessageId,
        userSettings: userSettingsData,
        globalParams: turnSettings.baseline?.globalParams,
        chatParams: turnSettings.chatParams,
        reasoningEffort: turnSettings.reasoningEffort,
        parentId: parentMsgMap?['parentId']?.toString(),
        userMessage: parentMsgMap,
        variables: promptVars2,
        files: _extractTopLevelRequestFiles(parentMsgMap),
        viaTether: viaTether,
        queueIfRunning: queue,
        authSnapshot: owner.authSnapshot,
      );
    } on ChatCompletionStopped {
      await settleStoppedOpenWebUiCompletion(
        ref,
        api: api,
        owner: owner,
        assistantMessageIds: [assistantMessageId],
      );
      return;
    } on ChatCompletionHeld {
      await settleHeldOpenWebUiCompletion(
        ref,
        api: api,
        owner: owner,
        questionId: parentMsgMap?['id']?.toString() ?? lastUserMessageId,
        assistantMessageIds: [assistantMessageId],
      );
      return;
    } on ChatCompletionHttpException catch (refusal) {
      if (refusal.mayPassLater) rethrow;
      await _settleRefusedOpenWebUiCompletion(
        ref,
        owner: owner,
        assistantMessageId: assistantMessageId,
        refusal: refusal,
        live: true,
      );
    }
    await _markAcceptedOpenWebUiCompletionOrAbort(
      ref,
      session: session,
      owner: owner,
      assistantMessageId: assistantMessageId,
    );

    owner.chatId = await resolveOpenWebUiCompletionChatId(
      ref,
      owner: owner,
      assistantMessageId: assistantMessageId,
    );
    final activeOwnerChatId = activeOpenWebUiChatIdForMutation(ref, owner);
    if (activeOwnerChatId == null) {
      DebugLogger.log(
        'queued-completion-owner-changed-after-submit',
        scope: 'chat/completion',
        data: {
          'chatId': owner.chatId,
          'assistantMessageId': assistantMessageId,
        },
      );
      await _finishSubmittedOpenWebUiCompletionHeadlessly(
        ref,
        session: session,
        owner: owner,
        assistantMessageId: assistantMessageId,
        submissionAlreadyMarked: true,
        viaTether: viaTether,
      );
      return;
    }
    owner.chatId = activeOwnerChatId;

    final modelUsesReasoning = _modelUsesReasoning(effectiveModelId);

    final bool isBackgroundFlow =
        isBackgroundToolsFlowPre ||
        enableWebSearch ||
        enableImageGeneration ||
        enableCodeInterpreter ||
        turnUserSettings.asksForTasks;

    final attached = await dispatchChatTransport(
      ref: ref,
      session: session,
      assistantMessageId: assistantMessageId,
      modelId: effectiveModelId,
      modelItem: modelItem,
      activeConversationId: owner.chatId,
      api: api,
      socketService: socketService,
      workerManager: ref.read(workerManagerProvider),
      webSearchEnabled: enableWebSearch,
      imageGenerationEnabled: enableImageGeneration,
      isBackgroundFlow: isBackgroundFlow,
      modelUsesReasoning: modelUsesReasoning,
      toolsEnabled:
          toolIdsForApi.isNotEmpty ||
          terminalId != null ||
          (toolServers != null && toolServers.isNotEmpty) ||
          enableImageGeneration ||
          enableCodeInterpreter,
      isTemporary: isTemporary,
      filterIds: selectedFilterIds.isNotEmpty ? selectedFilterIds : null,
      ownsActiveConversation: () =>
          activeOpenWebUiChatIdForMutation(ref, owner) != null,
      viaTether: viaTether,
    );
    if (!attached) {
      await _finishSubmittedOpenWebUiCompletionHeadlessly(
        ref,
        session: session,
        owner: owner,
        assistantMessageId: assistantMessageId,
        submissionAlreadyMarked: true,
        viaTether: viaTether,
      );
    }
  } finally {
    socketService?.stopBuffering(
      bufferedChatId,
      sessionId: socketSessionId,
      messageId: assistantMessageId,
    );
  }
}

/// HEADLESS completion (CDT-RFC-001 Option B). Drives a queued
/// `requestCompletion` for a chat the user is NOT looking at WITHOUT touching
/// the global UI providers (no active-conversation switch, no
/// chatMessagesProvider mutation).
///
/// This is feasible because Open WebUI persists the assistant message
/// SERVER-SIDE during the completion (`upsert_message_to_chat_by_id...` in the
/// server's `utils/middleware.py`; the outlet handler "replaces the POST
/// /api/chat/completed round-trip"). Verified live: firing the completion and
/// DISCARDING every stream chunk still leaves the full reply persisted on the
/// chat. So the client only has to: build the request from the DB rows, fire
/// it, drain the stream to EOF so the server runs to completion, then PULL the
/// chat to merge the server-persisted reply into the local DB (Phase 3 merge).
///
/// No second streaming implementation; the rich-field accumulation lives on the
/// server. [messages] is the target chat's history (DB-derived), NOT
/// `chatMessagesProvider` (which holds whatever chat the user is viewing).
/// [shown], a branch as the chat shows it, up to the last of [answerIds]:
/// a queued turn's request ends at its own question, whatever was sent
/// after it on that branch. Unchanged when none of them is there.
List<ChatMessage> messagesThroughAnswers(
  List<ChatMessage> shown,
  Set<String> answerIds,
) {
  final at = shown.lastIndexWhere((m) => answerIds.contains(m.id));
  return at < 0 ? shown : shown.sublist(0, at + 1);
}

Future<void> runHeadlessCompletion(
  dynamic ref, {
  required String chatId,
  required String assistantMessageId,
  required List<ChatMessage> messages,
  required Conversation conversation,
  required String model,
  List<String> toolIds = const <String>[],
  List<String> filterIds = const <String>[],
  String? terminalId,
  bool enableWebSearch = false,
  bool enableImageGeneration = false,
  bool enableCodeInterpreter = false,
  bool isVoiceMode = false,
  String? sessionIdOverride,
  OpenWebUiCompletionOwner? completionOwner,
  OpenWebUiChatSettingsSnapshot? chatSettings,
  bool askToQueue = false,

  /// Where the chat is open, when it is: the answer is written live into its
  /// own message there, whatever follows it. The operation still ends as any
  /// headless one does, once the server says the answer is done.
  dynamic openIn,
}) async {
  final api = ref.read(apiServiceProvider);
  if (api == null) {
    throw StateError('runHeadlessCompletion requires an API service');
  }
  api.beginSend(assistantMessageId, adopt: true);
  final owner =
      completionOwner ??
      captureOpenWebUiCompletionOwner(ref, chatId: chatId, api: api);
  void requireCurrentOwner() {
    if (!openWebUiCompletionContextIsCurrent(ref, owner)) {
      throw _QueuedCompletionDeferred(
        'runHeadlessCompletion: backend changed for $chatId',
      );
    }
  }

  requireCurrentOwner();
  final selectedModel = ref.read(selectedModelProvider);
  final effectiveModelId = model.isNotEmpty ? model : (selectedModel?.id ?? '');
  if (effectiveModelId.isEmpty) {
    throw StateError('runHeadlessCompletion has no model to send');
  }
  if (isTemporaryChat(chatId)) {
    // Temp chats are not persisted server-side, so headless persistence does
    // not apply; the caller never queues completions for them.
    return;
  }

  final turnUserSettings = await _TurnUserSettings.read(
    ref,
    first: () => api.getUserSettings(),
    toolIds: toolIds,
    terminalId: terminalId,
    stored: true,
    stillOwned: requireCurrentOwner,
  );
  final userSettingsData = turnUserSettings.values;
  final userSystemPrompt = _extractSystemPromptFromSettings(userSettingsData);
  requireCurrentOwner();

  if (enableCodeInterpreter) {
    final unsupported = await _recheckCodeInterpreterForCompletion(
      ref,
      api: api,
      requireCurrentOwner: requireCurrentOwner,
      modelId: effectiveModelId,
      terminalId: terminalId,
    );
    if (unsupported != null) {
      await _rejectUnsupportedCodeInterpreter(
        ref,
        owner: owner,
        assistantMessageId: assistantMessageId,
        reason: unsupported,
        live: false,
      );
    }
  }

  // Read through the captured owner, never the chat on screen.
  final turnSettings = await _resolveOpenWebUiTurnSettings(
    owner,
    conversation: conversation,
    snapshot: chatSettings,
    pickerReasoningEffort:
        selectedModel != null && selectedModel.id == effectiveModelId
        ? reasoningEffortForModel(ref.read, selectedModel)
        : null,
  );
  requireCurrentOwner();

  final toolIdsForApi = _extractToolIdsForApi(toolIds);

  // Build the request history from the PASSED messages (the target chat's DB
  // rows), never the globally-active chat's provider state.
  final requestMessages = await _buildCompletionRequestMessages(
    api: api,
    messages: messages,
    chatParams: turnSettings.chatParams,
    baseline: turnSettings.baseline,
    conversationSystemPrompt: conversation.systemPrompt,
    userSystemPrompt: userSystemPrompt,
    isTemporary: false,
  );
  requireCurrentOwner();

  final modelItem =
      (selectedModel != null && selectedModel.id == effectiveModelId)
      ? _buildLocalModelItem(selectedModel)
      : <String, dynamic>{'id': effectiveModelId, 'name': effectiveModelId};
  final viaTether = await _storedAnswerViaTether(owner, assistantMessageId);
  requireCurrentOwner();

  final socketService = _readOpenWebUiSocketForApi(ref, api);
  final socketSessionId =
      sessionIdOverride ?? await _ensureConnectedSocketSessionId(socketService);
  requireCurrentOwner();

  final admittedToolServers = <PersonalToolAdmission>[];
  final toolServers = await _resolveToolServersForRequest(
    ref,
    api: api,
    turn: turnUserSettings,
    selectedToolIds: toolIds,
    inOpenChat: false,
    admitted: admittedToolServers,
  );
  var titleGiven = false;
  requireCurrentOwner();

  Map<String, dynamic> bgTasks() => turnUserSettings.backgroundTasks(
    titleGiven: titleGiven,
    shouldGenerateTitle: _shouldGenerateQueuedTitle(
      messages,
      assistantMessageId: assistantMessageId,
      isTemporary: false,
    ),
    webSearchEnabled: enableWebSearch,
    imageGenerationEnabled: enableImageGeneration,
  );

  final lastUserMessageId = _lastUserMessageId(messages);
  Map<String, dynamic>? promptVars;
  Map<String, dynamic>? parentMsgMap;
  try {
    promptVars = await _buildOpenWebUiPromptVariablesForRequest(
      ref,
      now: DateTime.now(),
      turn: turnUserSettings,
      prompts: _openWebUiRequestPrompts(
        requestMessages,
        // The model the request goes to, which the picker may not show.
        models: <Model?>[
          _openWebUiRequestModel(
            ref,
            effectiveModelId,
            selected: selectedModel,
          ),
        ],
      ),
    );
  } catch (_) {}
  requireCurrentOwner();
  try {
    parentMsgMap = _buildOpenWebUiUserMessage(
      messages: messages,
      userMessageId: lastUserMessageId,
      modelId: effectiveModelId,
      assistantChildMessageId: assistantMessageId,
    );
  } catch (_) {}

  _admitPersonalToolServers(
    socketService,
    sessionId: socketSessionId,
    chatId: owner.chatId,
    messageId: assistantMessageId,
    admitted: admittedToolServers,
  );
  if (api.sendStopped(assistantMessageId)) {
    await settleStoppedOpenWebUiCompletion(
      ref,
      api: api,
      owner: owner,
      assistantMessageIds: [assistantMessageId],
    );
    return;
  }
  final queue = await _takeQueueAsk(
    owner,
    assistantMessageId,
    askToQueue,
    socketSessionId,
  );
  titleGiven = await _named(owner, assistantMessageId);
  final bufferedChatId = owner.chatId;
  if (openIn != null) {
    socketService?.startBuffering(
      bufferedChatId,
      sessionId: socketSessionId,
      messageId: assistantMessageId,
    );
  }
  final toolsEnabled =
      toolIdsForApi.isNotEmpty ||
      terminalId != null ||
      (toolServers != null && toolServers.isNotEmpty) ||
      enableImageGeneration ||
      enableCodeInterpreter;
  try {
    final ChatCompletionSession session;
    try {
      session = await api.sendMessageSession(
        messages: requestMessages,
        model: effectiveModelId,
        conversationId: owner.chatId,
        terminalId: terminalId,
        toolIds: toolIdsForApi.isNotEmpty ? toolIdsForApi : null,
        filterIds: filterIds.isNotEmpty ? filterIds : null,
        enableWebSearch: enableWebSearch,
        enableImageGeneration: enableImageGeneration,
        enableCodeInterpreter: enableCodeInterpreter,
        isVoiceMode: isVoiceMode,
        modelItem: modelItem,
        sessionIdOverride: socketSessionId,
        toolServers: toolServers,
        backgroundTasks: bgTasks,
        responseMessageId: assistantMessageId,
        userSettings: userSettingsData,
        globalParams: turnSettings.baseline?.globalParams,
        chatParams: turnSettings.chatParams,
        reasoningEffort: turnSettings.reasoningEffort,
        parentId: parentMsgMap?['parentId']?.toString(),
        userMessage: parentMsgMap,
        variables: promptVars,
        files: _extractTopLevelRequestFiles(parentMsgMap),
        viaTether: viaTether,
        queueIfRunning: queue,
        authSnapshot: owner.authSnapshot,
      );
    } on ChatCompletionStopped {
      await settleStoppedOpenWebUiCompletion(
        ref,
        api: api,
        owner: owner,
        assistantMessageIds: [assistantMessageId],
      );
      return;
    } on ChatCompletionHeld {
      await settleHeldOpenWebUiCompletion(
        ref,
        api: api,
        owner: owner,
        questionId: parentMsgMap?['id']?.toString() ?? lastUserMessageId,
        assistantMessageIds: [assistantMessageId],
      );
      return;
    } on ChatCompletionHttpException catch (refusal) {
      if (refusal.mayPassLater) rethrow;
      await _settleRefusedOpenWebUiCompletion(
        ref,
        owner: owner,
        assistantMessageId: assistantMessageId,
        refusal: refusal,
        live: false,
      );
    }
    await _markAcceptedOpenWebUiCompletionOrAbort(
      ref,
      session: session,
      owner: owner,
      assistantMessageId: assistantMessageId,
    );

    // Written live, the operation still stays until the server says the answer
    // is done: the message waiting behind it goes then.
    if (openIn != null &&
        session.transport == ChatCompletionTransport.taskSocket) {
      await dispatchChatTransport(
        ref: openIn,
        session: session,
        assistantMessageId: assistantMessageId,
        slotMessageId: assistantMessageId,
        modelId: effectiveModelId,
        modelItem: modelItem,
        activeConversationId: owner.chatId,
        api: api,
        socketService: socketService,
        workerManager: ref.read(workerManagerProvider),
        webSearchEnabled: enableWebSearch,
        imageGenerationEnabled: enableImageGeneration,
        isBackgroundFlow:
            toolsEnabled || enableWebSearch || turnUserSettings.asksForTasks,
        modelUsesReasoning: _modelUsesReasoning(effectiveModelId),
        toolsEnabled: toolsEnabled,
        isTemporary: false,
        filterIds: filterIds.isNotEmpty ? filterIds : null,
        ownsActiveConversation: () =>
            activeOpenWebUiChatIdForMutation(openIn, owner) != null,
        viaTether: viaTether,
      );
      deferWhileWrittenLive(openIn, assistantMessageId);
    }
    await _finishSubmittedOpenWebUiCompletionHeadlessly(
      ref,
      session: session,
      owner: owner,
      assistantMessageId: assistantMessageId,
      submissionAlreadyMarked: true,
      viaTether: viaTether,
    );
  } finally {
    if (openIn != null) {
      socketService?.stopBuffering(
        bufferedChatId,
        sessionId: socketSessionId,
        messageId: assistantMessageId,
      );
    }
  }
}

/// Whether this attempt of the turn writing [assistantMessageId] asks the
/// server to hold its question ([RequestCompletionPayload.queue]), taking
/// that ask from its op first: a later attempt may find the answer this one
/// stores, and must not ask. A take that fails sends nothing, as when a delete
/// took the request back; [onDeleted] says that the answer went too. The op
/// notes first that the request is made, with [sessionId]
/// ([OutboxCompletionTries.noteCompletionTry]).
Future<bool> _takeQueueAsk(
  OpenWebUiCompletionOwner owner,
  String assistantMessageId,
  bool askToQueue,
  String? sessionId, {
  void Function()? onDeleted,
}) async {
  final database = owner.database;
  if (database == null) return false;
  final stands = await database.outboxDao.noteCompletionTry(
    owner.chatId,
    assistantMessageId,
    listed: sessionId != null,
  );
  if (!stands) {
    final messages = database.messagesDao;
    if (await messages.getMessage(owner.chatId, assistantMessageId) == null) {
      onDeleted?.call();
    }
    throw const _QueuedCompletionDeferred('a delete goes before the request');
  }
  if (!askToQueue) return false;
  return database.outboxDao.takeQueueAsk(owner.chatId, assistantMessageId);
}

/// Whether the person has named the chat, as the request for its answer goes
/// out ([OutboxCompletionTries.nameCompletions]): it asks for no title then.
Future<bool> _named(OpenWebUiCompletionOwner owner, String answerId) async =>
    await owner.database?.outboxDao.completionNamed(owner.chatId, answerId) ??
    false;

/// The answers whose request the server held ([ChatCompletionHeld]), as
/// [settleHeldOpenWebUiCompletion] records them before settling them. What
/// follows a turn reads its outcome here: a pull can answer the held question
/// or replace it meanwhile, and the settle then leaves it unmarked.
final heldCompletionsProvider = Provider<HeldCompletions>(
  (_) => HeldCompletions(),
);

/// The newest held answer ids ([heldCompletionsProvider]).
final class HeldCompletions {
  static const int _limit = 512;
  final Set<String> _held = <String>{};

  void _record(Iterable<String> answerIds) {
    for (final id in answerIds) {
      _held
        ..remove(id)
        ..add(id);
    }
    while (_held.length > _limit) {
      _held.remove(_held.first);
    }
  }

  /// Whether the server held the request that was to write answer [answerId].
  bool contains(String answerId) => _held.contains(answerId);
}

/// Settles a turn the server holds ([ChatCompletionHeld]) until a reply
/// running in its chat ends: it answers question [questionId] then, under new
/// ids, and `chat:reload` brings that answer to a chat on screen.
///
/// The empty answers [assistantMessageIds] go, from the server first: the
/// outbox pushed them with the question before the request, and Open WebUI
/// answers a held question only while nothing answers it. A delete that fails
/// stays in the outbox, retried until it lands ([ChatsDao.settleHeldTurn]).
/// The question stays, held, and the request is never sent again: the hold
/// is recorded in the outbox before anything else ([ChatsDao.recordHeldTurn]),
/// where no pull reaches it, so a retry of the turn after a failed settle
/// only settles it again. A question the server answered meanwhile is not
/// shown waiting; its answers are recorded held all the same, first of all
/// ([heldCompletionsProvider]).
///
/// [earlierHoldIds] are the empty answers an earlier hold of the question
/// left, which a regeneration of it hid. Those, any others the stored chat
/// knows as a hold's, and [assistantMessageIds] are the only answers the
/// settle takes the question to have ([ChatsDao.settleHeldTurn]), and they
/// all leave the transcript.
Future<void> settleHeldOpenWebUiCompletion(
  dynamic ref, {
  required Object? api,
  required OpenWebUiCompletionOwner owner,
  required String? questionId,
  required Iterable<String> assistantMessageIds,
  Iterable<String> earlierHoldIds = const <String>[],
}) async {
  final answerIds = assistantMessageIds.toList(growable: false);
  final earlierHolds = earlierHoldIds.toSet();
  (ref.read(heldCompletionsProvider) as HeldCompletions)._record(answerIds);
  DebugLogger.log(
    'queued-completion-held',
    scope: 'chat/completion',
    data: {'chatId': owner.chatId, 'assistantMessageIds': answerIds},
  );
  final database = owner.database;
  final locks = ref.read(chatLocksProvider) as ChatLocks;
  var heldRecorded = true;
  try {
    await locks.runExclusive(owner.chatId, () async {
      await database?.chatsDao.recordHeldTurn(
        owner.chatId,
        questionId: questionId,
        assistantMessageIds: answerIds,
        earlierHoldIds: earlierHolds,
      );
    });
  } catch (error, stackTrace) {
    heldRecorded = false;
    DebugLogger.error(
      'held-answer-marker-failed',
      scope: 'chat/completion',
      error: error,
      stackTrace: stackTrace,
      data: {'chatId': owner.chatId},
    );
  }
  final unsent = <String>[];
  var answeredMeanwhile = false;
  var removed = <String>{...answerIds, ...earlierHolds};
  try {
    for (final id in answerIds) {
      if (api is! ApiService) {
        unsent.add(id);
        continue;
      }
      api.endSend(id);
      try {
        // As the owner's session: one that replaced it meanwhile refuses it
        // unsent, and the delete waits in the outbox as one that failed.
        await api.deleteConversationMessage(
          owner.chatId,
          id,
          authSnapshot: owner.authSnapshot,
        );
      } catch (error) {
        // Already gone, with its chat.
        if (error is! DioException || error.response?.statusCode != 404) {
          DebugLogger.warning(
            'held-answer-delete-failed',
            scope: 'chat/completion',
            data: {'chatId': owner.chatId, 'error': error.toString()},
          );
          unsent.add(id);
          continue;
        }
      }
      // Landed as a push does: a copy of the chat read before it still has
      // the empty answer, and a pull stores nothing of it.
      database?.chatsDao.noteMessageDeletesLanded(owner.chatId, [id]);
    }
    await locks.runExclusive(owner.chatId, () async {
      final settled = await database?.chatsDao.settleHeldTurn(
        owner.chatId,
        questionId: questionId,
        assistantMessageIds: answerIds,
        earlierHoldIds: earlierHolds,
        unsentServerDeletes: unsent,
      );
      if (settled == null) return;
      answeredMeanwhile = settled.answeredMeanwhile;
      removed = settled.removed;
    });
  } catch (error) {
    if (heldRecorded) rethrow;
    // Nothing tells a retry that the request went out: it would send the
    // question again.
    throw SyncTerminalException(
      statusCode: 500,
      message:
          'The server holds this message until its chat\'s running reply '
          'ends, but settling it here failed: $error',
    );
  }
  if (unsent.isNotEmpty &&
      database != null &&
      openWebUiCompletionContextIsCurrent(ref, owner)) {
    final engine = ref.read(syncEngineProvider.notifier) as SyncEngine;
    unawaited(
      engine.drainNowForDatabase(database).catchError((Object error) {
        DebugLogger.error(
          'held-answer-delete-drain-failed',
          scope: 'chat/completion',
          error: error,
        );
      }),
    );
  }
  if (activeOpenWebUiChatIdForMutation(ref, owner) == null) return;
  final notifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  for (final id in answerIds) {
    notifier.removeMessageById(id);
  }
  if (questionId != null) {
    // Another hold's empty answer, such as a regenerated answer's earlier one
    // kept hidden while the new one ran: the held question ends the chat now,
    // as it does in the stored copy.
    final shown = ref.read(chatMessagesProvider) as List<ChatMessage>;
    final at = shown.indexWhere((m) => m.id == questionId);
    if (at >= 0) {
      for (final later in shown.skip(at + 1).toList()) {
        if (removed.contains(later.id)) notifier.removeMessageById(later.id);
      }
    }
    if (answeredMeanwhile) return;
    notifier.updateMessageById(
      questionId,
      (question) => question.copyWith(
        metadata: <String, dynamic>{
          ...?question.metadata,
          kMessageHeldByServerMetadataKey: true,
        },
      ),
    );
  }
}

/// Settles a queued Open WebUI turn whose completion request the server
/// refused with an error status, as the inline send settles the chat on
/// screen: the answer shows the server's words, its stored row is marked
/// refused, and [SyncTerminalException] parks the op.
///
/// Ends the answers whose request a Stop kept from going out: stored as
/// done, as the Stop left them on screen. The Stop is let go only once that
/// is written: a write that fails throws, the operation is not counted done,
/// and its retry still finds the Stop and still does not send.
Future<void> settleStoppedOpenWebUiCompletion(
  dynamic ref, {
  required Object? api,
  required OpenWebUiCompletionOwner owner,
  required Iterable<String> assistantMessageIds,
}) async {
  DebugLogger.log(
    'queued-completion-stopped',
    scope: 'chat/completion',
    data: {
      'chatId': owner.chatId,
      'assistantMessageIds': assistantMessageIds.toList(),
    },
  );
  final locks = ref.read(chatLocksProvider) as ChatLocks;
  await locks.runExclusive(owner.chatId, () async {
    for (final id in assistantMessageIds) {
      // False only when the answer's row is gone: nothing is left that
      // could show it streaming.
      await owner.database?.messagesDao.markAssistantStopped(
        chatId: owner.chatId,
        messageId: id,
      );
    }
  });
  if (api is ApiService) {
    for (final id in assistantMessageIds) {
      api.endSend(id);
    }
  }
}

/// Without this a refusal went back to the outbox as a transient failure:
/// the answer streamed on with nothing behind it while the drainer sent the
/// same refused request four more times, then parked it with the answer
/// still open. Nothing reached a model, so there is nothing to pull; a saved
/// answer the server finished despite the status was already recovered by
/// the API before the refusal was thrown. A status a later attempt may pass
/// ([ChatCompletionHttpException.mayPassLater]) still goes back to the outbox
/// to be sent again.
Future<Never> _settleRefusedOpenWebUiCompletion(
  dynamic ref, {
  required OpenWebUiCompletionOwner owner,
  required String assistantMessageId,
  required ChatCompletionHttpException refusal,
  required bool live,
}) async {
  DebugLogger.log(
    'queued-completion-refused',
    scope: 'chat/completion',
    data: {
      'chatId': owner.chatId,
      'assistantMessageId': assistantMessageId,
      'status': refusal.statusCode,
    },
  );
  // A turn whose parent is gone shows only its queued notice, with Remove:
  // no words of the server's on the answer.
  final parentGone = refusal.statusCode == 409;
  // Only while the chat is still the one this scope shows: the user may
  // have opened another while the request was out.
  if (live && activeOpenWebUiChatIdForMutation(ref, owner) != null) {
    final notifier =
        ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
    notifier.failLastStreamingAssistant(
      refusal,
      assistantMessageId: assistantMessageId,
    );
    if (parentGone) {
      notifier.updateMessageById(
        assistantMessageId,
        (message) => message.copyWith(error: null),
      );
    }
  }
  try {
    // Under the chat lock, queued behind the live failure's own echo write,
    // so that echo cannot replace the marker.
    final locks = ref.read(chatLocksProvider) as ChatLocks;
    await locks.runExclusive(owner.chatId, () async {
      await owner.database?.messagesDao.markAssistantCompletionRefused(
        chatId: owner.chatId,
        messageId: assistantMessageId,
        error: parentGone
            ? null
            : chatMessageErrorFor(refusal, _openWebUiSource(ref)),
      );
    });
  } catch (cause, stackTrace) {
    DebugLogger.error(
      'refused-completion-marker-failed',
      scope: 'chat/completion',
      error: cause,
      stackTrace: stackTrace,
    );
  }
  _checkSessionAfterRefusedCompletion(ref, refusal);
  if (parentGone) {
    // The message this turn follows is gone from the server: the chat is
    // read again, so it shows what the server keeps. Not once another
    // account or server is in charge: the engine would ask it for this one's
    // chat. Nor for a copy with no history (Open WebUI refuses every turn
    // there): it would show none of this turn. Who is in charge is asked
    // last, with no wait before the pull.
    try {
      final hasHistory =
          await owner.database?.chatsDao.storedCopyHasHistory(owner.chatId) ==
          true;
      if (hasHistory && openWebUiCompletionContextIsCurrent(ref, owner)) {
        await (ref.read(syncEngineProvider.notifier) as SyncEngine).pullChatNow(
          owner.chatId,
        );
      }
    } catch (cause, stackTrace) {
      DebugLogger.error(
        'stale-parent-pull-failed',
        scope: 'chat/completion',
        error: cause,
        stackTrace: stackTrace,
      );
    }
    throw const StaleParentRefusal();
  }
  throw SyncTerminalException(
    statusCode: refusal.statusCode,
    message: refusal.toString(),
  );
}

/// Takes ownership of a completion POST that has already been accepted after
/// its foreground conversation stopped owning the global chat providers.
///
/// The distinct submitted marker is written after `sendMessageSession`
/// returns an accepted session and before draining. If the stream then fails,
/// an outbox retry takes the pull-only recovery path instead of issuing a
/// duplicate POST. Recovery exhaustion persists an explicit error; it never
/// turns an empty placeholder into a silent successful response.
Future<void> _finishSubmittedOpenWebUiCompletionHeadlessly(
  dynamic ref, {
  required ChatCompletionSession session,
  required OpenWebUiCompletionOwner owner,
  required String assistantMessageId,
  int recoveryAttempts = 6,
  Duration recoveryDelay = const Duration(seconds: 2),
  bool requireDurableSubmittedMarker = true,
  bool submissionAlreadyMarked = false,

  /// Whether the answer recorded, when its request was made, that it went
  /// to a model one of the user's devices offers. An answer that had no row
  /// then has the record written on the row its pull lands.
  required bool viaTether,
}) async {
  final chatId = owner.chatId;
  final markerPersisted =
      submissionAlreadyMarked ||
      await _markHeadlessCompletionSubmitted(
        ref,
        owner: owner,
        assistantMessageId: assistantMessageId,
      );
  if (!markerPersisted && requireDurableSubmittedMarker) {
    // The request crossed the server boundary, but without a durable marker an
    // outbox retry could POST it again. Abort the owned stream and park this op
    // as terminal rather than accepting duplicate generation.
    await _abortQuietly(session);
    throw const SyncTerminalException(
      statusCode: 500,
      message:
          'Completion was submitted, but its recovery marker could not be '
          'persisted. The request was stopped to prevent a duplicate retry.',
    );
  }

  // Drain the HTTP byte stream to EOF (discarding chunks) so the server runs to
  // completion + persists. The socket/task flow has no byteStream — the server
  // generates it as a background task; the subsequent pull(s) collect it.
  final byteStream = session.byteStream;
  Object? drainFailure;
  if (byteStream != null) {
    try {
      await byteStream.drain<void>().timeout(_headlessStreamDrainTimeout);
    } on TimeoutException catch (error) {
      DebugLogger.error(
        'headless-stream-drain-timeout',
        scope: 'chat/completion',
        error: error,
        data: {'chatId': chatId},
      );
      await _abortQuietly(session);
      drainFailure = error;
    } catch (error) {
      DebugLogger.error(
        'headless-stream-drain-failed',
        scope: 'chat/completion',
        error: error,
        data: {'chatId': chatId},
      );
      await _abortQuietly(session);
      // The client closed under the wait (the host shutting down): nothing
      // can be read now, and the reply may still finish. The turn stays
      // queued, and its retry reads the reply (it is marked submitted).
      if (error is HeldReplyAbandoned) {
        throw const _QueuedCompletionDeferred(
          'The wait for a held reply ended with its client; it is read again '
          'on the next drain.',
        );
      }
      drainFailure = error;
    }
  }

  final end = await _pullSubmittedOpenWebUiCompletion(
    ref,
    owner: owner,
    assistantMessageId: assistantMessageId,
    viaTether: viaTether,
    attempts: recoveryAttempts,
    delay: recoveryDelay,
    outbox: requireDurableSubmittedMarker,
  );
  if (end == _LandingEnd.landed || end == _LandingEnd.unsettled) return;
  if (end == _LandingEnd.ownerChanged && drainFailure == null) return;

  await _markHeadlessCompletionRecoveryFailed(
    ref,
    owner: owner,
    assistantMessageId: assistantMessageId,
  );
  DebugLogger.error(
    'headless-completion-recovery-failed',
    scope: 'chat/completion',
    error: drainFailure,
    data: {'chatId': chatId, 'assistantMessageId': assistantMessageId},
  );
}

/// Pull-only recovery for an accepted completion found by an outbox retry.
/// This is intentionally public so [ChatRequestCompletionRunner] can honor the
/// durable submitted marker without issuing a second completion request.
Future<void> recoverSubmittedOpenWebUiCompletion(
  dynamic ref, {
  required OpenWebUiCompletionOwner owner,
  required String assistantMessageId,
  int recoveryAttempts = 6,
  Duration recoveryDelay = const Duration(seconds: 2),
}) async {
  final end = await _pullSubmittedOpenWebUiCompletion(
    ref,
    owner: owner,
    assistantMessageId: assistantMessageId,
    attempts: recoveryAttempts,
    delay: recoveryDelay,
    outbox: true,
  );
  if (end != _LandingEnd.missing) return;
  await _markHeadlessCompletionRecoveryFailed(
    ref,
    owner: owner,
    assistantMessageId: assistantMessageId,
  );
}

/// Whether the answer [answerId] among [messages] records that its request
/// goes to a model one of the user's devices offers.
bool _answerRecordsViaTether(List<ChatMessage> messages, String answerId) =>
    messages.any(
      (message) => message.id == answerId && answerViaTether(message),
    );

/// Whether the stored row of a queued turn's answer records, as its
/// admission wrote it, that its request goes to a model one of the user's
/// devices offers. A row that cannot be read records nothing.
Future<bool> _storedAnswerViaTether(
  OpenWebUiCompletionOwner owner,
  String answerId,
) async {
  try {
    final row = await owner.database?.messagesDao.getMessage(
      owner.chatId,
      answerId,
    );
    final payload = row == null ? null : jsonDecode(row.payload);
    final metadata = payload is Map ? payload['metadata'] : null;
    return metadata is Map && metadata[kCompletionViaTetherKey] == true;
  } catch (_) {
    return false;
  }
}

/// An answer asked of one of the user's devices before it had a row, as an
/// inline send's or a regeneration's, gets its record on the row its pull
/// wrote, which reads the server's saved error with it. An answer admitted
/// with a row has kept its record through the pull.
Future<void> _recordLandedTetherAnswer(
  dynamic ref, {
  required OpenWebUiCompletionOwner owner,
  required String answerId,
}) async {
  try {
    final locks = ref.read(chatLocksProvider) as ChatLocks;
    await locks.runExclusive(owner.chatId, () async {
      await owner.database?.messagesDao.recordAnswerViaTether(
        chatId: owner.chatId,
        messageId: answerId,
      );
    });
  } catch (cause, stackTrace) {
    DebugLogger.error(
      'tether-answer-record-failed',
      scope: 'chat/completion',
      error: cause,
      stackTrace: stackTrace,
    );
  }
  if (activeOpenWebUiChatIdForMutation(ref, owner) == null) return;
  (ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier)
      .updateMessageById(answerId, withTetherRecord);
}

@visibleForTesting
Future<void> finishSubmittedOpenWebUiCompletionHeadlesslyForTest(
  dynamic ref, {
  required ChatCompletionSession session,
  required String chatId,
  required String assistantMessageId,
  int recoveryAttempts = 1,
  Duration recoveryDelay = Duration.zero,
  bool requireDurableSubmittedMarker = true,
  bool submissionAlreadyMarked = false,
  bool viaTether = false,
}) {
  final owner = captureOpenWebUiCompletionOwner(ref, chatId: chatId);
  return _finishSubmittedOpenWebUiCompletionHeadlessly(
    ref,
    session: session,
    owner: owner,
    assistantMessageId: assistantMessageId,
    recoveryAttempts: recoveryAttempts,
    recoveryDelay: recoveryDelay,
    requireDurableSubmittedMarker: requireDurableSubmittedMarker,
    submissionAlreadyMarked: submissionAlreadyMarked,
    viaTether: viaTether,
  );
}

class _QueuedCompletionDeferred implements OutboxDeferralException {
  const _QueuedCompletionDeferred(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Cancels the active completion's underlying request (e.g. the Dio
/// CancelToken for the httpStream transport), tearing down the byte-stream
/// subscription and closing the socket. Swallows abort errors so callers can
/// continue propagating their original failure/deferral.
Future<void> _abortQuietly(ChatCompletionSession session) async {
  final abort = session.abort;
  if (abort == null) return;
  try {
    await abort();
  } catch (error, stackTrace) {
    DebugLogger.error(
      'headless-stream-abort-failed',
      scope: 'chat/completion',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

Future<void> _markAcceptedOpenWebUiCompletionOrAbort(
  dynamic ref, {
  required ChatCompletionSession session,
  required OpenWebUiCompletionOwner owner,
  required String assistantMessageId,
}) async {
  try {
    await beginOpenWebUiCompletionSubmission(
      ref,
      owner: owner,
      assistantMessageId: assistantMessageId,
    );
  } catch (_) {
    // The server accepted the request, but without a durable marker a later
    // outbox retry could submit it again. Stop the exact accepted session and
    // preserve the marker failure as the terminal result.
    await _abortQuietly(session);
    rethrow;
  }
}

Future<bool> _markHeadlessCompletionSubmitted(
  dynamic ref, {
  required OpenWebUiCompletionOwner owner,
  required String assistantMessageId,
}) async {
  final chatId = owner.chatId;
  final db = owner.database;
  if (db == null) return false;
  try {
    return await db.chatsDao.recordCompletionSubmitted(
      chatId: chatId,
      messageId: assistantMessageId,
    );
  } catch (error, stackTrace) {
    DebugLogger.error(
      'headless-completion-marker-failed',
      scope: 'chat/completion',
      error: error,
      stackTrace: stackTrace,
      data: {'chatId': chatId, 'assistantMessageId': assistantMessageId},
    );
    return false;
  }
}

/// Durable accepted-submission marker for replayable OpenWebUI completions.
///
/// Call only after `sendMessageSession` returns. A recreated outbox runner may
/// treat this marker as proof that the POST crossed the server boundary and use
/// pull-only recovery. Failure to persist it is terminal; callers must abort
/// the accepted session to reduce the chance of duplicate generation.
Future<void> beginOpenWebUiCompletionSubmission(
  dynamic ref, {
  required OpenWebUiCompletionOwner owner,
  required String assistantMessageId,
}) async {
  final persisted = await _markHeadlessCompletionSubmitted(
    ref,
    owner: owner,
    assistantMessageId: assistantMessageId,
  );
  if (persisted) return;
  throw const SyncTerminalException(
    statusCode: 500,
    message:
        'Completion was accepted, but its recovery marker could not be '
        'persisted.',
  );
}

const String _headlessCompletionRecoveryError =
    'Conduit could not confirm or recover this response from Open WebUI. '
    'Refresh this chat to try again.';

Future<void> _markHeadlessCompletionRecoveryFailed(
  dynamic ref, {
  required OpenWebUiCompletionOwner owner,
  required String assistantMessageId,
}) async {
  final chatId = owner.chatId;
  final db = owner.database;
  if (db == null) return;
  try {
    await db.messagesDao.markAssistantCompletionRecoveryFailed(
      chatId: chatId,
      messageId: assistantMessageId,
      error: _headlessCompletionRecoveryError,
    );
  } catch (error, stackTrace) {
    DebugLogger.error(
      'headless-completion-recovery-marker-failed',
      scope: 'chat/completion',
      error: error,
      stackTrace: stackTrace,
      data: {'chatId': chatId, 'assistantMessageId': assistantMessageId},
    );
  }
}
