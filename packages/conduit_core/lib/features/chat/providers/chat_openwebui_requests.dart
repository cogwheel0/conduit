part of 'chat_providers.dart';

bool _shouldIncludeConversationHistoryMessage(ChatMessage message) {
  if (message.role.isEmpty) return false;
  if (message.content.isEmpty) {
    // A user turn of files alone is still a turn.
    return message.role == 'user' &&
        ((message.attachmentIds?.isNotEmpty ?? false) ||
            (message.files?.isNotEmpty ?? false));
  }
  if (message.role != 'assistant') {
    return true;
  }
  return assistantMessageResponseCompleted(message);
}

bool _isArchivedAssistantVariant(ChatMessage message) {
  return message.role == 'assistant' &&
      message.metadata?['archivedVariant'] == true;
}

ChatMessageVersion _buildAssistantVersionSnapshot(ChatMessage message) {
  return ChatMessageVersion(
    id: message.id,
    content: message.content,
    timestamp: message.timestamp,
    model: message.model,
    modelName: messageModelName(message),
    files: message.files == null
        ? null
        : List<Map<String, dynamic>>.from(message.files!),
    output: message.output == null
        ? null
        : List<Map<String, dynamic>>.from(message.output!),
    embeds: message.embeds == null
        ? null
        : List<Map<String, dynamic>>.from(message.embeds!),
    sources: List<ChatSourceReference>.from(message.sources),
    followUps: List<String>.from(message.followUps),
    codeExecutions: List<ChatCodeExecution>.from(message.codeExecutions),
    usage: message.usage == null
        ? null
        : Map<String, dynamic>.from(message.usage!),
    error: message.error,
    // The earlier answer keeps its column and merge, so stepping back to it
    // after a regeneration still lands in the right slot.
    modelIdx: message.metadata?[kMessageModelIdxMetadataKey] is int
        ? message.metadata![kMessageModelIdxMetadataKey] as int
        : null,
    merged: message.metadata?[kMessageMergedMetadataKey] is Map
        ? Map<String, dynamic>.from(
            message.metadata![kMessageMergedMetadataKey] as Map,
          )
        : null,
    transport: switch (message.metadata?['transport']) {
      final String transport => transport,
      _ => null,
    },
  );
}

List<ChatMessageVersion> _buildReplayVersions(ChatMessage message) {
  return [...message.versions, _buildAssistantVersionSnapshot(message)];
}

ChatMessage _directRegenerationCompletedBase(ChatMessage message) {
  final isEmptyPlaceholder =
      message.content.isEmpty &&
      message.files?.isNotEmpty != true &&
      message.output?.isNotEmpty != true &&
      message.embeds?.isNotEmpty != true &&
      message.sources.isEmpty &&
      message.statusHistory.isEmpty &&
      message.followUps.isEmpty &&
      message.codeExecutions.isEmpty &&
      message.usage?.isNotEmpty != true &&
      message.error == null;
  if (!message.isStreaming || message.versions.isEmpty || !isEmptyPlaceholder) {
    return message.copyWith(isStreaming: false);
  }
  final completed = message.versions.last;
  final metadata = <String, dynamic>{...?message.metadata}..remove('transport');
  if (completed.transport case final transport?) {
    metadata['transport'] = transport;
  }
  final modelName = completed.modelName?.trim();
  if (modelName != null && modelName.isNotEmpty) {
    metadata['modelName'] = modelName;
  }
  return message.copyWith(
    content: completed.content,
    timestamp: completed.timestamp,
    model: completed.model,
    files: completed.files,
    output: completed.output,
    embeds: completed.embeds,
    sources: completed.sources,
    followUps: completed.followUps,
    codeExecutions: completed.codeExecutions,
    usage: completed.usage,
    versions: message.versions.sublist(0, message.versions.length - 1),
    error: completed.error,
    metadata: metadata.isEmpty ? null : metadata,
    isStreaming: false,
  );
}

/// A chat a send makes and stores here, before its server has it: marked with
/// its store from the start, since its id reads as a temporary chat's.
Conversation _newStoredConversation({
  required String id,
  required String title,
  required String model,
  required List<ChatMessage> messages,
  required String? folderId,
  required Map<String, dynamic> chatParams,
}) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: title,
    createdAt: DateTime.now(),
    updatedAt: DateTime.now(),
    model: model,
    messages: messages,
    folderId: folderId,
    chatParams: chatParams,
  ),
  ChatStorageKind.openWebUi,
);

/// Runs [store], which writes [chat] ([_newStoredConversation]). One it could
/// not write is kept nowhere, so the open chat loses the mark again: its next
/// message would look for a chat that is not there.
Future<void> _whileStored(
  dynamic ref,
  Conversation chat,
  Future<void> Function() store,
) async {
  try {
    await store();
  } catch (_) {
    final open = ref.read(activeConversationProvider) as Conversation?;
    if (open?.id == chat.id) {
      ref
          .read(activeConversationProvider.notifier)
          .set(
            open!.copyWith(
              metadata: {...open.metadata}..remove(kChatStorageKindMetadataKey),
            ),
          );
    }
    (ref.read(draftBoxesProvider) as DraftBoxes).notStored(chat);
    rethrow;
  }
}

