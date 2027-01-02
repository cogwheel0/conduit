part of 'chat_providers.dart';

/// How often a start the server deferred (starting up, the previous turn
/// still being saved) is tried, with the same request id.
const int _libreChatStartAttempts = 4;

/// Marks a message the server has not confirmed yet: its id is still the one
/// minted here, so no later turn may name it as its parent. In memory only.
const String _kLibreChatPendingKey = 'libreChatPending';

/// The approval or question a LibreChat run is paused on, on its reply while
/// it waits. In memory only; the overlay that answers it reads this.
const String kLibreChatPendingActionKey = 'libreChatPendingAction';

/// The waits LibreChat turns use between start attempts and reconnects.
/// Tests replace it to run without real time.
final libreChatTurnSleepProvider = Provider<Future<void> Function(Duration)>(
  (ref) => Future<void>.delayed,
);

/// The chat a LibreChat turn belongs to: none yet for a new chat, which the
/// server names when it starts the turn.
final class _LibreChatConversationOwner {
  _LibreChatConversationOwner(Conversation? conversation)
    : _snapshot = conversation;

  Conversation? _snapshot;

  /// For a new chat the server has not named yet: the id of the turn's own
  /// user message, which only the draft it was sent from shows. New Chat,
  /// or another draft's send, is not this turn's draft.
  String? Function()? draftMessageId;

  String? get conversationId => _snapshot?.id;
  String? get _title => _snapshot?.title;

  /// The notifier scope of the chat, for its owner checks.
  String? get notifierConversationId {
    final snapshot = _snapshot;
    return snapshot == null
        ? null
        : chatMutationOwnerScopeForConversation(snapshot);
  }

  bool isActive(dynamic ref) {
    final active = ref.read(activeConversationProvider) as Conversation?;
    final snapshot = _snapshot;
    if (snapshot == null) {
      if (active != null) return false;
      final draftId = draftMessageId?.call();
      if (draftId == null) return false;
      final shown = ref.read(chatMessagesProvider) as List<ChatMessage>;
      return shown.any((message) => message.id == draftId);
    }
    return active != null &&
        isLibreChatConversation(active) &&
        active.id == snapshot.id;
  }

  void bind(Conversation conversation) => _snapshot = conversation;
}

/// Refuses a new LibreChat chat while temporary chat is on, before anything
/// is sent: LibreChat would keep it in the history.
final class LibreChatTemporaryChatException implements TemporaryChatRefused {
  const LibreChatTemporaryChatException();

  @override
  String toString() =>
      'LibreChatTemporaryChatException: LibreChat keeps every chat; turn '
      'off temporary chat to send';
}

/// Whether [message] is a LibreChat turn its server has not accepted: its id
/// is this device's, which the server knows nothing of (to fork from, say).
bool isUnconfirmedLibreChatMessage(ChatMessage message) =>
    message.metadata?[_kLibreChatPendingKey] == true;

/// Refuses a second turn in a LibreChat chat while its reply still runs,
/// before anything is written: it would follow the running reply, which
/// would then go on with no Stop.
final class LibreChatReplyRunningException implements Exception {
  const LibreChatReplyRunningException();

  @override
  String toString() =>
      'LibreChatReplyRunningException: a reply is still running in this chat';
}

/// Whether a LibreChat reply still runs in [active], or, with no chat open,
/// in the draft a new chat is starting from (the server has not named it
/// yet): a second turn there is refused.
bool isLibreChatReplyRunning(dynamic ref, Conversation? active) {
  final runs = ref.read(libreChatRunRegistryProvider) as LibreChatRunRegistry;
  final running = active != null
      ? runs.forConversation(active.id)
      : runs.forDraft(ref.read(chatMessagesProvider) as List<ChatMessage>);
  return running != null;
}

/// Whether a regeneration in [active] with [model] runs on LibreChat.
bool usesLibreChatTransportForRegeneration(Conversation? active, Model model) =>
    active == null ? isLibreChatModel(model) : isLibreChatConversation(active);

/// The message a new LibreChat turn answers: the latest message the server
/// has confirmed. Messages minted here and never confirmed (a turn that
/// failed to start) are passed over.
String? _libreChatParentFor(List<ChatMessage> messages) {
  for (final message in messages.reversed) {
    if (message.metadata?[_kLibreChatPendingKey] == true) continue;
    return message.id;
  }
  return null;
}

/// Takes [unsent], a user message the server never took, out of the chat
/// with everything after it (its failed reply), and out of its parent's
/// replies.
void _dropUnsentLibreChatTurn(dynamic ref, ChatMessage unsent) {
  final notifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  final messages = ref.read(chatMessagesProvider) as List<ChatMessage>;
  final index = messages.indexWhere((message) => message.id == unsent.id);
  if (index < 0) return;
  notifier.setMessages(messages.sublist(0, index));
  final parentId = unsent.metadata?['parentId'];
  if (parentId is! String) return;
  notifier.updateMessageById(parentId, (parent) {
    final children = message_tree.chatMessageChildrenIds(parent);
    if (!children.contains(unsent.id)) return parent;
    return parent.copyWith(
      metadata: <String, dynamic>{
        ...?parent.metadata,
        'childrenIds': [
          for (final id in children)
            if (id != unsent.id) id,
        ],
      },
    );
  });
}

/// How an uploaded file shows on the user's message until the server's copy
/// replaces it: the same descriptor the stored message maps to.
Map<String, dynamic> _libreChatFileDescriptor(Map<String, dynamic> file) {
  final type = file['type'];
  final isImage =
      (type is String && type.startsWith('image/')) || file['width'] is num;
  return <String, dynamic>{
    'type': isImage ? 'image' : 'file',
    'url': file['filepath'],
    'name': ?file['filename'],
    'size': ?file['bytes'],
    if (type is String) 'content_type': type,
    'libreChatFileId': ?file['file_id'],
  };
}

/// The ids of [message]'s LibreChat uploads, sendable again: records the
/// composer no longer holds (it forgets them once their turn goes out, and
/// a reopened chat never had them) are rebuilt from the files the message
/// shows, so an edited message goes out with its files. Null when it has
/// none.
List<String>? reattachLibreChatFiles(dynamic ref, ChatMessage message) {
  final files = message.files;
  if (files == null || files.isEmpty) return null;
  final uploads = ref.read(
    libreChatUploadedFilesProvider.notifier,
  ) as LibreChatUploadedFiles;
  final ids = <String>[];
  for (final file in files) {
    final id = file['libreChatFileId'];
    if (id is! String || id.isEmpty) continue;
    if (!uploads.has(id)) {
      final type = file['content_type'];
      uploads.record(<String, dynamic>{
        'file_id': id,
        'filepath': ?file['url'],
        'filename': ?file['name'],
        'bytes': ?file['size'],
        if (type is String) 'type': type,
      });
    }
    ids.add(id);
  }
  return ids.isEmpty ? null : ids;
}

