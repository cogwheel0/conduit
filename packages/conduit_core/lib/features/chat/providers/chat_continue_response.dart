part of 'chat_providers.dart';

/// The answer Continue Response would go on writing in [messages], or null
/// when [messageId] is not one it takes: Open WebUI offers it on the chat's
/// last message only, an answer that has finished (not one still writing,
/// one the server holds, or one that failed), and that has words to go on
/// from, and not one of a comparison's columns.
ChatMessage? continuableAnswer(List<ChatMessage> messages, String messageId) {
  final last = messages.lastOrNull;
  if (last == null ||
      last.id != messageId ||
      last.role != 'assistant' ||
      last.isStreaming ||
      last.isHeldByServer ||
      last.error != null) {
    return null;
  }
  final hasOutput = last.output?.isNotEmpty ?? false;
  if (last.content.trim().isEmpty && !hasOutput) return null;
  // A comparison's columns answer the same prompt; continuing one message
  // would leave the others behind.
  if (last.versions.isNotEmpty &&
      ChatComparisonGroup.fromMessage(last).isComparison) {
    return null;
  }
  return last;
}

/// The model [answer] was written with, as Open WebUI continues it: the one
/// an arena picked for it, else the one it names.
String? continuedAnswerModelId(ChatMessage answer) {
  final picked = answer.metadata?['selectedModelId'];
  if (picked is String && picked.isNotEmpty) return picked;
  final model = answer.model;
  return model == null || model.isEmpty ? null : model;
}