/// Has the server take the order of chat [chatId] first, where it has questions
/// in a loop still that were put back here: what it is asked next goes by its
/// own copy. Asks for nothing in any other chat. Refused, or not taken within
/// five seconds (no such limit with [untilOver]), the caller goes on all the
/// same, and nothing waits for it.
Future<void> sendQuestionsPutBack(
  dynamic ref,
  AppDatabase? db,
  String chatId, {
  bool untilOver = false,
}) async {
  try {
    if (db == null || !await db.messagesDao.serverHasLoop(chatId)) return;
    final engine = ref.read(syncEngineProvider.notifier) as SyncEngine;
    final saved = engine.saveNowForDatabase(db, chatId);
    await (untilOver ? saved : saved.timeout(const Duration(seconds: 5)));
  } on Object catch (error) {
    DebugLogger.error('put-back-not-sent', scope: 'chat/sync', error: error);
  }
}

/// How long [_requireServerHasChat] waits for a chat to be made.
const Duration _chatCreationWait = Duration(seconds: 10);

/// Has the server make the open chat [owner] names, if it is a stored one the
/// server does not have yet: under the id it has until then, an answer would be
/// a temporary chat's, stored nowhere. Throws when the chat could not be made,
/// or is no longer the open one.
Future<void> _requireServerHasChat(
  dynamic ref,
  ChatMutationOwnerToken owner,
) async {
  final chat = owner.conversation;
  if (chat == null || !isTemporaryChat(chat.id) || isUnstoredChat(chat)) return;
  final db = _readAppDatabaseOrNull(ref);
  final create = await db?.outboxDao.liveCreateForChat(chat.id);
  if (db != null && create != null) {
    final engine = ref.read(syncEngineProvider.notifier) as SyncEngine;
    Future<void> make() async {
      // One tried before may have made the chat, its reply lost. A pull finds
      // it then, as on a reconnect; sent again first, it would make a second.
      // What else the pull reads is not waited for once the chat is settled.
      if (create.attempts > 0) {
        await db.outboxDao.untilTried(
          create,
          orUntil: engine.requestPull(reason: 'chat-needed'),
        );
      }
      // With a drain already running, this one returns at once.
      final drained = engine
          .drainNowForDatabase(db)
          .then((_) => engine.untilCreateTried(chat.id))
          .catchError((Object _) {});
      await db.outboxDao.untilTried(create, orUntil: drained);
    }

    await make().timeout(_chatCreationWait, onTimeout: () {});
  }
  // The open chat took its server id as the server made it.
  final open = ref.read(activeConversationProvider) as Conversation?;
  if (open == null ||
      isTemporaryChat(open.id) ||
      !chatMutationTokenStillActive(ref, owner)) {
    throw StateError('The server does not have this chat yet.');
  }
}

/// How long a message waits for the change of its folder that is on its way.
const Duration _folderChangeWait = _chatCreationWait;

/// Waits for what was just changed in the folder of [chat], or [folderId], to be on the
/// server, which reads the folder's prompt, models and knowledge as it answers. Refused,
/// put off or without a connection, it is not waited for.
Future<void> _untilFolderChangeSent(
  dynamic ref, {
  String? chatId,
  String? folderId,
}) async {
  final db = _readAppDatabaseOrNull(ref);
  if (db == null || !(ref.read(isOnlineProvider) as bool)) return;
  final folder =
      folderId ??
      (chatId == null ? null : (await db.chatsDao.getChat(chatId))?.folderId);
  if (folder == null) return;
  final change = await db.outboxDao.dueFolderData(folder);
  if (change == null) return;
  final engine = ref.read(syncEngineProvider.notifier) as SyncEngine;
  final waited = Completer<void>();
  final deadline = Timer(_folderChangeWait, waited.complete);
  engine.drainNowForDatabase(db).ignore();
  try {
    await db.outboxDao.untilTried(
      change,
      orUntil: waited.future,
      orPutOff: true,
    );
  } finally {
    deadline.cancel();
  }
}

// Pre-seed an assistant skeleton message (with a given id or a new one) and
// return the id. Persisted chats rely on `/api/chat/completions` to update the
// server-side history; pushing the local buffer back first can truncate chats
// when the client has only partially loaded history.
Future<String> _preseedAssistantAndPersist(
  dynamic ref, {
  String? existingAssistantId,
  required String modelId,
  String? modelName,
  Map<String, dynamic>? placeholderMetadata,
}) async {
  // Choose id: reuse existing if provided, else create new
  final String assistantMessageId =
      (existingAssistantId != null && existingAssistantId.isNotEmpty)
      ? existingAssistantId
      : const Uuid().v4();

  final trimmedModelName = modelName?.trim();
  final modelNameMetadata = <String, dynamic>{
    if (trimmedModelName != null && trimmedModelName.isNotEmpty)
      'modelName': trimmedModelName,
    ...?placeholderMetadata,
  };

  // If the message with this id doesn't exist locally, add a placeholder
  final msgs = ref.read(chatMessagesProvider);
  final exists = msgs.any((m) => m.id == assistantMessageId);
  if (!exists) {
    final placeholder = ChatMessage(
      id: assistantMessageId,
      role: 'assistant',
      content: '',
      timestamp: DateTime.now(),
      model: modelId,
      isStreaming: true,
      metadata: modelNameMetadata,
    );
    ref.read(chatMessagesProvider.notifier).addMessage(placeholder);
  } else {
    // If it exists and is the last assistant, ensure we mark it streaming
    try {
      final last = msgs.isNotEmpty ? msgs.last : null;
      if (last != null &&
          last.id == assistantMessageId &&
          last.role == 'assistant' &&
          !last.isStreaming) {
        final notifier =
            ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
        notifier.updateLastMessageWithFunction(
          (ChatMessage m) => m.copyWith(
            isStreaming: true,
            metadata: {
              ...?notifier._metadataWithoutResponseDone(m.metadata),
              ...modelNameMetadata,
            },
          ),
        );
      }
    } catch (_) {}
  }

  return assistantMessageId;
}