String _libreChatDraftTitle(String text) {
  final line = shownQuestionText(text).trim().split('\n').first.trim();
  if (line.isEmpty) return kNewChatTitle;
  return line.length <= 60 ? line : '${line.substring(0, 57)}...';
}

/// Sends [message] in the active LibreChat chat, or starts one, with
/// [model] and the tools in [toolIds] (none when null, as for the other
/// backends). [replacing] is a message of this chat the server never took,
/// which this send takes the place of, with its reply. [temporary] refuses to
/// start one.
Future<void> _sendLibreChatMessage(
  dynamic ref,
  String message,
  List<String>? attachments, {
  required Model model,
  List<String>? toolIds,
  ChatSendVoiceContext? voice,
  void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,
  ChatMessage? replacing,
  required bool temporary,
  List<FileUploadState> states = const [],

  /// The message as the page shows it already: it goes on under the same ids.
  TurnOnItsWay? ahead,
}) async {
  if (voice?.reply != null) {
    throw StateError('LibreChat chats do not keep spoken answers.');
  }
  final active = ref.read(activeConversationProvider) as Conversation?;
  if (active != null && !isLibreChatConversation(active)) {
    throw const ChatBackendNotReadyException(
      ChatBackendNotReady.modelCannotAnswer,
    );
  }
  // LibreChat keeps every chat it starts, so a new chat meant to stay out of
  // the history is not sent there.
  if (active == null && temporary) {
    throw const LibreChatTemporaryChatException();
  }
  // One turn at a time in a chat: a send that slipped past the composer's
  // Stop (a shortcut, the expanded editor) is refused here.
  if (isLibreChatReplyRunning(ref, active)) {
    throw const LibreChatReplyRunningException();
  }
  final target = libreChatTargetOf(model);
  final streams =
      ref.read(libreChatStreamClientProvider) as LibreChatStreamClient?;
  if (target == null || streams == null) {
    throw StateError('The selected LibreChat model is not available.');
  }
  // Files went up when they were attached; the turn names them. A file
  // whose upload this session no longer holds stops the send rather than
  // going out without it.
  final uploads = ref.read(
    libreChatUploadedFilesProvider.notifier,
  ) as LibreChatUploadedFiles;
  final fileIds = attachments ?? const <String>[];
  refuseOtherModelFiles(fileIds, taken: uploads.has, states: states);
  final files = uploads.recordsFor(fileIds);
  // The send's own tools: a follow-up that leaves the composer alone does
  // not take the tools picked for the unsent draft.
  final tools = libreChatModelTakesTools(model)
      ? libreChatToolSelectionFor(toolIds ?? const <String>[])
      : const LibreChatToolSelection();
  final mutationOwner = captureChatMutationOwner(ref, active);
  // One that failed is kept until this one is safe, which it becomes.
  final again = replacing == null
      ? null
      : (ref.read(sentMessagesProvider) as SentMessages).again(replacing.id) ??
            _keepSent(ref, message, fromBox: false, model: model);
  if (replacing != null) _dropUnsentLibreChatTurn(ref, replacing);
  final existing = ref.read(chatMessagesProvider) as List<ChatMessage>;
  final parentId = active == null ? null : _libreChatParentFor(existing);
  final userId = ahead?.userMessageId ?? const Uuid().v4();
  if (replacing != null) {
    (ref.read(leftInBoxProvider) as LeftInBox).isNow(replacing.id, userId);
  }
  final assistantId = ahead?.assistantMessageId ?? const Uuid().v4();
  final now = DateTime.now();
  final user = ChatMessage(
    id: userId,
    role: 'user',
    content: message,
    timestamp: now,
    model: model.id,
    attachmentIds: fileIds.isEmpty ? null : List<String>.of(fileIds),
    files: files.isEmpty
        ? null
        : [for (final file in files) _libreChatFileDescriptor(file)],
    metadata: <String, dynamic>{
      'parentId': parentId,
      'childrenIds': <String>[assistantId],
      'models': <String>[model.id],
      _kLibreChatPendingKey: true,
    },
  );
  final placeholder = ChatMessage(
    id: assistantId,
    role: 'assistant',
    content: '',
    timestamp: now,
    model: model.id,
    isStreaming: true,
    metadata: <String, dynamic>{
      'parentId': userId,
      'childrenIds': const <String>[],
      'transport': kLibreChatTransport,
      _kLibreChatPendingKey: true,
      if (model.name.trim().isNotEmpty) 'modelName': model.name.trim(),
    },
  );
  final notifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  if (parentId != null) {
    notifier.updateMessageById(parentId, (parent) {
      final children = message_tree
          .chatMessageChildrenIds(parent)
          .toList(growable: true);
      if (children.contains(userId)) return parent;
      return parent.copyWith(
        metadata: <String, dynamic>{
          ...?parent.metadata,
          'childrenIds': [...children, userId],
        },
      );
    });
  }
  notifier.addMessages([user, placeholder]);
  final handle = ChatSendPlaceholderHandle._(
    userMessageId: userId,
    assistantMessageId: assistantId,
    mutationOwner: mutationOwner,
  );
  if (again != null) handle._keptAs(again);
  onAssistantPlaceholderCreated?.call(handle);

  final request = LibreChatTurnRequest(
    text: message,
    endpoint: target.endpoint,
    endpointType: target.endpointType,
    model: target.model,
    agentId: target.agentId,
    spec: target.spec,
    conversationId: active?.id,
    parentMessageId: parentId,
    clientRequestId: const Uuid().v4(),
    files: [for (final file in files) libreChatTurnFile(file)],
    ephemeralAgent: tools.toEphemeralAgent(),
    parameters: target.turnParameters,
  );
  final account = ref.read(activeLibreChatAccountProvider) as LibreChatAccount?;
  handle._sent?.known(
    said: message,
    parentId: parentId,
    before: [
      for (final shown in existing)
        if (shown.role == 'user' &&
            message_tree.chatMessageParentId(shown) == parentId)
          shown.id,
    ],
    startsChat: active != null || account == null
        ? null
        : libreChatConversationStartedBy(
            userId: account.userId,
            clientRequestId: request.clientRequestId,
          ),
  );
  final registry =
      ref.read(libreChatRunRegistryProvider) as LibreChatRunRegistry;
  try {
    await _runLibreChatTurn(
      registry,
      streams: streams,
      owner: _LibreChatConversationOwner(active),
      request: request,
      user: user,
      assistant: placeholder,
      model: model,
      sendHandle: handle,
    );
  } catch (_) {
    if (again != null) standsFailed(again, _shownIn(ref));
    rethrow;
  }
  handle.accepted = true;
  // Spent once the server has the turn. A refused one keeps them, for the
  // draft that is sent again. Read through the registry: the page that sent
  // may be gone.
  registry._ref.read(libreChatUploadedFilesProvider.notifier).forget(fileIds);
}

