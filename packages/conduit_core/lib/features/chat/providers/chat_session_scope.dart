part of 'chat_providers.dart';

/// One chat's own copy of the chat library, for a host that keeps several
/// chats live at once.
///
/// The chat library was written for one open chat: the transcript, the
/// active conversation and the composer's choices (model, tools, web search,
/// reasoning, terminal) are app-wide providers, and a turn reads them where
/// it runs. A host that answers in two chats at the same time -- one where a
/// user starts a turn, opens another chat and starts another -- gives each
/// chat a scope instead: a child [ProviderContainer] in which those providers
/// are made afresh, from the same notifiers and create functions the root
/// uses. A turn is then started through the ordinary entry points
/// ([durableSend], [regenerateHistoricalMessageById],
/// [resendEditedUserMessage], [stopGenerationSettledProvider]) with the
/// scope's container as its `ref`, and streams into that scope's own
/// [ChatMessagesNotifier], exactly as a phone streams into the one on screen.
///
/// Everything not in [chatSessionScopeOverrides] is shared with the root: the
/// account, its database, API client and socket, the sync engine and outbox,
/// the model and conversation lists, the Direct and Hermes run registries and
/// the saved preferences. Those belong to every chat at once.
///
/// The phone's own interface runs in the root, and a host inside the phone
/// app opens scopes only for chats other than the one the app has open: that
/// one it serves from the root itself ([ChatSessionScope.overRoot]).
///
/// Two things a scope cannot learn from the root, because the root only
/// updates its own copies:
///
/// * a chat's `local:` id replaced by the server's. The scope follows those
///   itself (see [applyChatRemapToActiveConversation]);
/// * an account change or sign-out, which the root answers by clearing its
///   own open chat. The host disposes its scopes then: a chat is another
///   account's once the account changes.
final class ChatSessionScope {
  ChatSessionScope._(
    this._parent,
    this.container, {
    bool overRoot = false,
    bool Function()? isShown,
  }) : _overRoot = overRoot,
       _isShown = isShown;

  /// The root's own open chat, seen through a scope's interface: reads and
  /// entry points act on [root] itself. [dispose] only marks it disposed,
  /// for the host that let go of it: the root is the app's, never closed
  /// here.
  factory ChatSessionScope.overRoot(ProviderContainer root) =>
      ChatSessionScope._(root, root, overRoot: true);

  final bool _overRoot;

  /// Opens a scope under [parent], the host's root container.
  ///
  /// [overrides] come after the scope's own: what the host adds for this
  /// chat alone, such as how its queue sends ([chatDraftQueueSendProvider]).
  /// [isShown] tells whether someone has the chat on screen, for a host that
  /// keeps a scope past that.
  factory ChatSessionScope.open(
    ProviderContainer parent, {
    List<Override> overrides = const <Override>[],
    bool Function()? isShown,
  }) {
    final container = ProviderContainer(
      parent: parent,
      overrides: <Override>[...chatSessionScopeOverrides(), ...overrides],
    );
    final scope = ChatSessionScope._(parent, container, isShown: isShown);
    parent.read(chatSessionRegistryProvider)._add(scope);
    // Held for the scope's life: the remap follower; the one scoped provider
    // that would otherwise dispose between a write and a read; and the
    // transcript and the selected model, which follow the account, its API
    // client and socket, and its sign-in through listeners of their own.
    // Riverpod keeps a provider's own listeners awake only while something
    // listens to it, a read alone not counting, so a host that only read
    // them would see an account change only at its next read.
    container
      ..listen<void>(_chatSessionRemapFollowerProvider, (_, _) {})
      ..listen<bool>(temporaryChatEnabledProvider, (_, _) {})
      ..listen<List<ChatMessage>>(chatMessagesProvider, (_, _) {})
      ..listen<Model?>(selectedModelProvider, (_, _) {});
    return scope;
  }

  final ProviderContainer _parent;
  final bool Function()? _isShown;

  /// Whether someone has the chat on screen, who can answer what it asks.
  bool get isShown => _isShown?.call() ?? true;

  /// The scope's container. Pass it as the `ref` of the chat library's entry
  /// points, and read the scope's state from it.
  final ProviderContainer container;