/// Continue Response (Open WebUI's): the model keeps writing [messageId], the
/// open chat's last answer, in that same message.
///
/// The request names the answer (`assistant_message_id`) and the server
/// appends to what it stored, so the answer keeps its id: it streams again
/// where it is, a Stop or a dropped connection settles it as any answer
/// running on the server, and the chat syncs it as one message. A saved
/// Open WebUI chat only, with a live connection (the server streams a
/// continuation to the socket that asked for it).
///
/// Throws when the chat cannot take it: nothing has changed then. A failure
/// before the server took the request puts the answer back as it was.
/// [stopped] says a Stop came while it prepared: nothing is sent then
/// ([ContinueAnswerStopped]).
Future<void> continueOpenWebUiAnswer(
  dynamic ref,
  String messageId, {
  bool Function()? stopped,
  void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,
}) async {
  final ApiService? api = ref.read(apiServiceProvider);
  final Conversation? conversation = ref.read(activeConversationProvider);
  if (api == null ||
      conversation == null ||
      ref.read(reviewerModeProvider) == true ||
      isTemporaryChat(conversation.id) ||
      !conversationUsesOpenWebUiStorage(conversation)) {
    throw const ContinueAnswerUnsupported();
  }
  final List<ChatMessage> messages = ref.read(chatMessagesProvider);
  final original = continuableAnswer(messages, messageId);
  if (original == null) {
    throw StateError('Only the last finished answer can be continued.');
  }
  final modelId = continuedAnswerModelId(original);
  if (waitForAnswerer(ref, conversation, modelId) case final waiting?) {
    await waiting;
  }
  final model = modelId == null
      ? null
      : _listedModel(ref, modelId, TurnModel.chosenNow(ref, conversation));
  if (model == null ||
      (hasReservedDirectIdentity(model) &&
          ref.read(directModelRegistryProvider).resolve(model) == null)) {
    throw ChatBackendNotReadyException(whyModelIsGone(ref, modelId));
  }
  // A model the app reaches by itself (on-device, or a connection of the
  // user's own) never saw the server's stored answer.
  if (await _resolveDirectRoute(ref, model) != null) {
    throw const ContinueAnswerUnsupported();
  }

  final owner = captureOpenWebUiCompletionOwner(
    ref,
    chatId: conversation.id,
    api: api,
  );
  final ChatMessagesNotifier notifier = ref.read(chatMessagesProvider.notifier);
  final going = ChatSendPlaceholderHandle._(
    assistantMessageId: messageId,
    mutationOwner: captureChatMutationOwner(ref, conversation),
  );
  onAssistantPlaceholderCreated?.call(going);

  /// The answer is still the chat's last and still this continuation's.
  bool ownsContinuation() {
    final activeChatId = activeOpenWebUiChatIdForMutation(ref, owner);
    if (activeChatId == null) return false;
    owner.chatId = activeChatId;
    final List<ChatMessage> now = ref.read(chatMessagesProvider);
    final last = now.lastOrNull;
    return last != null && last.id == messageId && last.isStreaming;
  }

  void requireOwner() {
    if (activeOpenWebUiChatIdForMutation(ref, owner) == null) {
      throw StateError('The conversation changed while continuing.');
    }
    if (stopped?.call() ?? false) throw const ContinueAnswerStopped();
  }

  /// The answer as it was when it was marked to go on.
  ChatMessage? before;

  /// Nothing reached the server: the answer is shown as it was.
  void putBack() {
    final restore = before;
    if (restore == null || !ownsContinuation()) return;
    notifier.updateMessageById(messageId, (_) => restore);
    // A saved copy that landed meanwhile was held off: it lands now.
    notifier.releaseContinuation(messageId, reread: true);
    api.endSend(messageId);
  }

  // Picked once, as for Regenerate.
  final selectedToolIds = ref.read(selectedToolIdsProvider) as List<String>;
  final terminalIdForApi = terminalIdForModelRequest(
    model,
    selectedTerminalId: ref.read(selectedTerminalIdProvider) as String?,
  );
  await _untilFolderChangeSent(ref, chatId: owner.chatId);
  final turnUserSettings = await _TurnUserSettings.read(
    ref,
    first: () => api.getUserSettings(),
    toolIds: selectedToolIds,
    terminalId: terminalIdForApi,
    stillOwned: requireOwner,
  );
  final userSettingsData = turnUserSettings.values;
  final userSystemPrompt = _extractSystemPromptFromSettings(userSettingsData);
  requireOwner();
  await sendQuestionsPutBack(ref, owner.database, owner.chatId);
  requireOwner();
  final turnSettings = await _resolveOpenWebUiTurnSettings(
    owner,
    conversation: conversation,
    pickerReasoningEffort: reasoningEffortForModel(ref.read, model),
  );
  requireOwner();
  // The answer must still be the one asked for once the waits are over.
  final List<ChatMessage> current = ref.read(chatMessagesProvider);
  if (continuableAnswer(current, messageId) == null) {
    throw StateError('Only the last finished answer can be continued.');
  }
  final requestMessages = await _buildCompletionRequestMessages(
    api: api,
    messages: current,
    chatParams: turnSettings.chatParams,
    conversationSystemPrompt: conversation.systemPrompt,
    userSystemPrompt: userSystemPrompt,
    isTemporary: false,
  );
  requireOwner();

  final toolIdsForApi = _extractToolIdsForApi(selectedToolIds);
  final selectedFilterIds = selectedFilterIdsForModel(ref, model);
  final socketService = _readOpenWebUiSocketForApi(ref, api);
  final socketSessionId = await _ensureConnectedSocketSessionId(socketService);
  requireOwner();
  if (socketSessionId == null) {
    final httpsOnly = await api.leadsToHttps();
    requireOwner();
    throw ContinueAnswerNeedsConnection(httpsOnly: httpsOnly);
  }

  final admittedToolServers = <PersonalToolAdmission>[];
  final toolServers = await _resolveToolServersForRequest(
    ref,
    api: api,
    turn: turnUserSettings,
    selectedToolIds: selectedToolIds,
    inOpenChat: true,
    admitted: admittedToolServers,
  );
  requireOwner();

  // The question it answers, as the request names it.
  final questionId =
      message_tree.chatMessageParentId(original) ??
      current.lastWhere((m) => m.role == 'user', orElse: () => original).id;
  Map<String, dynamic>? userMessage;
  Map<String, dynamic>? variables;
  try {
    userMessage = _buildOpenWebUiUserMessage(
      messages: current,
      userMessageId: questionId,
      modelId: model.id,
      assistantChildMessageId: messageId,
    );
  } catch (_) {}
  try {
    variables = await _buildOpenWebUiPromptVariablesForRequest(
      ref,
      now: DateTime.now(),
      turn: turnUserSettings,
      prompts: _openWebUiRequestPrompts(requestMessages, models: [model]),
    );
  } catch (_) {}
  requireOwner();
  // Follow-ups only: the chat has its title, and its tags, already.
  Map<String, dynamic> bgTasks() => turnUserSettings.backgroundTasks(
    shouldGenerateTitle: false,
    webSearchEnabled: false,
    imageGenerationEnabled: false,
  );
  final viaTether = answerViaTether(original);

  // The answer goes on in place: it streams again, keeping its words.
  requireOwner();
  final latest = ref.read(chatMessagesProvider) as List<ChatMessage>;
  before = continuableAnswer(latest, messageId);
  if (before == null) {
    throw StateError('Only the last finished answer can be continued.');
  }
  // A new attempt for this answer: a Stop of an earlier one is over.
  api.beginSend(messageId);
  notifier.updateMessageById(
    messageId,
    (m) => m.copyWith(
      isStreaming: true,
      metadata: notifier._metadataWithoutResponseDone(m.metadata),
    ),
  );
  notifier.holdContinuation(messageId);

  final bufferedChatId = owner.chatId;
  socketService?.startBuffering(
    bufferedChatId,
    sessionId: socketSessionId,
    messageId: messageId,
  );
  try {
    _admitPersonalToolServers(
      socketService,
      sessionId: socketSessionId,
      chatId: owner.chatId,
      messageId: messageId,
      admitted: admittedToolServers,
    );
    final ChatCompletionSession session;
    try {
      going._beginStoring();
      session = await api.sendMessageSession(
        messages: requestMessages,
        model: model.id,
        conversationId: owner.chatId,
        terminalId: terminalIdForApi,
        toolIds: toolIdsForApi.isNotEmpty ? toolIdsForApi : null,
        filterIds: selectedFilterIds.isNotEmpty ? selectedFilterIds : null,
        modelItem: _buildLocalModelItem(model),
        sessionIdOverride: socketSessionId,
        toolServers: toolServers,
        backgroundTasks: bgTasks,
        responseMessageId: messageId,
        userSettings: userSettingsData,
        chatParams: turnSettings.chatParams,
        reasoningEffort: turnSettings.reasoningEffort,
        parentId: userMessage?['parentId']?.toString(),
        userMessage: userMessage,
        variables: variables,
        files: _extractTopLevelRequestFiles(userMessage),
        viaTether: viaTether,
        continueAnswer: true,
        authSnapshot: owner.authSnapshot,
      );
    } on ChatCompletionStopped {
      // Stopped before it went out: the answer is as it was.
      putBack();
      return;
    } on Object {
      putBack();
      rethrow;
    }
    going.accepted = true;

    final activeOwnerChatId = activeOpenWebUiChatIdForMutation(ref, owner);
    if (activeOwnerChatId == null) {
      // Another chat is shown now: the server's answer is read once it ends.
      await _finishSubmittedOpenWebUiCompletionHeadlessly(
        ref,
        session: session,
        owner: owner,
        assistantMessageId: messageId,
        requireDurableSubmittedMarker: false,
        viaTether: viaTether,
      );
      return;
    }
    owner.chatId = activeOwnerChatId;
    if (!ownsContinuation()) {
      // Stopped, or the answer replaced, while the request went out.
      await _abortQuietly(session);
      unawaited(
        _stopRequestTasksQuietly(
          api,
          administrator: _maySingleTasksBeStopped(ref),
          taskIds: [?session.taskId],
          session: owner.authSnapshot,
        ),
      );
      return;
    }

    final attached = await dispatchChatTransport(
      ref: ref,
      session: session,
      assistantMessageId: messageId,
      modelId: model.id,
      modelItem: _buildLocalModelItem(model),
      activeConversationId: owner.chatId,
      api: api,
      socketService: socketService,
      workerManager: ref.read(workerManagerProvider),
      webSearchEnabled: false,
      imageGenerationEnabled: false,
      isBackgroundFlow: true,
      modelUsesReasoning: _modelUsesReasoning(model.id),
      toolsEnabled:
          toolIdsForApi.isNotEmpty ||
          terminalIdForApi != null ||
          (toolServers?.isNotEmpty ?? false),
      isTemporary: false,
      filterIds: selectedFilterIds.isNotEmpty ? selectedFilterIds : null,
      ownsActiveConversation: () =>
          activeOpenWebUiChatIdForMutation(ref, owner) != null,
      ownsPendingPlaceholder: ownsContinuation,
      viaTether: viaTether,
    );
    if (!attached) {
      if (activeOpenWebUiChatIdForMutation(ref, owner) != null &&
          !ownsContinuation()) {
        await _abortQuietly(session);
        unawaited(
          _stopRequestTasksQuietly(
            api,
            administrator: _maySingleTasksBeStopped(ref),
            taskIds: [?session.taskId],
            session: owner.authSnapshot,
          ),
        );
      } else {
        await _finishSubmittedOpenWebUiCompletionHeadlessly(
          ref,
          session: session,
          owner: owner,
          assistantMessageId: messageId,
          requireDurableSubmittedMarker: false,
          viaTether: viaTether,
        );
      }
    }
  } finally {
    // Attached (its transport guards it now), finished, or put back.
    notifier.releaseContinuation(messageId);
    socketService?.stopBuffering(
      bufferedChatId,
      sessionId: socketSessionId,
      messageId: messageId,
    );
  }
}