/// Starts [request] and follows it, trying a start the server deferred
/// again with the same request id, so the server takes it once.
Stream<LibreChatTurnUpdate> _startLibreChatTurn(
  LibreChatRun run,
  LibreChatTurnRunner runner,
  LibreChatTurnRequest request,
  Future<void> Function(Duration) sleep,
) async* {
  for (var attempt = 1; ; attempt++) {
    // `yield*` would pass the start's error on rather than throw it here.
    var started = false;
    try {
      await for (final update in runner.run(request)) {
        started = true;
        yield update;
      }
      return;
    } on LibreChatTurnDeferredException catch (error) {
      if (started || attempt >= _libreChatStartAttempts) rethrow;
      final wait = error.retryAfter ?? Duration(seconds: 2 * attempt);
      await sleep(
        wait > const Duration(seconds: 30) ? const Duration(seconds: 30) : wait,
      );
      if (run._stopRequested) return;
    }
  }
}

/// [LibreChatTurnClient] of [run]: never another account's, whoever signed in.
FutureOr<LibreChatStreamClient?> _libreChatClientOf(
  Ref ref,
  LibreChatRun run,
  LibreChatStreamClient last, {
  required bool expired,
}) {
  final container = ref.container;
  bool left() {
    final registry = container.read(libreChatRegistryProvider).value;
    return registry != null && registry.activeId != run.accountId;
  }

  LibreChatStreamClient? client() {
    final now = container.read(libreChatStreamClientProvider);
    return expired && identical(now, last) ? null : now;
  }

  if (left()) return null;
  if (client() case final now?) return now;
  final next = Completer<LibreChatStreamClient?>();
  void look() {
    if (next.isCompleted) return;
    final gone = left();
    final now = gone ? null : client();
    if (gone || now != null) next.complete(now);
  }

  final watches = [
    container.listen(libreChatRegistryProvider, (_, _) => look()),
    container.listen(libreChatStreamClientProvider, (_, _) => look()),
  ];
  return Future.any([next.future, run.done.then((_) => null)]).whenComplete(() {
    for (final watch in watches) {
      watch.close();
    }
  });
}