  bool _disposed = false;
  bool get isDisposed => _disposed;

  /// The conversation this scope has open, or null for a new chat that has
  /// not been sent yet.
  Conversation? get conversation => container.read(activeConversationProvider);

  /// The scope's transcript.
  List<ChatMessage> get messages => container.read(chatMessagesProvider);

  /// Whether an answer is streaming in this scope.
  bool get isStreaming => container.read(isChatStreamingProvider);

  /// Whether this scope still has an answer to come, one waiting to be sent
  /// included.
  bool get isAnswerOwed => container.read(isChatAnswerOwedProvider);

  /// Disposes the container, and with it every stream, socket handler and
  /// database watch the scope's transcript held. Idempotent.
  void dispose() {
    if (_markDisposed() && !_overRoot) container.dispose();
  }

  /// [dispose], from a provider listener: the listener runs inside whichever
  /// read rebuilt the provider, which may be a read of this scope, and
  /// disposing the container under that read breaks it. The scope reads as
  /// disposed at once; its container goes once the read is done.
  void disposeAfterRead() {
    if (_markDisposed() && !_overRoot) scheduleMicrotask(container.dispose);
  }

  bool _markDisposed() {
    if (_disposed) return false;
    _disposed = true;
    if (_overRoot) return true;
    try {
      _parent.read(chatSessionRegistryProvider)._remove(this);
    } catch (_) {
      // The root may already be gone at shutdown.
    }
    return true;
  }
}

/// The chat session scopes open under a root container.
///
/// Read by the outbox's completion runner, which runs in the root: a queued
/// Open WebUI completion for a chat a scope has open streams live into that
/// scope, as one for the root's own open chat streams into the root, instead
/// of running headless. Never holds a [ChatSessionScope.overRoot].
final class ChatSessionRegistry {
  final List<ChatSessionScope> _scopes = <ChatSessionScope>[];

  /// The open scopes, oldest first.
  List<ChatSessionScope> get scopes =>
      List<ChatSessionScope>.unmodifiable(_scopes);

  void _add(ChatSessionScope scope) => _scopes.add(scope);

  void _remove(ChatSessionScope scope) => _scopes.remove(scope);
}

final chatSessionRegistryProvider = Provider<ChatSessionRegistry>(
  (_) => ChatSessionRegistry(),
);