String? _extractSystemPromptFromSettings(Map<String, dynamic>? settings) =>
    systemPromptFromSettings(settings);

/// The connection went before a turn asked for its answer, while it read the
/// settings: a failed connection to whoever shows it, and nothing sent to the
/// outbox, which holds the turn and spends no try. A request that was sent
/// must not end with this: without an answer it may have arrived.
final class _OfflineBeforeAsked extends DioException
    implements OfflineOutboxDeferral {
  _OfflineBeforeAsked()
    : super(
        requestOptions: RequestOptions(path: '/api/v1/users/user/settings'),
        type: DioExceptionType.connectionError,
      );
}

/// The account's settings as one turn has them: all of them, or the turn is
/// refused. Not read is not the same as not set.
final class _TurnUserSettings {
  _TurnUserSettings._(
    this.values,
    this._reason, {
    required this.own,
    required this.personalConnections,
  });

  /// Those the account's turns go by ([OpenWebUiUserSettingsCache.read]), read
  /// with [first], or as [session] (the one signed in now, when none is given)
  /// through the client in use by then. [stored] is a turn the outbox sends.
  ///
  /// Something of the person's own may go along: their location, a tool server
  /// or a terminal the turn names in [toolIds] or [terminalId], a terminal of
  /// theirs that is switched on. Only a read this turn started says so, as it
  /// may have been switched off or removed elsewhere since any other
  /// ([forTheirOwn]). Without one the turn leaves the location out, and is
  /// refused where it needs a server of theirs. A turn that [takesNothing] of
  /// it needs none.
  ///
  /// Throws [ChatSettingsUnread] when they can't be had, or what keeps the
  /// server out of reach ([_outOfReach]), once [stillOwned] has had its say
  /// about a turn nobody waits for any more. With [refusesLater] the turn calls
  /// [require] itself, once its answer has a place to say so.
  static Future<_TurnUserSettings> read(
    dynamic ref, {
    Object? session,
    required Future<Map<String, dynamic>> Function() first,
    Iterable<String> toolIds = const <String>[],
    String? terminalId,
    bool stored = false,
    bool takesNothing = false,
    void Function()? stillOwned,
    bool refusesLater = false,
  }) async {
    final ProviderContainer account = ref.read(_accountContainerProvider);
    final Object asked =
        session ?? account.read(openWebUiAuthSessionEpochProvider);
    Object? owner() =>
        identical(asked, account.read(openWebUiAuthSessionEpochProvider))
        ? openWebUiSettingsOwnerKey(account, account.read(apiServiceProvider))
        : null;
    final ownerKey = owner();
    final cache = account.read(openWebUiUserSettingsCacheProvider);
    final personalConnections = _personalConnectionsAvailable(ref);
    Future<OpenWebUiTurnSettingsRead?> ask({
      bool own = false,
      bool needed = false,
      Stopwatch? since,
    }) => cache.read(
      ownerKey,
      first: first,
      again: () => sendAuthorizedInOpenWebUiSession(
        account,
        asked,
        (api, authSnapshot) => api.getUserSettings(authSnapshot: authSnapshot),
      ),
      current: () => owner() == ownerKey,
      stored: stored,
      own: own,
      needed: needed,
      since: since,
    );
    bool takesServer(Map<String, dynamic>? settings) =>
        personalConnections &&
        (_namesPersonalConnection(toolIds, terminalId) ||
            _filterEnabledDirectTerminalServers(
              _extractConfiguredTerminalServers(settings),
            ).isNotEmpty);
    bool takesOwn(Map<String, dynamic>? settings) =>
        !takesNothing &&
        (takesServer(settings) || _sharesLocation(settings));
    OpenWebUiTurnSettingsRead? answer;
    Object? failure;
    var unread = false;
    try {
      var known = cache.copyFor(ownerKey);
      // With a copy to go by the turn waits its 3 seconds once, though a read
      // it joined shows that it needs one of its own.
      final waited = known == null
          ? null
          : (steadyStopwatch(cache._clock)..start());
      if (!takesOwn(known)) {
        answer = await ask();
        known = answer?.settings;
      }
      if (answer?.own != true && takesOwn(known)) {
        answer = null;
        final needed = takesServer(known);
        final read = await ask(
          own: true,
          needed: needed,
          since: needed ? null : waited,
        );
        unread = read?.own != true;
        // The copy left at the end may be the first to tell of a terminal.
        if (read != null && (read.own || !takesServer(read.settings))) {
          answer = read;
        }
      }
    } catch (error) {
      failure = error;
    }
    // A queued turn waits for a connection that went meanwhile: sent on the
    // copy, it would spend a try on finding out.
    final away = answer == null || stored && (unread || !cache.isFresh(ownerKey))
        ? _outOfReach(account, failure)
        : null;
    if (away != null) answer = null;
    if (answer == null) stillOwned?.call();
    final settings = _TurnUserSettings._(
      answer?.settings,
      away,
      own: answer?.own ?? false,
      personalConnections: personalConnections,
    );
    if (!refusesLater) settings.require();
    return settings;
  }

  /// Null only before a [require] still to come.
  final Map<String, dynamic>? values;

  /// Whether a read this turn started brought [values].
  final bool own;

  /// What says whether anything of the person's own goes along ([read]). Null
  /// takes nothing.
  Map<String, dynamic>? get forTheirOwn => own ? values : null;

  /// Whether personal connections counted as the settings were read. Allowed
  /// only since, they are for the next turn: [values] may be a copy that holds
  /// one removed meanwhile.
  final bool personalConnections;

  /// What kept the read from ever reaching the server, Tailscale's refusal or no
  /// connection: said, and waited out, as for any other request.
  final Object? _reason;