/// Runs one LibreChat turn into the chat: a new turn from [request], or,
/// without one, the generation already running in the owner's chat.
///
/// The run lives in [libreChatRunRegistryProvider], not in the visible
/// message list: it carries on while another chat is open and is put back
/// when its own is opened again. When it ends, the conversation is fetched
/// so the stored copy holds what the server saved, and the server's rows
/// take the place of the ones shown while it ran.
///
/// Returns once the server has taken a new turn, while the reply still runs,
/// so the composer is free for the next message. Throws when the turn ended
/// before the server took it (refused, or stopped while starting): the
/// message was never sent, and its draft stays.
Future<void> _runLibreChatTurn(
  LibreChatRunRegistry registry, {
  required LibreChatStreamClient streams,
  required _LibreChatConversationOwner owner,
  LibreChatTurnRequest? request,
  Map<String, dynamic>? followStatus,
  ChatMessage? user,
  required ChatMessage assistant,
  Model? model,
  ChatSendPlaceholderHandle? sendHandle,
  String? replaces,
}) async {
  // The caller's ref may be a page's, gone once the page closes, or the chat
  // notifier's own; the run outlives both, so it reads through the
  // registry's.
  final runRef = registry._ref;
  final sleep = runRef.read(libreChatTurnSleepProvider);
  final following = request == null;
  final createdAt = followStatus?['createdAt'];
  final followCreatedAt = createdAt is int ? createdAt : null;
  final opened = {
    if (following)
      for (final message in runRef.read(chatMessagesProvider)) message.id,
  };
  final run =
      LibreChatRun._(
          assistantMessageId: assistant.id,
          userMessageId: user?.id,
          accountId: runRef.read(activeLibreChatAccountProvider)?.id,
          turn: request?.toJson() ?? <String, dynamic>{},
        )
        ..user = user
        ..assistant = assistant
        // A followed reply's generation, which Stop names so it cannot end
        // a newer one another device started.
        ..generationCreatedAt = followCreatedAt
        .._replaces = replaces;
  final runner = LibreChatTurnRunner(
    streams,
    sleep: sleep,
    cancelToken: run._requests,
    lifecycle: runRef.read(appLifecycleProvider),
    network: runRef.read(connectivityPortProvider),
    client: (last, {required expired}) =>
        _libreChatClientOf(runRef, run, last, expired: expired),
  );
  run._endWait = runner.endWait;
  // Not `ref.listen`: that pauses with a page.
  final clients = runRef.container.listen(
    libreChatStreamClientProvider,
    (_, _) => runner.endWait(),
  );
  unawaited(run.done.then((_) => clients.close()));
  registry._add(run);
  owner.draftMessageId ??= () => run.userMessageId;
  // The account the turn runs for: a chat the server names is listed in its
  // database, never in one signed in since.
  final startDatabase = runRef
      .read(chatDatabaseRepositoryProvider)
      .libreChatLocation
      ?.database;
  final startConversationId = owner.conversationId;
  if (startConversationId != null) registry._bind(run, startConversationId);
  final held = ChatGenerationHold(runRef);
  run._generation = held;
  final projector = StructuredOutputStreamingProjector();
  var content = assistant.content;
  var materialized = !following;
  String? pendingTitle;
  String? latestTitle;
  // A followed generation is already the server's.
  var taken = following;
  final admitted = Completer<void>();
  if (following) admitted.complete();
  void refuseAdmission(Object error, [StackTrace? stackTrace]) {
    if (!admitted.isCompleted) admitted.completeError(error, stackTrace);
  }

  ChatMessagesNotifier notifier() => runRef.read(chatMessagesProvider.notifier);
  bool ownerActive() =>
      runRef.read(activeLibreChatAccountProvider)?.id == run.accountId &&
      owner.isActive(runRef);

  void updateAssistant(ChatMessage Function(ChatMessage message) change) {
    run.assistant = change(run.assistant!);
    if (ownerActive()) {
      notifier().updateMessageById(run.assistantMessageId, change);
    }
  }

  // A followed turn shows its messages once the stream says what they are, or
  // once its server is lost: a reply nobody sees could not be stopped.
  // A reply the history already shows becomes the live one in its row.
  void materialize() {
    if (materialized) return;
    materialized = true;
    if (!ownerActive()) return;
    final current = runRef.read(chatMessagesProvider);
    final runUser = run.user;
    final shown = current.any((m) => m.id == run.assistantMessageId);
    notifier().answersAskedHere.follow(run.assistantMessageId);
    notifier().addMessages([
      if (runUser != null && !current.any((m) => m.id == runUser.id)) runUser,
      if (!shown) run.assistant!,
    ]);
    if (shown) {
      notifier().updateMessageById(
        run.assistantMessageId,
        (_) => run.assistant!,
      );
    }
  }

  void applyTitle(String title) {
    latestTitle = title;
    final conversationId = owner.conversationId;
    if (conversationId == null) {
      pendingTitle = title;
      return;
    }
    if (ownerActive()) {
      final active = runRef.read(activeConversationProvider);
      if (active != null && active.title != title) {
        runRef
            .read(activeConversationProvider.notifier)
            .set(active.copyWith(title: title));
      }
    }
    // A title arriving after the account was left belongs to that account,
    // not to the chat with the same id the new one lists.
    if (runRef.read(activeLibreChatAccountProvider)?.id != run.accountId) {
      return;
    }
    runRef
        .read(conversationsProvider.notifier)
        .applyLibreChatGeneratedTitle(conversationId, title);
  }

  void bindConversation(String conversationId) {
    registry._bind(run, conversationId);
    if (owner.conversationId != null) return;
    final wasActive = ownerActive();
    final now = DateTime.now();
    final visible = wasActive
        ? List<ChatMessage>.of(runRef.read(chatMessagesProvider))
        : <ChatMessage>[?run.user, ?run.assistant];
    final conversation = stampLibreChatProvenance(
      withChatStorageProvenance(
        Conversation(
          id: conversationId,
          title: pendingTitle ?? _libreChatDraftTitle(run.user?.content ?? ''),
          createdAt: now,
          updatedAt: now,
          model: model?.id,
          messages: visible,
        ),
        ChatStorageKind.libreChat,
      ),
    );
    owner.bind(conversation);
    runRef
        .read(libreChatActiveGenerationsProvider.notifier)
        .noteStarted(conversation.copyWith(messages: const <ChatMessage>[]));
    sendHandle?._bindConversation(conversation);
    if (wasActive) {
      runRef.read(activeConversationProvider.notifier).set(conversation);
    }
    // Listed at once, so the chat can be found again while its first reply
    // runs (sync skips a generating chat): its envelope only, as the server
    // named it, with nothing queued. The pull after the turn fills it in.
    unawaited(
      _listLibreChatChat(runRef, startDatabase, conversationId, conversation),
    );
    final title = pendingTitle;
    if (title != null) applyTitle(title);
  }

  void confirmUser(Map<String, dynamic> serverUser) {
    final serverId = serverUser['messageId'];
    if (serverId is! String || serverId.isEmpty) return;
    final localId = run.userMessageId;
    if (localId == null) {
      // A followed turn: the user message comes from the server.
      final text = serverUser['text'];
      final parent = serverUser['parentMessageId'];
      run.user = ChatMessage(
        id: serverId,
        role: 'user',
        content: text is String ? text : '',
        timestamp: DateTime.now(),
        metadata: <String, dynamic>{
          'parentId': parent is String && parent != kLibreChatRootParentId
              ? parent
              : null,
          'childrenIds': <String>[run.assistantMessageId],
        },
      );
      run.userMessageId = serverId;
      run.assistant = run.assistant!.copyWith(
        metadata: <String, dynamic>{
          ...?run.assistant!.metadata,
          'parentId': serverId,
        },
      );
      if (materialized && ownerActive()) {
        // The reply is on screen without its question: both again, in order.
        final shown = runRef.read(chatMessagesProvider);
        if (!shown.any((message) => message.id == serverId)) {
          notifier().removeMessageById(run.assistantMessageId);
        }
        materialized = false;
      }
      return;
    }
    if (ownerActive()) {
      notifier()
        ..renameMessage(localId, serverId)
        ..updateMessageById(serverId, _withoutPending);
    }
    // A stream resumed again names the same message: nothing was replaced.
    if (localId != serverId) {
      run._renamed[localId] = serverId;
      runRef.read(leftInBoxProvider).isNow(localId, serverId);
      registry._noteReplaced(localId, serverId);
    }
    run.userMessageId = serverId;
    run.user = _withoutPending(run.user!.copyWith(id: serverId));
    run.assistant = run.assistant!.copyWith(
      metadata: <String, dynamic>{
        ...?run.assistant!.metadata,
        'parentId': serverId,
      },
    );
  }

  // The reply's parts as the stream last reported them: re-read as ended
  // once the run settles, so a tool cut short stops showing as running.
  // Null while a saved reply stands: it gives way as a whole, once the parts
  // hold something that lasts (the agent's name, blank text, a thought yet to
  // say anything and an open question, which has its own card, do not), and
  // the parts are the whole answer from then on.
  List<Map<String, dynamic>>? lastParts;
  // What its tools found, which the words cite.
  var attachments = const <Map<String, dynamic>>[];
  // The sources of the saved copy it is picked up from: LibreChat says what its
  // tools found only once.
  var savedSources = const <ChatSourceReference>[];
  LibreChatCitations citationsOf(List<Map<String, dynamic>> attachments) =>
      LibreChatCitations.fromAttachments(
        attachments,
        known: [for (final source in savedSources) source.id ?? ''],
      );
  List<ChatSourceReference> sourcesOf(LibreChatCitations citations) => [
    ...savedSources,
    ...parseOpenWebUISourceList(citations.sources),
  ];
  // Its files, too.
  var savedFiles = const <Map<String, dynamic>>[];
  List<StructuredOutputBlock> blocksOf(
    List<Map<String, dynamic>> parts, [
    LibreChatCitations? citations,
  ]) => parseOpenWebUIStructuredOutput(
    LibreChatMessageMapper.outputItems(
      parts,
      inProgress: true,
      citations: citations,
    ),
  );
  bool holdsAnswer(List<StructuredOutputBlock> blocks) => blocks.any(
    (block) =>
        block is! StructuredOutputReasoningBlock ||
        block.text.trim().isNotEmpty,
  );
  // Whether the reply shows more than a thought yet to say anything.
  bool showsAnswer() {
    if (lastParts case final parts?) return holdsAnswer(blocksOf(parts));
    final shown = run.assistant!;
    return shown.content.isNotEmpty || (shown.output ?? const []).isNotEmpty;
  }

  void confirmAssistant(String? serverId) {
    if (serverId == null ||
        serverId.isEmpty ||
        serverId == run.assistantMessageId) {
      return;
    }
    final localId = run.assistantMessageId;
    run._renamed[localId] = serverId;
    registry._noteReplaced(localId, serverId);
    run.assistantMessageId = serverId;
    run.assistant = _withoutPending(run.assistant!.copyWith(id: serverId));
    final runUser = run.user;
    if (runUser != null) {
      run.user = ChatMessagesNotifier._withRenamedReferences(
        runUser,
        (id) => id == localId ? serverId : id,
      );
    }
    if (!ownerActive()) return;
    if (following) notifier().answersAskedHere.follow(serverId);
    final existing = runRef
        .read(chatMessagesProvider)
        .where((message) => message.id == serverId)
        .firstOrNull;
    if (existing == null) {
      notifier()
        ..renameMessage(localId, serverId)
        ..updateMessageById(serverId, _withoutPending);
      return;
    }
    // The history the chat opened with already shows the reply (one
    // followed after reopening the chat): that row becomes the live reply,
    // with its saved text, reasoning and tools until the run has some, and
    // the placeholder goes.
    final live = run.assistant!;
    savedSources = existing.sources;
    savedFiles = existing.files ?? const [];
    final answered = holdsAnswer(blocksOf(lastParts ?? const []));
    if (!answered) lastParts = null;
    // A pause told first (a resumed run replays it before its progress) is
    // the live reply's: the saved row lacks it, and it would have no card.
    final pause = run.pendingAction;
    run.assistant = _withoutPending(
      existing.copyWith(
        content: answered ? live.content : existing.content,
        output: answered ? null : existing.output,
        isStreaming: live.isStreaming,
        metadata: pause == null
            ? existing.metadata
            : <String, dynamic>{
                ...?existing.metadata,
                kLibreChatPendingActionKey: pause,
              },
      ),
    );
    notifier()
      ..removeMessageById(localId)
      ..updateMessageById(serverId, (_) => run.assistant!);
  }

  void progress(LibreChatTurnProgress update) {
    confirmAssistant(update.responseMessageId);
    materialize();
    if (update.parts.isEmpty) return;
    // Read once: this runs for every word of the reply.
    final citations = citationsOf(update.attachments);
    final blocks = blocksOf(update.parts, citations);
    // Parts with nothing to show replace nothing, neither a saved reply nor
    // what was streamed before a reconnect.
    if (!holdsAnswer(blocks) && showsAnswer()) return;
    if (lastParts == null) {
      // The live answer is all in its text until it ends.
      updateAssistant((message) => message.copyWith(output: null));
    }
    lastParts = update.parts;
    attachments = update.attachments;
    final sources = sourcesOf(citations);
    if (!const ListEquality<String?>().equals(
      [for (final source in sources) source.id],
      [for (final source in run.assistant!.sources) source.id],
    )) {
      updateAssistant((message) => message.copyWith(sources: sources));
    }
    final files = LibreChatMessageMapper.filesMade(
      savedFiles,
      attachments: update.attachments,
      parts: update.parts,
    );
    if (!const DeepCollectionEquality().equals(files, run.assistant!.files)) {
      updateAssistant((message) => message.copyWith(files: files));
    }
    final projection = projector.project(blocks);
    switch (projection) {
      case StructuredOutputStreamingAppend(content: final fragment):
        content = '$content$fragment';
        if (ownerActive()) {
          notifier().appendToMessageById(run.assistantMessageId, fragment);
        }
      case StructuredOutputStreamingReplace(content: final replacement):
        content = replacement;
        if (ownerActive()) {
          notifier().replaceMessageContentById(
            run.assistantMessageId,
            replacement,
          );
        }
      case null:
        break;
    }
    run.assistant = run.assistant!.copyWith(content: content);
  }

  final source = _libreChatSource(runRef);
  var settled = false;
  void settle({
    ChatMessageError? error,
    bool announce = true,
    bool unfinished = false,
  }) {
    if (settled) return;
    settled = true;
    final parts = lastParts;
    final citations = citationsOf(attachments);
    final endedItems = parts == null
        ? null
        : LibreChatMessageMapper.outputItems(parts, citations: citations);
    final sources = parts == null ? null : sourcesOf(citations);
    if (endedItems != null) {
      projector.project(parseOpenWebUIStructuredOutput(endedItems));
    }
    final last = projector.finish();
    if (parts != null) content = last?.content ?? '';
    // The half it was picked up from was marked so; its end says what holds.
    ChatMessage over(ChatMessage message) {
      // A question it still waited on ends with it.
      final last = _withoutPendingAction(message);
      if (!unfinished &&
          last.metadata?.containsKey(kLibreChatUnfinishedReplyKey) != true) {
        return last;
      }
      return last.copyWith(
        metadata: <String, dynamic>{
          for (final entry in (last.metadata ?? const {}).entries)
            if (entry.key != kLibreChatUnfinishedReplyKey) entry.key: entry.value,
          if (unfinished) kLibreChatUnfinishedReplyKey: true,
        },
      );
    }

    run.assistant = over(run.assistant!).copyWith(
      content: parts == null ? run.assistant!.content : content,
      output: endedItems ?? run.assistant!.output,
      sources: sources ?? run.assistant!.sources,
      isStreaming: false,
      error: error ?? run.assistant!.error,
    );
    if (ownerActive()) {
      final visible = notifier();
      if (parts != null) {
        visible.replaceMessageContentById(run.assistantMessageId, content);
      }
      visible.updateMessageById(
        run.assistantMessageId,
        (message) => over(message).copyWith(
          output: endedItems ?? message.output,
          sources: sources ?? message.sources,
          error: error ?? message.error,
        ),
      );
      visible.finishStreamingMessage(
        run.assistantMessageId,
        ownerConversationId: owner.notifierConversationId,
        requireConversationOwner: true,
        persistTurn: false,
      );
      // A followed reply the server never said a word of leaves no empty one,
      // unless the history had it.
      final ended = run.assistant!;
      if (following &&
          error == null &&
          !opened.contains(ended.id) &&
          ended.content.isEmpty &&
          (ended.output ?? const []).isEmpty) {
        visible
          ..removeMessageById(ended.id)
          .._syncConversationStateAfterStreamingUpdate();
      }
    }
    registry._finish(run);
    if (announce) {
      registry._announceCompletion(run, title: latestTitle ?? owner._title);
    }
    held.release();
    final conversationId = run.conversationId;
    // Through the account the run wrote for: after a switch, the engine in
    // use is another account's.
    if (conversationId != null &&
        runRef.read(activeLibreChatAccountProvider)?.id == run.accountId) {
      unawaited(
        _keepLibreChatConversation(
          runRef.read(libreChatSyncEngineProvider),
          conversationId,
          sleep,
          taken: taken,
        ),
      );
    }
    if (error != null) {
      refuseAdmission(
        LibreChatApiException(
          message:
              error.content ?? 'The LibreChat server did not take the message.',
        ),
      );
    }
  }

  run._settleLocally = () => settle();

  final updates = following
      ? runner.follow(
          owner.conversationId!,
          generationCreatedAt: followCreatedAt,
          resume: true,
          status: followStatus,
        )
      : _startLibreChatTurn(run, runner, request, sleep);
  run._subscription = updates.listen(
    (update) {
      switch (update) {
        case LibreChatTurnStarted(:final generation):
          run.generationCreatedAt = generation.createdAt;
          bindConversation(generation.conversationId);
          taken = true;
          if (!admitted.isCompleted) admitted.complete();
          if (run._stopRequested) unawaited(registry.stop(run));
        case LibreChatTurnCreated(:final userMessage):
          confirmUser(userMessage);
          materialize();
        case LibreChatTurnProgress():
          progress(update);
        case LibreChatTurnPaused(:final action):
          materialize();
          // A pause streamed after Stop is not the user's to answer.
          if (run._stopRequested) break;
          run.pendingAction = action;
          registry._publishAwaiting();
          updateAssistant(
            (message) => message.copyWith(
              metadata: <String, dynamic>{
                ...?message.metadata,
                kLibreChatPendingActionKey: action,
              },
            ),
          );
        case LibreChatTurnPauseCleared():
          // Answered elsewhere while the stream was away: its card goes,
          // and the reply carries on.
          if (run.pendingAction == null) break;
          run.pendingAction = null;
          registry._publishAwaiting();
          if (run.assistant != null) updateAssistant(_withoutPendingAction);
        case LibreChatTurnReach(:final reached):
          held.reached = reached;
          if (!reached) materialize();
        case LibreChatTurnTitled(:final title):
          applyTitle(title);
        case LibreChatTurnFinished(:final frame, :final lostTrack):
          run._overThere = true;
          if ((owner.conversationId, run.generationCreatedAt)
              case (final chat?, final began?) when frame != null && !lostTrack) {
            runRef.read(_libreChatEndedRepliesProvider)[chat] = began;
          }
          final responseId = frame?.responseMessage?['messageId'];
          confirmAssistant(responseId is String ? responseId : null);
          final title = frame?.title;
          if (title != null) applyTitle(title);
          // A final reply is the whole answer, an empty one too, stopped or
          // not: the server saved it so.
          final reply = frame?.responseMessage?['content'];
          if (reply is List) {
            lastParts = [
              for (final part in reply)
                if (part is Map) Map<String, dynamic>.from(part),
            ];
          }
          final found = frame?.responseMessage?['attachments'];
          if (found is List) {
            attachments = [
              for (final attachment in found)
                if (attachment is Map) Map<String, dynamic>.from(attachment),
            ];
          }
          settle(
            error: _libreChatFrameError(frame, source),
            announce: !lostTrack,
            unfinished:
                frame != null &&
                (frame.aborted || frame.responseMessage?['unfinished'] == true),
          );
        case LibreChatTurnFailed(:final refusal):
          if (refusal == null) run._overThere = true;
          materialize();
          settle(error: libreChatTurnError(update, source));
      }
    },
    onError: (Object error, StackTrace stackTrace) {
      DebugLogger.error(
        'turn-failed',
        scope: 'librechat/turn',
        error: error,
        stackTrace: stackTrace,
      );
      materialize();
      // Stopped, it is over, whatever became of its request.
      if (run._stopRequested) return settle(announce: false);
      refuseAdmission(error, stackTrace);
      settle(error: chatMessageErrorFor(error, source));
    },
    onDone: () {
      // A runner ends with Finished or Failed, or as its account was left.
      if (!settled) settle(announce: false);
    },
    cancelOnError: true,
  );
  // Closing the registry ends its runs without settling them.
  unawaited(
    run.done.then(
      (_) => run._stopRequested && !admitted.isCompleted
          ? admitted.complete()
          : refuseAdmission(
              const LibreChatApiException(
                message: 'The LibreChat server did not take the message.',
              ),
            ),
    ),
  );
  await admitted.future;
}