/// The overrides that make a [ChatSessionScope]: every provider holding one
/// conversation's state, or derived from it, built again from its own
/// notifier or create function.
///
/// Composed from each library's share so the private create functions stay
/// private. The root never reads it. Kept as one list so the audit of what a
/// chat owns is in one place:
///
/// * the conversation and its transcript: [activeConversationProvider],
///   [activeConversationInPlaceRemapProvider], [chatMessagesProvider],
///   [isLoadingConversationProvider], [streamingContentProvider] and the
///   streaming flags derived from them;
/// * the composer: [selectedModelProvider] and whether it was chosen by hand,
///   the model last picked in the chat ([chatModelPickProvider]),
///   web search, image generation and the code interpreter (with what makes
///   them available), tools, filters, terminal, attachments, the messages
///   queued behind the running answer, the chat's pending settings and
///   folder, temporary chat;
/// * reasoning effort, derived from the selected model;
/// * the selected model's controls and the option each applies (the picks
///   themselves are the account's settings on the server, and stay shared);
/// * the chat's terminal session and the terminals the server offers it,
///   the coding agents its terminal offers, whether the chat talks to one,
///   and the guard that drops an agent whose terminal is gone (a host that
///   offers agents keeps the guard alive in each scope, as the app does in
///   its root);
/// * the Hermes session the chat is bound to and its navigation epoch, which
///   the root bumps on every chat switch and a running Hermes turn checks;
/// * the providers that capture their `ref` to act on "the open chat" later:
///   stop, regenerate, merge, and the Hermes busy-turn controller;
/// * the Open WebUI prompt waiting in the chat (a confirmation, a question);
/// * a voice call in the chat ([chatVoiceModeControllerProvider]), with the
///   admission and realtime voice it reads;
/// * the LibreChat run registry, through whose `ref` a reply is shown.
List<Override> chatSessionScopeOverrides() => <Override>[
  ...chatSessionScopedAppOverrides(),
  // A turn's own: what another device asks for there is the page's to follow.
  chatMessagesProvider.overrideWith(
    () => ChatMessagesNotifier(followsOthers: false),
  ),
  isLoadingConversationProvider.overrideWith(IsLoadingConversation.new),
  hermesTurnBegunHereProvider.overrideWith(HermesTurnBegunHereNotifier.new),
  streamingContentProvider.overrideWith(StreamingContent.new),
  isChatStreamingProvider.overrideWith(_isChatStreaming),
  openChatAnswersProvider.overrideWith(_readAnswerStates),
  _shownChatAnswersProvider.overrideWith(_shownChatAnswers),
  _hermesKeptAnswersProvider.overrideWith(_hermesKeptAnswers),
  isOwnChatStreamingProvider.overrideWith(_isOwnChatStreaming),
  isChatRespondingProvider.overrideWith(_isChatResponding),
  isChatAnswerOwedProvider.overrideWith(_isChatAnswerOwed),
  isNextMessageHeldProvider.overrideWith(_isNextMessageHeld),
  shouldProtectLocalStreamingStateProvider.overrideWith(
    _shouldProtectLocalStreamingState,
  ),
  chatPicksSessionProvider.overrideWith(ChatPicksSession.new),
  folderModelLookupProvider.overrideWith(FolderModelLookups.new),
  // The model last picked in the chat, which regenerating an answer of an
  // earlier multi-model turn uses.
  chatModelPickProvider.overrideWith(ChatModelPickNotifier.new),
  prefilledInputTextProvider.overrideWith(PrefilledInputText.new),
  availableToolsProvider.overrideWith(AvailableToolsNotifier.new),
  webSearchEnabledProvider.overrideWith(WebSearchEnabledNotifier.new),
  imageGenerationEnabledProvider.overrideWith(
    ImageGenerationEnabledNotifier.new,
  ),
  codeInterpreterEnabledProvider.overrideWith(
    CodeInterpreterEnabledNotifier.new,
  ),
  codeInterpreterBlockProvider.overrideWith(_codeInterpreterBlock),
  codeInterpreterOfferProvider.overrideWith(_codeInterpreterOffer),
  _chatFeatureDefaultsProvider.overrideWith(_chatFeatureDefaults),
  pendingOpenWebUiChatSettingsProvider.overrideWith(
    PendingOpenWebUiChatSettings.new,
  ),
  selectedToolIdsProvider.overrideWith(SelectedToolIds.new),
  ...chatSessionScopedMcpOverrides(),
  selectedFilterIdsProvider.overrideWith(SelectedFilterIds.new),
  selectedTerminalIdProvider.overrideWith(SelectedTerminalId.new),
  contextAttachmentsProvider.overrideWith(
    () => ContextAttachmentsNotifier(followsChats: false),
  ),
  attachedFilesProvider.overrideWith(
    () => AttachedFilesNotifier(followsChats: false),
  ),
  draftBoxesProvider.overrideWith(DraftBoxes.new),
  queuedDraftAttachmentsProvider.overrideWith(
    QueuedDraftAttachmentsNotifier.new,
  ),
  // The messages queued behind this chat's running answer.
  ...chatSessionScopedDraftQueueOverrides(),
  ...chatSessionScopedComposerBusyOverrides(),
  ...chatSessionScopedQueuedCompletionOverrides(),
  chatBranchControlsProvider.overrideWith(_chatBranchControls),
  regenerateLastMessageProvider.overrideWith(_regenerateLastMessage),
  stopGenerationProvider.overrideWith(_stopGenerationAction),
  stopGenerationSettledProvider.overrideWith(_stopGenerationSettledAction),
  stopAnswerProvider.overrideWith(_stopAnswerAction),
  stoppedAnswersProvider.overrideWith(StoppedAnswers.new),
  stopOneAnswerProvider.overrideWith(_stopOneAnswerAction),
  stopOpenWebUiMainResponseProvider.overrideWith(
    _stopOpenWebUiMainResponseAction,
  ),
  openWebUiReplyStreamingProvider.overrideWith(_openWebUiReplyStreaming),
  hermesBusyTurnControllerProvider.overrideWith(HermesBusyTurnController.new),
  // A merge (Merge Responses) acts on the chat it was started in, and one
  // chat's merge never blocks another's.
  comparisonMergeProvider.overrideWith(ComparisonMergeController.new),
  // One Open WebUI prompt at a time per chat: a confirmation or question
  // raised in one chat must not replace another chat's.
  openWebUiLivePromptProvider.overrideWith(OpenWebUiLivePromptNotifier.new),
  openWebUiTextQuestionChatIdsProvider.overrideWith(OpenWebUiQuestionChats.new),
  openWebUiAsksHereProvider.overrideWith(openWebUiAsksHere),
  // A scope holds its own chat's prompt alone: nothing steps aside in it.
  openWebUiFormsRejoinProvider.overrideWithValue(false),
  // Whoever keeps the scope looks for answers begun elsewhere.
  libreChatListPullsBegunProvider.overrideWith(LibreChatListPulls.new),
  selectedModelControlStatesProvider.overrideWith(_selectedModelControlStates),
  terminalAgentScopeProvider.overrideWith(_terminalAgentScope),
  terminalAgentModelsProvider.overrideWith(_terminalAgentModels),
  activeChatUsesTerminalAgentProvider.overrideWith(
    _activeChatUsesTerminalAgent,
  ),
  terminalAgentSelectionGuardProvider.overrideWith(
    _terminalAgentSelectionGuard,
  ),
  ...chatSessionScopedReasoningOverrides(),
  ...chatSessionScopedTerminalOverrides(),
  ...chatSessionScopedHermesOverrides(),
  // The open Hermes chat's session, plan, background work and working
  // directory: left to the root, they would follow the root's open chat.
  ...chatSessionScopedHermesWorkOverrides(),
  // The Hermes session an Open WebUI chat's latest Hermes reply ran in
  // follows the scope's chat: its plan and background work read it.
  hermesTrustedMixedSessionProvider.overrideWith(_hermesTrustedMixedSession),
  // A voice call in the chat, with the admission and realtime voice it
  // reads.
  ...chatSessionScopedVoiceOverrides(),
  // A LibreChat reply streams through its run registry's `ref`.
  ...chatSessionScopedLibreChatOverrides(),
  _chatSessionRemapFollowerProvider.overrideWith(_followChatSessionRemaps),
];