  /// Why the server is out of reach now, whether the read ended with [failure]
  /// or only ran out of time; null when it is not, so that it is what failed.
  static Object? _outOfReach(ProviderContainer account, Object? failure) {
    if (tailscaleRefusalIn(failure) != null) return failure;
    final server = account.read(apiServiceProvider)?.serverConfig;
    final uri = server == null ? null : Uri.tryParse(server.url);
    if (uri != null && uri.host.isNotEmpty) {
      // The read may only have run out of time as the node went.
      if (account
              .read(tailscaleRouterProvider)
              .decideByLastAnswer(uri, explicitOverride: server!.tailscaleRouting)
          case TailscaleRefusedRoute(
            :final reason,
            :final pending,
            :final always,
          )) {
        return TailscaleRouteRefused(
          reason,
          pending: pending,
          always: always,
          uri: uri,
          routing: server.tailscaleRouting,
        );
      }
    }
    try {
      if (account.read(isOnlineProvider)) return null;
    } catch (_) {
      // Connectivity is unresolved.
      return null;
    }
    return _OfflineBeforeAsked();
  }

  void require() {
    if (values == null) throw _reason ?? const ChatSettingsUnread();
  }

  /// Whether the last [backgroundTasks] asked for any.
  bool asksForTasks = false;

  /// The tasks to ask for. [titleGiven] says the person named the chat already.
  Map<String, dynamic> backgroundTasks({
    required bool shouldGenerateTitle,
    bool titleGiven = false,
    bool webSearchEnabled = false,
    bool imageGenerationEnabled = false,
  }) {
    final tasks = _buildOpenWebUiBackgroundTasks(
      userSettings: values,
      shouldGenerateTitle: shouldGenerateTitle,
      webSearchEnabled: webSearchEnabled,
      imageGenerationEnabled: imageGenerationEnabled,
    );
    if (titleGiven) tasks.remove('title_generation');
    asksForTasks = tasks.isNotEmpty;
    return tasks;
  }
}

/// Null [userSettings] are settings that could not be read: no title, tags or
/// follow-ups then.
Map<String, dynamic> _buildOpenWebUiBackgroundTasks({
  required Map<String, dynamic>? userSettings,
  required bool shouldGenerateTitle,
  bool webSearchEnabled = false,
  bool imageGenerationEnabled = false,
}) {
  bool? readBool(Map<String, dynamic>? map, String key) {
    final value = map?[key];
    return value is bool ? value : null;
  }

  bool? readTitleAuto(Map<String, dynamic>? map) {
    final title = map?['title'];
    if (title is Map && title['auto'] is bool) {
      return title['auto'] as bool;
    }
    return null;
  }

  final uiMap = switch (userSettings?['ui']) {
    final Map<String, dynamic> map => map,
    final Map map => map.map((key, value) => MapEntry(key.toString(), value)),
    _ => null,
  };

  final autoTitle = readTitleAuto(userSettings) ?? readTitleAuto(uiMap) ?? true;
  final autoTags =
      readBool(userSettings, 'autoTags') ?? readBool(uiMap, 'autoTags') ?? true;
  final autoFollowUps =
      readBool(userSettings, 'autoFollowUps') ??
      readBool(uiMap, 'autoFollowUps') ??
      true;

  return <String, dynamic>{
    // Default to the same enabled behavior as the web client, but still honor
    // explicit backend-synced user settings when they disable generation.
    if (userSettings != null) ...{
      if (shouldGenerateTitle && autoTitle) 'title_generation': true,
      if (shouldGenerateTitle && autoTags) 'tags_generation': true,
      if (autoFollowUps) 'follow_up_generation': true,
    },
    if (webSearchEnabled) 'web_search': true,
    if (imageGenerationEnabled) 'image_generation': true,
  };
}

bool _shouldGenerateQueuedTitle(
  List<ChatMessage> messages, {
  required String assistantMessageId,
  required bool isTemporary,
}) {
  if (isTemporary) return false;
  final assistantIndex = messages.indexWhere(
    (message) => message.id == assistantMessageId,
  );
  if (assistantIndex < 0) return false;
  return messages
          .take(assistantIndex)
          .where((message) => message.role == 'user')
          .length ==
      1;
}

/// Exposes [_shouldGenerateQueuedTitle] for focused regression tests.
@visibleForTesting
bool shouldGenerateQueuedTitleForTest(
  List<ChatMessage> messages, {
  required String assistantMessageId,
  required bool isTemporary,
}) {
  return _shouldGenerateQueuedTitle(
    messages,
    assistantMessageId: assistantMessageId,
    isTemporary: isTemporary,
  );
}

/// Exposes [_buildOpenWebUiBackgroundTasks] for focused unit tests.
@visibleForTesting
Map<String, dynamic> buildOpenWebUiBackgroundTasksForTest({
  required Map<String, dynamic>? userSettings,
  required bool shouldGenerateTitle,
  bool webSearchEnabled = false,
  bool imageGenerationEnabled = false,
}) {
  return _buildOpenWebUiBackgroundTasks(
    userSettings: userSettings,
    shouldGenerateTitle: shouldGenerateTitle,
    webSearchEnabled: webSearchEnabled,
    imageGenerationEnabled: imageGenerationEnabled,
  );
}