ChatMessage _withoutPending(ChatMessage message) {
  final metadata = message.metadata;
  if (metadata == null || !metadata.containsKey(_kLibreChatPendingKey)) {
    return message;
  }
  return message.copyWith(
    metadata: Map<String, dynamic>.of(metadata)..remove(_kLibreChatPendingKey),
  );
}

/// Lists the chat the server named, [conversationId], in [database] (the
/// account the turn runs for), while that account is still the one signed
/// in: an envelope stub, as if the server had listed it.
Future<void> _listLibreChatChat(
  dynamic ref,
  AppDatabase? database,
  String conversationId,
  Conversation conversation,
) async {
  if (database == null) return;
  try {
    final current = (ref.read(
      chatDatabaseRepositoryProvider,
    ) as ChatDatabaseRepository).libreChatLocation?.database;
    if (!identical(current, database)) return;
    final seconds = conversation.createdAt.millisecondsSinceEpoch ~/ 1000;
    await (ref.read(libreChatChatLocksProvider) as ChatLocks).runExclusive(
      conversationId,
      () => database.chatsDao.upsertEnvelopeStub(
        activityOnlyIfPresent: true,
        id: conversationId,
        title: conversation.title,
        createdAt: seconds,
        updatedAt: seconds,
      ),
    );
  } catch (error, stackTrace) {
    DebugLogger.error(
      'list-new-chat-failed',
      scope: 'librechat/turn',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

/// [messages] with the live LibreChat run of [conversation] put back: its
/// user message, and its reply as the run last showed it.
List<ChatMessage> _restoreLiveLibreChatRunState(
  dynamic ref,
  List<ChatMessage> messages,
  Conversation? conversation,
) {
  if (conversation == null || !isLibreChatConversation(conversation)) {
    return messages;
  }
  final LibreChatRunRegistry registry;
  try {
    registry = ref.read(libreChatRunRegistryProvider) as LibreChatRunRegistry;
  } catch (_) {
    return messages;
  }
  final run = registry.forConversation(conversation.id);
  final assistant = run?.assistant;
  if (run == null || assistant == null) return messages;
  // A run of the account just left, stopping still, is not this chat's.
  if (run.accountId != ref.read(activeLibreChatAccountProvider)?.id) {
    return messages;
  }
  // A copy of the chat taken before the server named the run's messages
  // still has the ids minted here: those go, for the run's own below.
  // The reply a regeneration replaces goes the same way, for the new one.
  final renamed = run._renamed;
  final replaced = run._replaces;
  String swap(String id) =>
      renamed[id] ?? (id == replaced ? run.assistantMessageId : id);
  final next = <ChatMessage>[
    for (final message in messages)
      if (!renamed.containsKey(message.id) && message.id != replaced)
        renamed.isEmpty && replaced == null
            ? message
            : ChatMessagesNotifier._withRenamedReferences(message, swap),
  ];
  final user = run.user;
  if (user != null && !next.any((message) => message.id == user.id)) {
    next.add(user);
  }
  final index = next.indexWhere((message) => message.id == assistant.id);
  if (index >= 0) {
    next[index] = assistant;
  } else {
    next.add(assistant);
  }
  return List<ChatMessage>.unmodifiable(next);
}

/// When the reply of each chat began that last ended here, by the server's clock: it
/// can say for a moment after the end that it writes that one.
final _libreChatEndedRepliesProvider = Provider<Map<String, int>>((ref) {
  ref.watch(activeLibreChatAccountProvider.select((account) => account?.id));
  return {};
});

/// The message each chat ended in as it was read again for its half answer. A reply
/// that was stopped stays marked as half there: one more read brings nothing.
final _libreChatReadAgainProvider = Provider<Map<String, String>>((ref) {
  ref.watch(activeLibreChatAccountProvider.select((account) => account?.id));
  return {};
});

/// What the server says of the reply it writes in [chat] now, or null with
/// whether [chat] was read again: a reply that ended after [chat] was read is
/// only half there.
Future<(Map<String, dynamic>? status, bool readAgain)> _lookAtLibreChatReply(
  dynamic ref,
  LibreChatStreamClient streams,
  String chatId,
  FutureOr<Conversation> chat,
) async {
  final sleep =
      ref.read(libreChatTurnSleepProvider) as Future<void> Function(Duration);
  // Of the account [streams] is of: another can be in charge once it answers,
  // and its server is told nothing of this chat.
  final engine = ref.read(libreChatSyncEngineProvider) as LibreChatSyncEngine?;
  final ended = ref.read(_libreChatEndedRepliesProvider) as Map<String, int>;
  final read = ref.read(_libreChatReadAgainProvider) as Map<String, String>;
  for (var tries = 1; ; tries++) {
    try {
      final status = await streams.status(chatId);
      if (status['active'] == true &&
          (status['createdAt'] == null ||
              status['createdAt'] != ended[chatId])) {
        return (status, false);
      }
      break;
    } on LibreChatApiException catch (error) {
      // It is saving the end of a reply just now.
      if (error.statusCode != 503 || tries == 3) return (null, false);
    } catch (_) {
      return (null, false);
    }
    await sleep(const Duration(seconds: 1));
  }
  final tail = (await chat).messages.lastOrNull;
  final half =
      tail != null &&
      (tail.role == 'user' ||
          tail.metadata?[kLibreChatUnfinishedReplyKey] == true);
  if (!half || read[chatId] == tail.id) return (null, false);
  if (await _pullLibreChatConversation(engine, chatId) == true) {
    read[chatId] = tail.id;
  }
  return (null, true);
}

/// What [lookAtLibreChatReply] found.
enum LibreChatReplyLook { writing, readAgain, nothing }

/// Whether the server is writing a reply in [chat], for a host that opens a page
/// for a chat only while something runs in it. A chat whose reply has ended
/// since it was read is read again. The server is asked while [chat] is still
/// being read.
Future<LibreChatReplyLook> lookAtLibreChatReply(
  ProviderContainer container,
  String chatId,
  Future<Conversation> chat,
) async {
  final streams = container.read(libreChatStreamClientProvider);
  if (streams == null) return LibreChatReplyLook.nothing;
  final (status, again) = await _lookAtLibreChatReply(
    container,
    streams,
    chatId,
    chat,
  );
  if (status != null) return LibreChatReplyLook.writing;
  return again ? LibreChatReplyLook.readAgain : LibreChatReplyLook.nothing;
}

/// Follows the reply the server is writing in [chat], open in [page], and
/// completes once it is over, or none was found.
Future<void> followLibreChatReplyIn(
  ProviderContainer page,
  Conversation chat,
) async {
  await _followLibreChatGenerationOnOpen(page, chat);
  await page
      .read(libreChatRunRegistryProvider)
      .forConversation(chat.id)
      ?.done;
}

/// Looks at the open chat, whose messages are [shown], as opening it does, each time
/// the chat list is about to be pulled: as the app comes to the front, say, or is
/// online again. Another device can have had it answered since. A reply that ended
/// meanwhile comes with the pull.
void _followLibreChatRepliesElsewhere(
  Ref ref,
  List<ChatMessage> Function() shown,
) {
  ref.listen(libreChatListPullsBegunProvider, (_, _) {
    final open = ref.read(activeConversationProvider);
    if (open == null ||
        !isLibreChatConversation(open) ||
        isUnstoredChat(open)) {
      return;
    }
    // What it was opened with can be older than the page.
    final now = open.copyWith(messages: shown());
    unawaited(_followLibreChatGenerationOnOpen(ref, now));
  });
}

/// Follows a reply the server is still writing in [conversation], opened
/// while no run of this session follows it (after a restart, or a reply
/// started elsewhere).
Future<void> _followLibreChatGenerationOnOpen(
  dynamic ref,
  Conversation conversation,
) async {
  final LibreChatRunRegistry registry;
  final LibreChatStreamClient? streams;
  // The chat notifier calls this with its own ref, which cannot read the
  // messages it holds; the registry's can.
  final Ref runRef;
  try {
    registry = ref.read(libreChatRunRegistryProvider) as LibreChatRunRegistry;
    runRef = registry._ref;
    streams = runRef.read(libreChatStreamClientProvider);
  } catch (_) {
    return;
  }
  if (streams == null || registry.forConversation(conversation.id) != null) {
    return;
  }
  final (status, _) = await _lookAtLibreChatReply(
    runRef,
    streams,
    conversation.id,
    conversation,
  );
  if (status == null || !runRef.mounted) return;
  final active = runRef.read(activeConversationProvider);
  if (active == null ||
      !isLibreChatConversation(active) ||
      active.id != conversation.id ||
      registry.forConversation(conversation.id) != null) {
    return;
  }
  final messages = runRef.read(chatMessagesProvider);
  final model = runRef.read(selectedModelProvider);
  final placeholder = ChatMessage(
    id: const Uuid().v4(),
    role: 'assistant',
    content: '',
    timestamp: DateTime.now(),
    model: model?.id,
    isStreaming: true,
    metadata: <String, dynamic>{
      'parentId': messages.lastOrNull?.id,
      'childrenIds': const <String>[],
      'transport': kLibreChatTransport,
      _kLibreChatPendingKey: true,
    },
  );
  await _runLibreChatTurn(
    registry,
    streams: streams,
    owner: _LibreChatConversationOwner(active),
    followStatus: status,
    assistant: placeholder,
    model: model,
  );
}

/// Stops the LibreChat reply [message], when one of this session's runs
/// writes it. Null when none does.
Future<bool>? _stopLibreChatTurn(dynamic ref, ChatMessage message) {
  final LibreChatRunRegistry registry;
  try {
    registry = ref.read(libreChatRunRegistryProvider) as LibreChatRunRegistry;
  } catch (_) {
    return null;
  }
  final run = registry.forMessage(message.id);
  if (run == null) return null;
  return registry.stop(run);
}

/// Regenerates the latest LibreChat reply with [model]: the server answers
/// the last user message again, as a sibling of the old reply, which stays
/// one of the reply's versions.
Future<void> _regenerateLibreChatMessage(
  dynamic ref, {
  required Model model,
}) async {
  final messages = ref.read(chatMessagesProvider) as List<ChatMessage>;
  final replayedIndex = messages.lastIndexWhere(
    (message) => message.role == 'user',
  );
  if (replayedIndex < 0) {
    throw StateError('There is no message to answer again.');
  }
  final replayed = messages[replayedIndex];
  // The server never took this message (its start was refused), so it has
  // nothing to answer again: the message goes out as a new turn instead.
  if (replayed.metadata?[_kLibreChatPendingKey] == true) {
    await _sendLibreChatMessage(
      ref,
      replayed.content,
      reattachLibreChatFiles(ref, replayed),
      model: model,
      toolIds: ref.read(selectedToolIdsProvider) as List<String>,
      replacing: replayed,
      temporary: ref.read(temporaryChatEnabledProvider) as bool,
    );
    return;
  }
  final active = ref.read(activeConversationProvider) as Conversation?;
  // One turn at a time, as for a send: asked again here, after the checks
  // before it waited, and before the reply is replaced. Whoever changed the
  // transcript for this puts it back.
  if (isLibreChatReplyRunning(ref, active)) {
    throw const LibreChatReplyRunningException();
  }
  final target = libreChatTargetOf(model);
  final streams =
      ref.read(libreChatStreamClientProvider) as LibreChatStreamClient?;
  if (active == null || target == null || streams == null) {
    throw StateError('The selected LibreChat model is not available.');
  }
  // Answered again as it was asked: with the message's files, and the tools
  // chosen now, as a send takes them.
  final files =
      (ref.read(libreChatUploadedFilesProvider.notifier)
              as LibreChatUploadedFiles)
          .recordsFor(reattachLibreChatFiles(ref, replayed) ?? const []);
  final tools = libreChatModelTakesTools(model)
      ? libreChatToolSelectionFor(
          ref.read(selectedToolIdsProvider) as List<String>,
        )
      : const LibreChatToolSelection();
  final previous = messages.lastOrNull?.role == 'assistant'
      ? messages.last
      : null;
  final placeholder = ChatMessage(
    id: const Uuid().v4(),
    role: 'assistant',
    content: '',
    timestamp: DateTime.now(),
    model: model.id,
    isStreaming: true,
    versions: previous == null
        ? const <ChatMessageVersion>[]
        : _buildReplayVersions(previous),
    metadata: <String, dynamic>{
      'parentId': replayed.id,
      'childrenIds': const <String>[],
      'transport': kLibreChatTransport,
      _kLibreChatPendingKey: true,
      if (model.name.trim().isNotEmpty) 'modelName': model.name.trim(),
    },
  );
  final notifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  notifier
    ..answersAskedHere.add(placeholder)
    ..setMessages([...messages.sublist(0, replayedIndex + 1), placeholder]);
  final parent = replayed.metadata?['parentId'];
  final request = LibreChatTurnRequest(
    text: replayed.content,
    endpoint: target.endpoint,
    endpointType: target.endpointType,
    model: target.model,
    agentId: target.agentId,
    spec: target.spec,
    conversationId: active.id,
    parentMessageId: parent is String ? parent : null,
    clientRequestId: const Uuid().v4(),
    isRegenerate: true,
    overrideParentMessageId: replayed.id,
    files: [for (final file in files) libreChatTurnFile(file)],
    ephemeralAgent: tools.toEphemeralAgent(),
    parameters: target.turnParameters,
  );
  await _runLibreChatTurn(
    ref.read(libreChatRunRegistryProvider) as LibreChatRunRegistry,
    streams: streams,
    owner: _LibreChatConversationOwner(active),
    request: request,
    assistant: placeholder,
    model: model,
    replaces: previous?.id,
  );
}

/// The settings a turn with [model] in [conversationId] runs with, for a
/// resume whose original request is not at hand.
Map<String, dynamic> _libreChatTurnSettingsFor(
  Model? model,
  String? conversationId,
) {
  final target = model == null ? null : libreChatTargetOf(model);
  if (target == null) {
    return <String, dynamic>{'conversationId': conversationId};
  }
  return <String, dynamic>{
    ...target.turnParameters,
    'endpoint': target.endpoint,
    'endpointType': ?target.endpointType,
    'model': ?target.model,
    'agent_id': ?target.agentId,
    'spec': ?target.spec,
    'conversationId': conversationId,
  };
}