/// Swaps [ref]'s open chat from a `local:` id to the server's, in place, when
/// the sync engine reports that remap.
///
/// The root does this through `remapRouteSyncProvider`; a scope through
/// [_chatSessionRemapFollowerProvider]. Shared so the two cannot drift.
void applyChatRemapToActiveConversation(dynamic ref, RemapEvent event) {
  if (event.entityKind != 'chat') return;
  final active = ref.read(activeConversationProvider) as Conversation?;
  if (active == null ||
      active.id != event.fromId ||
      !conversationUsesOpenWebUiStorage(active)) {
    return;
  }
  DebugLogger.log(
    'remap-active-chat',
    scope: 'chat/remap',
    data: {'from': event.fromId, 'to': event.toId},
  );
  (ref.read(activeConversationProvider.notifier) as ActiveConversationNotifier)
      .remapIdInPlace(fromId: event.fromId, toId: event.toId);
}

/// In the root it does nothing; each scope overrides it with
/// [_followChatSessionRemaps].
final _chatSessionRemapFollowerProvider = Provider<void>((_) {});

void _followChatSessionRemaps(Ref ref) {
  final subscription = ref.read(syncEngineProvider.notifier).remapEvents.listen(
    (event) {
      if (event.entityKind == 'chat') {
        applyChatRemapToActiveConversation(ref, event);
      } else if (event.entityKind == 'folder' &&
          ref.read(pendingFolderIdProvider) == event.fromId) {
        ref.read(pendingFolderIdProvider.notifier).set(event.toId);
      }
    },
  );
  ref.onDispose(subscription.cancel);
}