/// The texts Open WebUI fills `{{USER_LOCATION}}` into for a request: the
/// system text it sends ([messages]' system messages) and each of [models]'
/// own system prompt, as far as the model list shows it.
List<String?> _openWebUiRequestPrompts(
  Iterable<Map<String, dynamic>> messages, {
  Iterable<Model?> models = const <Model?>[],
}) {
  String? textOf(Object? content) => switch (content) {
    final String text => text,
    final List<dynamic> parts =>
      parts
          .map((part) => part is Map ? part['text']?.toString() ?? '' : '')
          .join('\n'),
    _ => null,
  };
  String? modelSystem(Model? model) {
    final info = model?.metadata?['info'];
    final params = info is Map ? info['params'] : null;
    final system = params is Map ? params['system'] : null;
    return system is String ? system : null;
  }

  return <String?>[
    for (final message in messages)
      if ((message['role']?.toString().toLowerCase() ?? '') == 'system')
        textOf(message['content']),
    for (final model in models) modelSystem(model),
  ];
}

/// The model a request for [modelId] goes to: [selected] when it is that
/// model, else the account's model list's, as loaded. Null when neither has
/// it.
Model? _openWebUiRequestModel(dynamic ref, String modelId, {Model? selected}) {
  if (selected != null && selected.id == modelId) return selected;
  try {
    final loaded = ref.read(modelsProvider) as AsyncValue<List<Model>>;
    return loaded.asData?.value
        .where((model) => model.id == modelId)
        .firstOrNull;
  } catch (_) {
    return null;
  }
}

/// Exposes [_openWebUiRequestModel] for focused unit tests.
@visibleForTesting
Model? openWebUiRequestModelForTest(
  dynamic ref,
  String modelId, {
  Model? selected,
}) => _openWebUiRequestModel(ref, modelId, selected: selected);

/// Exposes [_openWebUiRequestPrompts] for focused unit tests.
@visibleForTesting
List<String?> openWebUiRequestPromptsForTest(
  Iterable<Map<String, dynamic>> messages, {
  Iterable<Model?> models = const <Model?>[],
}) => _openWebUiRequestPrompts(messages, models: models);

/// [prompts]: the request's texts that may name `{{USER_LOCATION}}`
/// ([_openWebUiRequestPrompts]); a host whose [LocationService.policy] asks
/// the device only when one does reads them.
Future<Map<String, dynamic>> _buildOpenWebUiPromptVariablesForRequest(
  dynamic ref, {
  required DateTime now,
  required _TurnUserSettings? turn,
  Iterable<String?> prompts = const <String?>[],
}) async {
  String userName = 'User';
  String userEmail = 'Unknown';
  String userLanguage = 'en-US';
  String? userLocation;

  try {
    final userData = ref.read(currentUserProvider);
    if (userData is AsyncData) {
      final user = userData.value;
      if (user != null) {
        userName = user.name?.trim().isNotEmpty == true
            ? user.name!.trim()
            : user.email;
        userEmail = user.email;
      }
    }
  } catch (_) {}

  try {
    final String? languageTag = ref.read(appLanguageTagProvider);
    if (languageTag != null) {
      userLanguage = languageTag;
    }
  } catch (_) {}

  try {
    final locationService = ref.read(locationServiceProvider);
    final api = ref.read(apiServiceProvider);
    userLocation = await locationService.resolveLocationForRequest(
      turn?.forTheirOwn,
      api: api,
      prompts: prompts,
    );
  } catch (error, stackTrace) {
    DebugLogger.error(
      'Failed to resolve user location',
      scope: 'chat/providers',
      error: error,
      stackTrace: stackTrace,
    );
  }

  return buildOpenWebUiPromptVariables(
    now: now,
    userName: userName,
    userEmail: userEmail,
    userLanguage: userLanguage,
    userLocation: userLocation,
  );
}

String? _resolveOpenWebUiParentIdForNewUserMessage(List<ChatMessage> messages) {
  for (var index = messages.length - 1; index >= 0; index--) {
    final messageId = messages[index].id.trim();
    if (messageId.isNotEmpty) {
      return messageId;
    }
  }
  return null;
}

/// [history], each message with what any server is sent of it, as this one takes
/// it. Asked for once nothing is waited for any more: a message deleted since has
/// taken the summaries that tell of it along.
List<Map<String, dynamic>> _asServerTakes(
  dynamic ref,
  List<(ChatMessage, Map<String, dynamic>)> history,
) {
  if (ref.read(contextCompactionEnabledProvider) != true) {
    return [for (final (_, sent) in history) sent];
  }
  final now = {
    for (final message in ref.read(chatMessagesProvider) as List<ChatMessage>)
      message.id: message,
  };
  return [
    for (final (message, sent) in history)
      asServerThatShortensTakes(message, sent, now: now[message.id]),
  ];
}

/// What a request made now sends of [history], the system message first. Built
/// again for the request itself: see [_asServerTakes].
List<Map<String, dynamic>> _requestMessagesNow(
  dynamic ref,
  List<(ChatMessage, Map<String, dynamic>)> history, {
  required Map<String, dynamic> chatParams,
  required String? legacyChatSystem,
  required String? globalSystem,
  required bool isTemporary,
}) {
  final conversationMessages = _asServerTakes(ref, history);
  _insertOpenWebUiSystemMessage(
    conversationMessages,
    chatParams: chatParams,
    legacyChatSystem: legacyChatSystem,
    globalSystem: globalSystem,
  );
  return _buildChatCompletionMessages(
    conversationMessages: conversationMessages,
    isTemporary: isTemporary,
  );
}

Map<String, dynamic>? _buildOpenWebUiUserMessage({
  required List<ChatMessage> messages,
  required String? userMessageId,
  required String modelId,
  String? assistantChildMessageId,
  bool useModelIdForModels = false,
}) {
  if (userMessageId == null || userMessageId.isEmpty) {
    return null;
  }

  ChatMessage? userMessage;
  ChatMessage? previousMessage;
  for (var index = 0; index < messages.length; index++) {
    final message = messages[index];
    if (message.id == userMessageId) {
      userMessage = message;
      if (index > 0) {
        previousMessage = messages[index - 1];
      }
      break;
    }
  }
  if (userMessage == null) {
    return null;
  }

  final metadata = userMessage.metadata;
  final parentId =
      message_tree.chatMessageParentId(userMessage) ?? previousMessage?.id;
  final childrenIds = message_tree
      .chatMessageChildrenIds(userMessage)
      .toList(growable: true);
  if (assistantChildMessageId != null &&
      assistantChildMessageId.isNotEmpty &&
      !childrenIds.contains(assistantChildMessageId)) {
    childrenIds.add(assistantChildMessageId);
  }

  final rawModels = metadata?['models'];
  final models = rawModels is List
      ? rawModels
            .map((model) => model?.toString() ?? '')
            .where((model) => model.isNotEmpty)
            .toList(growable: false)
      : <String>[];

  return <String, dynamic>{
    'id': userMessage.id,
    'parentId': parentId,
    'childrenIds': childrenIds,
    'role': userMessage.role,
    'content': userMessage.content,
    if (userMessage.role == 'user')
      'models': useModelIdForModels || models.isEmpty
          ? <String>[modelId]
          : models,
    'timestamp': userMessage.timestamp.millisecondsSinceEpoch ~/ 1000,
    if (userMessage.files != null && userMessage.files!.isNotEmpty)
      'files': userMessage.files,
    if (userMessage.attachmentIds != null &&
        userMessage.attachmentIds!.isNotEmpty)
      'attachment_ids': List<String>.from(userMessage.attachmentIds!),
  };
}

List<Map<String, dynamic>>? _extractTopLevelRequestFiles(
  Map<String, dynamic>? userMessage,
) {
  final rawFiles = userMessage?['files'];
  if (rawFiles is! List) {
    return null;
  }

  final files = rawFiles
      .whereType<Map>()
      .map((file) => file.map((key, value) => MapEntry(key.toString(), value)))
      .toList(growable: false);
  return files.isEmpty ? null : files;
}

bool _isDirectServerToolSelection(String id) {
  return id.startsWith('direct_server:') ||
      id.startsWith(kDirectMcpToolIdPrefix);
}

/// Whether [settings] share a location: the device's, or a place typed in.
bool _sharesLocation(Map<String, dynamic>? settings) {
  final setting = extractUserLocationSetting(settings);
  return setting.autoRefreshEnabled || setting.legacyLocation != null;
}

/// Whether a turn picked a tool server or a terminal of the account's own. A
/// terminal of theirs is picked by its address, the server's by an id.
bool _namesPersonalConnection(Iterable<String> toolIds, String? terminalId) =>
    toolIds.any((id) => id.startsWith(kDirectServerSelectionPrefix)) ||
    (terminalId?.contains('://') ?? false);

List<String> _extractToolIdsForApi(Iterable<String> selectedToolIds) {
  return selectedToolIds
      .where(
        (id) => !_isDirectServerToolSelection(id) && !isLibreChatToolId(id),
      )
      .toList(growable: false);
}

List _extractConfiguredToolServers(Map<String, dynamic>? settings) {
  return effectivePersonalServerList(
    settings,
    PersonalConnectionKind.toolServer.settingsKey,
  );
}

List _extractConfiguredTerminalServers(Map<String, dynamic>? settings) {
  return effectivePersonalServerList(
    settings,
    PersonalConnectionKind.terminal.settingsKey,
  );
}

bool _isConfiguredServerEnabled(dynamic server) {
  if (server is! Map) {
    return false;
  }

  final config = server['config'];
  if (config is Map && config.containsKey('enable')) {
    return config['enable'] == true;
  }

  final enabled = server['enabled'];
  if (enabled is bool) {
    return enabled;
  }

  return true;
}

List _filterSelectedConfiguredToolServers(
  List rawServers,
  Iterable<String> selectedToolIds,
) {
  // Selections name an entry by key or by position plus fingerprint. Resolve
  // them against the list being sent, so a selection made before the list was
  // reordered or pruned never lands on a different server.
  final selection = resolvePersonalToolSelections(rawServers, selectedToolIds);
  final filtered = <dynamic>[];
  for (final index in selection.matchedIndices) {
    final server = rawServers[index];
    if (server is Map && _isConfiguredServerEnabled(server)) {
      filtered.add(server);
    }
  }
  return filtered;
}

List _filterEnabledDirectTerminalServers(List rawServers) {
  final filtered = <dynamic>[];
  for (final server in rawServers) {
    if (server is! Map || !_isConfiguredServerEnabled(server)) {
      continue;
    }

    final serverId = server['id']?.toString().trim();
    final url = server['url']?.toString().trim() ?? '';
    if ((serverId == null || serverId.isEmpty) && url.isNotEmpty) {
      filtered.add(server);
    }
  }

  return filtered;
}

/// Drops `direct_server:` selections that name no current connection and tells
/// the personal connections screen which ones went, instead of letting a
/// stale position pick up whichever server now sits there.
void _clearUnresolvedPersonalToolSelections(
  dynamic ref,
  List<String> unresolvedIds,
) {
  final current = List<String>.from(ref.read(selectedToolIdsProvider) as List);
  final remaining = current
      .where((id) => !unresolvedIds.contains(id))
      .toList(growable: false);
  if (remaining.length == current.length) return;
  ref.read(selectedToolIdsProvider.notifier).set(remaining);
  ref
      .read(personalSelectionNoticeProvider.notifier)
      .add(unresolvedIds.map(personalToolSelectionLabel));
}

/// Whether the account's personal tool servers and terminals may join a
/// request. Open WebUI 0.12.4 ignores them while Direct Integrations is off,
/// as its web client no longer sends them then.
bool _personalConnectionsAvailable(dynamic ref) =>
    ref.read(personalConnectionsOfferedProvider) as bool;

/// The personal tool servers and terminals a request carries; null for none,
/// and when they could not be put together.
///
/// A picked tool server that is gone is switched off, and said so, when the
/// turn is [inOpenChat]: the picks of [ref] are that chat's.
Future<List<Map<String, dynamic>>?> _resolveToolServersForRequest(
  dynamic ref, {
  required dynamic api,
  required _TurnUserSettings? turn,
  required List<String> selectedToolIds,
  required bool inOpenChat,
  List<PersonalToolAdmission>? admitted,
}) async {
  try {
    // Their specs are not fetched either: an unreachable server would only
    // hold the request up.
    final userSettings = turn?.forTheirOwn;
    if (turn == null ||
        userSettings == null ||
        !turn.personalConnections ||
        !_personalConnectionsAvailable(ref)) {
      return null;
    }
    final configuredToolServers = _extractConfiguredToolServers(userSettings);
    final unresolved = resolvePersonalToolSelections(
      configuredToolServers,
      selectedToolIds,
    ).unresolvedIds;
    if (inOpenChat && unresolved.isNotEmpty) {
      _clearUnresolvedPersonalToolSelections(ref, unresolved);
    }
    final selectedRawToolServers = _filterSelectedConfiguredToolServers(
      configuredToolServers,
      selectedToolIds,
    );
    final directTerminalServers = _filterEnabledDirectTerminalServers(
      _extractConfiguredTerminalServers(userSettings),
    );

    if (selectedRawToolServers.isEmpty && directTerminalServers.isEmpty) {
      return null;
    }

    final resolved = <Map<String, dynamic>>[];
    if (selectedRawToolServers.isNotEmpty) {
      resolved.addAll(
        await _resolveToolServers(
          selectedRawToolServers,
          api,
          admitted: admitted,
        ),
      );
    }
    if (directTerminalServers.isNotEmpty) {
      resolved.addAll(
        await _resolveToolServers(
          directTerminalServers,
          api,
          terminal: true,
          admitted: admitted,
        ),
      );
    }

    return resolved.isEmpty ? null : resolved;
  } catch (_) {
    return null;
  }
}

/// Builds the chat-completion request `messages` for both the foreground
/// ([runQueuedCompletion]) and headless ([runHeadlessCompletion]) paths:
/// rebuild the live conversation history (skip archived/non-history rows,
/// sanitize content, merge attachment/file/output payloads), prepend the
/// effective system message (chat `params.system`, then the legacy
/// conversation prompt, then the user prompt) when one is absent, then apply
/// [_buildChatCompletionMessages].
///
/// Only a temporary chat's history keeps its attachments, so only there are
/// they fetched: a saved chat's request carries its system message alone.
Future<List<Map<String, dynamic>>> _buildCompletionRequestMessages({
  required dynamic api,
  required List<ChatMessage> messages,
  required Map<String, dynamic> chatParams,
  required String? conversationSystemPrompt,
  required String? userSystemPrompt,
  required bool isTemporary,
  OpenWebUiAdmittedBaseline? baseline,
}) async {
  final conversationMessages = <Map<String, dynamic>>[];
  for (final msg in messages) {
    if (_isArchivedAssistantVariant(msg)) continue;
    if (!_shouldIncludeConversationHistoryMessage(msg)) continue;
    final cleaned = outboundProviderReplayText(msg);
    final attachments = msg.attachmentIds ?? const <String>[];
    if (attachments.isNotEmpty && isTemporary) {
      final messageMap = await _buildMessagePayloadWithAttachments(
        api: api,
        role: msg.role,
        cleanedText: cleaned,
        attachmentIds: attachments,
      );
      if (msg.files != null && msg.files!.isNotEmpty) {
        final raw = messageMap['files'];
        final existing = raw is List
            ? raw.whereType<Map<String, dynamic>>().toList()
            : <Map<String, dynamic>>[];
        messageMap['files'] = [...existing, ...msg.files!];
      }
      if (msg.output != null && msg.output!.isNotEmpty) {
        messageMap['output'] = msg.output;
      }
      conversationMessages.add(messageMap);
    } else {
      conversationMessages.add({
        'role': msg.role,
        'content': cleaned,
        if (msg.files != null) 'files': msg.files,
        if (msg.output != null) 'output': msg.output,
      });
    }
  }

  _insertOpenWebUiSystemMessage(
    conversationMessages,
    chatParams: chatParams,
    legacyChatSystem: conversationSystemPrompt,
    globalSystem: userSystemPrompt,
    baseline: baseline,
  );

  return _buildChatCompletionMessages(
    conversationMessages: conversationMessages,
    isTemporary: isTemporary,
  );
}

@visibleForTesting
Future<List<Map<String, dynamic>>>
buildOpenWebUiCompletionRequestMessagesForTest({
  required List<ChatMessage> messages,
  dynamic api,
  bool isTemporary = true,
}) => _buildCompletionRequestMessages(
  api: api,
  messages: messages,
  chatParams: const <String, dynamic>{},
  conversationSystemPrompt: null,
  userSystemPrompt: null,
  isTemporary: isTemporary,
);

/// Last `user`-role message id in [messages], scanning newest-first; `null`
/// when none exists.
String? _lastUserMessageId(List<ChatMessage> messages) {
  for (int i = messages.length - 1; i >= 0; i--) {
    if (messages[i].role == 'user') {
      return messages[i].id;
    }
  }
  return null;
}

/// Whether [modelId] looks like a reasoning model, based on common naming
/// patterns (o1/o3/deepseek-r1/reasoning/think).
bool _modelUsesReasoning(String modelId) {
  final m = modelId.toLowerCase();
  return m.contains('o1') ||
      m.contains('o3') ||
      m.contains('deepseek-r1') ||
      m.contains('reasoning') ||
      m.contains('think');
}

List<Map<String, dynamic>> _buildChatCompletionMessages({
  required List<Map<String, dynamic>> conversationMessages,
  required bool isTemporary,
}) {
  final requestMessages = isTemporary
      ? conversationMessages
      : conversationMessages.where((message) {
          return (message['role']?.toString().toLowerCase() ?? '') == 'system';
        });

  return requestMessages
      .map((message) => Map<String, dynamic>.from(message))
      .toList(growable: false);
}

bool _coerceBool(dynamic value, {required bool fallback}) {
  if (value is bool) {
    return value;
  }
  if (value is String) {
    final normalized = value.trim().toLowerCase();
    if (normalized == 'true' || normalized == '1') {
      return true;
    }
    if (normalized == 'false' || normalized == '0') {
      return false;
    }
  }
  if (value is num) {
    return value != 0;
  }
  return fallback;
}

bool modelSupportsTerminal(dynamic selectedModel) {
  final metadata = selectedModel?.metadata as Map<String, dynamic>?;
  final info = metadata?['info'] as Map<String, dynamic>?;
  final infoMeta = info?['meta'] as Map<String, dynamic>?;
  final capabilities = infoMeta?['capabilities'];
  if (capabilities is Map) {
    return _coerceBool(capabilities['terminal'], fallback: true);
  }
  return true;
}

String? _resolveTerminalIdForRequest({required String? selectedTerminalId}) {
  String? normalize(dynamic value) {
    final text = value?.toString().trim();
    if (text == null || text.isEmpty) {
      return null;
    }
    return text;
  }

  final explicitSelection = normalize(selectedTerminalId);
  if (explicitSelection != null) {
    return explicitSelection;
  }

  return null;
}

@visibleForTesting
List<String> extractToolIdsForApiForTest(List<String> selectedToolIds) {
  return _extractToolIdsForApi(selectedToolIds);
}

@visibleForTesting
List filterSelectedConfiguredToolServersForTest({
  required List rawServers,
  required List<String> selectedToolIds,
}) {
  return _filterSelectedConfiguredToolServers(rawServers, selectedToolIds);
}

@visibleForTesting
List<Map<String, dynamic>> buildChatCompletionMessagesForTest({
  required List<Map<String, dynamic>> conversationMessages,
  required bool isTemporary,
}) {
  return _buildChatCompletionMessages(
    conversationMessages: conversationMessages,
    isTemporary: isTemporary,
  );
}

@visibleForTesting
String? resolveTerminalIdForRequestForTest(String? selectedTerminalId) {
  return _resolveTerminalIdForRequest(selectedTerminalId: selectedTerminalId);
}

/// Stops the Hermes run owned by the visible assistant and clears its session
/// binding before a navigation/reset replaces the message list.
void _observeDetachedCancellation(
  Future<void>? cancellation, {
  required String scope,
}) {
  if (cancellation == null) return;
  unawaited(
    cancellation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {
        // Cancellation is best-effort after registry ownership was revoked.
        // Observe hostile transport cleanup futures so they cannot surface as
        // uncaught zone errors from synchronous UI actions.
        try {
          DebugLogger.error('detached-cancellation-failed', scope: scope);
        } catch (_) {}
      },
    ),
  );
}

/// The answers of question [questionId] besides [placeholderId] when all of
/// them are empty ones a hold of it left, and null once one of them answers
/// it. An earlier hold's answer is marked held ([kCompletionHeldMetadataKey])
/// in the transcript, or the stored chat knows it as one
/// ([ChatsDao.questionAnswers]): the transcript's copy is usually the one its
/// send showed, which no mark reaches, and the stored row may be one a pull
/// wrote.
///
/// The transcript is read only while it shows [owner]'s chat: message ids
/// are a chat's own, and another chat may hold the same ones.
Future<Set<String>?> _heldQuestionEarlierHolds(
  dynamic ref,
  OpenWebUiCompletionOwner owner, {
  required String? questionId,
  required String placeholderId,
}) async {
  final earlierHolds = <String>{};
  if (questionId == null) return earlierHolds;
  final shownAnswers = <ChatMessage>[];
  if (activeOpenWebUiChatIdForMutation(ref, owner) != null) {
    final shown = ref.read(chatMessagesProvider) as List<ChatMessage>;
    final at = shown.indexWhere((m) => m.id == questionId);
    if (at >= 0) {
      for (final later in shown.skip(at + 1)) {
        if (later.role == 'user') break;
        if (later.role == 'assistant') shownAnswers.add(later);
      }
    }
  }
  final stored =
      await owner.database?.chatsDao.questionAnswers(
        owner.chatId,
        questionId,
      ) ??
      (answers: const <String>[], holds: const <String>{});
  // Whether [id] answers the question: false for an earlier hold's, noted.
  bool answers(String id, {Object? metadata}) {
    if (id == placeholderId || earlierHolds.contains(id)) return false;
    if ((metadata is Map && metadata[kCompletionHeldMetadataKey] == true) ||
        stored.holds.contains(id)) {
      earlierHolds.add(id);
      return false;
    }
    return true;
  }

  for (final answer in shownAnswers) {
    if (answers(answer.id, metadata: answer.metadata)) return null;
  }
  for (final id in stored.answers) {
    if (answers(id)) return null;
  }
  return earlierHolds;
}
