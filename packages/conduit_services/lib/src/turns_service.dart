import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:collection/collection.dart';

import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/database/local_conversation_loader.dart'
    show readStoredConversation;
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart'
    show chatModelPickProvider, modelForId;
import 'package:conduit_core/features/chat/composer/composer_busy.dart';
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart'
    show AttachmentDestination;
import 'package:conduit_core/features/chat/composer/openwebui_prompt_answers.dart'
    show canUsePersistedOpenWebUiPrompt;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_prompt_resolution.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart'
    show
        ChatContextNotTakenException,
        ChatSendRoute,
        chatSendRoute,
        chatSendSignalsTurnStart,
        chatSendTakesContext;
import 'package:conduit_core/features/chat/services/chat_turn_gate.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/chat/utils/message_targeting.dart';
import 'package:conduit_core/features/chat/utils/openwebui_tasks.dart';
import 'package:conduit_core/features/chat/views/answer_links.dart';
import 'package:conduit_core/features/chat/views/assistant_message_blocks.dart';
import 'package:conduit_core/features/chat/views/chat_page_rules.dart'
    show ChatBarTemporaryAction, chatBarActions;
import 'package:conduit_core/features/chat/voice_mode/chat_voice_send.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show
        DirectChatInputException,
        kDirectMcpApprovalMetadataKey,
        kDirectTransport;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/controllers/hermes_busy_turn_controller.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_session_tools.dart'
    show HermesRestoredHistory, hermesRestoredHistory;
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart'
    show HermesFilesRefusedException, hermesFilesAllowedInChat;
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart'
    show HermesSteerUncertain;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show HermesDesktopApiService;
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show HermesDesktopRpcException;
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart'
    show kHermesConnectionIdentityMetadataKey;
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart'
    show mergeHermesTranscriptResetPage;
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart'
    show
        FolderMachine,
        TerminalFileRequest,
        chatFolderMachineProvider,
        terminalDisplayFileProvider;
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart'
    show
        isTerminalAgentModelId,
        terminalAgentDisplayName,
        terminalAgentTerminalId;
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/chat/providers/temporary_chat_save.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart'
    show OpenWebUiChatSettingsAccess, kChatParamSystem;
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:conduit_core/providers/answering_chats.dart'
    show windowPromptChatIdsProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart'
    show answerErrorText;
import 'package:conduit_core/services/chat_completion_transport.dart'
    show ChatCompletionHttpException, ContinueAnswerNeedsConnection, ContinueAnswerStopped, ContinueAnswerUnsupported, tailscaleAlwaysRefusalMessage;
import 'package:conduit_core/services/message_rating.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/utils/after_refresh.dart';
import 'package:conduit_core/utils/conversation_citations.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/features/librechat/services/librechat_answer_errors.dart'
    show libreChatRefusalText;
import 'package:conduit_core/features/librechat/services/librechat_errors.dart'
    show LibreChatApiException;
import 'package:conduit_core/features/librechat/models/librechat_model.dart'
    show isLibreChatModel;
import 'package:conduit_core/features/librechat/models/librechat_tools.dart';
import 'package:conduit_core/features/librechat/models/librechat_transport.dart'
    show kLibreChatTransport;
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';

import 'apple_models_service.dart' show appleErrorType;
import 'chat_prompts_service.dart';
import 'chats_service.dart' show ChatTurns;
import 'composer_wire.dart';
import 'account_scope.dart';
import 'event_bus.dart';
import 'files_service.dart';
import 'hermes_cards_service.dart';
import 'hermes_connection.dart' show HermesConnectionKey;
import 'direct_files_service.dart';
import 'hermes_files_service.dart';
import 'model_refusals.dart';
import 'hermes_service.dart';
import 'block_parser_worker.dart';
import 'librechat_pauses.dart';
import 'message_blocks.dart';
import 'models_service.dart';
import 'queued_completions_service.dart';
import 'servers_service.dart' show AddressReplies;
import 'settled.dart';
import 'stored_chat.dart';
import 'tailscale_refusal_error.dart';
import 'temporary_chats.dart';
import 'ui_requests_service.dart';

part 'open_chat_approvals.dart';
part 'open_chat_prompts.dart';
part 'open_chat_send.dart';
part 'queue_service.dart';
part 'turns_columns.dart';
part 'turns_earlier.dart';
part 'turns_held.dart';
part 'turns_model.dart';
part 'turns_pending.dart';
part 'turns_turn.dart';

/// Implements `turns.*` by driving the core's chat library, the one mobile
/// streams through.
///
/// Each chat with a turn in it gets a [ChatSessionScope]: the chat library's
/// per-conversation state (the open chat, its transcript, the composer's
/// model and toggles) in a child container of its own. A turn is started
/// through the same entry points the phone's composer uses -- [durableSend],
/// [regenerateHistoricalMessageById], [resendEditedUserMessage] and the stop
/// provider -- with the scope as `ref`, and streams into that scope's own
/// transcript. So a user can start a turn, open another chat and start
/// another, and both answer at once, through one pipeline for Open WebUI,
/// direct connections and Hermes alike.
///
/// What this class adds is what the phone's screen does around the
/// pipeline:
///
/// * it projects the scope's transcript onto the `turn.*` events, coalesced
///   to 60 Hz -- the text as `turn.delta`, the parsed answer as
///   `turn.blocks` -- and answers a window that subscribes mid-turn with the
///   answer so far ([progress]); every window, whichever chat it shows,
///   hears `turn.finished`;
/// * it asks the user, through `ui.request`, for the approvals the pipeline
///   leaves for the screen to show: a direct connection's MCP tool, a Hermes
///   agent wanting to act. Open WebUI's own prompts reach the user through
///   the core's [UiRequestPort], which the daemon binds;
/// * it tells the windows when the stored copy has the answer
///   (`chats.changed`), and when the server renamed or tagged the chat.
///
/// A scope lives while its turn runs and for [lingerAfterTurn] afterwards,
/// for the title, tags and follow-ups the server sends once the answer is
/// done. It is disposed sooner when the account changes or the user signs
/// out: its chat belongs to the account it was opened under.
///
/// Over an app's own container (the phone's, `followsAppChat`), the chat
/// the app has open is never given a scope: a window that shows it, or a
/// request that names it, is served from the root itself
/// ([ChatSessionScope.overRoot]), so the app keeps one transcript and one
/// answer. Every turn running there is followed, whoever started it (the
/// app's composer, an intent, a notification), while a window shows the
/// chat; the follow ends when the app opens another chat or an account
/// change ends this one. Open WebUI's questions and approvals there are
/// offered on `chatPrompts.*` as the app's page shows them, and answered as
/// it answers them, never by default ([OpenChatPrompts]). The app's other
/// turns and approvals stay the app's: nothing here stops, answers or
/// stores them.
final class TurnsService implements ChatTurns, AddressReplies {
  TurnsService(
    this._container,
    this._events, {
    TemporaryChats? temporary,
    UiRequestsService? uiRequests,
    HermesService? hermes,
    FilesService? files,
    HermesFilesService? hermesFiles,
    DirectFilesService? directFiles,
    ChatPromptsService? chatPrompts,
    QueuedCompletionsService? queued,
    BlockParser? blockParser,
    List<Override> Function()? scopeOverrides,
    DateTime Function()? now,
    Future<void> Function(Duration)? pause,
    bool followsAppChat = false,
  }) : temporary = temporary ?? TemporaryChats(),
       _followsAppChat = followsAppChat,
       _now = now ?? DateTime.now,
       _pause = pause ?? Future<void>.delayed,
       _ownClock = pause != null,
       _uiRequests = uiRequests,
       _hermes = hermes,
       _files = files,
       _hermesFiles = hermesFiles,
       _directFiles = directFiles,
       _chatPrompts = chatPrompts,
       _queuedCompletions = queued,
       _blockParser = blockParser ?? BlockParserWorker(),
       _ownsBlockParser = blockParser == null,
       _scopeOverrides = scopeOverrides {
    // A chat keeps its scope while it has answers waiting to go out, so one
    // that goes out streams there; once none wait it may go.
    queued?.onChanged = (chatId) {
      // Letting go of one can open another.
      for (final session in [..._sessions]) {
        if (session.chatId != chatId) continue;
        _handOffQueued(session);
        _scheduleLinger(session);
      }
    };
    // Open WebUI's questions and approvals in a chat: the ones saved in a
    // stored answer are found, and answered, in that chat's scope.
    chatPrompts
      ?..onWaiting = _promptsWait
      ..storedPrompt = storedPrompt
      ..resolveStored = resolveStoredPrompt;
    // What the service before this one said, on the same container, is over.
    if (chatPrompts != null) _promptsWait(chatPrompts.waitingChatIds);
    // A chat belongs to the account it is stored in: a change of that
    // account closes it, its running turn with it. A chat stored in none
    // stays open, its answer running on ([accountChangeEndsChat]).
    _accountWatches = <ProviderSubscription<Object?>>[
      _container.listen<Object?>(openWebUiAuthSessionEpochProvider, (
        previous,
        next,
      ) {
        _closeEndedBy(
          AccountChange.openWebUiSession,
          reason: 'account-changed',
        );
        _forgetTemporaryEndedBy(AccountChange.openWebUiSession);
      }),
      _container.listen<Object?>(apiServiceProvider, (previous, next) {
        if (!identical(previous, next)) {
          _closeEndedBy(
            AccountChange.openWebUiClient,
            reason: 'session-changed',
          );
        }
      }),
      // The account in charge of the chats: one LibreChat account after
      // another changes neither Open WebUI's session nor its client.
      _container.listen<PrimaryAccountRef>(primaryAccountProvider, (
        previous,
        next,
      ) {
        if (previous == null || previous == next) return;
        _closeEndedBy(AccountChange.chatsAccount, reason: 'account-changed');
        _forgetTemporaryEndedBy(AccountChange.chatsAccount);
      }),
      // The terminal the account selects (`terminal.select`) is every open
      // chat's from then on: whichever way its next turn goes out (typed,
      // a queued batch, words in a call), its tools run there.
      _container.listen<String?>(selectedTerminalIdProvider, (previous, next) {
        for (final session in _sessions) {
          if (!session.scope.isDisposed) {
            _followAccountTerminal(session.scope.container);
          }
        }
      }),
      if (followsAppChat)
        _container.listen<Conversation?>(
          activeConversationProvider,
          _onAppChat,
        ),
    ];
    _remaps = _container
        .read(syncEngineProvider.notifier)
        .remapEvents
        .where((event) => event.entityKind == 'chat')
        .listen((event) => _followRemap(event.fromId, event.toId));
  }

  final ProviderContainer _container;
  final EventBus _events;

  /// The container is an app's own, whose interface has a chat open in it
  /// (the phone's): that chat is served from the app's own state, never
  /// from a scope of its own ([_appChat]).
  final bool _followsAppChat;

  /// The app's open chat while a window shows it or a request acts on it:
  /// a session over the root, in [_sessions] first.
  _ChatSession? _appChat;

  /// Messages `queue.remove` took out lately, by draft id ([TurnsQueue]).
  final Map<String, _RemovedDraft> _removedDrafts = <String, _RemovedDraft>{};

  /// The clock and the pause the waits before a turn ([_untilQuiet],
  /// [_settleBeforeTurn]) measure and wait with; a test passes its own.
  final DateTime Function() _now;
  final Future<void> Function(Duration) _pause;
  final bool _ownClock;

  /// Conversations the server never stores. Shared with `ChatsService`,
  /// which answers `chats.get` for them from the same memory.
  final TemporaryChats temporary;

  /// Where the approvals this class hosts are asked. Without one they are
  /// denied, as the pipeline's own questions are with no window attached.
  final UiRequestsService? _uiRequests;

  /// Hermes sessions' transcripts, for opening a Hermes chat in a scope and
  /// refreshing what `chats.get` shows after a turn.
  final HermesService? _hermes;

  /// What this daemon uploaded, to name a queued message's files.
  final FilesService? _files;

  /// A Hermes chat's files held on this computer: read only for a turn to
  /// a Hermes agent ([send]), never for any other.
  final HermesFilesService? _hermesFiles;

  /// A Direct (or Apple) model's files held on this computer: read only for
  /// a turn whose files the core keeps on this device ([send]).
  final DirectFilesService? _directFiles;

  /// The model a message to [id] goes to, as [send] finds it.
  Future<Model> modelForTurn(String id) => _resolveModel(id);

  /// `files.releaseHeld`: lets go of files held on this computer for a
  /// message not sent, for a Direct model or a Hermes gateway.
  Future<OkResult> releaseHeld(HeldFileIds request) async {
    await Future.wait(<Future<void>>[
      ?_directFiles?.release(request.ids.where(DirectFilesService.holds)),
      ?_hermesFiles?.release(request.ids.where(HermesFilesService.holds)),
    ]);
    return const OkResult(ok: true);
  }

  /// Where Open WebUI's prompts in a chat wait for an answer.
  final ChatPromptsService? _chatPrompts;

  /// Answers waiting in the outbox (sent while offline, or failed).
  final QueuedCompletionsService? _queuedCompletions;

  final BlockParser _blockParser;
  final bool _ownsBlockParser;
  int _nextStreamId = 1;

  /// What the host adds to every chat's scope, such as its schedulers
  /// ([ProtocolHostPorts.chatScopeOverrides] says what it may not).
  final List<Override> Function()? _scopeOverrides;

  late final List<ProviderSubscription<Object?>> _accountWatches;
  StreamSubscription<Object?>? _remaps;

  /// Replaced, never changed in place: reading the app's open chat can close it
  /// (its account went), and with it its session, under a walk of this list.
  List<_ChatSession> _sessions = const <_ChatSession>[];

  /// The answers this daemon announced (`turn.started` or `turn.finished`),
  /// newest last: the windows notify for those themselves, so the server's
  /// own word of them (its socket's `chat:completion`) is not another.
  final LinkedHashSet<String> _announced = LinkedHashSet<String>();

  void _remember(String messageId) {
    if (messageId.isEmpty) return;
    _announced
      ..remove(messageId)
      ..add(messageId);
    if (_announced.length > 512) _announced.remove(_announced.first);
  }

  /// Whether this daemon announced the answer [messageId] (it ran it, or
  /// followed it in a chat it holds), so its windows notify for it.
  bool announced(String messageId) => _announced.contains(messageId);
  bool _disposed = false;

  /// The pulls after a turn, and the checks of what they stored, that are out
  /// ([_announceWhenSynced]). [dispose] waits for them: the core is disposed
  /// next, and its database is never used after that.
  final Set<Future<void>> _syncing = <Future<void>>{};

  /// Continuations not yet started, by the chat id each was asked for.
  final Map<String, _ContinueAsk> _continueAsks = <String, _ContinueAsk>{};

  /// Coalescing window for `turn.delta`: a 60 Hz ceiling. A fast model emits
  /// tokens far quicker than that, and every extra frame costs a JSON
  /// encode, a socket write and a markdown parse for text nobody can read at
  /// that rate.
  static const Duration _deltaInterval = Duration(milliseconds: 16);

  /// How long a chat's scope outlives its turn. The server sends a new
  /// chat's title, its tags and the follow-up suggestions after the answer,
  /// over the chat's socket subscription, which lives in the scope.
  /// Assignable so a test can shorten it.
  static Duration lingerAfterTurn = const Duration(seconds: 30);

  /// How long a chat's scope waits for the answer to a question the server
  /// holds ([_requestHeld]) when no window shows the chat. The answer comes
  /// on the scope's socket; once the scope has closed, the next pull of the
  /// chat brings it instead. Measured with [_now] and waited with [_pause].
  static const Duration heldOpenLimit = Duration(minutes: 10);

  /// How long to keep looking for a finished answer in the server's copy
  /// before telling the windows it changed. Open WebUI writes the answer
  /// when its own stream handler finishes, which is not the moment ours
  /// does. Assignable so a test can shorten it.
  static List<Duration> syncRetryDelays = const <Duration>[
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
  ];

  /// Chats currently generating, for the sidebar's spinner.
  @override
  Iterable<String> get activeChatIds => <String>[
    for (final session in _sessions)
      if (session.turn case final turn? when !turn.finished) turn.chatId,
  ];

  /// Whether an Open WebUI answer is being written, or sent for: one that
  /// arrives through the active account's address, unlike a direct or
  /// Hermes one, which this process talks to the provider for itself, or a
  /// LibreChat one, which its own server writes.
  @override
  bool get addressAnswering => _sessions.any(
    (session) => !session.root && _answersThroughAddress(session),
  );

  /// Stops the answers [addressAnswering] counts, as they are when asked:
  /// the running ones, and at once each send of one not yet started, dropped
  /// as Stop drops one ([_dropSend]) rather than waited out (with no socket,
  /// Open WebUI answers such a request only once its whole reply is
  /// written). An answer another window starts meanwhile is not one of them.
  @override
  Future<void> stopAddressAnswers() async {
    bool counted(_Turn turn) => answersThroughAddress(
      running: true,
      sending: false,
      transport: turn.transport,
    );
    await Future.wait(<Future<void>>[
      _stopRunning(where: counted),
      for (final session in List<_ChatSession>.of(_sessions))
        if (session.pending case final pending?
            when !session.root &&
                !pending.started.isCompleted &&
                _answersThroughAddress(session))
          _dropSend(session, pending, where: counted),
    ]);
  }

  /// Drops [pending], a send not yet started, as the phone's Stop does: it
  /// is marked dropped, so a send still waiting to go (a voice turn waiting
  /// for quiet) never goes, and the core's stop in its chat keeps the
  /// request from going out. Once the send has settled, the answer it
  /// started meanwhile, if [where] picks it, is stopped too: that one only,
  /// never a turn that took the chat after it.
  Future<void> _dropSend(
    _ChatSession session,
    _PendingTurn pending, {
    bool Function(_Turn turn)? where,
  }) async {
    if (!pending.dropped) pending.drop.complete();
    if (!session.scope.isDisposed) {
      try {
        await session.scope.container.read(stopGenerationSettledProvider)();
      } on Object catch (error, stackTrace) {
        DebugLogger.error(
          'turn-send-stop-failed',
          scope: 'daemon/turns',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    await pending.started.future.then<void>((_) {}, onError: (_) {});
    final started = session.turn;
    if (started != null &&
        !started.finished &&
        identical(started.pending, pending) &&
        (where?.call(started) ?? true) &&
        !session.scope.isDisposed) {
      await _stopTurn(session, started);
    }
  }

  bool _answersThroughAddress(_ChatSession session) {
    final turn = session.turn;
    if (turn != null && !turn.finished) {
      return answersThroughAddress(
        running: true,
        sending: false,
        transport: turn.transport,
      );
    }
    final pending = session.pending;
    final answer = pending == null
        ? null
        : _pendingAnswer(session, pending, session.scope.messages);
    return answersThroughAddress(
      running: false,
      sending: pending != null && !pending.started.isCompleted,
      transport: answer == null
          ? _transportToCome(session)
          : answer.metadata?['transport'],
    );
  }

  /// Whether Stop drops [pending], not yet started: any send with no answer
  /// yet, whoever is to answer it, and an Open WebUI one until it starts.
  /// A direct, Hermes or LibreChat answer that shows has its own run to stop.
  bool _stopDrops(_ChatSession session, _PendingTurn pending) =>
      answersThroughAddress(
        running: false,
        sending: true,
        transport: _pendingAnswer(
          session,
          pending,
          session.scope.messages,
        )?.metadata?['transport'],
      );

  /// The transport the answer to a send in [session]'s chat will name, while
  /// it has none yet: null for Open WebUI's.
  static String? _transportToCome(_ChatSession session) {
    if (session.scope.isDisposed) return null;
    final scope = session.scope.container;
    final chat = session.scope.conversation;
    final model = scope.read(selectedModelProvider);
    if (isNativeHermesConversation(chat) ||
        model != null && isHermesModel(model)) {
      return kHermesTransport;
    }
    if (isLibreChatConversation(chat) ||
        model != null && isLibreChatModel(model)) {
      return kLibreChatTransport;
    }
    return model != null &&
            scope.read(directModelRegistryProvider).resolve(model)?.source ==
                DirectModelSource.device
        ? kDirectTransport
        : null;
  }

  /// Stops the answers running now (those [where] picks), each as Stop
  /// does: the ones taken here, never a turn that took a chat's place
  /// while an earlier one was stopped (a Direct answer started after one
  /// finished, say). One that finished or went meanwhile is left.
  Future<void> _stopRunning({
    bool Function(_Turn turn)? where,
    bool Function(_ChatSession session)? inChat,
  }) async {
    // Never the app's open chat's: the app asks about its own answers.
    final running = [
      for (final session in _sessions)
        if (session.turn case final turn?
            when !session.root &&
                !turn.finished &&
                (where?.call(turn) ?? true) &&
                (inChat?.call(session) ?? true))
          (session, turn),
    ];
    for (final (session, turn) in running) {
      if (!_sessions.contains(session) ||
          session.scope.isDisposed ||
          !identical(session.turn, turn) ||
          turn.finished) {
        continue;
      }
      await _stopTurn(session, turn);
    }
  }

  /// Whether [chatId] is answering, or about to.
  @override
  bool isRunning(String chatId) {
    final session = _sessionOf(chatId);
    return session != null && _busy(session);
  }

  /// Whether [chatId] has a scope here: a turn, a merge or a queue in it,
  /// or one just finished.
  bool hasScope(String chatId) => _sessionOf(chatId) != null;

  /// The chat whose send holds Hermes session [sessionId], so a question
  /// about that send is the chat's alone: the one chat with a running send
  /// that holds the session (its `local:hermes_` chat, a chat that names the
  /// session, or an Open WebUI chat with a Hermes answer of that session).
  /// Null, so the question is not asked, when no running send holds it or
  /// several do: an old answer of the session in another chat never takes
  /// it.
  String? hermesChatOf(String sessionId) {
    if (sessionId.isEmpty) return null;
    bool holds(_ChatSession session) {
      final chatId = session.chatId;
      if (chatId == '$kHermesSessionConversationIdPrefix$sessionId') {
        return true;
      }
      final conversation = session.scope.conversation;
      if (conversation?.metadata['hermesSessionId']?.toString() == sessionId) {
        return true;
      }
      return session.scope.messages.any(
        (m) => m.metadata?['hermesSessionId']?.toString() == sessionId,
      );
    }

    // Running: admitted and not finished. A turn stops counting the moment
    // it finishes (its send is kept until the sync after it); a send whose
    // turn has not started yet counts.
    bool sending(_ChatSession session) {
      final turn = session.turn;
      if (turn != null && !turn.finished) return true;
      final pending = session.pending;
      return pending != null &&
          !(turn != null && identical(turn.pending, pending));
    }

    final live = <_ChatSession>[
      for (final session in _sessions)
        if (!session.scope.isDisposed && (session.chatId ?? '').isNotEmpty)
          session,
    ];
    final holding = <_ChatSession>[
      for (final session in live)
        if (sending(session) && holds(session)) session,
    ];
    return holding.length == 1 ? holding.single.chatId : null;
  }

  @override
  Future<void> settled(String chatId) async {
    final settling = _sessionOf(chatId)?.settling;
    if (settling == null) return;
    await settling.timeout(_settleTimeout, onTimeout: () {});
  }

  /// Whether a merge (Merge Responses) is writing in [chatId].
  @override
  bool mergeRunning(String chatId) => mergeTarget(chatId) != null;

  @override
  String? mergeTarget(String chatId) => _sessionOf(chatId)?.merge?.targetId;

  @override
  List<ChatMessage>? openMessages(String chatId) {
    if (chatId == _appChatId()) {
      return List<ChatMessage>.of(_container.read(chatMessagesProvider));
    }
    final session = _sessionOf(chatId);
    if (session == null ||
        session.scope.isDisposed ||
        session.staleHermes != null) {
      return null;
    }
    return List<ChatMessage>.of(session.scope.messages);
  }

  @override
  Conversation? appConversation(String chatId) {
    if (chatId != _appChatId()) return null;
    return _container
        .read(activeConversationProvider)
        ?.copyWith(messages: _container.read(chatMessagesProvider));
  }

  /// The chat tells, as on the app's own page: its temporary switch is the
  /// next new chat's.
  @override
  bool appChatTemporary(String chatId) =>
      chatId == _appChatId() &&
      TemporaryChats.isUnstored(_container.read(activeConversationProvider));

  @override
  int? staleHermesRevision(String chatId) =>
      _sessionOf(chatId)?.staleHermes?.revision;

  /// Bumped by each restore that leaves a scope stale: a read is installed
  /// only under the mark it started under.
  var _staleRevision = 0;

  @override
  void adoptHermesRead(
    String chatId,
    List<ChatMessage> messages, {
    required String connection,
    required int revision,
  }) {
    final session = _sessionOf(chatId);
    final stale = session?.staleHermes;
    if (session == null ||
        stale == null ||
        stale.revision != revision ||
        stale.connection != connection ||
        _hermes?.connection.gateway != connection ||
        session.scope.isDisposed ||
        session.claims > 0 ||
        session.deleting ||
        _busy(session)) {
      return;
    }
    session.scope.container
        .read(chatMessagesProvider.notifier)
        .setMessages(messages);
    session.staleHermes = null;
  }

  /// Reads a stale Hermes scope's transcript again before a turn acts on
  /// it, under the turn's claim (no queued send is admitted meanwhile);
  /// refused when it cannot be read, or the connection is another.
  Future<void> _refreshStaleHermes(_ChatSession session) async {
    final stale = session.staleHermes;
    final hermes = _hermes;
    if (stale == null || hermes == null) return;
    if (hermes.connection.gateway != stale.connection) {
      throw HermesConnectionKey.otherGateway();
    }
    final List<ChatMessage> read;
    try {
      // No client (Hermes off) is no read: the chat stays stale.
      read =
          await hermes.gatewayTranscript(stale.sessionId, reload: true) ??
          (throw StateError('no Hermes client to read the chat from'));
    } on Object {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        retryable: true,
        debugMessage: 'this Hermes chat could not be read again',
      );
    }
    if (session.staleHermes != stale) return;
    if (hermes.connection.gateway != stale.connection) {
      throw HermesConnectionKey.otherGateway();
    }
    if (!session.scope.isDisposed) {
      session.scope.container
          .read(chatMessagesProvider.notifier)
          .setMessages(read);
    }
    session.staleHermes = null;
  }

  @override
  void prependOpenMessages(
    String chatId,
    List<ChatMessage> messages, {
    bool reset = false,
    bool wholeWindow = false,
  }) {
    final session = _sessionOf(chatId);
    if (session == null || session.scope.isDisposed) return;
    if (reset) {
      // The reset page is the server's rows; what only this window has (the
      // turn still running here, a prompt never sent, a decision it waits
      // on) is not the server's to drop.
      final current = session.scope.messages;
      session.scope.container
          .read(chatMessagesProvider.notifier)
          .setMessages(mergeHermesTranscriptResetPage(messages, current));
      return;
    }
    if (messages.isEmpty) return;
    final current = session.scope.messages;
    if (wholeWindow) {
      // Every row the chat holds, so what only this scope has (a prompt kept
      // off a declined model switch, its note, the turn still running) stays
      // where the chat shows it rather than after the newest answer.
      session.scope.container
          .read(chatMessagesProvider.notifier)
          .setMessages(mergeHermesTranscriptResetPage(messages, current));
      return;
    }
    final addedIds = <String>{for (final m in messages) m.id};
    // The reply's own order first (a page is older rows, a terminal answer is
    // the whole window), then what only this window holds: a local turn, a
    // decision, a prompt never sent.
    final merged = <ChatMessage>[
      ...messages,
      for (final m in current)
        if (!addedIds.contains(m.id)) m,
    ];
    if (merged.length == current.length &&
        merged.indexed.every((entry) => entry.$2.id == current[entry.$1].id)) {
      return;
    }
    session.scope.container
        .read(chatMessagesProvider.notifier)
        .setMessages(merged);
  }

  /// Lets go of [chatId]'s scope when nothing runs in it: its transcript was
  /// read before the stored copy changed (another branch, say), and the next
  /// turn must start from the stored one.
  @override
  void forgetIdle(String chatId) {
    final session = _sessionOf(chatId);
    final pending = session?.pending;
    if (session == null ||
        session.root ||
        session.holds > 0 ||
        // A send still on its way owns the scope; one that has gone out and
        // whose answer finished only waits for the stored copy, which the
        // settle reads from the account's container.
        (pending != null &&
            (!pending.sendSettled || !pending.started.isCompleted)) ||
        session.merge != null ||
        isRunning(chatId) ||
        _queued(session)) {
      return;
    }
    _close(session);
  }

  /// [chatId]'s running turn as a window that subscribes now needs it: the
  /// whole answer so far, or null when nothing is running there.
  ///
  /// A new chat's id reaches the window with the reply to `turns.send`, and
  /// `turn.started` has gone out by then to no one subscribed to it -- so
  /// without this the composer offered Send in a busy chat until the first
  /// token.
  TurnDelta? progress(String chatId) {
    final session = _sessionOf(chatId);
    final turn = session?.turn;
    if (session == null || turn == null || turn.finished || !turn.announced) {
      return null;
    }
    _refreshText(session, turn);
    return TurnDelta(
      chatId: turn.chatId,
      messageId: turn.messageId,
      text: turn.text,
    );
  }

  /// [chatId]'s running answer, parsed, as a window that subscribes now
  /// needs it; null when nothing is running there.
  TurnBlocks? progressBlocks(String chatId) {
    final session = _sessionOf(chatId);
    final turn = session?.turn;
    if (session == null || turn == null || turn.finished || !turn.announced) {
      return null;
    }
    _refreshText(session, turn);
    final answer = _answerOf(session, turn);
    final inputs = answer == null ? null : messageBlockInputsHash(answer);
    if (turn.hasParsedBlocks &&
        turn.parsedText == turn.text &&
        (answer == null || turn.parsedBlockInputs == inputs)) {
      return _lastBlocks(session, turn);
    }
    return _blocksSync(session, turn);
  }

  /// Sends [sessionId] what it missed in the chats [subscription] names.
  ///
  /// For a chat answering now, the answer so far as a `turn.delta` and a
  /// `turn.blocks`, whether or not the window was listening before (a
  /// snapshot is harmless), after its `turn.started` for a chat the window
  /// only now adds (it names a comparison's other answers). For a chat it has only now added, whose answer
  /// finished since the window could last have seen it -- a fast model can
  /// finish before `turns.send` returns the new chat's id -- that turn's
  /// final `turn.blocks` and its `turn.completed` or `turn.failed`, for as
  /// long as its scope lingers; for a turn the server held, the `turn.finished`
  /// of each of its answers.
  void catchUp(
    String sessionId,
    EventSubscription subscription, {
    Set<String> alreadySubscribed = const <String>{},
  }) {
    bool wants(String event) =>
        subscription.events.isEmpty || subscription.events.contains(event);
    for (final chatId in subscription.scopes) {
      // The app's open chat is followed from now on; a turn already running
      // there is taken now, its `turn.started` sent as it is taken.
      var startedNow = false;
      var endedNow = false;
      if (chatId == _appChatId()) {
        final before = _appChat?.turn;
        final endedBefore = _appChat?.ended;
        _reconcileAppChat();
        final session = _appChat ?? _openAppChat();
        _project(session);
        startedNow = !identical(session.turn, before);
        // Its end, if taking the chat ended a turn, went out as it ended.
        endedNow = !identical(session.ended, endedBefore);
      }
      final running = progress(chatId);
      if (running != null) {
        // Which answers the turn writes: a new chat's window subscribes after
        // `turn.started` went out, and a comparison's columns are named only
        // there.
        final turn = _sessionOf(chatId)?.turn;
        if (turn != null &&
            !startedNow &&
            !alreadySubscribed.contains(chatId) &&
            wants(ConduitEvents.turnStarted)) {
          _events.emitTo(
            sessionId,
            ConduitEventSpecs.turnStarted,
            _startOf(_sessionOf(chatId)!, turn),
            scope: chatId,
          );
        }
        // An answer already over has its blocks and its end, never words as if
        // it were still written; a window that met the turn just now has
        // heard them.
        if (turn?.told?.end case final end?) {
          if (!startedNow) _emitEndTo(sessionId, chatId, wants, end);
        } else {
          if (wants(ConduitEvents.turnDelta)) {
            _events.emitTo(
              sessionId,
              ConduitEventSpecs.turnDelta,
              running,
              scope: chatId,
            );
          }
          final blocks = progressBlocks(chatId);
          if (blocks != null && wants(ConduitEvents.turnBlocks)) {
            _events.emitTo(
              sessionId,
              ConduitEventSpecs.turnBlocks,
              blocks,
              scope: chatId,
            );
          }
        }
        // A comparison's other answers, as far as they have got.
        final session = _sessionOf(chatId);
        if (session != null && turn != null) {
          for (final entry in turn.companions.entries) {
            final companion = entry.value;
            if (companion.end case final end?) {
              if (!startedNow) _emitEndTo(sessionId, chatId, wants, end);
              continue;
            }
            if (wants(ConduitEvents.turnDelta)) {
              _events.emitTo(
                sessionId,
                ConduitEventSpecs.turnDelta,
                TurnDelta(
                  chatId: turn.chatId,
                  messageId: entry.key,
                  text: companion.text,
                ),
                scope: chatId,
              );
            }
            if (wants(ConduitEvents.turnBlocks)) {
              _events.emitTo(
                sessionId,
                ConduitEventSpecs.turnBlocks,
                _companionProgressBlocks(session, turn, entry.key),
                scope: chatId,
              );
            }
          }
        }
        continue;
      }
      if (alreadySubscribed.contains(chatId) || endedNow) continue;
      final ended = _sessionOf(chatId)?.ended;
      if (ended == null) continue;
      if (wants(ConduitEvents.turnFinished)) {
        for (final finished in ended.held) {
          // Unscoped, as it went out ([_emitHeld]).
          _events.emitTo(sessionId, ConduitEventSpecs.turnFinished, finished);
        }
      }
      _emitEndTo(sessionId, chatId, wants, ended);
    }
  }

  /// The chat the app's own interface has open (`chats.open`).
  OpenChat openChat() {
    if (!_followsAppChat) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'this host shows no chat of its own',
      );
    }
    return OpenChat(chatId: _appChatId());
  }

  /// The id of the chat the app has open; null for a new chat, or when the
  /// container is not an app's.
  String? _appChatId() =>
      _followsAppChat ? _container.read(activeConversationProvider)?.id : null;

  /// [session] over the root, opened for a window or a request.
  _ChatSession _openAppChat() {
    final session = _ChatSession(
      ChatSessionScope.overRoot(_container),
      requestedChatId: _appChatId(),
      root: true,
    )..account = _accountNow();
    _appChat = session;
    _sessions = <_ChatSession>[session, ..._sessions];
    session.subscriptions.addAll(<ProviderSubscription<Object?>>[
      _container.listen<List<ChatMessage>>(
        chatMessagesProvider,
        (_, _) => _project(session),
      ),
      // The app's own queue, as its composer and its turns change it: told
      // to the windows as a scope's is ([_openSession]). The open chat's
      // queue, which [_queueState] reads: told once it has followed the
      // change, never before.
      _container.listen<ChatDraftQueue?>(
        activeChatDraftQueueProvider,
        (_, _) => _publishQueue(session),
      ),
      _container.listen<bool>(
        chatDraftQueueOfferProvider,
        (_, _) => _publishQueue(session),
      ),
      _container.listen<List<QueuedDraftAttachment>>(
        queuedDraftAttachmentsProvider,
        (_, _) => _publishQueue(session),
      ),
      // What the message box offers while an answer runs.
      _container.listen<ComposerBusyFacts>(
        composerBusyFactsProvider,
        (_, _) => _publishQueue(session),
      ),
    ]);
    _followAppChatPrompts(session);
    _followAppChatApprovals(session);
    return session;
  }

  /// The container a request acts on [session]'s chat in, after any wait:
  /// refused once that chat has closed meanwhile. A scope's container is
  /// disposed with it, but the app's open chat is served from the root,
  /// which outlives it: after the app opens another chat, the root is that
  /// chat's, and nothing asked for the first may act there.
  ProviderContainer _actOn(_ChatSession session) {
    if (session.scope.isDisposed || (session.root && !_stillOpen(session))) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: <String, String>{'reason': 'closed'},
        debugMessage: 'the chat closed before this could be done',
      );
    }
    return session.scope.container;
  }

  _ChatSession _holdAppChat() {
    _reconcileAppChat();
    final session = _appChat ?? _openAppChat();
    session.holds++;
    return session;
  }

  /// Keeps the app's session in step with the chat the app has open, after
  /// anything that may have moved either: ends a session that no longer
  /// follows that chat (the app opened another, or the send that was to make
  /// a new chat made none), and opens one when a window shows the open chat,
  /// so the window hears its turns without asking again.
  void _reconcileAppChat() {
    if (!_followsAppChat || _disposed) return;
    final current = _appChat;
    if (current != null && !_stillOpen(current)) _endAppChat(current);
    final open = _appChatId();
    if (_appChat == null && open != null && _events.watches(open)) {
      _project(_openAppChat());
    }
  }

  /// Whether [session] still follows the chat the app has open: the same
  /// chat, the server's id for it, or the chat a new one's send made.
  bool _stillOpen(_ChatSession session) {
    final open = _appChatId();
    final followed = session.requestedChatId;
    if (followed == open) return true;
    if (followed == null) {
      // Only the send that makes the chat may take its id, and only once the
      // chat holds that send's own answer: a chat the app opens meanwhile is
      // not the send's. Undecided until then.
      final pending = session.pending;
      if (pending == null) return false;
      final answerId = pending.assistantMessageId;
      if (open != null &&
          answerId != null &&
          _container.read(chatMessagesProvider).any((m) => m.id == answerId)) {
        session.requestedChatId = open;
      }
      return true;
    }
    if (open != null &&
        isActiveConversationInPlaceRemap(_container, followed, open)) {
      session.requestedChatId = open;
      if (session.turn case final turn? when !turn.finished) {
        turn.chatId = open;
      }
      return true;
    }
    return false;
  }

  /// Whether the app has opened another chat than the one [pending] was
  /// sent in. A new chat's send may have made its chat without [_stillOpen]
  /// having seen its answer there: the send itself says which chat it made.
  bool _appOpenedAnother(_ChatSession session, _PendingTurn pending) =>
      session.requestedChatId != null
      ? !_stillOpen(session)
      : _appChatId() != null &&
            !(pending.handle?.wentIntoOpenChat(_container) ?? false);

  void _onAppChat(Conversation? previous, Conversation? next) {
    final session = _appChat;
    if (session != null && _stillOpen(session)) {
      if (previous != null && previous.id == next?.id) {
        _onConversation(session, previous, next);
      }
      _project(session);
    } else {
      _reconcileAppChat();
    }
    if (previous?.id == next?.id) return;
    if (!isActiveConversationInPlaceRemap(_container, previous?.id, next?.id)) {
      if (TemporaryChats.isUnstored(previous)) {
        final deleted = _container.read(deletedTemporaryChatsProvider);
        deleted.contains(previous!.id)
            ? temporary.delete(previous.id)
            : temporary.left(previous.id);
      }
      _events.emit(
        ConduitEventSpecs.chatsOpenChanged,
        OpenChat(chatId: next?.id),
      );
    } else if (_changedBetweenLocalIds(previous!.id, next!.id)) {
      // A Hermes answer continued in another session, or a temporary chat
      // under another id: the sync engine makes neither change, so no
      // `route.remap` of its own follows.
      _goesOnAs(null, previous, next);
      _events.emit(
        ConduitEventSpecs.routeRemap,
        RouteRemap(fromId: previous.id, toId: next.id),
      );
    }
  }

  /// The sync engine changes a `local:` id into the server's, never into
  /// another `local:` one.
  static bool _changedBetweenLocalIds(String from, String to) =>
      isTemporaryChat(from) && isTemporaryChat(to);

  /// The account in charge of the chats, and the Open WebUI session.
  Object _accountNow() => (
    _container.read(primaryAccountProvider),
    _container.read(openWebUiAuthSessionEpochProvider),
  );

  /// The app opened another chat: nothing more of [session]'s is sent, its
  /// turn left to run on in the app. A send still on its way is refused.
  ///
  /// Or the app closed it because its account went, which can be seen here
  /// before [_closeEndedBy] comes to it: it ends as that one ends it.
  void _endAppChat(_ChatSession session) {
    // Asking whether it is still open can have ended it.
    if (!_sessions.contains(session)) return;
    if (session.account != _accountNow()) {
      _expirePending(session);
      if (session.turn case final turn?) _endExpired(session, turn);
      _close(session, afterRead: true);
      return;
    }
    final pending = session.pending;
    if (pending != null && !pending.started.isCompleted) {
      pending.started.completeError(
        const RpcError(
          code: ConduitErrorCodes.conflict,
          args: <String, String>{'reason': 'closed'},
          debugMessage: 'the app opened another chat',
        ),
      );
    }
    final chatId = session.chatId;
    _close(session);
    if (chatId != null) _announce(chatId);
  }

  /// A turn running in the app's open chat that no `turns.*` request here
  /// started, followed as one while a window shows the chat; null when
  /// there is none.
  _Turn? _followAppTurn(_ChatSession session, List<ChatMessage> messages) {
    // Answers another session told stay its own while the app shows them
    // still streaming as they were; once the app shows one settled, its next
    // writing (a continuation, a regeneration under the same id) is new.
    session.toldElsewhere.removeWhere(
      (id) => !messages.any((m) => m.id == id && m.isStreaming),
    );
    final chatId = session.chatId;
    if (chatId == null || !_events.watches(chatId)) return null;
    final streaming = messages.lastWhereOrNull(
      (m) => m.role == 'assistant' && m.isStreaming,
    );
    // A LibreChat answer is known by the server's ids once it names them
    // ([_maybeStart]).
    if (streaming == null || isUnconfirmedLibreChatMessage(streaming)) {
      return null;
    }
    // A comparison's answers, its first column the turn, as a window's own
    // comparison is followed ([_maybeStart]).
    final columns = _comparisonColumns(messages, streaming);
    // A held request's empty answers only wait to be taken away.
    if (columns.any((c) => _requestHeld(c.id))) return null;
    for (final column in columns) {
      if (_publishedElsewhere(session, chatId, column.id)) {
        session.toldElsewhere.add(column.id);
      }
    }
    if (columns.any((c) => session.toldElsewhere.contains(c.id))) return null;
    final answer = columns.first;
    // An answer of the turn just followed, still streaming as it was: the
    // same turn. Written again once it had settled (a continuation), it is a
    // turn of its own.
    final last = session.turn;
    if (last != null &&
        columns.any(
          (column) =>
              column.isStreaming &&
              last.answers.contains(column.id) &&
              !last.settled.contains(column.id),
        )) {
      return null;
    }
    final transport = answer.metadata?['transport'];
    return _startFollowed(
      session,
      answer,
      messages,
      clientOwned:
          transport == kHermesTransport || transport == kDirectTransport,
      transport: transport,
      companions: columns.skip(1),
    );
  }

  /// [answer]'s comparison, column by column, when it is one of a Compare
  /// Models turn's answers; otherwise [answer] alone.
  static List<ChatMessage> _comparisonColumns(
    List<ChatMessage> messages,
    ChatMessage answer,
  ) {
    final question = answer.metadata?['parentId']?.toString();
    if (question == null ||
        answer.metadata?[kMessageModelIdxMetadataKey] is! int) {
      return <ChatMessage>[answer];
    }
    final columns = <ChatMessage>[
      for (final m in messages)
        if (m.role == 'assistant' &&
            m.metadata?['parentId']?.toString() == question &&
            m.metadata?[kMessageModelIdxMetadataKey] is int)
          m,
    ];
    columns.sort(
      (a, b) => (a.metadata![kMessageModelIdxMetadataKey] as int).compareTo(
        b.metadata![kMessageModelIdxMetadataKey] as int,
      ),
    );
    return columns;
  }

  // ---------------------------------------------------------------------------
  // turns.*
  // ---------------------------------------------------------------------------

  Future<SendTurnAccepted> send(SendTurn request) async {
    // The account the words are for: every wait below (the model, the
    // rights, the chat) is followed by its check, last as the turn starts.
    final account = AccountScope.capture(_container);
    // So is what the app's composer showed, such as its temporary switch.
    var appAsked = request.openChat ? captureChatSendOwner(_container) : null;
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    _refuseDeleted(request.chatId);
    _admitOpenChat(request);
    // A chat other than a Hermes session's is stored on its server, files
    // and all: a file held for the gateway never goes into one.
    if (!hermesFilesAllowedInChat(request.chatId) &&
        request.fileIds.any(HermesFilesService.holds)) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'files held for Hermes go only to a Hermes chat',
      );
    }
    // `@` users and channels and `$` skills, in Open WebUI's wire format.
    final text = composerWireText(request.text, request.mentions).trim();
    // Files alone are a message, as Open WebUI's composer, the phone and
    // Hermes Desktop send them.
    if (text.isEmpty &&
        request.fileIds.isEmpty &&
        (request.shownTray?.isEmpty ?? true)) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'turns.send needs a text or files',
      );
    }
    // A comparison runs on its own models: the first is the one chosen.
    final model = await _resolveModel(
      request.compareModels.isNotEmpty
          ? request.compareModels.first
          : request.model,
      asked: ask(request.chatId),
      // A send that only names the chat goes on in it, should the app leave.
      mayLeave: !request.openChat,
    );
    account.require('the model was read');
    final hermes = isHermesModel(model);
    // Files held for a Hermes gateway go to a Hermes agent's turn and
    // nowhere else: not to Open WebUI or any other model, nor compared.
    final held = request.fileIds.where(HermesFilesService.holds).toList();
    if (held.isNotEmpty && (!hermes || request.compareModels.isNotEmpty)) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'files held for Hermes go only to a Hermes agent',
      );
    }
    // Files held on this computer go with one message, to the model whose
    // own request carries them; never compared.
    final directHeld = request.fileIds.where(DirectFilesService.holds).toList();
    if (directHeld.isNotEmpty && request.compareModels.isNotEmpty) {
      throw _directFilesElsewhere;
    }
    if (request.chatId == null) {
      await _requireChatParamsAccess(model, request, account);
    }
    await _requireBackendFor(model, request.chatId);
    if (request.chatId == null) {
      await _accountStoreFor(request, model, account, appAsked);
    }
    account.require('the backend was ready');
    // Another blank draft has no chat id either: it is not the one asked for.
    if (appAsked != null) _requireAppDraft(appAsked);
    final session = await _sessionFor(
      request.chatId,
      account: account,
      openChat: request.openChat,
    );
    _Claim? claim;
    ComposerTraySend? tray;
    var trayHandedOver = false;
    try {
      claim = await _requireIdle(session, behindQueued: true);
      final scope = _actOn(session);
      // A comparison goes in no temporary chat: refused below, not asked.
      final earlier = request.compareModels.isNotEmpty
          ? null
          : _agreedTo(session, model, request.earlierMessages);
      // The chat as this turn will find it, judged so before it is.
      Conversation? target() {
        final open = scope.read(activeConversationProvider);
        return earlier == null || open == null ? open : asTheAccounts(open);
      }

      final shown = request.shownTray;
      if (shown != null) {
        tray = _takeShownTray(scope, shown);
        if (text.isEmpty && tray.files.isEmpty) {
          throw const RpcError(
            code: ConduitErrorCodes.invalidParams,
            debugMessage: 'turns.send needs a text or files',
          );
        }
      } else if (session.root && !request.followUp) {
        _refuseWhileAppComposerHolds(scope);
      }
      _choose(
        scope,
        model,
        webSearch: request.webSearch,
        imageGeneration: request.imageGeneration,
        codeInterpreter: request.codeInterpreter,
        toolIds: request.toolIds,
        filterIds: request.filterIds,
        // Whether the app's open chat is temporary is the app's.
        temporary: session.root
            ? null
            : request.chatId == null
            ? request.temporary
            : temporary.contains(request.chatId!),
        appChat: session.root,
        // The app's own comparison leaves its pick as it is, whatever the
        // request names.
        named:
            !(session.root && request.compareModels.isNotEmpty) &&
            (request.model != null || request.compareModels.isNotEmpty),
      );
      // Only now is it known whether it can go behind an answer that waits.
      if (scope.read(isNextMessageHeldProvider)) throw _alreadyGenerating;
      // The context shown beside the files, as [_takeShownTray] found it, or
      // named with the message: refused now if the model takes none.
      final namedContext = tray == null
          ? null
          : request.shownTray!.toSet().difference(<String>{
              for (final file in tray.files) composerTrayFileKey(file),
            });
      if ((namedContext?.isNotEmpty ??
              request.context.isNotEmpty || request.knowledge.isNotEmpty) &&
          !chatSendTakesContext(chatSendRouteFactsFor(scope, chat: target()))) {
        throw _contextNotOffered;
      }
      // Where this message's files go is the core's: files held on this
      // computer go only where it keeps them. Beside them the core takes
      // what it takes for this model on the phone: a picture inline, or an
      // Open WebUI upload it reads as a picture.
      final route = attachmentRouteForChat(scope, chat: target());
      if (directHeld.isNotEmpty &&
          route.destination != AttachmentDestination.device) {
        throw _directFilesElsewhere;
      }
      final serverFiles = request.fileIds
          .where(
            (id) =>
                !DirectFilesService.holds(id) && !id.startsWith('data:image/'),
          )
          .toList();
      // Asked of the server only when there is one to ask about: a send with
      // none takes no wait here.
      final readsServerFiles =
          route.destination == AttachmentDestination.device &&
          serverFiles.isNotEmpty;
      if (readsServerFiles) {
        await _refuseServerDocuments(scope, serverFiles);
        account.require('the server files were read');
      }
      final DirectTurnFiles? directFiles;
      if (directHeld.isEmpty) {
        directFiles = null;
      } else {
        final store = _directFiles;
        if (store == null) {
          throw const RpcError(
            code: ConduitErrorCodes.notFound,
            debugMessage: 'a file held on this computer is no longer here',
          );
        }
        directFiles = await store.forTurn(
          request.fileIds,
          model: model,
          chatId: request.chatId,
        );
        account.require('the held files were read');
      }
      // Puts back what this send stored for a new chat, when it is refused
      // before anything is written: the next new chat must not take it.
      void Function()? undoNewChat;
      if (request.chatId == null) {
        // A new chat: made in its folder ("New Chat in Folder"), so the
        // folder's prompt and knowledge apply from the first answer, and
        // with the settings its window kept for it (`chatSettings.*`).
        // Checked again here, as they are stored: the rights were the
        // asking account's, and the waits since could have let another in.
        account.require('the chat settings were stored');
        if (appAsked != null) _requireAppDraft(appAsked);
        final folderBefore = scope.read(pendingFolderIdProvider);
        final paramsBefore = scope.read(pendingOpenWebUiChatSettingsProvider);
        final folderId = request.folderId;
        if (folderId != null && folderId.isNotEmpty) {
          // A copy of its own, so the undo below can tell this send's folder
          // from the same folder chosen again for a newer draft.
          scope
              .read(pendingFolderIdProvider.notifier)
              .set(String.fromCharCodes(folderId.codeUnits));
          _followAccountTerminal(scope);
        }
        final params = request.chatParams;
        if (params != null && params.isNotEmpty) {
          scope
              .read(pendingOpenWebUiChatSettingsProvider.notifier)
              .replace(params);
        }
        final folderSet = scope.read(pendingFolderIdProvider);
        final paramsSet = scope.read(pendingOpenWebUiChatSettingsProvider);
        undoNewChat = () {
          if (!account.isCurrent) return;
          if (identical(scope.read(pendingFolderIdProvider), folderSet)) {
            scope.read(pendingFolderIdProvider.notifier).set(folderBefore);
          }
          if (identical(
            scope.read(pendingOpenWebUiChatSettingsProvider),
            paramsSet,
          )) {
            scope
                .read(pendingOpenWebUiChatSettingsProvider.notifier)
                .replace(paramsBefore);
          }
        };
      }
      // Knowledge bases chosen with `#`: the composer's context attachments,
      // which the core sends as Open WebUI's own client does.
      final knowledge = <ChatContextAttachment>[
        for (final base in request.knowledge)
          ChatContextAttachment.knowledgeBase(
            id: base.id,
            name: base.name,
            description: base.description,
          ),
        // Web pages, transcripts, notes and knowledge files.
        for (final context in request.context) contextFromDto(context),
      ];
      if (request.compareModels.isNotEmpty) {
        return await _compare(
          session,
          request,
          text,
          knowledge,
          account,
          tray: tray,
          namedContext: namedContext,
          onRefused: undoNewChat,
        );
      }
      // Held files go as the phone's own: read on this computer, sent to
      // the gateway with the message.
      final HermesTurnFiles? heldFiles;
      if (held.isEmpty) {
        heldFiles = null;
      } else {
        final hermesFiles = _hermesFiles;
        if (hermesFiles == null) {
          throw const RpcError(
            code: ConduitErrorCodes.notFound,
            debugMessage: 'a file held for Hermes is no longer here',
          );
        }
        heldFiles = await hermesFiles.forTurn(request.fileIds);
        account.require('the held files were read');
      }
      final fileIds =
          heldFiles?.attachmentIds ??
          directFiles?.attachmentIds ??
          request.fileIds;
      // The tools belong to the chat: the app's open chat sends with the
      // ones its composer has chosen, as the app's own send does.
      final tools = session.root
          ? scope.read(selectedToolIdsProvider)
          : request.toolIds;
      // No wait without a yes: the app could open another chat in it.
      final agreed = earlier == null ? null : await _yesTo(earlier, session);
      account.require('the settings on their way were saved');
      final accepted = await _run(
        session,
        account: account,
        refuseIfBusy: true,
        modelId: model.id,
        userMessageId: null,
        start: (onPlaceholder) {
          final taken = tray;
          if (taken == null) {
            return durableSend(
              scope,
              text,
              fileIds.isEmpty ? null : fileIds,
              toolIds: tools.isEmpty ? null : tools,
              // A follow-up names none, so takes none from the tray.
              contextAttachments: knowledge,
              attachmentStates: heldFiles?.states ?? directFiles?.states,
              // Files held here, or read from the server, go to the model
              // they were judged for, or nowhere: a model chosen meanwhile by
              // another call refuses the send.
              filesModelId: directFiles != null || readsServerFiles
                  ? model.id
                  : null,
              // The core refuses the turn on any other Hermes connection.
              filesHermesConnection: heldFiles?.hermesConnection,
              onAssistantPlaceholderCreated: onPlaceholder,
              pendingFolderIdOverride: _folderOf(request),
              askedBy: appAsked,
              agreed: agreed,
            );
          }
          trayHandedOver = true;
          return _sendShownTray(
            scope,
            text,
            taken,
            namedContext: namedContext!,
            toolIds: tools,
            onPlaceholder: onPlaceholder,
            onRefused: undoNewChat,
            folderId: _folderOf(request),
            askedBy: appAsked,
            agreed: agreed,
          );
        },
      );
      // The message has them now: a failed send keeps them to send again.
      unawaited(_hermesFiles?.release(held));
      unawaited(_directFiles?.release(directHeld));
      return accepted;
    } finally {
      // Refused before its send began: the tray's files stay as they are.
      if (!trayHandedOver && tray != null) unawaited(tray.release());
      claim?.end();
      _release(session);
    }
  }

  static const _directFilesElsewhere = RpcError(
    code: ConduitErrorCodes.invalidParams,
    args: <String, String>{'reason': 'notDevice'},
    debugMessage: 'files held on this computer go only to a model they stay on',
  );

  static const _alreadyGenerating = RpcError(
    code: ConduitErrorCodes.conflict,
    args: <String, String>{'reason': 'generating'},
    debugMessage: 'that chat is already generating',
  );

  static const _contextNotOffered = RpcError(
    code: ConduitErrorCodes.unsupported,
    args: <String, String>{'reason': 'contextNotOffered'},
    debugMessage: 'this chat\'s model takes no context attachments',
  );

  /// A new Open WebUI chat's settings ([SendTurn.chatParams]) are saved as
  /// it is made: held to the rule `chatSettings.save` keeps, the system
  /// prompt by the account's prompt right and the rest by its parameters
  /// right. A Direct or Hermes chat keeps no Open WebUI settings.
  ///
  /// The rights are [account]'s: another account in charge once they are
  /// read gets nothing stored or sent.
  Future<void> _requireChatParamsAccess(
    Model model,
    SendTurn request,
    AccountScope account,
  ) async {
    final params = request.chatParams;
    if (params == null || params.isEmpty) return;
    // Only a chat this device runs keeps no Open WebUI settings: Hermes, or
    // a Direct connection of its own. A server's own connection is still
    // the server's chat, held to its rights.
    if (isHermesModel(model) ||
        _container.read(directModelRegistryProvider).resolve(model)?.source ==
            DirectModelSource.device) {
      return;
    }
    OpenWebUiChatSettingsAccess access;
    try {
      access = await readSettled(
        _container,
        openWebUiChatSettingsAccessProvider.future,
      );
    } on Object {
      access = OpenWebUiChatSettingsAccess.denied;
    }
    account.require('its chat rights were read');
    for (final key in params.keys) {
      final allowed = key == kChatParamSystem
          ? access.canEditSystemPrompt
          : access.canEditParameters;
      if (!allowed) {
        throw RpcError(
          code: ConduitErrorCodes.unauthorized,
          args: const <String, String>{'reason': 'permissionDenied'},
          debugMessage: 'this account may not set "$key" on a chat',
        );
      }
    }
  }

  /// Compare Models: one message to two models, as one durable Open WebUI
  /// turn (the core's [durableCompareSend]); the server answers each under
  /// its own message id.
  ///
  /// The windows follow the first model's answer as the turn, and the
  /// others as its companions (`turn.started` names them): each streams
  /// under its own id and ends with its own `turn.completed` or
  /// `turn.failed`, the first one too; the turn ends (`turn.finished`) once
  /// every answer has.
  ///
  /// With the app composer's [tray] (`SendTurn.shownTray`), every answer
  /// gets its files and the context shown beside them ([namedContext]), as
  /// the app's own comparison takes them; they leave the tray once the turn
  /// is stored. [onRefused] runs when the comparison is refused before it
  /// is stored: before the core's send began, or by that send itself before
  /// it reports the turn stored. Never once it has, whatever fails after
  /// (the app leaving the chat while the turn's first drain runs, the tray's
  /// retirement throwing).
  Future<SendTurnAccepted> _compare(
    _ChatSession session,
    SendTurn request,
    String text,
    List<ChatContextAttachment> context,
    AccountScope account, {
    ComposerTraySend? tray,
    Set<String>? namedContext,
    void Function()? onRefused,
  }) async {
    // The core's send began: from then on its own outcome says whether the
    // turn was stored.
    var began = false;
    try {
      return await _compareBeginning(
        session,
        request,
        text,
        context,
        account,
        tray: tray,
        namedContext: namedContext,
        began: () => began = true,
        onRefused: onRefused,
      );
    } on Object {
      if (!began) onRefused?.call();
      rethrow;
    }
  }

  Future<SendTurnAccepted> _compareBeginning(
    _ChatSession session,
    SendTurn request,
    String text,
    List<ChatContextAttachment> context,
    AccountScope account, {
    required ComposerTraySend? tray,
    required Set<String>? namedContext,
    required void Function() began,
    required void Function()? onRefused,
  }) async {
    final scope = session.scope.container;
    // The core's own rule, refused as the core refuses it.
    if (!scope.read(comparisonRuntimeAvailableProvider)) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{
          'reason': ComparisonAdmissionFailure.unavailable.name,
        },
        debugMessage: 'comparing models needs a stored Open WebUI chat',
      );
    }
    final models = <Model>[
      for (final id in request.compareModels) await _resolveModel(id),
    ];
    // The tools belong to the chat: the app's open chat compares with the
    // ones its composer has chosen, as the app's own comparison does.
    final tools = session.root
        ? scope.read(selectedToolIdsProvider)
        : request.toolIds;
    var first = true;
    return _run(
      session,
      account: account,
      refuseIfBusy: true,
      modelId: models.first.id,
      userMessageId: null,
      compare: true,
      start: (onPlaceholder) {
        if (tray == null) {
          // The core reads the knowledge and context from the scope's
          // tray, which choosing the model emptied: both answers get them,
          // as a normal send does.
          final shown = scope.read(contextAttachmentsProvider.notifier)
            ..clear();
          for (final attachment in context) {
            shown.add(attachment);
          }
        } else if (!const SetEquality<String>().equals(
          _shownContextKeys(scope).toSet(),
          namedContext,
        )) {
          // The core reads the app's context as it starts, with no wait
          // before: it must be what the page showed.
          throw const RpcError(
            code: ConduitErrorCodes.conflict,
            args: <String, String>{'reason': 'trayChanged'},
            debugMessage: 'the context changed before the send took it',
          );
        }
        final fileIds = tray == null
            ? request.fileIds
            : <String>[for (final file in tray.files) file.fileId!];
        // The context the core takes, as it takes it: read here, with no
        // wait before.
        final taken = scope.read(contextAttachmentsProvider);
        final retire = tray == null
            ? null
            : _shownTrayRetirer(scope, tray, () => taken);
        began();
        // Set first as the core reports the turn stored: nothing after it,
        // the retirement below included, may roll the new chat back.
        var stored = false;
        return durableCompareSend(
          scope,
          text,
          fileIds.isEmpty ? null : fileIds,
          models: models,
          toolIds: tools.isEmpty ? null : tools,
          attachmentStates: tray?.files,
          // Stored with the turn: they leave the tray then, or once the send
          // returns when the app showed another chat by then.
          onCommitted: () {
            stored = true;
            retire?.call();
          },
          onAssistantPlaceholderCreated: (handle) {
            // The first slot is the turn the windows follow.
            if (first) onPlaceholder(handle);
            first = false;
          },
        ).then(
          (_) => retire?.call(),
          onError: (Object error, StackTrace stackTrace) {
            // The core fails a comparison before it stores it, or later
            // only through the callback above.
            if (!stored) onRefused?.call();
            Error.throwWithStackTrace(switch (error) {
              HermesFilesRefusedException() => OpenChatSend._hermesFilesRefused(
                error,
              ),
              ComparisonAdmissionException() => OpenChatSend.comparisonRefused(
                error,
              ),
              _ => error,
            }, stackTrace);
          },
        );
      },
    );
  }

  /// Runs a turn again, replacing one assistant answer.
  ///
  /// A branch, not an overwrite: the new answer is another child of the same
  /// question, so the previous one stays reachable as a version.
  ///
  /// [selectedNow] names the model the chat shows now (its window's pick),
  /// for a request that names none and an answer that is not a comparison
  /// column's; without it, the account's selection.
  Future<SendTurnAccepted> regenerate(
    RegenerateTurn request, {
    Future<String?> Function()? selectedNow,
  }) async {
    final account = AccountScope.capture(_container);
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    _refuseTemporary(request.chatId);
    final session = await _sessionFor(request.chatId, account: account);
    _Claim? claim;
    try {
      claim = await _requireIdle(session);
      final target = resolveAssistantRegenerationTarget(
        session.scope.messages,
        request.messageId,
      );
      if (target == null) {
        final known = session.scope.messages.any(
          (message) => message.id == request.messageId,
        );
        throw RpcError(
          code: known
              ? ConduitErrorCodes.invalidParams
              : ConduitErrorCodes.notFound,
          debugMessage: known
              ? 'only an answer to a question can be regenerated'
              : 'no such message in that conversation',
        );
      }
      // The model selected now, as the core regenerates on mobile, except
      // that a comparison's answer keeps its column's own model there: so
      // the readiness check, the selection and `turn.started` name the model
      // that answers.
      final pick = _actOn(session).read(chatModelPickProvider);
      final column = request.model != null
          ? null
          : comparisonColumnModelId(
              question: target.userMessage,
              answer: target.assistantMessage,
              picked: pick?.chatId == session.chatId ? pick : null,
            );
      // The app's open chat runs on the app composer's selection, which
      // the core's regeneration reads: checked against that, not a model a
      // window would have chosen for the chat.
      final model = await _resolveModel(
        request.model ??
            column ??
            (session.root ? null : await selectedNow?.call()),
        asked: session.root ? ask(session.chatId) : null,
      );
      if (!modelCanRegenerateIn(
        _actOn(session).read(activeConversationProvider),
        model,
      )) {
        throw backendRefusal(
          ChatBackendNotReady.modelCannotAnswer,
          model: model.id,
        );
      }
      await _requireBackendFor(model, session.chatId);
      _choose(
        _actOn(session),
        model,
        webSearch: request.webSearch,
        imageGeneration: request.imageGeneration,
        codeInterpreter: request.codeInterpreter,
        toolIds: request.toolIds,
        keepContext: session.root,
        appChat: session.root,
        named: request.model != null || column != null,
      );
      if (request.withoutReasoningEffort) {
        // "Automatic" clears the local pick and, for a model that was sent
        // it, the chat's saved override; the retry goes only once both are
        // confirmed, or it would resend the rejected value.
        final cleared = await clearReasoningEffortForRetry(
          _actOn(session),
          model,
        );
        if (!cleared) {
          throw const RpcError(
            code: ConduitErrorCodes.serverError,
            args: <String, String>{'reason': 'effortNotCleared'},
            debugMessage: 'the reasoning effort could not be cleared',
          );
        }
      }
      return await _run(
        session,
        account: account,
        refuseIfBusy: true,
        modelId: model.id,
        userMessageId: target.userMessage.id,
        start: (_) => regenerateHistoricalMessageById(
          session.scope.container,
          request.messageId,
          onAssistantPlaceholderCreated: session.pending?.follow,
        ),
      );
    } finally {
      claim?.end();
      _release(session);
    }
  }

  /// Continue Response: the model keeps writing [ContinueTurn.messageId],
  /// the chat's last answer, in that same message (Open WebUI's).
  ///
  /// Offered as the chat's abilities say ([ChatAbilities.continueResponse]),
  /// and refused otherwise. The turn runs under the answer's own id: the
  /// windows see it stream again where it is, and a Stop ends it there.
  Future<SendTurnAccepted> continueAnswer(ContinueTurn request) async {
    final account = AccountScope.capture(_container);
    // A Stop from here on is kept: one that comes before the turn has
    // started (its chat opening, the idle wait, the model lookup) still
    // keeps the request from going out.
    // One continuation prepares per chat, so a Stop always has the one to
    // mark: another asked meanwhile would be refused at the idle wait once
    // the first starts, and is refused now.
    if (_continueAsks.containsKey(request.chatId)) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        args: <String, String>{'reason': 'generating'},
        debugMessage: 'that chat is already generating',
      );
    }
    final ask = _ContinueAsk(request.messageId);
    _continueAsks[request.chatId] = ask;
    void requireGoing() {
      if (ask.stopped) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          args: <String, String>{'reason': 'stopped'},
          debugMessage: 'the continuation was stopped before it went out',
        );
      }
    }

    try {
      if (_moved(request.chatId) case final moved?) {
        request = request.copyWith(chatId: await moved);
        if (_continueAsks.containsKey(request.chatId) &&
            !identical(_continueAsks[request.chatId], ask)) {
          throw const RpcError(
            code: ConduitErrorCodes.conflict,
            args: <String, String>{'reason': 'generating'},
            debugMessage: 'that chat is already generating',
          );
        }
        _continueAsks[request.chatId] = ask;
      }
      _refuseTemporary(request.chatId);
      final session = await _sessionFor(request.chatId, account: account);
      _Claim? claim;
      try {
        requireGoing();
        claim = await _requireIdle(session);
        requireGoing();
        final answer = continuableAnswer(
          session.scope.messages,
          request.messageId,
        );
        if (answer == null) {
          final known = session.scope.messages.any(
            (message) => message.id == request.messageId,
          );
          throw RpcError(
            code: known
                ? ConduitErrorCodes.invalidParams
                : ConduitErrorCodes.notFound,
            debugMessage: known
                ? 'only the last finished answer can be continued'
                : 'no such message in that conversation',
          );
        }
        final conversation = session.scope.conversation;
        final offered = conversation == null
            ? null
            : await chatActionAvailability(_actOn(session), conversation);
        requireGoing();
        if (offered == null || !offered.continueResponse) {
          throw const RpcError(
            code: ConduitErrorCodes.unsupported,
            debugMessage: 'this chat does not continue an answer',
          );
        }
        final model = await _resolveModel(continuedAnswerModelId(answer));
        requireGoing();
        await _requireBackendFor(model, session.chatId);
        requireGoing();
        return await _run(
          session,
          account: account,
          refuseIfBusy: true,
          modelId: model.id,
          userMessageId: null,
          assistantMessageId: request.messageId,
          continues: true,
          start: (_) {
            final pending = session.pending;
            return continueOpenWebUiAnswer(
              session.scope.container,
              request.messageId,
              stopped: () => ask.stopped || (pending?.dropped ?? false),
              onAssistantPlaceholderCreated: pending?.follow,
            );
          },
        );
      } finally {
        claim?.end();
        _release(session);
      }
    } finally {
      _continueAsks.removeWhere((_, value) => identical(value, ask));
    }
  }

  /// Replaces one of the user's messages and answers the new text.
  ///
  /// The new question is a sibling of the old one, so the old question keeps
  /// its answer and everything after it. [selectedNow] is as [regenerate]'s.
  Future<SendTurnAccepted> edit(
    EditTurn request, {
    Future<String?> Function()? selectedNow,
  }) async {
    final account = AccountScope.capture(_container);
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    _refuseTemporary(request.chatId);
    final text = request.text.trim();
    if (text.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'turns.edit needs a non-empty text',
      );
    }
    final session = await _sessionFor(request.chatId, account: account);
    _Claim? claim;
    try {
      claim = await _requireIdle(session);
      final messages = session.scope.messages;
      final index = messages.indexWhere((m) => m.id == request.messageId);
      if (index < 0) {
        throw const RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'no such message in that conversation',
        );
      }
      if (messages[index].role != 'user') {
        throw const RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'only a user message can be edited',
        );
      }
      if (messages[index].content.trim() == text) {
        throw const RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'the edited text is the same as the original',
        );
      }
      final model = await _resolveModel(
        request.model ?? (session.root ? null : await selectedNow?.call()),
        asked: session.root ? ask(session.chatId) : null,
      );
      await _requireBackendFor(model, session.chatId);
      if (session.root) _refuseWhileAppComposerHolds(_actOn(session));
      _choose(
        _actOn(session),
        model,
        webSearch: request.webSearch,
        imageGeneration: request.imageGeneration,
        codeInterpreter: request.codeInterpreter,
        toolIds: request.toolIds,
        appChat: session.root,
        named: request.model != null,
      );
      return await _run(
        session,
        account: account,
        refuseIfBusy: true,
        modelId: model.id,
        userMessageId: null,
        // A Hermes session keeps the chat, and the core reports its edit
        // only once the answer has ended: that one starts as it shows.
        startsOnceTaken: hermesSessionOf(request.chatId) == null,
        start: (_) async {
          final pending = session.pending;
          final bool sent;
          try {
            sent = await resendEditedUserMessage(
              session.scope.container,
              messageId: request.messageId,
              newText: text,
              isStillCurrent: () => !session.scope.isDisposed,
              isCancelled: () => pending?.dropped ?? false,
              onAssistantPlaceholderCreated: pending?.follow,
              onTaken: () {
                pending?.taken = true;
                _project(session);
              },
            );
          } on ChatViewClosedException {
            // Its chat closed while the backend got ready (an account change
            // closes it): nothing was sent, for an account no longer in
            // charge.
            throw const RpcError(
              code: ConduitErrorCodes.sessionExpired,
              args: <String, String>{'reason': 'account'},
              debugMessage: 'the chat closed before the edit was sent',
            );
          } on ChatEditCancelledException {
            throw const RpcError(
              code: ConduitErrorCodes.conflict,
              args: <String, String>{'reason': 'stopped'},
              debugMessage: 'the edit was stopped before it was sent',
            );
          }
          if (!sent) {
            throw const RpcError(
              code: ConduitErrorCodes.notFound,
              debugMessage: 'that message is no longer in the conversation',
            );
          }
        },
      );
    } finally {
      claim?.end();
      _release(session);
    }
  }

  // ---------------------------------------------------------------------------
  // messages.delete, turns.merge, chats.saveTemporary
  // ---------------------------------------------------------------------------

  /// Deletes [DeleteMessages.messageIds] (each with the answers to it) from
  /// the chat, as a phone's Delete does (the core's
  /// [deleteChatMessageGroup], in the chat's scope); or, for a dry run,
  /// counts what would go. Answers with how many messages that is. Refused
  /// while the chat is answering.
  /// Branch from Here on reply [request.messageId] of Hermes chat
  /// [request.chatId]: a new session with the chat up to the end of that
  /// reply's turn (the phone's `branchHermesChatFromMessage`), told to the
  /// windows and answered with, to open.
  Future<HermesSessionDto> branchHermes(HermesBranch request) async {
    final account = AccountScope.capture(_container);
    final hermes = _hermes;
    final sessionId = hermesSessionOf(request.chatId);
    if (hermes == null || sessionId == null) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'chatId': request.chatId},
        debugMessage: 'not a Hermes chat',
      );
    }
    final session = await _sessionFor(request.chatId, account: account);
    _Claim? claim;
    try {
      _refuseReadOnlyHermes(hermes, sessionId);
      // Never from a reply still being written.
      claim = await _requireIdle(session);
      account.require('the branch was made');
      final scope = _actOn(session);
      final messages = session.scope.messages;
      final index = messages.indexWhere((m) => m.id == request.messageId);
      if (index < 0) {
        throw const RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'no such reply in that chat',
        );
      }
      final title = session.scope.conversation?.title ?? '';
      final branch = await scope
          .read(hermesSessionsProvider.notifier)
          .branchFromMessage(
            sessionId: sessionId,
            title: title,
            messages: messages,
            index: index,
          );
      if (branch == null) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          retryable: true,
          debugMessage: 'a branch is already being made, or Hermes changed',
        );
      }
      return await hermes.adopt(branch.session, transcript: branch.transcript);
    } on StateError catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.conflict,
        retryable: true,
        debugMessage: error.message,
      );
    } finally {
      claim?.end();
      _release(session);
    }
  }

  /// Undo Last Turn of Hermes chat [request.id] (a Desktop Gateway's): its
  /// last question and everything after go, in the gateway's transcript
  /// and in the chat. `ok` is false when there was nothing to undo.
  /// Another Hermes app's session (read-only here): its history is not
  /// this app's to branch or undo, whoever asks. Read after the session's
  /// scope opened, which is when its owner is known. Nor is a session of
  /// another connection.
  static void _refuseReadOnlyHermes(HermesService hermes, String sessionId) {
    hermes.connection.requireSession(sessionId);
    if (hermes.chatState(sessionId).readOnly) {
      throw RpcError(
        code: ConduitErrorCodes.unsupported,
        args: <String, String>{'sessionId': sessionId},
        debugMessage: 'that Hermes session is read-only',
      );
    }
  }

  Future<OkResult> undoHermes(ChatRef request) async {
    final account = AccountScope.capture(_container);
    final sessionId = hermesSessionOf(request.id);
    if (_hermes == null || sessionId == null) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'chatId': request.id},
        debugMessage: 'not a Hermes chat',
      );
    }
    final session = await _sessionFor(request.id, account: account);
    var reserved = false;
    _Claim? claim;
    try {
      _refuseReadOnlyHermes(_hermes, sessionId);
      // As for a restore: another request holding the chat (an edit, a
      // regenerate, a send or queued batch still on its way to its turn)
      // would write into a transcript the undo then cuts, or its reload
      // replaces.
      if (isRunning(request.id) ||
          _busy(session) ||
          session.claims > 0 ||
          session.admitting != null ||
          session.merge != null ||
          session.saving ||
          session.deleting) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          debugMessage: 'that chat is answering or changing',
        );
      }
      // Reserved, as a restore is, until the chat shows what the undo left:
      // a request admitted while the undo is out, or while the chat is read
      // again after one cut off, would have its turn replaced by that read.
      session.deleting = reserved = true;
      claim = await _requireIdle(session, deleting: true);
      account.require('the last turn was undone');
      final began = _hermes.connection.gateway;
      final bool undone;
      try {
        undone = await undoLastHermesTurn(_actOn(session));
      } on Object catch (error) {
        if (_hermesOutcomeUnknown(error)) {
          final refreshed = await _hermesHistoryMayHaveChanged(
            session,
            chatId: request.id,
            sessionId: sessionId,
            began: began,
          );
          throw _hermesOutcomeUnknownError(error, refreshed: refreshed);
        }
        rethrow;
      }
      if (undone) {
        // The undone answer must not come back as the turn a window that
        // subscribes is caught up on.
        session.ended = null;
        _hermes.forget(sessionId, latest: session.scope.messages);
        _hermes.announceSessions();
        _announce(request.id);
      }
      return OkResult(ok: undone);
    } on StateError catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.conflict,
        retryable: true,
        debugMessage: error.message,
      );
    } finally {
      claim?.end();
      if (reserved) session.deleting = false;
      _release(session);
    }
  }

  /// Whether [error] leaves it unknown if the gateway made the change it
  /// was asked for: the request went out and no answer came back (it timed
  /// out, or the connection dropped or changed meanwhile). A refusal Hermes
  /// sent, or a failure before the request went, changed nothing.
  static bool _hermesOutcomeUnknown(Object error) =>
      error is HermesDesktopRpcException && error.deliveryAmbiguous;

  /// What the window is told of [error], an outcome not known
  /// ([_hermesOutcomeUnknown]): marked so (`reason: outcomeUnknown`), so it
  /// says the change may have been made rather than that it failed.
  /// [refreshed]: whether the chat was then read again from the gateway,
  /// so the window says what it shows now.
  static RpcError _hermesOutcomeUnknownError(
    Object error, {
    required bool refreshed,
  }) => RpcError(
    code: ConduitErrorCodes.connectionFailed,
    args: <String, String>{
      'reason': 'outcomeUnknown',
      'refreshed': '$refreshed',
    },
    debugMessage: error is HermesDesktopRpcException ? error.message : '$error',
  );

  /// A change to the history of Hermes chat [chatId] (session [sessionId]),
  /// asked of connection [began], that the gateway may have made: what the
  /// chat holds is no longer current. The scope is stale, as after a
  /// restore whose reload failed: its next read from [began] installs the
  /// gateway's transcript, and a turn reads it first. Of that connection
  /// still, what was read of the session is forgotten and the chat is read
  /// again from it (the chat still held, so nothing is admitted meanwhile):
  /// whether that read succeeded, so the window can say so. Either way the
  /// windows are told; another connection's is left alone.
  Future<bool> _hermesHistoryMayHaveChanged(
    _ChatSession session, {
    required String chatId,
    required String sessionId,
    required String began,
  }) async {
    final hermes = _hermes;
    if (hermes == null) return false;
    final current = hermes.connection.gateway == began;
    if (current) {
      session.ended = null;
      hermes.forget(
        sessionId,
        latest: session.scope.isDisposed ? null : session.scope.messages,
      );
      List<ChatMessage>? read;
      try {
        read = await hermes.gatewayTranscript(sessionId, reload: true);
      } on Object catch (error) {
        DebugLogger.warning(
          'outcome-unknown-reload-failed',
          scope: 'hermes/history',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
      if (read != null &&
          hermes.connection.gateway == began &&
          !session.scope.isDisposed) {
        session.scope.container
            .read(chatMessagesProvider.notifier)
            .setMessages(read);
        session.staleHermes = null;
        hermes.announceSessions();
        _announce(chatId);
        return true;
      }
    }
    if (!session.scope.isDisposed) {
      session.scope.container
          .read(chatMessagesProvider.notifier)
          .setMessages(const <ChatMessage>[]);
      session.staleHermes = (
        sessionId: sessionId,
        connection: began,
        revision: ++_staleRevision,
      );
    }
    if (current) {
      hermes.announceSessions();
      _announce(chatId);
    }
    return false;
  }

  /// Restores a checkpoint of Hermes chat [request.chatId] on the gateway's
  /// machine (`HermesService.restoreCheckpoint`), with the chat idle: Hermes
  /// refuses a whole restore mid-turn, and one that also took the last turn
  /// off the chat would race the answer. When it did take turns off, the
  /// chat shows the gateway's transcript from then on, also while a window
  /// holds its scope.
  Future<HermesCheckpointRestored> restoreHermesCheckpoint(
    HermesCheckpointRef request,
  ) async {
    final account = AccountScope.capture(_container);
    final hermes = _hermes;
    final sessionId = hermesSessionOf(request.chatId);
    if (hermes == null || sessionId == null) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'chatId': request.chatId},
        debugMessage: 'not a Hermes chat',
      );
    }
    hermes.connection.require(request.connection);
    final session = await _sessionFor(request.chatId, account: account);
    var reserved = false;
    _Claim? claim;
    try {
      // Another request holding the chat (an edit, a regenerate, a send
      // or queued batch still on its way to its turn) would write a
      // transcript the restore's reload then replaces: the restore is
      // refused instead.
      if (isRunning(request.chatId) ||
          _busy(session) ||
          session.claims > 0 ||
          session.admitting != null ||
          session.merge != null ||
          session.saving ||
          session.deleting) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          debugMessage: 'that chat is answering or changing',
        );
      }
      // Reserved, as a delete is, in the same moment, until the chat shows
      // the restored transcript: a send meanwhile is refused (and the
      // core's own sends wait), so the reload never replaces a turn started
      // after it.
      session.deleting = reserved = true;
      // Its own reload replaces a stale copy: not read again first.
      claim = await _requireIdle(session, deleting: true, refreshStale: false);
      account.require('the checkpoint was restored');
      // The connection the restore went to: the chat is read again only
      // from it.
      final began = hermes.connection.gateway;
      final HermesCheckpointRestored result;
      try {
        result = await hermes.restoreCheckpoint(request);
      } on Object catch (error) {
        if (_hermesOutcomeUnknown(error)) {
          final refreshed = await _hermesHistoryMayHaveChanged(
            session,
            chatId: request.chatId,
            sessionId: sessionId,
            began: began,
          );
          throw _hermesOutcomeUnknownError(error, refreshed: refreshed);
        }
        rethrow;
      }
      final history = hermesRestoredHistory(
        success: result.success,
        removed: result.historyRemoved,
        sameGateway: hermes.connection.gateway == began,
      );
      if (history == HermesRestoredHistory.stale) {
        // Another connection since: nothing of its is forgotten or
        // announced. This scope's copy is its own connection's, and stale.
        if (!session.scope.isDisposed) {
          session.scope.container
              .read(chatMessagesProvider.notifier)
              .setMessages(const <ChatMessage>[]);
          session.staleHermes = (
            sessionId: sessionId,
            connection: began,
            revision: ++_staleRevision,
          );
        }
        return result.copyWith(refreshed: false);
      }
      if (history == HermesRestoredHistory.reload) {
        // The answer that ended here last is gone on the gateway: never
        // replayed to a window that opens the chat now.
        session.ended = null;
        // Its scope may have closed while the restore was out: the restore
        // stands all the same.
        hermes.forget(
          sessionId,
          latest: session.scope.isDisposed ? null : session.scope.messages,
        );
        var refreshed = false;
        if (hermes.connection.gateway == began) {
          try {
            final read = await hermes.gatewayTranscript(
              sessionId,
              reload: true,
            );
            if (read != null &&
                hermes.connection.gateway == began &&
                !session.scope.isDisposed) {
              session.scope.container
                  .read(chatMessagesProvider.notifier)
                  .setMessages(read);
              // Current again: a read that began before this restore is
              // never installed (only a stale scope adopts a read).
              session.staleHermes = null;
              refreshed = true;
            }
          } on Object catch (error) {
            DebugLogger.warning(
              'restore-reload-failed',
              scope: 'hermes/rollback',
              data: {'errorType': error.runtimeType.toString()},
            );
          }
        }
        // The restore stands; only the reading failed. The copy held here
        // shows turns the gateway took off, so it is not current: the
        // chat's next read from this connection installs the gateway's, and
        // a turn on it reads it first.
        if (!refreshed && !session.scope.isDisposed) {
          session.scope.container
              .read(chatMessagesProvider.notifier)
              .setMessages(const <ChatMessage>[]);
          session.staleHermes = (
            sessionId: sessionId,
            connection: began,
            revision: ++_staleRevision,
          );
        }
        hermes.announceSessions();
        _announce(request.chatId);
        return result.copyWith(refreshed: refreshed);
      }
      return result;
    } finally {
      claim?.end();
      if (reserved) session.deleting = false;
      _release(session);
    }
  }

  Future<int> deleteMessages(DeleteMessages request) async {
    final account = AccountScope.capture(_container);
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    final session = await _sessionFor(request.chatId, account: account);
    // Read where it is used: the delete may move a chat made here to its
    // server id (its own drain), and the waits below may see it moved.
    String chatId() => session.chatId ?? request.chatId;
    var reserved = false;
    _Claim? claim;
    try {
      if (isRunning(chatId()) || session.merge != null || session.deleting) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          debugMessage: 'that chat is still answering',
        );
      }
      // Reserved before the first await: the core writes the shorter
      // transcript before the delete is made, and puts the old one back if
      // it fails, so a turn or merge started meanwhile would be lost.
      session.deleting = reserved = true;
      claim = await _requireIdle(session, deleting: true);
      // Counted or deleted for the account that asked, or not at all.
      account.require('the messages were deleted');
      final scope = _actOn(session);
      final count = chatMessageIdsRemovedByDelete(
        session.scope.messages,
        request.messageIds,
      ).length;
      if (count == 0) {
        throw const RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'no such message in that conversation',
        );
      }
      if (request.dryRun) return count;
      final outcome = await deleteChatMessageGroup(
        scope,
        request.messageIds,
        isStillCurrent: () => !session.scope.isDisposed,
      );
      switch (outcome) {
        case ChatMessageDeleteOutcome.nothingToDelete:
          throw const RpcError(
            code: ConduitErrorCodes.notFound,
            debugMessage: 'no such message in that conversation',
          );
        case ChatMessageDeleteOutcome.persistFailed:
          // The server may have taken the deletes before the one it refused:
          // the windows read back what it still has.
          if (!session.scope.isDisposed && account.isCurrent) {
            _forgetDeletedEnd(session);
            await _pull(chatId());
            if (account.isCurrent) _announce(chatId());
          }
          throw const RpcError(
            code: ConduitErrorCodes.serverError,
            debugMessage: 'the server kept the message',
          );
        case ChatMessageDeleteOutcome.deleted:
          break;
      }
      // The chat was closed meanwhile (an account change closes it), so
      // nothing of it is left to update.
      if (session.scope.isDisposed) return count;
      _forgetDeletedEnd(session);
      if (temporary.contains(chatId())) {
        temporary.replace(
          chatId(),
          session.scope.messages,
          chat: session.scope.conversation,
        );
        _announce(chatId());
      } else if (account.isCurrent) {
        // Deleted; another account in charge since is told nothing of it. The
        // chat is read again only while its store still has one of them: what
        // is deleted here first shows at once, offline too.
        final store = _container.read(appDatabaseProvider)?.messagesDao;
        for (final id in request.messageIds) {
          final stored = await store?.getMessage(chatId(), id);
          if (!account.isCurrent) return count;
          if (stored == null) continue;
          await _pull(chatId());
          break;
        }
        _container.invalidate(loadConversationProvider(chatId()));
        if (account.isCurrent) _announce(chatId());
      }
      return count;
    } finally {
      if (reserved) session.deleting = false;
      claim?.end();
      _release(session);
    }
  }

  /// The turn that ended here last is replayed to a window that opens the
  /// chat now ([catchUp]); an answer that is gone must not come back. A held
  /// turn's answers are gone already, and it is replayed as held.
  void _forgetDeletedEnd(_ChatSession session) {
    final answer = session.ended?.blocks?.messageId;
    if (answer != null && !session.scope.messages.any((m) => m.id == answer)) {
      session.ended = null;
    }
  }

  /// Merge Responses: [MergeTurn.sourceIds] (by default, the answers a
  /// merge may read) merged into one response and saved on
  /// [MergeTurn.targetId], through the core's merge, in the chat's scope.
  /// The text goes out as `messages.merge`, at most one frame per tick, and
  /// once more as it ends. [MergeTurn.stop] stops the running merge.
  Future<MergeStarted> merge(MergeTurn request) async {
    final account = AccountScope.capture(_container);
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    if (request.stop) {
      final session = _sessionOf(request.chatId);
      final running = session?.merge;
      if (session != null && running != null && !session.scope.isDisposed) {
        await session.scope.container
            .read(comparisonMergeProvider.notifier)
            .cancel();
      }
      return MergeStarted(targetId: running?.targetId ?? request.targetId);
    }
    // An answer named twice would be weighed twice.
    if (request.sourceIds.toSet().length != request.sourceIds.length) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'reason': 'notMergeable'},
        debugMessage: 'an answer is named more than once',
      );
    }
    _refuseTemporary(request.chatId);
    final session = await _sessionFor(request.chatId, account: account);
    var started = false;
    // Reserved before the first await, so a second merge, or a send, edit
    // or regenerate ([_requireIdle]), is refused while this one is admitted.
    _Merge? run;
    _Claim? claim;
    try {
      if (isRunning(session.chatId ?? request.chatId) ||
          session.merge != null) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          args: <String, String>{'reason': 'busy'},
          debugMessage: 'that chat is answering or merging already',
        );
      }
      run = _Merge(
        chatId: request.chatId,
        messageId: request.messageId,
        targetId: request.targetId,
      );
      session.merge = run;
      claim = await _requireIdle(session, admitting: run);
      final displayed = session.scope.messages
          .where((m) => m.id == request.messageId && m.role == 'assistant')
          .lastOrNull;
      if (displayed == null) {
        throw const RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'no such answer in that conversation',
        );
      }
      final group = ChatComparisonGroup.fromMessage(displayed);
      final answers = <String, ChatComparisonAnswer>{
        for (final slot in group.slots)
          for (final answer in slot.answers) answer.messageId: answer,
      };
      final target = answers[request.targetId];
      final sources = request.sourceIds.isEmpty
          ? group.mergeableAnswers(shownId: request.targetId)
          : <ChatComparisonAnswer>[
              for (final id in request.sourceIds) ?answers[id],
            ];
      final parentId = group.parentId;
      if (!group.isComparison ||
          target == null ||
          parentId == null ||
          sources.length < 2 ||
          // Every answer named must be one of this question's.
          (request.sourceIds.isNotEmpty &&
              sources.length != request.sourceIds.length) ||
          !target.isMergeable ||
          sources.any((answer) => !answer.isMergeable)) {
        throw const RpcError(
          code: ConduitErrorCodes.invalidParams,
          args: <String, String>{'reason': 'notMergeable'},
          debugMessage: 'those answers cannot be merged',
        );
      }
      final scope = _actOn(session);
      final model = target.model ?? displayed.model ?? '';
      account.require('the merge started');
      // The account it runs under: its notice, when it ends, is that
      // account's only.
      final switches = _container.read(accountSwitchCountProvider);
      // The hold [_sessionFor] took is the merge's now; [_endMerge] lets it
      // go.
      final admitted = run;
      started = true;
      run.ticker = Timer.periodic(
        _deltaInterval,
        (_) => _emitMerge(session, admitted),
      );
      final merging = scope
          .read(comparisonMergeProvider.notifier)
          .merge(
            targetMessageId: target.messageId,
            displayedMessageId: displayed.id,
            parentMessageId: parentId,
            model: model,
            responses: <String>[
              for (final answer in sources) answer.sourceText,
            ],
          );
      unawaited(
        merging.then<void>(
          (_) => _endMerge(session, admitted, switches: switches),
          onError: (Object error) => _endMerge(
            session,
            admitted,
            switches: switches,
            error: error is ComparisonMergeException
                ? error.reason.name
                : ComparisonMergeFailure.failed.name,
          ),
        ),
      );
      return MergeStarted(targetId: target.messageId);
    } finally {
      claim?.end();
      if (!started) {
        if (run != null && identical(session.merge, run)) session.merge = null;
        _release(session);
      }
    }
  }

  /// The merged text [run] writes, as the scope's transcript has it now.
  String _mergeText(_ChatSession session, _Merge run) {
    if (session.scope.isDisposed) return run.text;
    final message = session.scope.messages
        .where((m) => m.id == run.messageId)
        .lastOrNull;
    if (message == null) return run.text;
    Object? raw;
    if (message.id == run.targetId) {
      raw = message.metadata?[kMessageMergedMetadataKey];
    } else {
      for (final version in message.versions) {
        if (version.id == run.targetId) raw = version.merged;
      }
    }
    return ChatMergedResponse.tryFrom(raw)?.content ?? run.text;
  }

  void _emitMerge(_ChatSession session, _Merge run) {
    final text = _mergeText(session, run);
    if (text == run.text && run.published) return;
    run.text = text;
    run.published = true;
    _events.emit(
      ConduitEventSpecs.messagesMerge,
      MergeProgress(
        chatId: session.chatId ?? run.chatId,
        messageId: run.messageId,
        targetId: run.targetId,
        text: text,
      ),
      scope: session.chatId ?? run.chatId,
    );
  }

  void _endMerge(
    _ChatSession session,
    _Merge run, {
    String? error,
    int? switches,
  }) {
    run.ticker?.cancel();
    run.text = _mergeText(session, run);
    if (identical(session.merge, run)) session.merge = null;
    _events.emit(
      ConduitEventSpecs.messagesMerge,
      MergeProgress(
        chatId: session.chatId ?? run.chatId,
        messageId: run.messageId,
        targetId: run.targetId,
        text: run.text,
        running: false,
        error: error,
      ),
      scope: session.chatId ?? run.chatId,
    );
    _release(session);
    // The merge's stored copy, as a turn's: a turn started before its pull
    // lands would have the transcript it reads replaced.
    final synced = _announceWhenSynced(
      () => session.chatId ?? run.chatId,
      switches: switches,
    );
    session.settling = synced;
    unawaited(
      synced.whenComplete(() {
        if (identical(session.settling, synced)) session.settling = null;
      }),
    );
  }

  /// Save Chat: the temporary chat [chatId] becomes a stored one (the core's
  /// [saveTemporaryChat], in its scope). Windows showing it follow it to its
  /// new id (`route.remap`), which this answers with.
  Future<ChatForked> saveTemporary(String chatId) async {
    final account = AccountScope.capture(_container);
    // The app's own temporary chat is saved as the app saves it, its
    // transcript the app's.
    final appChat = appChatTemporary(chatId);
    if (!temporary.contains(chatId) && !appChat) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'only a temporary chat can be saved',
      );
    }
    if (_container.read(temporaryChatEnforcedProvider)) throw _keptTemporary;
    final session = await _sessionFor(chatId, account: account);
    // One save at a time: a second would make a second server chat.
    if (session.saving) {
      _release(session);
      _refuseSaving();
    }
    session.saving = true;
    var closing = false;
    _Claim? claim;
    // The app's temporary chat is gone once the app opens another, which it
    // may do during any of the save's waits.
    void refuseIfLeft() {
      if (appChat && chatId != _appChatId()) {
        throw const RpcError(
          code: ConduitErrorCodes.sessionExpired,
          args: <String, String>{'reason': 'closed'},
          debugMessage: 'the chat closed before this could be done',
        );
      }
    }

    try {
      claim = await _requireIdle(session, saving: true);
      await Future.wait([...session.changes]);
      // Deleted during those waits, it never goes to the server.
      _refuseDeleted(chatId);
      account.require('the temporary chat was read');
      refuseIfLeft();
      final messages = session.scope.messages;
      if (messages.isEmpty) {
        throw const RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'an empty chat has nothing to save',
        );
      }
      // The model the chat is saved with: its last answer's.
      final answeredWith = messages
          .where((m) => m.role == 'assistant')
          .lastOrNull
          ?.model;
      final model = await _resolveModel(answeredWith);
      // Saved into the account that asked, or not at all.
      account.require('the temporary chat was saved');
      _requireOpenWebUi();
      final scope = _actOn(session);
      // The app's composer keeps its own choices.
      if (!session.root) _choose(scope, model, temporary: true);
      // Asked again as the request goes out.
      Conversation? aside;
      final outcome = await saveTemporaryChat(
        scope,
        isDeleted: () => temporary.isDeleted(chatId),
        onSavedAside: (saved) => aside = saved,
      );
      // The app opened another chat once the server had been asked: this one
      // is saved all the same, and a window that still shows it goes on in it.
      _refuseDeleted(chatId);
      if (aside case final saved?) return _savedAs(chatId, saved.id);
      if (outcome == TemporaryChatSaveOutcome.skipped) {
        _refuseDeleted(chatId);
        refuseIfLeft();
      }
      if (outcome == TemporaryChatSaveOutcome.failed &&
          _container.read(temporaryChatEnforcedProvider)) {
        throw _keptTemporary;
      }
      final saved = session.scope.conversation;
      if (outcome != TemporaryChatSaveOutcome.saved ||
          saved == null ||
          saved.id == chatId) {
        throw RpcError(
          code: ConduitErrorCodes.serverError,
          args: <String, String>{'reason': outcome.name},
          debugMessage: 'the chat could not be saved (${outcome.name})',
        );
      }
      closing = true;
      return _savedAs(chatId, saved.id);
    } finally {
      session.saving = false;
      claim?.end();
      _release(session);
      // Its scope holds the chat under the old id's turn state; the saved
      // chat opens fresh.
      if (closing && !session.scope.isDisposed && session.holds == 0) {
        _close(session);
      }
    }
  }

  /// The temporary chat [chatId] is the stored [savedId] from now on, for what
  /// is kept under its id and for the windows.
  ChatForked _savedAs(String chatId, String savedId) {
    temporary.goesOnAs(chatId, savedId);
    _directFiles?.goesOnAs(chatId, savedId);
    _events.emit(
      ConduitEventSpecs.routeRemap,
      RouteRemap(fromId: chatId, toId: savedId),
    );
    _announce(savedId);
    return ChatForked(chatId: savedId);
  }

  /// An answer's rating as the server holds it: what the rating sheet
  /// opens on.
  Future<TurnFeedback> feedback(AnswerRef request) async {
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    _refuseTemporaryRating(request.chatId);
    final MessageRatingState saved;
    try {
      saved = await MessageRating(_requireOpenWebUi())
          .read(chatId: request.chatId, messageId: request.messageId);
    } on StateError catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: error.message,
      );
    }
    return TurnFeedback(
      rating: saved.rating,
      details: RatingDetailsDto(
        score: saved.details.score,
        reason: saved.details.reason,
        comment: saved.details.comment,
      ),
    );
  }

  /// Takes an answer's rating off, its evaluation with it, and tells the
  /// windows once the stored copy has caught up.
  Future<void> unrate(AnswerRef request) async {
    final switches = _container.read(accountSwitchCountProvider);
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    _refuseTemporaryRating(request.chatId);
    try {
      await MessageRating(_requireOpenWebUi())
          .remove(chatId: request.chatId, messageId: request.messageId);
    } on RatingNotStored catch (error) {
      // The answer is there; the server kept its rating (it is unfinished).
      throw RpcError(
        code: ConduitErrorCodes.conflict,
        debugMessage: error.message,
      );
    } on StateError catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: error.message,
      );
    } finally {
      unawaited(_announceWhenSynced(() => request.chatId, switches: switches));
    }
  }

  void _refuseTemporaryRating(String chatId) {
    if (TemporaryChats.isTemporary(chatId)) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a temporary chat is not stored, so it cannot be rated',
      );
    }
  }

  /// Rates an answer up or down.
  ///
  /// The core's `MessageRating` does what Open WebUI's client does; this
  /// only refuses what cannot be rated and tells the windows afterwards, so
  /// the thumb comes back from the stored copy like everything else does.
  Future<void> rate(RateTurn request) async {
    final switches = _container.read(accountSwitchCountProvider);
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    if (request.rating != 1 && request.rating != -1) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a rating is 1 or -1',
      );
    }
    final details = request.details;
    final score = details?.score;
    if (score != null && !scoreFitsRating(score, request.rating)) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a score is 6 to 10 with a thumb up, 1 to 5 down',
      );
    }
    _refuseTemporaryRating(request.chatId);
    try {
      await MessageRating(_requireOpenWebUi()).rate(
        chatId: request.chatId,
        messageId: request.messageId,
        rating: request.rating,
        details: details == null
            ? null
            : MessageRatingDetails(
                score: details.score,
                reason: details.reason,
                comment: details.comment,
              ),
      );
    } on RatingNotStored catch (error) {
      // The answer is there; the server kept its own copy (unfinished).
      throw RpcError(
        code: ConduitErrorCodes.conflict,
        debugMessage: error.message,
      );
    } on StateError catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: error.message,
      );
    } finally {
      // Rated only on the server's copy, so by its id, which never moves.
      unawaited(_announceWhenSynced(() => request.chatId, switches: switches));
    }
  }

  /// Stop This Response: one answer of a Compare Models turn stopped, the
  /// others running on. True once that answer has stopped, by this request
  /// or by the end of it the server sent; false when there was nothing
  /// running to stop (or the account changed meanwhile). A stop the server
  /// refuses is an error, the answer still running.
  Future<bool> stopAnswer(String chatId, String messageId) async {
    if (await _stopContinuation(chatId, messageId)) return true;
    if (_moved(chatId) case final moved?) {
      try {
        chatId = await moved;
      } on RpcError {
        return false;
      }
      if (await _stopContinuation(chatId, messageId)) return true;
    }
    final session = _sessionOf(chatId);
    if (session == null || session.scope.isDisposed) return false;
    // The core checks the account, the answer and its task again once the
    // server has answered, and leaves the answer alone if any changed. It
    // reads the chat's own transcript: called on the scope, not through a
    // provider the root container would build.
    final ComparisonAnswerStop outcome;
    final turn = session.turn;
    try {
      outcome = await stopComparisonAnswer(
        session.scope.container,
        messageId,
        onStopped: (task) {
          if (turn?.messageId == messageId) turn!.stoppedTask = task;
        },
      );
    } on Object {
      // Another account took over and closed the chat's scope while the
      // server answered: nothing of the asker's was stopped.
      if (session.scope.isDisposed) return false;
      rethrow;
    }
    if (!session.scope.isDisposed) _project(session);
    return switch (outcome) {
      ComparisonAnswerStop.stopped => true,
      ComparisonAnswerStop.ignored => false,
      ComparisonAnswerStop.refused => throw const RpcError(
        code: ConduitErrorCodes.serverError,
        debugMessage: 'the server did not stop the answer',
      ),
    };
  }

  /// A Stop naming [messageId] while its continuation prepares: that
  /// continuation sends nothing, and only its own turn, once it has one, is
  /// stopped. Another turn in the chat (a claim does not keep one out) runs
  /// on. False when no continuation of that answer is on its way.
  Future<bool> _stopContinuation(String chatId, String messageId) async {
    final ask = _continueAsks[chatId];
    if (ask == null || ask.messageId != messageId) return false;
    ask.stopped = true;
    final session = _sessionOf(chatId);
    if (session == null) return true;
    final pending = session.pending;
    if (pending != null && pending.continues && !pending.started.isCompleted) {
      await _dropSend(session, pending);
      return true;
    }
    final turn = session.turn;
    if (turn != null && !turn.finished && turn.messageId == messageId) {
      await _stopTurn(session, turn);
    }
    return true;
  }

  /// Stops generation, keeping what has arrived.
  ///
  /// Not an error when nothing is running: a stop button pressed as the last
  /// token lands is the common case, not a mistake.
  Future<void> stop(String chatId) async {
    // The account the Stop was asked under: a stranded answer is read before
    // it is stopped, and nothing is stopped once another account is in charge.
    final account = AccountScope.capture(_container);
    // A continuation still on its way to its turn: it sends nothing.
    _continueAsks[chatId]?.stopped = true;
    if (_moved(chatId) case final moved?) {
      try {
        chatId = await moved;
        _continueAsks[chatId]?.stopped = true;
      } on RpcError {
        // Another account in charge: nothing of the asker's to stop.
        return;
      }
    }
    final session = _sessionOf(chatId);
    final turn = session?.turn;
    if (session == null || turn == null || turn.finished) {
      // A send not yet started: dropped now, not once the server answers
      // (with no socket, only when the whole reply is written). An edit
      // too: its answer may show before the chat has taken it.
      final pending = session?.pending;
      if (session != null &&
          pending != null &&
          !pending.started.isCompleted &&
          (pending.continues ||
              pending.startsOnceTaken ||
              _stopDrops(session, pending))) {
        await _dropSend(session, pending);
        return;
      }
      await _stopStranded(chatId, session, account);
      return;
    }
    await _stopTurn(session, turn);
  }

  /// Stops [turn]'s answer as Stop does: its generation ends in the core,
  /// then the turn is finished.
  Future<void> _stopTurn(_ChatSession session, _Turn turn) async {
    turn.stopped = true;
    _withdrawLibreChatPause(session);
    if (turn.clientOwned) {
      await _stopClientRun(session, turn);
    } else {
      await _stopInScope(session);
    }
    // Stopped is finished, whatever the transport did with its message.
    if (!session.scope.isDisposed) _project(session);
    if (!turn.finished) {
      _finish(
        session,
        turn,
        turn.clientOwned
            ? await _settledAnswer(session, turn)
            : _answerOf(session, turn),
      );
    }
  }

  /// The core's Stop in [session]'s scope.
  Future<void> _stopInScope(_ChatSession session) async {
    if (session.scope.isDisposed) return;
    try {
      await session.scope.container.read(stopGenerationSettledProvider)();
    } on Object catch (error, stackTrace) {
      DebugLogger.error(
        'turn-stop-failed',
        scope: 'daemon/turns',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Stops [turn]'s direct or Hermes run and waits for it to store its
  /// stopped answer, which it does itself once its stream lets go: read
  /// before then, the answer has none of its words. The core's Stop finds
  /// the run through the scope's transcript; the registries find it by the
  /// answer's id too, for a transcript that lost it (an Open WebUI context
  /// change rebinds a chat not yet synced to nothing).
  Future<void> _stopClientRun(_ChatSession session, _Turn turn) async {
    await _stopInScope(session);
    for (final stop in <Future<void>?>[
      _container
          .read(directRunRegistryProvider)
          .cancelForMessage(turn.messageId),
      _container.read(hermesRunRegistryProvider).cancelMessage(turn.messageId),
    ]) {
      unawaited(stop?.catchError((Object _) {}));
    }
    await _sendSettled(turn);
  }

  /// [turn]'s answer once its run has stored it: as the scope shows it, or
  /// as stored when the scope's transcript lost it.
  Future<ChatMessage?> _settledAnswer(_ChatSession session, _Turn turn) async {
    final shown = _answerOf(session, turn);
    if (shown != null && !shown.isStreaming) return shown;
    try {
      final stored = await _conversation(turn.chatId);
      return stored.messages
              .where((message) => message.id == turn.messageId)
              .lastOrNull ??
          shown;
    } on Object {
      return shown;
    }
  }

  /// Once [turn]'s send has settled, or [_clientStopSettles] has passed:
  /// a run that never lets go must not hold a stop, an account change or a
  /// quit.
  Future<void> _sendSettled(_Turn turn) async {
    final sending = turn.pending?.sending;
    if (sending == null) return;
    try {
      await sending.timeout(_clientStopSettles);
    } on TimeoutException {
      DebugLogger.warning(
        'turn-stop-unsettled',
        scope: 'daemon/turns',
        data: <String, Object?>{'chatId': turn.chatId},
      );
    } on Object {
      // Reported with the turn.
    }
  }

  static const Duration _clientStopSettles = Duration(seconds: 5);

  /// Stop on an answer the core still shows as generating with no turn of
  /// this daemon's behind it: one whose request never went out, which an
  /// earlier build could leave stored that way (the same-second stale pull).
  /// It refuses every later send ("already generating"), and the window
  /// shows Stop for it as the phone does; the core's own stop settles it,
  /// as the phone's Stop does (the answer marked done, the server's task
  /// told to stop, a request that never started dropped). A Hermes Desktop
  /// turn the gateway runs with no stream here is interrupted. Nothing
  /// happens for a chat that is quiet, or while a send is on its way (the
  /// window stops that one once it is answered).
  ///
  /// [account]: the account the Stop was asked under. Once another is in
  /// charge, nothing is stopped (logged, not an error, as a Stop with
  /// nothing running is not).
  Future<void> _stopStranded(
    String chatId,
    _ChatSession? open,
    AccountScope account,
  ) async {
    if (_disposed || open?.pending != null) return;
    final _ChatSession session;
    try {
      // The stored copy says so too: a chat with no scope open is opened.
      session = await _sessionFor(chatId, account: account);
    } on Object catch (error) {
      // Not a chat this daemon can open: nothing of its to stop.
      DebugLogger.warning(
        'turn-stop-stranded-unopened',
        scope: 'daemon/turns',
        data: {'error': error.toString()},
      );
      return;
    }
    try {
      if (session.scope.isDisposed) return;
      if (!session.scope.isStreaming) {
        // A Hermes Desktop turn the gateway runs with no stream here (the
        // chat reopened, or the turn came from elsewhere): the app's Stop
        // interrupts it, and so does this. Nothing for any other chat.
        if (account.isCurrent) {
          await _actOn(session)
              .read(hermesBusyTurnControllerProvider)
              .stopRecoveredTurn();
        }
        return;
      }
      if (!account.isCurrent) {
        DebugLogger.info(
          'turn-stop-stranded-stale',
          scope: 'daemon/turns',
          data: {'chatId': session.chatId ?? chatId},
        );
        return;
      }
      DebugLogger.info(
        'turn-stop-stranded',
        scope: 'daemon/turns',
        data: {'chatId': session.chatId ?? chatId},
      );
      await session.scope.container.read(stopGenerationSettledProvider)();
      if (!session.scope.isDisposed) _project(session);
      _announce(session.chatId ?? chatId);
    } on Object catch (error, stackTrace) {
      DebugLogger.error(
        'turn-stop-stranded-failed',
        scope: 'daemon/turns',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      _release(session);
    }
  }

  /// Hands [insertion] (Hermes' prefill) to the windows showing
  /// [session]'s chat, then takes it back, as a phone's composer clears what
  /// it took.
  void _insertText(_ChatSession session, ComposerTextInsertion? insertion) {
    if (insertion == null ||
        insertion.text.isEmpty ||
        insertion.targetId != chatComposerTextInsertionTargetId) {
      return;
    }
    // Words given back after a declined model switch (`onlyIntoEmpty`) stay
    // in the chat, with its note and Copy: a window's message box is never
    // written into on its own. They are taken all the same.
    if (!insertion.onlyIntoEmpty) {
      final chatId = session.chatId;
      if (chatId != null && chatId.isNotEmpty) {
        _events.emit(
          ConduitEventSpecs.composerInsertText,
          ComposerInsertText(chatId: chatId, text: insertion.text),
          scope: chatId,
        );
      } else {
        DebugLogger.warning(
          'composer-insert-without-chat',
          scope: 'daemon/turns',
        );
      }
    }
    // Not from inside the provider's own notification.
    scheduleMicrotask(() {
      if (session.scope.isDisposed) return;
      session.scope.container
          .read(composerTextInsertionProvider.notifier)
          .clear(insertion.id);
    });
  }

  // ---------------------------------------------------------------------------
  // Voice calls
  // ---------------------------------------------------------------------------

  static const _callOver = RpcError(
    code: ConduitErrorCodes.cancelled,
    debugMessage: 'the call ended before it took the chat',
  );

  /// The scope a voice call runs in: [chatId]'s, or a new chat's (with
  /// [folderId], temporary when [temporary]), with [model] chosen. Held, so
  /// it outlives any turn, until the hold's `release`. [asked] is
  /// what the call was asked for with ([ask]); one no longer wanted by the
  /// time it has the chat changes nothing in it, and is refused.
  Future<CallScopeHold> holdForCall({
    String? chatId,
    String? model,
    TurnAsked? asked,
    String? folderId,
    bool temporary = false,
    String? earlierMessages,
  }) async {
    asked ??= ask(chatId);
    final account = asked.account;
    account.require('the call\'s model is looked up');
    if (_moved(chatId) case final moved?) chatId = await moved;
    final chosen = await _resolveModel(model, asked: asked, mayLeave: true);
    account.require('the call\'s model was read');
    await _requireBackendFor(chosen, chatId);
    final EarlierMessagesYes? agreed;
    final session = await _sessionFor(chatId, account: account);
    try {
      account.require('the call took the chat');
      if (!asked.isWanted) {
        throw _callOver;
      }
      final earlier = _agreedTo(session, chosen, earlierMessages);
      // The call holds the yes, and takes the chat along once it listens.
      final wanted = asked;
      agreed = earlier == null
          ? null
          : await _yesTo(
              earlier,
              session,
              requireWanted: () {
                if (!wanted.isWanted) throw _callOver;
              },
            );
      account.require('the settings on their way were saved');
      final scope = _actOn(session);
      final running = session.turn != null && !session.turn!.finished;
      if (!running) {
        _choose(
          scope,
          chosen,
          temporary: chatId == null
              ? temporary
              : this.temporary.contains(chatId),
        );
      }
      if (chatId == null && folderId != null && folderId.isNotEmpty) {
        scope.read(pendingFolderIdProvider.notifier).set(folderId);
      }
      // A new chat: the call's start makes the scope a new chat again (the
      // app's own temporary default, no folder), so its first turn is made
      // with what the window chose ([_voiceSend]).
      if (chatId == null) {
        session.callNewChat = (
          owner: newChatOwner(scope, scope.read(selectedModelProvider)),
          temporary: temporary,
          folderId: (folderId?.isNotEmpty ?? false) ? folderId : null,
        );
      }
    } on Object {
      _release(session);
      rethrow;
    }
    session.linger?.cancel();
    var released = false;
    final hold = CallScopeHold._(
      session.scope,
      chatId: () => session.chatId,
      agreed: agreed,
      release: () {
        if (released) return;
        released = true;
        session.callClosed = null;
        session.callNewChat = null;
        _release(session);
      },
    );
    session.callClosed = () => hold.onClosed?.call();
    return hold;
  }

  /// One turn of a voice call ([chatVoiceSendProvider]): the user's words,
  /// a request the realtime voice handed over, or what was said with the
  /// voice's own reply. Through [_run], as a typed message goes.
  Future<void> _voiceSend(
    _ChatSession session,
    String text, {
    List<String>? toolIds,
    List<ChatContextAttachment>? contextAttachments,
    bool isVoiceMode = false,
    ChatSendVoiceContext? voice,
    void Function(ChatSendPlaceholderHandle handle)?
    onAssistantPlaceholderCreated,
    EarlierMessagesYes? agreed,
  }) async {
    final account = AccountScope.capture(_container);
    final scope = session.scope.container;
    // The call's choice for a new chat, as these words began: a call that
    // ends while they wait below still makes the chat as it chose.
    final choice = session.callNewChat;
    final model = turnModelNow(scope, agreed);
    final sent = Completer<void>();
    session.holds++;
    try {
      await _run(
        session,
        account: account,
        modelId: model?.id ?? '',
        userMessageId: null,
        // The user talked over the answer (barge-in): it stops as Stop
        // stops it, generation and all, before these words go (once words
        // said before them have started their turn).
        onAdmitted: () async {
          final running = session.turn;
          if (running != null && !running.finished) {
            await _stopTurn(session, running);
          }
        },
        start: (onPlaceholder) async {
          // A reply the user talked over has only just ended: quiet first,
          // as every turn the core sends waits ([_untilQuiet]); this turn is
          // admitted already, so a window's request waits for it, not it
          // for the request.
          void refuseIfStopped() {
            if (session.pending?.dropped ?? false) {
              throw const RpcError(
                code: ConduitErrorCodes.conflict,
                args: <String, String>{'reason': 'stopped'},
                debugMessage: 'the words were stopped before they went out',
              );
            }
          }

          // Stopped, they wait for nothing more: what holds the chat goes on.
          await _untilQuiet(
            session,
            ownPending: true,
            givenUp: session.pending?.drop.future,
          );
          refuseIfStopped();
          // The call's first turn makes its chat: temporary or not, and in
          // the folder, as the window chose, whatever the call's start reset.
          if (choice != null && !session.scope.isDisposed) {
            if (scope.read(activeConversationProvider) == null) {
              scope
                  .read(temporaryChatEnabledProvider.notifier)
                  .set(choice.temporary);
              final folderId = choice.folderId;
              if (folderId != null) {
                scope.read(pendingFolderIdProvider.notifier).set(folderId);
              }
            } else {
              session.callNewChat = null;
            }
          }
          final sending = durableSend(
            scope,
            text,
            null,
            toolIds: toolIds,
            contextAttachments: contextAttachments,
            isVoiceMode: isVoiceMode,
            voice: voice,
            onAssistantPlaceholderCreated: (handle) {
              onPlaceholder(handle);
              onAssistantPlaceholderCreated?.call(handle);
            },
            agreed: agreed,
          );
          sending.then(
            (_) {
              if (!sent.isCompleted) sent.complete();
            },
            onError: (Object error, StackTrace stackTrace) {
              if (!sent.isCompleted) sent.completeError(error, stackTrace);
            },
          );
          await sending;
        },
      );
    } on Object catch (error, stackTrace) {
      if (!sent.isCompleted) sent.completeError(error, stackTrace);
    } finally {
      _release(session);
    }
    // A Standard call's words are sent once their turn has started: a
    // direct or Hermes send runs to the end of its answer, and the call
    // must be free to hear the user talk over it. A later failure shows on
    // the answer, which the call follows.
    if (isVoiceMode && voice == null && !sent.isCompleted) {
      unawaited(sent.future.then((_) {}, onError: (Object _) {}));
      return;
    }
    return sent.future;
  }

  // ---------------------------------------------------------------------------
  // turns.steer -- a message typed while Hermes works
  // ---------------------------------------------------------------------------

  /// Hands [SteerTurn.text] to the Hermes turn running in its chat: to steer
  /// it, or as the next message. The core's busy-turn controller, in the
  /// chat's scope.
  Future<SteerResult> steer(SteerTurn request) async {
    final text = composerWireText(request.text, request.mentions).trim();
    if (text.isEmpty) return const SteerResult(accepted: false);
    // Not taken: the window gives the words back.
    final sessionId = hermesSessionOf(request.chatId);
    if (sessionId != null &&
        (_hermes?.connection.isElsewhere(sessionId) ?? false)) {
      return const SteerResult(accepted: false);
    }
    final account = AccountScope.capture(_container);
    final session = await _sessionFor(request.chatId, account: account);
    try {
      account.require('the words were handed to the running answer');
      final accepted = await _actOn(session)
          .read(hermesBusyTurnControllerProvider)
          .submit(
            action: request.redirect
                ? HermesBusyTurnAction.redirect
                : request.steer
                ? HermesBusyTurnAction.steer
                : HermesBusyTurnAction.sendNext,
            text: text,
            localStreaming: session.scope.isStreaming,
          );
      return SteerResult(accepted: accepted);
    } on HermesSteerUncertain {
      return const SteerResult(accepted: false, uncertain: true);
    } finally {
      _release(session);
    }
  }

  /// Stops every running answer, as leaving the account they belong to does
  /// once the user has agreed to: those running when it was agreed.
  Future<void> stopAll() => _stopRunning();

  /// Whether an answer runs in a chat an account change closes: one an
  /// account owns ([accountChangeEndsChat]). One in a chat kept on this
  /// device runs on through the change, so leaving needs no one's leave.
  bool get answersAnAccountChangeEnds => _sessions.any(
    (session) =>
        !session.root &&
        session.turn?.finished == false &&
        _endedBy(AccountChange.chatsAccount, session),
  );

  /// Stops the answers [answersAnAccountChangeEnds] counts, each as Stop
  /// does, its words so far kept.
  Future<void> stopAnswersAnAccountChangeEnds() => _stopRunning(
    inChat: (session) => _endedBy(AccountChange.chatsAccount, session),
  );

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _remaps?.cancel();
    for (final watch in _accountWatches) {
      watch.close();
    }
    for (final session in List<_ChatSession>.of(_sessions)) {
      // The app's own answer runs on without these services.
      if (session.turn case final turn? when !turn.finished && !session.root) {
        await stop(turn.chatId);
      }
      _close(session);
    }
    await Future.wait(<Future<void>>[..._closing, ..._syncing]);
    if (_ownsBlockParser) await _blockParser.dispose();
  }

  // ---------------------------------------------------------------------------
  // Running a turn
  // ---------------------------------------------------------------------------

  /// Starts [start] in [session]'s scope and returns once its answer has
  /// started: the placeholder is in the transcript, and the chat has the id
  /// the windows should address it by.
  ///
  /// The core's send does not return at the same moment for every backend.
  /// An Open WebUI turn returns once the server has the request and the
  /// stream is attached; a direct or Hermes turn returns when the answer is
  /// finished. So the send runs on its own and this waits for the answer to
  /// appear in the scope.
  ///
  /// One send at a time takes the chat's pending turn: a send that comes
  /// while an earlier one has not started its turn yet (words in a call or a
  /// queue's batch, waiting for the last answer to settle) goes after it, in
  /// order, so each turn has its own answer and every send's turn starts.
  /// [onAdmitted] runs once it is this send's turn, before it is pending.
  /// A window's own turn ([refuseIfBusy], after [_requireIdle]) is refused
  /// if an answer has started meanwhile: two answers would interleave.
  /// [account]: the account the turn was asked for, captured at its
  /// request's entry; checked once the turn is admitted, as it starts.
  Future<SendTurnAccepted> _run(
    _ChatSession session, {
    required AccountScope account,
    required String modelId,
    required String? userMessageId,
    bool compare = false,
    String? assistantMessageId,
    bool continues = false,
    bool refuseIfBusy = false,
    bool startsOnceTaken = false,
    Future<void> Function()? onAdmitted,
    required Future<void> Function(
      void Function(ChatSendPlaceholderHandle handle) onPlaceholder,
    )
    start,
  }) async {
    final earlier = session.admitting;
    final admitted = Completer<void>();
    session.admitting = admitted.future;
    try {
      if (earlier != null) await earlier;
      if (session.scope.isDisposed) {
        throw const RpcError(
          code: ConduitErrorCodes.sessionExpired,
          debugMessage: 'the chat closed before this turn could start',
        );
      }
      final running = session.turn;
      if (refuseIfBusy && running != null && !running.finished) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          args: <String, String>{'reason': 'generating'},
          debugMessage: 'that chat is already generating',
        );
      }
      await onAdmitted?.call();
      if (session.scope.isDisposed) {
        throw const RpcError(
          code: ConduitErrorCodes.sessionExpired,
          debugMessage: 'the chat closed before this turn could start',
        );
      }
      account.require('the turn started');
      return await _runAdmitted(
        session,
        modelId: modelId,
        userMessageId: userMessageId,
        compare: compare,
        assistantMessageId: assistantMessageId,
        continues: continues,
        startsOnceTaken: startsOnceTaken,
        start: start,
      );
    } finally {
      // Started (or refused): the next send may take its turn.
      admitted.complete();
      if (identical(session.admitting, admitted.future)) {
        session.admitting = null;
      }
    }
  }

  Future<SendTurnAccepted> _runAdmitted(
    _ChatSession session, {
    required String modelId,
    required String? userMessageId,
    required bool compare,
    required String? assistantMessageId,
    bool continues = false,
    bool startsOnceTaken = false,
    required Future<void> Function(
      void Function(ChatSendPlaceholderHandle handle) onPlaceholder,
    )
    start,
  }) async {
    session.linger?.cancel();
    session.ended = null;
    final pending = _PendingTurn(
      model: modelId,
      userMessageId: userMessageId,
      compare: compare,
      baseline: <String, ChatMessage>{
        for (final message in session.scope.messages)
          if (message.role == 'assistant') message.id: message,
      },
    );
    // An answer that goes on where it stopped (a prompt answered) is
    // known by its id from the start.
    pending.assistantMessageId = assistantMessageId;
    pending.continues = continues;
    pending.startsOnceTaken = startsOnceTaken;
    pending.queues =
        _container.read(primaryAccountProvider).kind ==
        PrimaryAccountKind.openWebUi;
    session.pending = pending;

    // A Hermes chat a restore or undo left stale is read again before any
    // turn starts on it, however it came (typed, said in a call, a queued
    // batch): the pending turn holds the chat meanwhile, and a Stop then
    // still drops it.
    Future<void> begin(
      void Function(ChatSendPlaceholderHandle handle) onPlaceholder,
    ) async {
      if (session.staleHermes != null) {
        await _refreshStaleHermes(session);
        pending.baseline
          ..clear()
          ..addAll(<String, ChatMessage>{
            for (final message in session.scope.messages)
              if (message.role == 'assistant') message.id: message,
          });
        if (pending.dropped) {
          throw const RpcError(
            code: ConduitErrorCodes.conflict,
            args: <String, String>{'reason': 'stopped'},
            debugMessage: 'the words were stopped before they went out',
          );
        }
      }
      return start(onPlaceholder);
    }

    Future<void> sending;
    try {
      sending = begin((handle) {
        pending.handle = handle;
        pending.assistantMessageId = handle.assistantMessageId;
        pending.userMessageId ??= handle.userMessageId;
        _project(session);
      });
    } on Object catch (error, stackTrace) {
      sending = Future<void>.error(error, stackTrace);
    }
    pending.sending = sending.then<void>(
      (_) {
        pending.sendSettled = true;
        if (!session.scope.isDisposed) _project(session);
      },
      onError: (Object error, StackTrace stackTrace) {
        pending.sendSettled = true;
        pending.sendError = error;
        DebugLogger.error(
          'turn-send-failed',
          scope: 'daemon/turns',
          error: error,
          stackTrace: stackTrace,
        );
        // An edit the chat has all the same: its turn starts, and ends failed.
        if (pending.taken) _project(session);
        // Only the turn this send started: one handed off to the outbox
        // has ended already, and the chat's turn may be a later one now.
        final turn = session.turn;
        final own =
            turn != null && !turn.finished && identical(turn.pending, pending);
        // Its placeholder ends with the send, however it failed: the scope's
        // transcript is what the chat is read as while it is open.
        if ((own || !pending.started.isCompleted) &&
            !session.scope.isDisposed) {
          recoverFailedChatSend(session.scope.container, error, pending.handle);
        }
        if (turn != null &&
            !turn.finished &&
            identical(turn.pending, pending)) {
          _finish(
            session,
            turn,
            _answerOf(session, turn),
            failure: _describe(error),
          );
        }
        if (!pending.started.isCompleted && !pending.expired) {
          // The app's chat: one the app has left meanwhile takes the words
          // no longer, whatever refused them. Any other failure is told as
          // itself.
          final left = session.root && _appOpenedAnother(session, pending);
          if (left && session.account != _accountNow()) _expirePending(session);
          // Asking can have ended the chat, and refused the send with it.
          if (pending.started.isCompleted || pending.expired) return;
          pending.started.completeError(
            left
                ? const RpcError(
                    code: ConduitErrorCodes.conflict,
                    args: <String, String>{'reason': 'closed'},
                    debugMessage: 'the app opened another chat',
                  )
                : _rpcErrorFor(error),
          );
        }
      },
    );
    _project(session);

    final _Turn turn;
    try {
      turn = await pending.started.future;
    } on Object {
      if (identical(session.pending, pending)) session.pending = null;
      _scheduleLinger(session);
      rethrow;
    }
    return SendTurnAccepted(
      chatId: turn.chatId,
      userMessageId: turn.userMessageId ?? '',
      assistantMessageId: turn.messageId,
    );
  }

  /// Brings [session]'s turn up to date with its scope's transcript: starts
  /// it once its answer has appeared, marks new text for the next frame,
  /// asks the approvals waiting in it, and finishes it when the answer has.
  void _project(_ChatSession session) {
    if (session.scope.isDisposed) return;
    // The root's transcript is another chat's once the app opens one; its
    // own listener may not have run yet.
    if (session.root && !_stillOpen(session)) {
      _endAppChat(session);
      _reconcileAppChat();
      return;
    }
    if (session.root) _hostAppSavedPrompt(session);
    final messages = session.scope.messages;
    final pending = session.pending;
    if (pending != null && !pending.started.isCompleted) {
      _maybeStart(session, pending, messages);
    }
    var current = session.turn;
    if ((current == null || current.finished) &&
        (pending == null || pending.started.isCompleted)) {
      current =
          _followQueued(session, messages) ??
          (session.root ? _followAppTurn(session, messages) : null) ??
          current;
    }
    _handOffQueued(session);
    final turn = current;
    if (turn == null || turn.finished) {
      if (turn != null) {
        for (final id in turn.answers) {
          if (turn.settled.contains(id)) continue;
          final answer = _find(session, messages, id);
          if (answer == null || !answer.isStreaming) turn.settled.add(id);
        }
      }
      final showsHeld = _showsHeldAnswer(session);
      if (showsHeld || (messages.lastOrNull?.isHeldByServer ?? false)) {
        session.heldSince ??= _now();
        if (!showsHeld && session.heldUnannounced) {
          session.heldUnannounced = false;
          if (session.chatId case final held?) _announce(held);
        }
      } else if (session.heldSince != null) {
        // The held question's answer has come: the windows read the chat
        // again to show it.
        session.heldUnannounced = false;
        session.heldSince = null;
        session.heldWait = null;
        _scheduleLinger(session);
        if (session.chatId case final answered?) _announce(answered);
      }
      // Between turns (a chat reopened while Hermes still waits on a
      // question): the latest answer's question, if any.
      final chatId = session.chatId;
      final conversation = session.scope.conversation;
      final latest = messages.lastWhereOrNull((m) => m.role == 'assistant');
      // The app's open chat shows its agent's cards itself.
      if (!session.root &&
          chatId != null &&
          conversation != null &&
          latest != null) {
        hermesCards?.project(
          chatId,
          session.scope.container,
          conversation.id,
          latest,
        );
      }
      return;
    }
    final answer = _answerOf(session, turn);
    if (answer == null) {
      if (_requestHeld(turn.messageId)) _endHeld(session, turn);
      return;
    }
    if (answer.isStreaming) {
      _refreshText(session, turn);
    } else if (turn.told == null && answer.content != turn.text) {
      turn.text = answer.content;
      turn.dirty = true;
    }
    // A status, a code execution, the sources: the blocks change without
    // the text.
    final inputs = messageBlockInputsHash(answer);
    if (inputs != turn.blockInputs) {
      turn.blockInputs = inputs;
      turn.blocksDirty = true;
    }
    // The app asks the approvals of its own open chat.
    if (session.root) {
      _hostLibreChatPause(session, answer);
    } else {
      _hostApprovals(session, turn, answer);
    }
    // A comparison's other answers, each ending on its own.
    for (final entry in turn.companions.entries) {
      final companion = entry.value;
      if (companion.finished) {
        _correctCompanion(session, turn, entry.key);
        continue;
      }
      final other = _answerOf(session, turn, entry.key);
      if (other == null) continue;
      if (other.isStreaming) {
        final live = session.scope.container
            .read(chatMessagesProvider.notifier)
            .contentForStreamingMessage(entry.key);
        if (live != null && live != companion.text) {
          companion.text = live;
          companion.dirty = true;
        }
      } else if (other.content != companion.text) {
        companion.text = other.content;
        companion.dirty = true;
      }
      final inputs = messageBlockInputsHash(other);
      if (inputs != companion.blockInputs) {
        companion.blockInputs = inputs;
        companion.blocksDirty = true;
      }
      if (_isOver(turn, other)) {
        _finishCompanion(session, turn, entry.key, other);
      }
    }
    final companionsDone = turn.companions.values.every((c) => c.finished);
    if (companionsDone) {
      if (_isOver(turn, answer)) _finish(session, turn, answer);
    } else if (_endsAlone(turn, answer)) {
      _endOwnColumn(session, turn, answer);
    }
  }

  TurnBlocks _companionProgressBlocks(
    _ChatSession session,
    _Turn turn,
    String id, {
    bool finished = false,
  }) {
    final companion = turn.companions[id]!;
    final answer = _answerOf(session, turn, id);
    final inputs = answer == null ? null : messageBlockInputsHash(answer);
    if (companion.hasParsedBlocks &&
        companion.parsedText == companion.text &&
        (answer == null || companion.parsedBlockInputs == inputs) &&
        companion.parsedFinished == finished) {
      return _lastCompanionBlocks(session, turn, id);
    }
    return _companionBlocksSync(session, turn, id, finished: finished);
  }

  /// Synchronous parse for a companion's final snapshot (reusing the worker's
  /// closed prefix) or a catch-up before any background parse has completed.
  TurnBlocks _companionBlocksSync(
    _ChatSession session,
    _Turn turn,
    String id, {
    bool finished = false,
    ChatMessage? over,
  }) {
    final companion = turn.companions[id]!;
    final answer = over ?? _answerOf(session, turn, id);
    if (answer != null) {
      companion.blocksEpoch++;
      if (!finished && companion.blocksInFlight) {
        companion.blocksReschedule = true;
      }
      companion.lastBlocks = MessageBlocks.toDtos(
        assistantMessageBlocks(
          answer,
          content: companion.text,
          streaming: finished ? false : null,
          live: companion.closedPrefix?.toStreamingBlocks(),
          carriedSources: _citations(
            session,
            turn,
          ).carriedSources(answer, content: companion.text),
        ),
      );
      companion.lastArtifacts = MessageBlocks.artifacts(companion.text);
      companion.parsedText = companion.text;
      companion.parsedBlockInputs = messageBlockInputsHash(answer);
      companion.parsedFinished = finished;
      companion.hasParsedBlocks = true;
    }
    return _lastCompanionBlocks(session, turn, id);
  }

  /// Ends companion [id] of [turn]: its whole answer, then its own
  /// `turn.completed`, or `turn.failed` with [failure] or its error. [again]
  /// when it had ended and has changed since ([_correctCompanion]).
  void _finishCompanion(
    _ChatSession session,
    _Turn turn,
    String id,
    ChatMessage? answer, {
    String? failure,
    bool again = false,
  }) {
    final companion = turn.companions[id];
    if (companion == null || companion.finished != again) return;
    companion.over = answer;
    companion.blocksEpoch++;
    _blockParser.releaseStream(companion.streamId);
    if (answer != null) companion.text = answer.content;
    // Seen settled now, as the turn's own answer is when it ends: written
    // again later, it is a turn of its own ([_followAppTurn]).
    if (answer != null && !answer.isStreaming) turn.settled.add(id);
    final blocks = _companionBlocksSync(
      session,
      turn,
      id,
      finished: true,
      over: answer,
    );
    companion.finished = true;
    _events.emit(ConduitEventSpecs.turnBlocks, blocks, scope: turn.chatId);
    final error = _shownError(answer) ?? failure;
    if (error != null || answer?.error != null) {
      final failed = TurnFailed(
        chatId: turn.chatId,
        messageId: id,
        code: ConduitErrorCodes.serverError,
        args: <String, String>{'detail': ?error},
        partialText: companion.text,
      );
      companion.end = _Ended(blocks: blocks, failed: failed);
      _events.emit(ConduitEventSpecs.turnFailed, failed, scope: turn.chatId);
    } else {
      final completed = TurnCompleted(
        chatId: turn.chatId,
        messageId: id,
        text: companion.text,
        usage: _usageOf(answer?.usage),
      );
      companion.end = _Ended(blocks: blocks, completed: completed);
      _events.emit(
        ConduitEventSpecs.turnCompleted,
        completed,
        scope: turn.chatId,
      );
    }
  }

  void _maybeStart(
    _ChatSession session,
    _PendingTurn pending,
    List<ChatMessage> messages,
  ) {
    // A send making the app's new chat starts only in the chat it made
    // ([_stillOpen]), never on another chat's answer.
    final answer = session.root && session.requestedChatId == null
        ? null
        : _pendingAnswer(session, pending, messages);
    if (pending.compare && answer != null) {
      for (final column in _comparisonColumns(messages, answer)) {
        pending.columns.add(column.id);
      }
    }
    // A held request never becomes a turn, though its empty answers may
    // still show as its send settles: the core takes them away after, as
    // Open WebUI's own client does at once.
    final answerId = pending.assistantMessageId;
    if (answerId != null && _requestHeld(answerId)) {
      _endHeldBeforeStart(session, pending, answerId);
      return;
    }
    if (answer == null) {
      if (pending.sendSettled && pending.sendError == null) {
        pending.started.completeError(
          const RpcError(
            code: ConduitErrorCodes.serverError,
            debugMessage: 'the core started no answer',
          ),
        );
      }
      return;
    }
    // A LibreChat answer streams under an id minted here until the server
    // names it (and its question): the windows are told the server's ids,
    // which the stored chat keeps, so the turn starts once they are named,
    // or once it ends unnamed.
    if (answer.isStreaming && isUnconfirmedLibreChatMessage(answer)) {
      return;
    }
    final transport = answer.metadata?['transport'];
    final clientOwned =
        transport == kHermesTransport || transport == kDirectTransport;
    // The id the windows address the chat by. A direct or Hermes chat has
    // it as soon as the core has made the chat; an Open WebUI turn returns
    // once its send has, by which time a new chat has the server's id.
    final chatId = session.scope.conversation?.id;
    if (chatId == null ||
        (!clientOwned && !pending.sendSettled && !pending.committed) ||
        (pending.startsOnceTaken && !pending.taken)) {
      return;
    }
    final index = messages.indexOf(answer);
    final asked = pending.userMessageId;
    final question =
        (asked == null ? null : _currentId(session, asked)) ??
        messages
            .take(index < 0 ? 0 : index)
            .lastWhere((m) => m.role == 'user', orElse: () => answer)
            .id;
    final turn =
        _Turn(
            streamId: _nextStreamId++,
            chatId: chatId,
            messageId: answer.id,
            model: answer.model ?? pending.model,
            userMessageId: question == answer.id ? null : question,
            clientOwned: clientOwned,
            transport: transport,
          )
          ..text = answer.content
          ..pending = pending;
    if (pending.compare) {
      // The other columns' answers: the same question's other placeholders.
      for (final other in messages) {
        if (other.role == 'assistant' &&
            other.id != answer.id &&
            other.metadata?['parentId']?.toString() == question &&
            other.metadata?[kMessageModelIdxMetadataKey] is int) {
          turn.companions[other.id] = _Companion(streamId: _nextStreamId++)
            ..text = other.content;
        }
      }
    }
    session.turn = turn;
    turn.announced = true;
    _remember(turn.messageId);
    _events.emit(
      ConduitEventSpecs.turnStarted,
      TurnStarted(
        chatId: chatId,
        messageId: turn.messageId,
        model: turn.model,
        companionIds: turn.companions.keys.toList(growable: false),
      ),
      scope: chatId,
    );
    // A Hermes session's row shows it working. Not the app's open chat's:
    // its follow can end while the answer runs on, with no word of its end.
    if (hermesSessionOf(chatId) case final sessionId? when !session.root) {
      _hermes?.setRunning(sessionId, true);
    }
    turn.ticker = Timer.periodic(
      _deltaInterval,
      (_) => _emitDelta(session, turn),
    );
    pending.started.complete(turn);
  }

  /// A queued answer (sent while offline, or failed and retried) that has
  /// gone out and streams into [session]'s scope, followed as a turn of its
  /// own so the windows see it stream; null when there is none.
  _Turn? _followQueued(_ChatSession session, List<ChatMessage> messages) {
    final queued = _queuedCompletions;
    final chatId = session.chatId;
    if (queued == null || chatId == null) return null;
    final answer = messages
        .where(
          (m) =>
              m.role == 'assistant' &&
              m.isStreaming &&
              queued.wasQueued(chatId, m.id) &&
              !queued.isQueued(chatId, m.id) &&
              !_requestHeld(m.id),
        )
        .lastOrNull;
    if (answer == null) return null;
    queued.followed(chatId, answer.id);
    return _startFollowed(
      session,
      answer,
      messages,
      clientOwned: false,
      // One request asks for every column of a comparison.
      companions: _comparisonColumns(
        messages,
        answer,
      ).where((column) => column.id != answer.id),
    );
  }

  /// Follows [answer], streaming in [session] though no request here
  /// started it, as a turn of its own: the windows hear it start, and
  /// stream, as any other.
  _Turn _startFollowed(
    _ChatSession session,
    ChatMessage answer,
    List<ChatMessage> messages, {
    required bool clientOwned,
    Object? transport,
    Iterable<ChatMessage> companions = const <ChatMessage>[],
  }) {
    final chatId = session.chatId!;
    final index = messages.indexOf(answer);
    final question = messages
        .take(index < 0 ? 0 : index)
        .where((m) => m.role == 'user')
        .lastOrNull;
    final turn = _Turn(
      streamId: _nextStreamId++,
      chatId: chatId,
      messageId: answer.id,
      model: answer.model ?? '',
      userMessageId: question?.id,
      clientOwned: clientOwned,
      transport: transport,
    )..text = answer.content;
    for (final other in companions) {
      turn.companions[other.id] = _Companion(streamId: _nextStreamId++)
        ..text = other.content;
    }
    session.linger?.cancel();
    session.ended = null;
    session.turn = turn;
    turn.announced = true;
    _remember(turn.messageId);
    _events.emit(
      ConduitEventSpecs.turnStarted,
      _startOf(session, turn),
      scope: chatId,
    );
    turn.ticker = Timer.periodic(
      _deltaInterval,
      (_) => _emitDelta(session, turn),
    );
    return turn;
  }

  /// [session]'s answer is queued by the core: its request waits in the
  /// outbox (the server is out of reach, or the request keeps failing). The
  /// turn ends here, with neither an answer nor a failure: `turns.send`
  /// answers now if it has not yet, and the windows fetch the chat, where
  /// the answer shows as queued, with Retry and Remove. Once the request
  /// goes out the answer streams, and is followed as a turn of its own
  /// ([_followQueued]).
  void _handOffQueued(_ChatSession session) {
    final queued = _queuedCompletions;
    final chatId = session.chatId;
    if (queued == null || chatId == null || session.scope.isDisposed) return;
    final pending = session.pending;
    if (pending != null && !pending.started.isCompleted) {
      final answerId = pending.assistantMessageId;
      if (answerId == null || !queued.isQueued(chatId, answerId)) return;
      _endQueuedBeforeStart(session, pending, answerId);
      _announce(chatId);
      return;
    }
    final turn = session.turn;
    if (turn == null ||
        turn.finished ||
        turn.clientOwned ||
        !queued.isQueued(chatId, turn.messageId)) {
      return;
    }
    _endWaitingCompanions(turn, queued: true);
    turn.finished = true;
    _releaseTurnStreams(turn);
    if (!turn.ended.isCompleted) turn.ended.complete();
    turn.ticker?.cancel();
    session.ended = null;
    // The turn is over here, its send settled or not: the scope may close
    // once nothing else holds it.
    if (pending != null && identical(pending, turn.pending)) {
      session.pending = null;
    }
    _scheduleLinger(session);
    // Not an answer yet: the windows end the turn and show the stored row
    // queued, and no "answer ready" goes out for it.
    _remember(turn.messageId);
    _events.emit(
      ConduitEventSpecs.turnFinished,
      TurnFinished(
        chatId: chatId,
        messageId: turn.messageId,
        ok: true,
        queued: true,
      ),
    );
    _announce(chatId);
  }

  /// `turns.retryQueued`: sends a queued answer's request again now.
  Future<RetryQueuedResult> retryQueued(QueuedTurnRef ref) async {
    final account = AccountScope.capture(_container);
    if (_moved(ref.chatId) case final moved?) {
      ref = ref.copyWith(chatId: await moved);
    }
    final session = await _sessionFor(ref.chatId, account: account);
    try {
      final info = await _queuedInfo(session, ref.messageId);
      account.require('the queued answer was sent again');
      final actions = _actOn(session).read(queuedCompletionActionsProvider);
      var cleared = true;
      if (ref.withoutReasoningEffort) {
        cleared = await clearEffortForQueuedRetry(_actOn(session), info);
        await actions.retryWithoutReasoningEffort(info);
      } else {
        await actions.retry(info);
      }
      _announce(session.chatId ?? ref.chatId);
      return RetryQueuedResult(effortCleared: cleared);
    } finally {
      _release(session);
    }
  }

  /// `turns.removeQueued`: removes a queued answer before it goes out.
  Future<OkResult> removeQueued(QueuedTurnRef ref) async {
    final account = AccountScope.capture(_container);
    if (_moved(ref.chatId) case final moved?) {
      ref = ref.copyWith(chatId: await moved);
    }
    final session = await _sessionFor(ref.chatId, account: account);
    try {
      // Whether it waits comes first, from the outbox once it is read: a chat
      // opened for this request has not read it yet.
      final info = await _queuedInfoOrNull(session, ref.messageId);
      account.require('the queued answer was removed');
      if (info == null) {
        await _stopAsItWent(session, ref);
        return const OkResult(ok: true);
      }
      final removed = await _actOn(session)
          .read(queuedCompletionActionsProvider)
          .cancel(info);
      // Nothing removed: the drain took the answer first, and it goes out as
      // the queued turn still followed.
      if (removed > 0) {
        _queuedCompletions?.followed(
          session.chatId ?? ref.chatId,
          ref.messageId,
        );
        // Removed before its hand-off was seen: the send waiting for it ends.
        final pending = session.pending;
        if (pending != null &&
            !pending.started.isCompleted &&
            pending.assistantMessageId == ref.messageId) {
          _endQueuedBeforeStart(session, pending, ref.messageId);
        }
      }
      _announce(session.chatId ?? ref.chatId);
      return OkResult(ok: removed > 0);
    } finally {
      _release(session);
    }
  }

  /// Reads the answer as the scope's transcript has it right now, including
  /// what the core has buffered since it last published the text: the core
  /// paints a phone's screen at its own cadence, and the windows get frames
  /// at [_deltaInterval].
  void _refreshText(_ChatSession session, _Turn turn) {
    if (session.scope.isDisposed || turn.quiet) return;
    final live = session.scope.container
        .read(chatMessagesProvider.notifier)
        .contentForStreamingMessage(_currentId(session, turn.messageId));
    if (live != null && live != turn.text) {
      turn.text = live;
      turn.dirty = true;
    }
  }

  /// Publishes at most one frame per tick, and only when something changed:
  /// the text as `turn.delta`, and the parsed answer as `turn.blocks` when
  /// the text or anything else it is made from moved.
  void _emitDelta(_ChatSession session, _Turn turn) {
    _refreshText(session, turn);
    if (!turn.finished) _emitCompanionDeltas(session, turn);
    if (turn.quiet || !(turn.dirty || turn.blocksDirty)) return;
    if (turn.dirty) {
      _events.emit(
        ConduitEventSpecs.turnDelta,
        TurnDelta(
          chatId: turn.chatId,
          messageId: turn.messageId,
          text: turn.text,
        ),
        scope: turn.chatId,
      );
    }
    turn.dirty = false;
    turn.blocksDirty = false;
    _scheduleBlocks(session, turn);
  }

  /// A frame for each companion still answering whose text or blocks moved.
  void _emitCompanionDeltas(_ChatSession session, _Turn turn) {
    if (turn.companions.isEmpty || session.scope.isDisposed) return;
    final notifier = session.scope.container.read(
      chatMessagesProvider.notifier,
    );
    for (final entry in turn.companions.entries) {
      final companion = entry.value;
      if (companion.finished) continue;
      final live = notifier.contentForStreamingMessage(entry.key);
      if (live != null && live != companion.text) {
        companion.text = live;
        companion.dirty = true;
      }
      if (!(companion.dirty || companion.blocksDirty)) continue;
      if (companion.dirty) {
        _events.emit(
          ConduitEventSpecs.turnDelta,
          TurnDelta(
            chatId: turn.chatId,
            messageId: entry.key,
            text: companion.text,
          ),
          scope: turn.chatId,
        );
      }
      companion.dirty = false;
      companion.blocksDirty = false;
      _scheduleCompanionBlocks(session, turn, entry.key);
    }
  }

  List<ChatTaskDto>? _tasksOf(_ChatSession session) {
    final metadata = session.scope.isDisposed
        ? null
        : session.scope.conversation?.metadata;
    return metadata?.containsKey(kOpenWebUiTasksMetadataKey) ?? false
        ? chatTaskDtos(metadata)
        : null;
  }

  void _scheduleBlocks(_ChatSession session, _Turn turn) {
    if (_disposed || turn.quiet || turn.expiring) return;
    if (turn.blocksInFlight) {
      turn.blocksReschedule = true;
      return;
    }
    final answer = _answerOf(session, turn);
    final text = turn.text;
    if (answer == null) {
      turn.lastArtifacts = MessageBlocks.artifacts(text);
      _events.emit(
        ConduitEventSpecs.turnBlocks,
        _lastBlocks(session, turn),
        scope: turn.chatId,
      );
      return;
    }
    final carried = _citations(
      session,
      turn,
    ).carriedSources(answer, content: text);
    final blockInputs = messageBlockInputsHash(answer);
    final epoch = ++turn.blocksEpoch;
    turn.blocksInFlight = true;
    turn.blocksReschedule = false;
    unawaited(
      _parseStreamingTurn(
        session,
        turn,
        epoch: epoch,
        answer: answer,
        text: text,
        blockInputs: blockInputs,
        carried: carried,
      ),
    );
  }

  Future<void> _parseStreamingTurn(
    _ChatSession session,
    _Turn turn, {
    required int epoch,
    required ChatMessage answer,
    required String text,
    required int blockInputs,
    required List<ChatSourceReference> carried,
  }) async {
    final ParsedBlocks parsed;
    try {
      parsed = await _blockParser.parseStream(
        StreamBlockRequest(
          streamId: turn.streamId,
          answer: answer,
          content: text,
          carriedSources: carried,
        ),
      );
    } on Object catch (error, stackTrace) {
      turn.blocksInFlight = false;
      if (!_disposed && !_blockParser.isClosed) {
        DebugLogger.error(
          'turn-blocks-parse-failed',
          scope: 'daemon/turns',
          error: error,
          stackTrace: stackTrace,
        );
        if (!turn.quiet &&
            !turn.expiring &&
            !session.scope.isDisposed &&
            turn.blocksReschedule) {
          turn.blocksReschedule = false;
          _scheduleBlocks(session, turn);
        }
      }
      return;
    }
    turn.blocksInFlight = false;
    if (_disposed ||
        turn.quiet ||
        turn.expiring ||
        session.scope.isDisposed) {
      return;
    }
    if (parsed.closedPrefix case final prefix?) {
      turn.closedPrefix = prefix;
    }
    if (turn.blocksEpoch != epoch) {
      if (turn.blocksReschedule) {
        turn.blocksReschedule = false;
        _scheduleBlocks(session, turn);
      }
      return;
    }
    turn.lastBlocks = parsed.blocks;
    turn.lastArtifacts = parsed.artifacts;
    turn.parsedText = text;
    turn.parsedBlockInputs = blockInputs;
    turn.hasParsedBlocks = true;
    _events.emit(
      ConduitEventSpecs.turnBlocks,
      TurnBlocks(
        chatId: turn.chatId,
        messageId: turn.messageId,
        openWebUiLinks: _openWebUiLinks(session, turn),
        blocks: parsed.blocks,
        artifacts: parsed.artifacts,
        tasks: _tasksOf(session),
      ),
      scope: turn.chatId,
    );
    if (turn.blocksReschedule) {
      turn.blocksReschedule = false;
      _scheduleBlocks(session, turn);
    }
  }

  void _scheduleCompanionBlocks(_ChatSession session, _Turn turn, String id) {
    final companion = turn.companions[id];
    if (companion == null ||
        _disposed ||
        companion.finished ||
        turn.finished ||
        turn.expiring) {
      return;
    }
    if (companion.blocksInFlight) {
      companion.blocksReschedule = true;
      return;
    }
    final answer = _answerOf(session, turn, id);
    final text = companion.text;
    if (answer == null) {
      companion.lastArtifacts = MessageBlocks.artifacts(text);
      _events.emit(
        ConduitEventSpecs.turnBlocks,
        _lastCompanionBlocks(session, turn, id),
        scope: turn.chatId,
      );
      return;
    }
    final carried = _citations(
      session,
      turn,
    ).carriedSources(answer, content: text);
    final blockInputs = messageBlockInputsHash(answer);
    final epoch = ++companion.blocksEpoch;
    companion.blocksInFlight = true;
    companion.blocksReschedule = false;
    unawaited(
      _parseStreamingCompanion(
        session,
        turn,
        id,
        companion,
        epoch: epoch,
        answer: answer,
        text: text,
        blockInputs: blockInputs,
        carried: carried,
      ),
    );
  }

  Future<void> _parseStreamingCompanion(
    _ChatSession session,
    _Turn turn,
    String id,
    _Companion companion, {
    required int epoch,
    required ChatMessage answer,
    required String text,
    required int blockInputs,
    required List<ChatSourceReference> carried,
  }) async {
    final ParsedBlocks parsed;
    try {
      parsed = await _blockParser.parseStream(
        StreamBlockRequest(
          streamId: companion.streamId,
          answer: answer,
          content: text,
          carriedSources: carried,
        ),
      );
    } on Object catch (error, stackTrace) {
      companion.blocksInFlight = false;
      if (!_disposed && !_blockParser.isClosed) {
        DebugLogger.error(
          'turn-companion-blocks-parse-failed',
          scope: 'daemon/turns',
          error: error,
          stackTrace: stackTrace,
        );
        if (!companion.finished &&
            !turn.finished &&
            !turn.expiring &&
            !session.scope.isDisposed &&
            companion.blocksReschedule) {
          companion.blocksReschedule = false;
          _scheduleCompanionBlocks(session, turn, id);
        }
      }
      return;
    }
    companion.blocksInFlight = false;
    if (_disposed ||
        companion.finished ||
        turn.finished ||
        turn.expiring ||
        session.scope.isDisposed) {
      return;
    }
    if (parsed.closedPrefix case final prefix?) {
      companion.closedPrefix = prefix;
    }
    if (companion.blocksEpoch != epoch) {
      if (companion.blocksReschedule) {
        companion.blocksReschedule = false;
        _scheduleCompanionBlocks(session, turn, id);
      }
      return;
    }
    companion.lastBlocks = parsed.blocks;
    companion.lastArtifacts = parsed.artifacts;
    companion.parsedText = text;
    companion.parsedBlockInputs = blockInputs;
    companion.parsedFinished = false;
    companion.hasParsedBlocks = true;
    _events.emit(
      ConduitEventSpecs.turnBlocks,
      TurnBlocks(
        chatId: turn.chatId,
        messageId: id,
        openWebUiLinks: _openWebUiLinks(session, turn, id),
        blocks: parsed.blocks,
        artifacts: parsed.artifacts,
      ),
      scope: turn.chatId,
    );
    if (companion.blocksReschedule) {
      companion.blocksReschedule = false;
      _scheduleCompanionBlocks(session, turn, id);
    }
  }

  /// Synchronous parse for a turn's final snapshot (reusing the worker's
  /// closed prefix) or a catch-up before any background parse has completed.
  TurnBlocks _blocksSync(
    _ChatSession session,
    _Turn turn, {
    bool finished = false,
  }) {
    final answer = _answerOf(session, turn);
    if (answer != null) {
      turn.blocksEpoch++;
      if (!finished && turn.blocksInFlight) {
        turn.blocksReschedule = true;
      }
      turn.lastBlocks = MessageBlocks.toDtos(
        assistantMessageBlocks(
          answer,
          content: turn.text,
          streaming: finished ? false : null,
          live: turn.closedPrefix?.toStreamingBlocks(),
          carriedSources: _citations(
            session,
            turn,
          ).carriedSources(answer, content: turn.text),
        ),
      );
      turn.lastArtifacts = MessageBlocks.artifacts(turn.text);
      turn.parsedText = turn.text;
      turn.parsedBlockInputs = messageBlockInputsHash(answer);
      turn.hasParsedBlocks = true;
    }
    return _lastBlocks(session, turn);
  }

  void _finish(
    _ChatSession session,
    _Turn turn,
    ChatMessage? answer, {
    String? failure,
  }) {
    if (turn.finished || turn.expiring) return;
    // A comparison's answers that had not ended end with the turn.
    for (final id in turn.companions.keys.toList()) {
      if (turn.companions[id]!.finished) continue;
      final other = _answerOf(session, turn, id);
      _finishCompanion(
        session,
        turn,
        id,
        other,
        failure: failure ?? (other?.isStreaming ?? true ? 'stopped' : null),
      );
    }
    final before = turn.told;
    final told = turn.told = _ownEnd(session, turn, answer, failure: failure);
    final ended = told.end;
    turn.finished = true;
    if (!turn.ended.isCompleted) turn.ended.complete();
    turn.ticker?.cancel();
    session.ended = ended;
    if (!identical(told, before)) _tellOwnEnd(session, turn, ended);
    final failed = ended.failed != null;
    if (hermesSessionOf(turn.chatId) case final sessionId?) {
      _hermes?.setRunning(sessionId, false);
    }
    // Unscoped: every window hears it, whichever chat it shows.
    _remember(turn.messageId);
    _events.emit(
      ConduitEventSpecs.turnFinished,
      TurnFinished(
        chatId: turn.chatId,
        messageId: turn.messageId,
        ok: !failed,
        code: failed ? ConduitErrorCodes.serverError : null,
      ),
    );
    final settling = _settleTurn(session, turn, answer, failed: failed);
    session.settling = settling;
    unawaited(
      settling.whenComplete(() {
        if (identical(session.settling, settling)) session.settling = null;
      }),
    );
  }

  /// The connection Hermes chat [conversation] of [sessionId] is on, by its
  /// identity; null where it does not say.
  static String? _hermesConnectionOf(
    Conversation? conversation,
    String sessionId,
  ) {
    if (conversation?.metadata['hermesSessionId'] != sessionId) return null;
    final identity =
        conversation?.metadata[kHermesConnectionIdentityMetadataKey];
    return identity is String ? identity : null;
  }

  /// After the turn: makes sure the stored copy has its answer, if not
  /// [failed], tells every window, and lets the scope go once unneeded.
  Future<void> _settle(
    _ChatSession session,
    _Turn turn, {
    required bool failed,
    int? asOf,
  }) async {
    // The account the turn ran under, before the wait for its send.
    final switches = asOf ?? _container.read(accountSwitchCountProvider);
    // A direct or Hermes send settles once its answer is stored. This
    // turn's own send: a queued message may already have put its own in
    // [session.pending], and it waits for this settle to start.
    try {
      await turn.pending?.sending;
    } on Object {
      // Reported with the turn.
    }
    if (session.root) {
      // The app stores and syncs its own open chat; `chats.get` reads it
      // from the app while it is open.
      if (hermesSessionOf(turn.chatId) case final sessionId?) {
        _hermes?.forget(
          sessionId,
          connection: _hermesConnectionOf(
            _container.read(activeConversationProvider),
            sessionId,
          ),
        );
        _hermes?.announceSessions();
      }
      _announce(turn.chatId);
      if (turn.pending != null && identical(session.pending, turn.pending)) {
        session.pending = null;
      }
      return;
    }
    final chatId = session.scope.isDisposed
        ? turn.chatId
        : (session.scope.conversation?.id ?? turn.chatId);
    if (temporary.contains(chatId) ||
        (TemporaryChats.isTemporary(chatId) &&
            hermesSessionOf(chatId) == null &&
            !session.scope.isDisposed &&
            _isTemporaryConversation(session.scope.conversation))) {
      if (!session.scope.isDisposed) {
        temporary.replace(
          chatId,
          session.scope.messages,
          chat: session.scope.conversation,
        );
      }
      _announce(chatId);
    } else if (hermesSessionOf(chatId) case final sessionId?) {
      final conversation = session.scope.isDisposed
          ? null
          : session.scope.conversation;
      _hermes?.forget(
        sessionId,
        latest: conversation == null ? null : session.scope.messages,
        connection: _hermesConnectionOf(conversation, sessionId),
      );
      _hermes?.announceSessions();
      _announce(chatId);
    } else if (_storedLocally(session, chatId)) {
      _container.invalidate(loadConversationProvider(chatId));
      _announce(chatId);
    } else {
      await _announceWhenSynced(
        () => session.scope.isDisposed
            ? turn.chatId
            : (session.scope.conversation?.id ?? turn.chatId),
        answerId: failed ? null : turn.messageId,
        switches: switches,
      );
    }
    // Only this turn's: a queued send installed meanwhile keeps its own,
    // so it is still announced, streams and can be stopped.
    if (turn.pending != null && identical(session.pending, turn.pending)) {
      session.pending = null;
    }
    _scheduleLinger(session);
  }

  bool _storedLocally(_ChatSession session, String chatId) {
    if (chatId.startsWith('direct-local:')) return true;
    final conversation = session.scope.isDisposed
        ? null
        : session.scope.conversation;
    return chatStorageKindOf(conversation) == ChatStorageKind.directLocal;
  }

  static bool _isTemporaryConversation(Conversation? conversation) =>
      TemporaryChats.isUnstored(conversation);

  void _scheduleLinger(_ChatSession session, {Duration? linger}) {
    session.linger?.cancel();
    if (session.scope.isDisposed) return;
    // The app's open chat has no linger: its session lasts while it follows
    // the chat the app has open, which a send that made no chat ends.
    if (session.root) {
      _reconcileAppChat();
      return;
    }
    session.linger = Timer(linger ?? lingerAfterTurn, () {
      if (session.holds > 0) return;
      final turn = session.turn;
      if (turn != null && !turn.finished) return;
      if (session.pending != null) return;
      // Queued messages live in the scope until they have gone out.
      if (_queued(session)) return;
      // So do answers waiting in the outbox: once one goes out, it streams
      // here and the windows follow it.
      final chatId = session.chatId;
      if (chatId != null && (_queuedCompletions?.hasQueued(chatId) ?? false)) {
        return;
      }
      // A question the server holds: its answer comes, under new ids, on this
      // scope's socket (`chat:reload`) once the reply before it ends. The
      // scope waits for it while a window shows the chat, and for at most
      // [heldOpenLimit] otherwise; it lingers again once its transcript has
      // that answer ([_project]).
      if (session.scope.messages.lastOrNull?.isHeldByServer ?? false) {
        final since = session.heldSince ??= _now();
        final left = heldOpenLimit - _now().difference(since);
        if (left > Duration.zero ||
            (chatId != null && _events.watches(chatId))) {
          _waitForHeld(session, left > Duration.zero ? left : heldOpenLimit);
          return;
        }
      }
      _close(session);
    });
  }

  /// Looks at [session] again after [wait] ([_scheduleLinger]), unless the
  /// held question's answer has come by then. Its linger is over already: a
  /// second one would keep the scope past [heldOpenLimit].
  void _waitForHeld(_ChatSession session, Duration wait) {
    final token = session.heldWait = Object();
    unawaited(
      _pause(wait).then((_) {
        if (!identical(session.heldWait, token)) return;
        if (session.scope.isDisposed) return;
        _scheduleLinger(session, linger: Duration.zero);
      }),
    );
  }

  // ---------------------------------------------------------------------------
  // Approvals the screen would show
  // ---------------------------------------------------------------------------

  void _hostApprovals(_ChatSession session, _Turn turn, ChatMessage answer) {
    final mcp = answer.metadata?[kDirectMcpApprovalMetadataKey];
    if (mcp is Map && mcp['state'] == 'pending') {
      final id = mcp['id']?.toString() ?? '';
      if (id.isNotEmpty &&
          _container.read(directRunRegistryProvider).hasLiveMcpApproval(id) &&
          session.asked.add(id)) {
        unawaited(
          _answerMcpApproval(
            id: id,
            until: _mcpApprovalEnds(id, turn),
            chatId: session.chatId,
            serverName: mcp['serverName']?.toString() ?? '',
            toolName: mcp['toolName']?.toString() ?? '',
            argumentsJson: mcp['arguments']?.toString() ?? '{}',
          ),
        );
      }
    }
    final toolPrompt = findPendingOpenWebUiToolPrompt(<ChatMessage>[answer]);
    final promptChat = session.chatId;
    if (toolPrompt != null &&
        promptChat != null &&
        session.asked.add('openwebui:${toolPrompt.callId}')) {
      // Docked above the chat's composer until answered there (or on
      // another device).
      _chatPrompts?.offerStored(promptChat, toolPrompt, by: session);
    }
    if (promptChat != null) {
      _chatPrompts?.settleAnswered(promptChat, <ChatMessage>[answer]);
    }
    final hermes = pendingHermesApprovalOf(session.scope.container, answer);
    if (hermes != null &&
        session.scope.conversation != null &&
        session.asked.add('hermes:${hermes.promptKey}')) {
      // The next prompt of a run is also all that tells the last one is gone.
      final before = session.hermesApprovalGone;
      if (before != null && !before.isCompleted) before.complete();
      final gone = session.hermesApprovalGone = Completer<void>();
      unawaited(_answerHermesApproval(session, turn, hermes, gone));
    }
    // A clarify form, a sudo password, a secret or an MCP set-up the agent
    // waits on, docked above the composer until answered (or gone).
    final conversation = session.scope.conversation;
    final cards = hermesCards;
    if (cards != null && conversation != null && promptChat != null) {
      cards.project(
        promptChat,
        session.scope.container,
        conversation.id,
        answer,
      );
    }
    _hostLibreChatPause(session, answer);
  }

  /// Takes back, now, the card of the LibreChat pause [session]'s turn
  /// waits on: Stop ends the pause at the press, though the server holds the
  /// run until its aborted frame comes.
  void _withdrawLibreChatPause(_ChatSession session) {
    final waiting = session.libreChatPause;
    session.libreChatPause = null;
    waiting?.withdraw();
  }

  /// Puts what a LibreChat run paused on to the windows and resumes it
  /// ([answerLibreChatPause]), for the turn writing [messageId].
  Future<void> _answerLibreChatAction(
    _ChatSession session,
    String messageId,
    LibreChatPendingAction action,
  ) async {
    final scope = session.scope;
    final turn = session.turn;
    if (turn == null) return;
    // The pause is the account's that was in charge when it arrived: its
    // card goes as soon as another account takes charge, and no answer to
    // it is sent under that one.
    final account = AccountScope.capture(_container);
    final gone = Completer<void>();
    void leave() {
      if (!gone.isCompleted) gone.complete();
    }

    final switches = _container.listen<int>(
      accountSwitchCountProvider,
      (_, _) => leave(),
    );
    unawaited(turn.ended.future.then((_) => leave(), onError: (_) => leave()));
    // Read where it is used: the chat the card is shown in, and taken back
    // from, is the chat's id as it is then.
    String chatId() => session.chatId ?? turn.chatId;
    final pausedIn = chatId();
    final pause = (
      messageId: messageId,
      actionId: action.actionId,
      withdraw: () {
        for (final id in {pausedIn, chatId()}) {
          _uiRequests?.withdrawLibreChatCards(id);
        }
        leave();
      },
    );
    session.libreChatPause = pause;
    // The turn that asked still runs, and still waits on this pause: a card
    // answered later touches no newer reply in the chat.
    bool asking() =>
        account.isCurrent &&
        !turn.finished &&
        !turn.stopped &&
        identical(session.turn, turn) &&
        !scope.isDisposed &&
        libreChatPendingActionFor(scope.container, messageId)?.actionId ==
            action.actionId;
    try {
      await answerLibreChatPause(
        action,
        windows: _uiRequests,
        chatId: chatId,
        asking: asking,
        until: gone.future,
        resume: ({decisions, answers}) {
          account.require('the LibreChat pause is answered');
          return resolveLibreChatPendingAction(
            scope.container,
            messageId, action.actionId,
            decisions: decisions,
            answers: answers,
          );
        },
      );
    } finally {
      switches.close();
      leave();
      if (session.libreChatPause?.actionId == pause.actionId) {
        session.libreChatPause = null;
      }
    }
  }

  /// When the Direct MCP approval [id] is over without a window's answer:
  /// [turn] ended (stopped, failed), or the registry no longer holds it.
  Future<void> _mcpApprovalEnds(String id, _Turn turn) {
    final registry = _container.read(directRunRegistryProvider);
    final released = registry.mcpApprovalRevisions
        .firstWhere((_) => !registry.hasLiveMcpApproval(id))
        // The registry closed: the approval went with it.
        .then<void>((_) {}, onError: (_) {});
    return Future.any(<Future<void>>[turn.ended.future, released]);
  }

  Future<void> _answerMcpApproval({
    required String id,
    required Future<void> until,
    required String? chatId,
    required String serverName,
    required String toolName,
    required String argumentsJson,
  }) async {
    final registry = _container.read(directRunRegistryProvider);
    final ask = _uiRequests;
    final choice = ask == null
        ? 'deny'
        : await ask.askMcpApproval(
            serverName: serverName,
            toolName: toolName,
            argumentsJson: argumentsJson,
            chatId: chatId,
            timeout: kDirectToolApprovalTimeout,
            until: until,
          );
    try {
      await _decideMcpApproval(id, choice);
    } on Object catch (error, stackTrace) {
      DebugLogger.error(
        'mcp-approval-failed',
        scope: 'daemon/turns',
        error: error,
        stackTrace: stackTrace,
      );
      registry.resolveMcpApprovalById(id, DirectToolApprovalDecision.deny);
    }
  }

  /// Puts a prompt Open WebUI raised over the socket, and the core holds
  /// for the chat, to the windows: a confirmation, or questions for the
  /// user. Its card goes once the core lets go of it (answered here,
  /// timed out, or cancelled by the server).
  void _hostLivePrompt(
    _ChatSession session,
    OpenWebUiLivePromptState? previous,
    OpenWebUiLivePromptState? next,
  ) {
    final prompts = _chatPrompts;
    if (prompts == null) return;
    if (previous != null &&
        (next == null || next.prompt.identity != previous.prompt.identity)) {
      prompts.withdraw(
        session.chatId ?? previous.conversationId,
        previous.prompt.identity,
      );
    }
    if (next == null || session.scope.isDisposed) return;
    final identity = next.prompt.identity;
    final kind = next.prompt.kind;
    final scope = session.scope;
    OpenWebUiLivePromptNotifier? notifier() => scope.isDisposed
        ? null
        : scope.container.read(openWebUiLivePromptProvider.notifier);
    prompts.offerLive(
      session.chatId ?? next.conversationId,
      next.prompt,
      onAnswer: (answers) => notifier()?.answer(identity, answers),
      onDecide: (approved) {
        final live = notifier();
        if (live == null) return;
        if (kind == OpenWebUiComposerPromptKind.confirmation) {
          live.decide(identity, approved);
        } else {
          // Questions declined.
          live.cancel();
        }
      },
      onElicit: (response) =>
          notifier()?.respondElicitation(identity, response),
      by: session,
    );
  }

  /// The prompt Open WebUI saved in [chatId]'s stored answer (a tool
  /// approval, `ask_user` in a saved chat, a coding agent's request), as a
  /// chat opened later finds it: from its open scope, else its stored
  /// transcript. None for a chat this server does not store.
  Future<OpenWebUiPendingToolPrompt?> storedPrompt(String chatId) async {
    if (_moved(chatId) case final moved?) chatId = await moved;
    if (temporary.contains(chatId) || hermesSessionOf(chatId) != null) {
      return null;
    }
    final open = _sessions
        .where((s) => !s.scope.isDisposed && s.chatId == chatId)
        .firstOrNull;
    final Conversation? conversation;
    final List<ChatMessage> messages;
    if (open != null) {
      conversation = open.scope.conversation;
      messages = open.scope.messages;
    } else {
      try {
        conversation = await readStoredChat(_container, chatId);
      } on Object {
        return null;
      }
      messages = conversation.messages;
    }
    if (conversation == null ||
        !conversationUsesOpenWebUiStorage(conversation) ||
        isTemporaryChat(conversation.id)) {
      return null;
    }
    return findPendingOpenWebUiToolPrompt(messages);
  }

  /// Answers [pending], a prompt saved in [chatId]'s answer: the server
  /// resolves the tool call, and the answer goes on where it stopped, as a
  /// turn of its own (the windows see it stream again).
  Future<void> resolveStoredPrompt(
    String chatId,
    OpenWebUiPendingToolPrompt pending,
    OpenWebUiToolCallAction action,
    Map<String, dynamic>? answers,
  ) async {
    final account = AccountScope.capture(_container);
    if (_moved(chatId) case final moved?) chatId = await moved;
    final session = await _sessionFor(chatId, account: account);
    _Claim? claim;
    try {
      final running = session.turn;
      if (running != null &&
          !running.finished &&
          running.messageId == pending.messageId) {
        // A coding agent waits on its card inside the turn still running:
        // the server hands that turn the answer and it goes on, so nothing
        // new is started and the busy check does not apply.
        await resolvePersistedOpenWebUiPrompt(
          _actOn(session),
          ownerConversationId: session.chatId ?? chatId,
          pending: pending,
          action: action,
          answers: answers,
          isMounted: () => !session.scope.isDisposed,
        );
        return;
      }
      claim = await _requireIdle(session);
      final answer = session.scope.messages
          .where((m) => m.id == pending.messageId)
          .lastOrNull;
      if (answer == null) {
        throw const RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'the answer that asked is no longer in that chat',
        );
      }
      await _run(
        session,
        account: account,
        refuseIfBusy: true,
        modelId: answer.model ?? '',
        userMessageId: null,
        assistantMessageId: pending.messageId,
        start: (_) => resolvePersistedOpenWebUiPrompt(
          session.scope.container,
          ownerConversationId: session.chatId ?? chatId,
          pending: pending,
          action: action,
          answers: answers,
          isMounted: () => !session.scope.isDisposed,
        ),
      );
    } finally {
      claim?.end();
      _release(session);
    }
  }

  void _showTerminalFile(_ChatSession session, TerminalFileRequest? request) {
    final chatId = session.chatId;
    final path = request?.path.trim() ?? '';
    if (chatId == null || path.isEmpty) return;
    _events.emit(
      ConduitEventSpecs.terminalDisplayFile,
      // The page a model named for a PDF: the window opens it there.
      TerminalDisplayFile(
        chatId: chatId,
        path: path,
        page: request?.page,
        modelId: request?.modelId,
      ),
      scope: chatId,
    );
  }

  Future<void> _answerHermesApproval(
    _ChatSession session,
    _Turn turn,
    HermesPendingApproval approval,
    Completer<void> gone,
  ) async {
    final ask = _uiRequests;
    // Nothing waits on the answer once its run is over, or the prompt gone.
    final until = Future.any<void>([turn.ended.future, gone.future]);
    bool over() =>
        session.scope.isDisposed || turn.finished || gone.isCompleted;
    Map<String, String>? heldBack;
    while (true) {
      final choice = ask == null
          ? 'deny'
          : await ask.askHermesApproval(
              summary: approval.summary ?? '',
              chatId: session.chatId,
              choices: OpenChatApprovals._hermesApprovalChoices(approval),
              cost: OpenChatApprovals._hermesApprovalCost(approval),
              approvalKind: approval.kind,
              access: approval.access,
              heldBack: heldBack,
              until: until,
            );
      if (choice == null || over()) return;
      final sent = await sentOrHeldBack(
        () => resolveHermesApproval(
          session.scope.container,
          approval,
          choice: choice,
        ),
      );
      if (sent.told == true) return;
      DebugLogger.warning('hermes-approval-not-taken', scope: 'daemon/turns');
      heldBack = sent.heldBack;
      // Asked again only for an answer Tailscale held back.
      if (heldBack == null || ask == null || over()) return;
    }
  }

  // ---------------------------------------------------------------------------
  // Scopes
  // ---------------------------------------------------------------------------

  /// The id a request's chat goes by now, when it names one by the `local:`
  /// id it had before the server stored it ([movedChatId]): replaced as the
  /// request comes in, so all it does is under the current id. Null for no
  /// chat, a temporary one, or one that cannot have moved.
  Future<String>? _moved(String? chatId) =>
      chatId == null || temporary.contains(chatId)
      ? null
      : movedChatId(_container, chatId);

  _ChatSession? _sessionOf(String chatId) {
    _ChatSession? found;
    for (final session in _sessions) {
      if (session.chatId != chatId) continue;
      // A scope still answering in a chat that has since become the app's
      // open chat publishes that answer, and is stopped, until it ends; the
      // app's session ([_appChat], first) takes the chat's turns after it.
      if (!session.root && _busy(session)) return session;
      found ??= session;
    }
    return found;
  }

  /// Whether a session other than [root] is telling answer [answerId] in
  /// [chatId] now, or is about to: one answer is told by one session.
  bool _publishedElsewhere(_ChatSession root, String chatId, String answerId) {
    for (final other in _sessions) {
      if (identical(other, root) || other.chatId != chatId) continue;
      final turn = other.turn;
      if (turn != null && !turn.finished && turn.answers.contains(answerId)) {
        return true;
      }
      if (other.pending?.assistantMessageId == answerId) return true;
    }
    return false;
  }

  /// [chatId]'s scope, opened with the chat in it; a new one for a new chat.
  /// A temporary chat the user deleted is answered no more.
  void _refuseDeleted(String? chatId) {
    if (chatId != null && temporary.isDeleted(chatId)) throw _gone(chatId);
  }

  static RpcError _gone(String chatId) => RpcError(
    code: ConduitErrorCodes.notFound,
    debugMessage: 'chat $chatId is no longer kept',
  );

  /// [account]: the account the request began under, captured at its entry
  /// (now, when not given).
  ///
  /// A chat that moved to its server id while the request waited (for the
  /// model, the backend) is the chat it became: settled here, after the
  /// last wait, so the caller reads the chat's id from the session from
  /// then on. Not for [follow] false: a hold released by the id it was
  /// taken under.
  Future<_ChatSession> _sessionFor(
    String? chatId, {
    AccountScope? account,
    bool follow = true,
    bool openChat = false,
  }) async {
    account ??= AccountScope.capture(_container);
    if (_disposed) {
      throw const RpcError(
        code: ConduitErrorCodes.shuttingDown,
        debugMessage: 'the daemon is stopping',
      );
    }
    // Whatever the caller waited for before this (a model, the backend),
    // an open chat too is handed only to the account that asked.
    account.require('the chat was asked for');
    if (follow) {
      if (_moved(chatId) case final moved?) chatId = await moved;
    }
    _refuseDeleted(chatId);
    // A send for the app's open chat takes it only while it is the chat the
    // send was asked for: the app may have opened another during the
    // request's waits, whatever still answers in the one it left.
    if (openChat) _requireAppChat(chatId);
    // A scope still busy in the chat (a send on its way, an answer told)
    // keeps the chat's requests until it is done, whether or not the app has
    // since opened the chat: one chat, one turn at a time.
    if (chatId != null) {
      final busy = _sessionOf(chatId);
      if (busy != null && !busy.root && _busy(busy)) {
        // A send for the app's open chat runs in the app's chat or not at
        // all: refused here as the scope itself would refuse it, so it can
        // never start in the scope should that go idle first.
        if (openChat) {
          throw const RpcError(
            code: ConduitErrorCodes.conflict,
            args: <String, String>{'reason': 'generating'},
            debugMessage: 'that chat is already generating',
          );
        }
        busy.linger?.cancel();
        busy.holds++;
        return busy;
      }
    }
    // The app's open chat is the app's: never a copy in a scope.
    if (openChat || (chatId != null && chatId == _appChatId())) {
      return _holdAppChat();
    }
    if (chatId == null) return _openSession(null, account);
    final existing = _sessionOf(chatId);
    if (existing != null) {
      // Held by this request until it has started its turn or failed.
      existing.linger?.cancel();
      existing.holds++;
      return existing;
    }
    // Another request is opening this chat, for the account still in
    // charge: one scope, held by both, so a window and a change to the chat
    // (a restore) act on the same copy. One opened for an account no longer
    // in charge is never joined: its outcome is that account's.
    if (_opening[chatId] case final opening? when opening.account.isCurrent) {
      final _ChatSession session;
      try {
        session = await opening.open;
      } on Object {
        // Refused for the opener's account, gone since: this request, of
        // the account in charge now, opens the chat itself. Any other
        // failure (the chat could not be read) is this request's too.
        if (!opening.account.isCurrent && account.isCurrent) {
          return _sessionFor(chatId, account: account, follow: false);
        }
        rethrow;
      }
      account.require('the chat opened');
      if (session.scope.isDisposed) {
        return _sessionFor(chatId, account: account, follow: false);
      }
      session.linger?.cancel();
      session.holds++;
      return session;
    }
    final open = _openSession(chatId, account);
    final opening = (open: open, account: account);
    _opening[chatId] = opening;
    try {
      return await open;
    } finally {
      if (identical(_opening[chatId], opening)) _opening.remove(chatId);
    }
  }

  /// Chats a scope is being opened for now, by the id they were asked by,
  /// with the account each is opened for.
  final Map<String, ({Future<_ChatSession> open, AccountScope account})>
  _opening = <String, ({Future<_ChatSession> open, AccountScope account})>{};

  /// Opens [chatId]'s scope ([_sessionFor]), held once by the caller.
  Future<_ChatSession> _openSession(
    String? chatId,
    AccountScope account,
  ) async {
    // Loaded under one account, a chat is not opened under the next: an
    // account change while it loads closes only the sessions already open.
    final Conversation? conversation;
    try {
      conversation = chatId == null ? null : await _conversation(chatId);
    } on Object {
      account.require('the chat opened');
      rethrow;
    }
    account.require('the chat opened');
    late final _ChatSession session;
    final scope = ChatSessionScope.open(
      _container,
      isShown: () => switch (session.chatId) {
        final id? => _events.watches(id),
        null => false,
      },
      overrides: <Override>[
        // What is said in a voice call goes out through [_run] too, so the
        // windows see it stream into the chat like a typed message.
        chatVoiceSendProvider.overrideWithValue(
          (
            ref,
            text, {
            toolIds,
            contextAttachments,
            isVoiceMode = false,
            voice,
            onAssistantPlaceholderCreated,
            agreed,
          }) => _voiceSend(
            session,
            text,
            toolIds: toolIds,
            contextAttachments: contextAttachments,
            isVoiceMode: isVoiceMode,
            voice: voice,
            onAssistantPlaceholderCreated: onAssistantPlaceholderCreated,
            agreed: agreed,
          ),
        ),
        // A batch of queued messages goes out through [_run], so it is
        // followed and published like a turn a window started.
        chatDraftQueueSendProvider.overrideWithValue(
          (
            ref,
            text,
            fileIds, {
            required attachmentStates,
            toolIds,
            contextAttachments,
            onAssistantPlaceholderCreated,
            onCommitted,
            agreed,
          }) => _queuedSend(
            session,
            text,
            fileIds,
            attachmentStates: attachmentStates,
            toolIds: toolIds,
            contextAttachments: contextAttachments,
            onAssistantPlaceholderCreated: onAssistantPlaceholderCreated,
            onCommitted: onCommitted,
            agreed: agreed,
          ),
        ),
        // ...once the chat has settled after the answer before it, with the
        // composer free meanwhile: the core's turn gate, strict here (this
        // chat reads the stored copy, whose pulls replace the transcript),
        // over this session's turns, stored copy and holds.
        chatTurnGateSettingsProvider.overrideWithValue(
          ChatTurnGateSettings.strict.withClock(
            now: _now,
            pause: _ownClock ? _pause : null,
          ),
        ),
        chatTurnHostHoldsProvider.overrideWithValue(
          _SessionHolds(() => session),
        ),
        // Words the core gives this chat's composer (Hermes' prefill)
        // belong to this chat, not to whichever one a phone would show:
        // each scope has its own, sent to the chat's windows
        // (`composer.insertText`).
        composerTextInsertionProvider.overrideWith(
          ComposerTextInsertionNotifier.new,
        ),
        ...?_scopeOverrides?.call(),
      ],
    );
    session = _ChatSession(scope, requestedChatId: chatId)..holds = 1;
    _followAccountTerminal(scope.container);
    _sessions = <_ChatSession>[..._sessions, session];
    session.subscriptions.addAll(<ProviderSubscription<Object?>>[
      scope.container.listen<List<ChatMessage>>(
        chatMessagesProvider,
        (_, _) => _project(session),
      ),
      scope.container.listen<ComposerTextInsertion?>(
        composerTextInsertionProvider,
        (_, next) => _insertText(session, next),
      ),
      // The chat's folder may fix its machine, known once the folder's
      // settings have been read.
      scope.container.listen<FolderMachine?>(
        chatFolderMachineProvider,
        (_, _) => _followAccountTerminal(scope.container),
      ),
      // The messages queued behind the answer, and whether one may be. The
      // chat's own queue, which [_queueState] reads, not the list it follows:
      // told of that list first, it would read the queue as it was before.
      scope.container.listen<ChatDraftQueue?>(
        activeChatDraftQueueProvider,
        (_, _) => _publishQueue(session),
      ),
      scope.container.listen<bool>(
        chatDraftQueueOfferProvider,
        (_, _) => _publishQueue(session),
      ),
      scope.container.listen<List<QueuedDraftAttachment>>(
        queuedDraftAttachmentsProvider,
        (_, _) => _publishQueue(session),
      ),
      scope.container.listen<ComposerBusyFacts>(
        composerBusyFactsProvider,
        (_, _) => _publishQueue(session),
      ),
      scope.container.listen<Conversation?>(activeConversationProvider, (
        previous,
        next,
      ) {
        _onConversation(session, previous, next);
        // A new chat's id can arrive after its answer has started.
        _project(session);
      }),
      // A question or confirmation Open WebUI raised mid-turn.
      scope.container.listen<OpenWebUiLivePromptState?>(
        openWebUiLivePromptProvider,
        (previous, next) => _hostLivePrompt(session, previous, next),
      ),
      // A file the model's terminal tool asked to show.
      scope.container.listen<TerminalFileRequest?>(
        terminalDisplayFileProvider,
        (_, next) => _showTerminalFile(session, next),
      ),
    ]);
    if (conversation != null) {
      if (hermesSessionOf(conversation.id) case final sessionId?) {
        scope.container
            .read(hermesActiveSessionProvider.notifier)
            .set(sessionId);
      }
      scope.container
          .read(activeConversationProvider.notifier)
          .set(conversation);
    }
    return session;
  }

  /// The chat [chatId] names, as a turn in it would read it: as a session
  /// open on it shows it, else as a scope opens it ([_conversation]) -- a
  /// temporary chat, a native Hermes session, or the core's stored chat.
  /// Throws when it cannot be read.
  Future<Conversation> readChat(String chatId) async {
    // A deleted temporary chat's scope may still be open: it is gone.
    _refuseDeleted(chatId);
    final open = _sessionOf(chatId);
    if (open != null && !open.scope.isDisposed) {
      final shown = open.scope.container.read(activeConversationProvider);
      if (shown != null && shown.id == chatId) return shown;
    }
    return _conversation(chatId);
  }

  /// The conversation [chatId] names, as a scope opens it.
  Future<Conversation> _conversation(String chatId) async {
    if (temporary.contains(chatId)) {
      final folderId = await temporary.folderOf(_container, chatId);
      // Deleted meanwhile, or forgotten with its account.
      if (!temporary.contains(chatId)) throw _gone(chatId);
      final messages = temporary.transcript(chatId);
      final now = DateTime.now();
      final chat =
          temporary.conversation(chatId) ??
          Conversation(
            id: chatId,
            title: '',
            createdAt: now,
            updatedAt: now,
            messages: messages,
          );
      return chat.copyWith(
        // Without it the core takes the chat for the account's, and closes
        // it when none is signed in: the next message would start another. In
        // an account's chat it says that a Direct or Apple model was asked
        // last, which the server has not been sent.
        metadata: <String, dynamic>{
          ...chat.metadata,
          if (temporary.ownerOf(chatId, messages) == ChatOwner.device)
            'backend': kDirectTransport,
        },
        title: messages.isEmpty ? '' : messages.first.content.split('\n').first,
        folderId: folderId,
      );
    }
    if (hermesSessionOf(chatId) case final sessionId?) {
      final hermes = _hermes;
      if (hermes == null) {
        throw const RpcError(
          code: ConduitErrorCodes.daemonUnavailable,
          debugMessage: 'the core is not up yet',
        );
      }
      final other = await hermes.elsewhere(sessionId);
      final identity = other?.connection ?? hermes.connection.identity;
      final messages =
          other?.messages ?? await hermes.transcript(sessionId, reload: true);
      final now = DateTime.now();
      return markNativeHermesConversation(
        Conversation(
          id: chatId,
          title: other?.title ?? await hermes.titleOf(sessionId) ?? '',
          createdAt: now,
          updatedAt: now,
          messages: messages,
          metadata: <String, dynamic>{
            'backend': 'hermes',
            'hermesSessionId': sessionId,
            kHermesConnectionIdentityMetadataKey: ?identity,
            // A Bot Chat runs as its bot, as the phone opens it.
            ...other?.metadata ?? hermes.chatMetadata(sessionId),
          },
        ),
      );
    }
    try {
      return await readStoredChat(_container, chatId);
    } on RpcError {
      rethrow;
    } on Object catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        args: <String, String>{'chatId': chatId},
        debugMessage: 'could not open that chat: $error',
      );
    }
  }

  void _onConversation(
    _ChatSession session,
    Conversation? previous,
    Conversation? next,
  ) {
    final turn = session.turn;
    if (next != null && turn != null && !turn.finished) {
      // A chat's id can change under a running turn: a `local:` id replaced
      // by the server's. The windows follow the chat (`route.remap`), so
      // the turn publishes under the new id from then on.
      turn.chatId = next.id;
    }
    if (!session.root &&
        previous != null &&
        next != null &&
        previous.id != next.id &&
        isActiveConversationInPlaceRemap(
          session.scope.container,
          previous.id,
          next.id,
        ) &&
        _changedBetweenLocalIds(previous.id, next.id)) {
      // A Hermes answer continued in another session, or a temporary chat
      // under another id: what the sync engine does not announce. The windows
      // move before anything is published under the new id, so they hear the
      // rest of the answer there. The turn already names the new id (above): a window that
      // subscribes as it hears this is caught up under that id. (The app's
      // own open chat is announced from [_onAppChat].)
      if (session.requestedChatId == previous.id) {
        session.requestedChatId = next.id;
      }
      _goesOnAs(session, previous, next);
      _events.emit(
        ConduitEventSpecs.routeRemap,
        RouteRemap(fromId: previous.id, toId: next.id),
      );
    }
    // The server titles a new chat, or tags it, after the answer.
    if (previous != null &&
        next != null &&
        previous.id == next.id &&
        (previous.title != next.title ||
            !_sameTags(previous.tags, next.tags))) {
      _announce(next.id);
    }
    // A tool updated the chat's task checklist: the running turn's next
    // frame carries it, or the windows fetch the chat again.
    if (previous != null &&
        next != null &&
        previous.id == next.id &&
        !_deepEquality.equals(
          previous.metadata[kOpenWebUiTasksMetadataKey],
          next.metadata[kOpenWebUiTasksMetadataKey],
        )) {
      if (turn != null && !turn.quiet) {
        turn.blocksDirty = true;
      } else {
        _announce(next.id);
      }
    }
  }

  static const DeepCollectionEquality _deepEquality = DeepCollectionEquality();

  static bool _sameTags(List<String> a, List<String> b) =>
      a.length == b.length && a.toSet().containsAll(b);

  void _followRemap(String fromId, String toId) {
    _chatPrompts?.remap(fromId, toId);
    // A continuation preparing in the chat: a Stop under the new id finds it.
    if (_continueAsks.remove(fromId) case final ask?) {
      _continueAsks[toId] = ask;
    }
    for (final session in _sessions) {
      if (session.turn case final turn? when turn.chatId == fromId) {
        turn.chatId = toId;
      }
      if (session.requestedChatId == fromId) session.requestedChatId = toId;
    }
  }

  /// Lets go of [session] for a request that has started its turn, or failed
  /// to; it lingers from then on as any finished chat does.
  void _release(_ChatSession session) {
    if (session.holds > 0) session.holds--;
    if (session.holds > 0 || session.scope.isDisposed) return;
    final turn = session.turn;
    final running = turn != null && !turn.finished;
    if (!running && session.pending == null) _scheduleLinger(session);
  }

  /// [afterRead]: closed from a provider listener ([_closeEndedBy]), which runs
  /// inside the read that noticed the change; what the close reads is read
  /// now, and only the scope's container waits for that read to finish.
  void _close(_ChatSession session, {bool afterRead = false}) {
    session.linger?.cancel();
    if (identical(_appChat, session)) _appChat = null;
    _releasePrompts(session);
    _releaseAppApprovals(session);
    final turn = session.turn;
    // The app's answer runs on, followed no more: nothing of it is sent or
    // settled from here.
    if (session.root && turn != null && !turn.finished) {
      turn.finished = true;
      if (!turn.ended.isCompleted) turn.ended.complete();
    }
    if (turn != null) {
      turn.ticker?.cancel();
      turn.blocksEpoch++;
      _blockParser.releaseStream(turn.streamId);
      for (final companion in turn.companions.values) {
        companion.blocksEpoch++;
        _blockParser.releaseStream(companion.streamId);
      }
    }
    for (final subscription in session.subscriptions) {
      subscription.close();
    }
    session.subscriptions.clear();
    // A temporary chat's transcript lived in the scope; keep it for the next
    // turn and for `chats.get`. The app keeps its own open chat's.
    if (!session.root && !session.scope.isDisposed) {
      final conversation = session.scope.conversation;
      if (conversation != null && _isTemporaryConversation(conversation)) {
        if (session.forgetsTemporary) {
          temporary.forget(conversation.id);
        } else {
          temporary.replace(
            conversation.id,
            session.scope.messages,
            chat: conversation,
          );
        }
      }
    }
    if (afterRead) {
      session.scope.disposeAfterRead();
    } else {
      session.scope.dispose();
    }
    _drop(session);
  }

  void _drop(_ChatSession session) {
    _sessions = <_ChatSession>[
      for (final open in _sessions)
        if (!identical(open, session)) open,
    ];
    // A call in the app's own open chat runs in the root, which goes on.
    if (!session.root) session.callClosed?.call();
  }

  /// Who owns [session]'s chat ([chatOwnerOf]).
  ChatOwner _ownerOf(_ChatSession session) {
    final conversation = session.scope.isDisposed
        ? null
        : session.scope.conversation;
    if (_isTemporaryConversation(conversation)) {
      return temporary.ownerOf(conversation!.id, session.scope.messages);
    }
    if (session.callNewChat case final call?
        when conversation == null && session.chatId == null) {
      return call.owner;
    }
    return chatOwnerOf(conversation, chatId: session.chatId);
  }

  /// Whether [change] closes [session]'s chat ([accountChangeEndsChat]).
  bool _endedBy(AccountChange change, _ChatSession session) {
    final turn = session.turn;
    return accountChangeEndsChat(
      change,
      _ownerOf(session),
      replyBypassesOpenWebUi:
          turn != null &&
          !turn.finished &&
          !answersThroughAddress(
            running: true,
            sending: false,
            transport: turn.transport,
          ),
    );
  }

  /// The chat lists follow the prompts held here: told of one in a listener
  /// too, so once the refresh it runs in is over.
  void _promptsWait(Set<String> chatIds) {
    final waiting = _container.read(windowPromptChatIdsProvider.notifier);
    unawaited(afterRefresh(_container, () => waiting.replace(chatIds)));
  }

  /// Closes the chats [change] ends. A direct or Hermes answer running in
  /// one is stopped first ([_closeAfterStop]); an Open WebUI one ends here,
  /// its server left to finish it.
  void _closeEndedBy(AccountChange change, {required String reason}) {
    // Another account's prompts are not this one's to answer.
    _chatPrompts?.clear();
    // The app's open chat closes first if its account went ([_onAppChat]).
    _appChatId();
    final ending = <_ChatSession>[
      for (final session in _sessions)
        if (_endedBy(change, session)) session,
    ];
    // One it leaves open goes on under the account now in charge.
    if (_appChat case final open? when !ending.contains(open)) {
      open.account = _accountNow();
    }
    if (ending.isEmpty) return;
    DebugLogger.log(
      'chat-scopes-closed',
      scope: 'daemon/turns',
      data: <String, Object?>{
        'reason': reason,
        'count': ending.length,
        'kept': _sessions.length - ending.length,
      },
    );
    for (final session in ending) {
      // Another session's, or another account's: neither kept for the next,
      // nor written back as the scope closes. A new client for the same
      // session keeps it.
      session.forgetsTemporary = change != AccountChange.openWebUiClient;
      _expirePending(session);
      final turn = session.turn;
      // The app's open chat: its answer is the app's to stop, or not.
      if (session.root) {
        if (turn != null && !turn.finished) _endExpired(session, turn);
        _close(session, afterRead: true);
        continue;
      }
      if (turn != null && !turn.finished && turn.clientOwned) {
        turn.expiring = true;
        // No other turn takes the chat while this one settles.
        _drop(session);
        final closing = _closeAfterStop(session, turn);
        _closing.add(closing);
        unawaited(closing.whenComplete(() => _closing.remove(closing)));
        continue;
      }
      if (turn != null && !turn.finished) _endExpired(session, turn);
      _close(session, afterRead: true);
    }
  }

  /// Forgets the temporary chats [change] ends: one an account owned must
  /// not be read or continued under the next. One kept on this device (a
  /// Direct chat's) stays, as its scope does when one is open.
  void _forgetTemporaryEndedBy(AccountChange change) {
    for (final id in temporary.ids) {
      final open = _sessionOf(id);
      final owner = open != null
          ? _ownerOf(open)
          : temporary.ownerOf(id, temporary.transcript(id));
      if (accountChangeEndsChat(change, owner)) temporary.forget(id);
    }
    temporary.leaveAccount();
  }

  /// Account changes waiting on a stopped answer to settle before their
  /// chat's scope goes.
  final Set<Future<void>> _closing = <Future<void>>{};

  /// Ends [turn], a direct or Hermes answer in a chat an account change
  /// closed: the core's stop ends its run, which stores the words that came
  /// as a finished answer, and only then does the scope go, as the run's own
  /// settling reads it. Out of the listener's read: a scope disposed under
  /// it breaks that read ([ChatSessionScope.disposeAfterRead]).
  Future<void> _closeAfterStop(_ChatSession session, _Turn turn) async {
    await Future<void>.value();
    turn.stopped = true;
    _withdrawLibreChatPause(session);
    await _stopClientRun(session, turn);
    if (!session.scope.isDisposed) _project(session);
    if (!turn.finished) {
      final answer = await _settledAnswer(session, turn);
      if (answer != null && !answer.isStreaming) turn.text = answer.content;
      _endExpired(session, turn);
    }
    _close(session, afterRead: true);
  }

  void _releaseTurnStreams(_Turn turn) {
    turn.blocksEpoch++;
    _blockParser.releaseStream(turn.streamId);
    for (final companion in turn.companions.values) {
      companion.blocksEpoch++;
      _blockParser.releaseStream(companion.streamId);
    }
  }

  /// Tells the windows [turn] ended because its account's session did, with
  /// the words it had.
  void _endExpired(_ChatSession session, _Turn turn) {
    if (turn.finished) return;
    turn.finished = true;
    _releaseTurnStreams(turn);
    if (!turn.ended.isCompleted) turn.ended.complete();
    turn.ticker?.cancel();
    if (hermesSessionOf(turn.chatId) case final sessionId?) {
      _hermes?.setRunning(sessionId, false);
    }
    _remember(turn.messageId);
    _tellExpired(turn);
    _events.emit(
      ConduitEventSpecs.turnFinished,
      TurnFinished(
        chatId: turn.chatId,
        messageId: turn.messageId,
        ok: false,
        code: ConduitErrorCodes.sessionExpired,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // The composer, as the request describes it
  // ---------------------------------------------------------------------------

  /// Sets [scope]'s composer to what this turn asks for. Chosen by hand, so
  /// the core's default-model restore leaves it alone. A switch or list the
  /// request does not name stays as the chat has it.
  ///
  /// In the app's open chat ([appChat]) the composer is the app's, hidden
  /// under a native page that sends through here: its switches, tools,
  /// filters, context and pick stand. The model is set only when the request
  /// [named] one (a pick, made by hand) or the app has none (its own send
  /// fills that in without marking it a pick).
  void _choose(
    ProviderContainer scope,
    Model model, {
    bool? webSearch,
    bool? imageGeneration,
    bool? codeInterpreter,
    List<String>? toolIds,
    List<String>? filterIds,
    bool? temporary,
    bool keepContext = false,
    bool appChat = false,
    bool named = false,
  }) {
    if (appChat) {
      if (named) {
        scope.read(isManualModelSelectionProvider.notifier).set(true);
      }
      if (named || scope.read(selectedModelProvider) == null) {
        scope
            .read(selectedModelProvider.notifier)
            .set(model, allowHidden: true);
      }
      return;
    }
    scope.read(isManualModelSelectionProvider.notifier).set(true);
    scope.read(selectedModelProvider.notifier).set(model, allowHidden: true);
    if (webSearch != null) {
      scope.read(webSearchEnabledProvider.notifier).set(webSearch);
    }
    if (imageGeneration != null) {
      scope.read(imageGenerationEnabledProvider.notifier).set(imageGeneration);
    }
    if (codeInterpreter != null) {
      scope.read(codeInterpreterEnabledProvider.notifier).set(codeInterpreter);
    }
    if (toolIds != null) {
      scope.read(selectedToolIdsProvider.notifier).set(toolIds);
    }
    if (filterIds != null) {
      scope.read(selectedFilterIdsProvider.notifier).set(filterIds);
    }
    // A scope's tray holds only what a request left there. The app's holds
    // what its composer attached for a message not yet sent. A turn that
    // sends a message (a send, an edit sent again) goes through the core's
    // send, which takes whatever the tray holds: emptied first, so nothing
    // unrelated goes with it. A turn that sends none keeps it ([keepContext]).
    if (!keepContext) scope.read(contextAttachmentsProvider.notifier).clear();
    if (temporary != null) {
      scope.read(temporaryChatEnabledProvider.notifier).set(temporary);
    }
    // Hermes' Fast tier, as the window's picker last set it
    // (`models.setFastTier`): the scope's own resets with its model.
    scope
        .read(hermesFastTierSelectionProvider.notifier)
        .set(_container.read(hermesFastTierSelectionProvider));
    _followAccountTerminal(scope);
  }

  /// Gives [scope] the terminal chats use: the account's (`terminal.select`,
  /// the composer's Terminal section), as on mobile, or a coding agent's own
  /// when the scope's model is one (it runs nowhere else). A chat whose
  /// folder fixes its machine runs on that one (Open WebUI refuses any
  /// other). One a folder only suggests is not applied: the account's
  /// selection is every chat's, so none selected cannot tell "none" from
  /// "not chosen". The one place a scope's terminal is set: when the scope
  /// opens, when a turn chooses its composer or its folder, when the
  /// folder's machine is read, and whenever the account selects another, so
  /// every send reads the selection current when it goes out.
  void _followAccountTerminal(ProviderContainer scope) {
    // The app's own terminal choice is the app's.
    if (identical(scope, _container)) return;
    final agent = terminalAgentTerminalId(scope.read(selectedModelProvider));
    final folder = scope.read(chatFolderMachineProvider);
    final terminal =
        agent ??
        (folder != null && folder.fixed
            ? folder.selectionId
            : _container.read(selectedTerminalIdProvider));
    if (scope.read(selectedTerminalIdProvider) != terminal) {
      scope.read(selectedTerminalIdProvider.notifier).set(terminal);
    }
  }

  /// The Hermes agent cards (`hermes.*` work and decisions), told about
  /// every answer a scope projects.
  HermesCardsService? hermesCards;

  /// The model a window's chat shows now, for a turn that names none
  /// ([ModelsService.modelFor]): a queued message goes to it.
  Future<String> Function(String chatId)? modelNow;

  /// Opens [chatId]'s live scope, or joins the one open, and keeps it open
  /// until [releaseScope]: a window showing a Hermes chat follows its
  /// agent's work there between turns.
  Future<ProviderContainer> holdScope(String chatId) async {
    final session = await _sessionFor(chatId, follow: false);
    // The app shows its open chat's agent work itself: a hold of the root
    // would outlive the chat, the root then another chat's.
    if (session.root) {
      _release(session);
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        args: <String, String>{'reason': 'appChat'},
        debugMessage: 'the app shows its open chat\'s agent work itself',
      );
    }
    // Held: a turn's own hold comes and goes beside this one.
    session.linger?.cancel();
    return session.scope.container;
  }

  /// The temporary chat [chatId] as a turn in it would read it; null when
  /// there is none, and refused once it was deleted, its scope still open or
  /// not.
  Future<Conversation?> readTemporary(String chatId) async {
    _refuseDeleted(chatId);
    if (!_isTemporaryNow(chatId)) return null;
    // From where a change goes ([_sessionFor]): a scope still answering keeps
    // the chat, though the app has opened it since.
    final open = _sessionOf(chatId);
    final answering = open != null && !open.root && _busy(open);
    return asItsOwners(
      appChatTemporary(chatId) && !answering
          ? _container.read(activeConversationProvider)!
          : await readChat(chatId),
    );
  }

  /// Whether [chatId] is a temporary chat, kept or open: [temporary] has it
  /// only once its first turn has ended.
  bool _isTemporaryNow(String chatId) {
    final open = _sessionOf(chatId)?.scope;
    return temporary.contains(chatId) ||
        appChatTemporary(chatId) ||
        open != null &&
            !open.isDisposed &&
            _isTemporaryConversation(open.conversation);
  }

  /// Runs [change] with [chatId]'s scope open, when it is a temporary chat:
  /// the scope is the one owner of its settings, and [temporary] keeps only
  /// what it leaves as it closes.
  ///
  /// Never beside [saveTemporary], which would make the server's chat without
  /// the change: that waits for those under way, and one that comes during it
  /// is refused.
  Future<T> inTemporary<T>(String chatId, Future<T> Function() change) async {
    _refuseDeleted(chatId);
    if (!_isTemporaryNow(chatId)) return change();
    final session = await _sessionFor(chatId);
    final done = Completer<void>();
    session.changes.add(done.future);
    try {
      if (session.saving) _refuseSaving();
      final changed = await change();
      // Deleted meanwhile, it keeps nothing.
      _refuseDeleted(chatId);
      return changed;
    } finally {
      session.changes.remove(done.future);
      done.complete();
      // By the session, not its id: the chat may have another by now.
      _release(session);
    }
  }

  static Never _refuseSaving() => throw const RpcError(
    code: ConduitErrorCodes.conflict,
    args: <String, String>{'reason': 'saving'},
    debugMessage: 'that chat is being saved already',
  );

  /// Lets go of a [holdScope]; the scope lingers then, as a finished
  /// chat's does.
  void releaseScope(String chatId) {
    final session = _sessionOf(chatId);
    if (session != null) _release(session);
  }

  /// The container [chatId]'s live scope runs in, or null when the chat has
  /// none open: `chatSettings.*` saves there, so the open chat follows.
  @override
  ProviderContainer? scopeOf(String chatId) {
    final session = _sessionOf(chatId);
    return session == null || session.scope.isDisposed
        ? null
        : session.scope.container;
  }

  /// Refuses a send for the app's open chat once that is not [chatId].
  void _requireAppChat(String? chatId) {
    if (chatId == _appChatId()) return;
    throw const RpcError(
      code: ConduitErrorCodes.conflict,
      args: <String, String>{'reason': 'closed'},
      debugMessage: 'the app has another chat open',
    );
  }

  void _requireAppDraft(ChatSendOwner asked) {
    if (chatMutationTokenStillActive(_container, asked.chat)) return;
    throw const RpcError(
      code: ConduitErrorCodes.conflict,
      args: <String, String>{'reason': 'closed'},
      debugMessage: 'the app has another chat open',
    );
  }

  static String? _folderOf(SendTurn request) =>
      (request.folderId?.isEmpty ?? true) ? null : request.folderId;

  /// Waits for the account's store before a session takes [request]'s new chat
  /// on [model] ([accountStoreForTurn]): made without it, the chat would change
  /// its id under the session.
  Future<void> _accountStoreFor(
    SendTurn request,
    Model model,
    AccountScope account,
    ChatSendOwner? appAsked,
  ) async {
    try {
      await accountStoreForTurn(
        _container,
        model,
        temporary: appAsked?.temporary ?? request.temporary,
        openChat: request.openChat,
        shows: request.openChat && request.model == null,
      );
    } on ChatBackendNotReadyException {
      account.require('its store was open');
      throw _openWebUiSignedOut;
    } on ChatSendNotSent {
      account.require('its store was open');
      if (request.openChat) _requireAppChat(request.chatId);
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        args: <String, String>{'reason': 'changed'},
        debugMessage: 'the account was not ready, or what was asked for changed',
      );
    }
  }

  static final _openWebUiSignedOut = backendRefusal(
    ChatBackendNotReady.openWebUiSignedOut,
    model: '',
  );

  /// The signed-in server, or the error that says why there is none.
  ApiService _requireOpenWebUi() {
    if (!openWebUiSignedIn(_container)) throw _openWebUiSignedOut;
    return _container.read(apiServiceProvider)!;
  }

  /// Refuses a second turn in a chat that is already generating: two
  /// answers would interleave into one transcript.
  ///
  /// A chat this daemon is not answering in is first let settle. Opening an
  /// Open WebUI chat starts the core's reconciliation with the stored and the
  /// server's copies, which can briefly put a finished answer back to
  /// streaming while it checks whether that answer is still running; a
  /// regenerate or an edit started meanwhile loses its claim on the
  /// transcript and the core quietly drops it. On a phone the user's tap
  /// comes after that settles; here the call can come first. So the turn
  /// waits for the transcript to be quiet and not streaming, for at most
  /// the strict gate's quiet limit ([settleChatTranscript]), and only a chat still generating after that is
  /// refused.
  ///
  /// A chat with an answer waiting to be sent is refused too, but to a send
  /// ([behindQueued]), which goes out behind it.
  ///
  /// The request has the chat from then until it ends ([_Claim.end], in its
  /// `finally`): a queued batch waiting to go ([_untilQuiet]) lets it
  /// go first, as the phone's composer does while its queue waits.
  Future<_Claim> _requireIdle(
    _ChatSession session, {
    _Merge? admitting,
    bool saving = false,
    bool deleting = false,
    bool refreshStale = true,
    bool behindQueued = false,
  }) async {
    // A merge in the way is not a reply running: a client that shows Stop
    // for `generating` would offer to stop nothing.
    void refuse({bool merging = false}) => throw RpcError(
      code: ConduitErrorCodes.conflict,
      args: <String, String>{'reason': merging ? 'merging' : 'generating'},
      debugMessage: merging
          ? 'that chat is being merged'
          : 'that chat is already generating',
    );
    // A temporary chat being saved takes nothing else meanwhile: the saved
    // chat would miss it, and the temporary one goes once it is saved.
    void refuseWhileReserved() {
      if (session.saving && !saving) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          args: <String, String>{'reason': 'saving'},
          debugMessage: 'that chat is being saved',
        );
      }
      if (session.deleting && !deleting) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          args: <String, String>{'reason': 'deleting'},
          debugMessage: 'messages in that chat are being deleted',
        );
      }
    }

    refuseWhileReserved();
    // A merge writes into the transcript too: nothing else starts meanwhile.
    bool merging() =>
        session.merge != null && !identical(session.merge, admitting);
    if (_busy(session)) refuse();
    if (merging()) refuse(merging: true);
    final claim = _Claim(session);
    try {
      // A Hermes chat whose restore could not be read again: read it now,
      // with the claim held so nothing is admitted over the read, and a
      // turn acts on the messages the window shows.
      if (refreshStale && session.staleHermes != null) {
        await _refreshStaleHermes(session);
        refuseWhileReserved();
        if (_busy(session)) refuse();
        if (merging()) refuse(merging: true);
      }
      // The last turn's stored copy first: until it has the answer, the
      // pulls that bring it keep replacing the transcript a new turn reads.
      final settling = session.settling;
      if (settling != null) await _atMost(settling, _settleTimeout);
      if (session.requestedChatId != null ||
          session.scope.conversation != null) {
        await _settleBeforeTurn(session);
      }
      refuseWhileReserved();
      // Another request may have started a turn during those waits.
      if (_busy(session)) refuse();
      if (!session.scope.isDisposed &&
          (behindQueued
              ? session.scope.isStreaming
              : session.scope.isAnswerOwed)) {
        refuse();
      }
      if (merging()) refuse(merging: true);
    } on Object {
      claim.end();
      rethrow;
    }
    return claim;
  }

  /// Refuses, before anything is written, an Open WebUI upload in [ids] that
  /// is not a picture: a model whose files stay on this device takes a
  /// server file only as a picture, and the core would otherwise refuse it
  /// once the turn was written.
  Future<void> _refuseServerDocuments(
    ProviderContainer scope,
    Iterable<String> ids,
  ) async {
    final api = scope.read(apiServiceProvider);
    const unread = RpcError(
      code: ConduitErrorCodes.serverError,
      args: <String, String>{'reason': 'fileUnread'},
      debugMessage: 'a server file could not be read',
    );
    // No server to ask: what the file is cannot be known.
    if (api == null) throw unread;
    for (final id in ids) {
      String type;
      try {
        type = openWebUiFileContentType(await api.getFileInfo(id));
      } on Object {
        // The server did not say what it is: nothing is sent, and the
        // caller is told it could not be read, not that it is a document.
        throw const RpcError(
          code: ConduitErrorCodes.serverError,
          args: <String, String>{'reason': 'fileUnread'},
          debugMessage: 'a server file could not be read',
        );
      }
      // The server gave no type: not known, rather than not a picture.
      if (type.isEmpty) throw unread;
      if (!type.startsWith('image/')) {
        throw const RpcError(
          code: ConduitErrorCodes.invalidParams,
          args: <String, String>{'reason': 'notPicture'},
          debugMessage: 'this model takes a server file only as a picture',
        );
      }
    }
  }

  /// A turn runs in [session], or one is on its way to its answer.
  static bool _busy(_ChatSession session) {
    final turn = session.turn;
    final pending = session.pending;
    return (turn != null && !turn.finished) ||
        (pending != null && !pending.started.isCompleted);
  }

  /// What every turn the core sends on its own (a queued batch, a voice
  /// call's words) waits for: the core's turn gate ([untilChatQuietForTurn])
  /// over this session ([_SessionHolds]). Nothing here holds the chat's
  /// admission ([_run]): a queued batch waits for this, then takes admission
  /// and asks [chatQuietForTurnNow] again ([_queuedSend]), so words said
  /// meanwhile can still talk over an answer.
  Future<void> _untilQuiet(
    _ChatSession session, {
    bool ownPending = false,
    Set<Future<void>>? waitedOut,
    Future<void>? givenUp,
  }) async {
    if (session.scope.isDisposed) return;
    await untilChatQuietForTurn(
      session.scope.container,
      ownPending: ownPending,
      waitedOut: waitedOut,
      givenUp: givenUp,
    );
  }

  /// Longest a turn waits for the previous one to reach the stored copy:
  /// past [syncRetryDelays]' total, so a sync that is merely slow is waited
  /// for, and one that has failed outright does not hold the turn.
  static const Duration _settleTimeout = Duration(seconds: 20);

  /// [future], or [limit] on this service's clock, whichever comes first.
  Future<void> _atMost(Future<void> future, Duration limit) {
    final ended = future.then((_) {}, onError: (Object _) {});
    if (!_ownClock) return ended.timeout(limit, onTimeout: () {});
    return Future.any(<Future<void>>[ended, _pause(limit)]);
  }

  /// Waits for [session]'s transcript to be quiet and not streaming
  /// ([settleChatTranscript]).
  Future<void> _settleBeforeTurn(_ChatSession session) async {
    if (session.scope.isDisposed) return;
    await settleChatTranscript(session.scope.container);
  }

  void _refuseTemporary(String chatId) {
    if (temporary.contains(chatId)) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'a temporary chat has no history to branch',
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Telling the windows
  // ---------------------------------------------------------------------------

  void _announce(String chatId) {
    // Unscoped, so every window's sidebar reorders; the payload names the
    // chat, so only a window showing it refetches its transcript.
    _events.emit(ConduitEventSpecs.chatsChanged, ChatsChanged(chatId: chatId));
  }

  /// [chatId] is read at each use: a chat made here may move to its server
  /// id while the pulls wait.
  ///
  /// [switches] is the count of account changes as the notice began, when
  /// that was before the caller's own wait; otherwise read now. Once another
  /// account is in charge, nothing more is pulled or told.
  Future<void> _announceWhenSynced(
    String Function() chatId, {
    String? answerId,
    int? switches,
  }) async {
    final asOf = switches ?? _container.read(accountSwitchCountProvider);
    bool over() =>
        _disposed || _container.read(accountSwitchCountProvider) != asOf;
    // A drain that another caller started may be storing it: told under
    // the id that gives it, once that drain has tried. The settle does not
    // wait for it, so the chat's next turn starts at once, as it did; an
    // account in charge since is told nothing.
    if (TemporaryChats.isTemporary(chatId())) {
      final made = chatId();
      unawaited(() async {
        try {
          await _synced(
            () => _container
                .read(syncEngineProvider.notifier)
                .untilCreateTried(made),
          );
        } on Object catch (error) {
          DebugLogger.error(
            'create-wait-failed',
            scope: 'daemon/turns',
            error: error,
          );
        }
        if (over()) return;
        // Where it went is read from the account's record of the move:
        // its scope, which would say, may be gone by now (a version choice
        // lets it go, as its own linger does).
        var stored = made;
        try {
          if (_moved(made) case final moved?) stored = await moved;
        } on Object {
          // Another account's by now.
          return;
        }
        if (over()) return;
        String current() {
          final live = chatId();
          return TemporaryChats.isTemporary(live) ? stored : live;
        }

        // Nothing to pull for a chat the server never stored.
        if (TemporaryChats.isTemporary(current())) {
          _announce(current());
          return;
        }
        await _announceWhenSynced(current, answerId: answerId, switches: asOf);
      }());
      return;
    }
    for (final delay in <Duration>[Duration.zero, ...syncRetryDelays]) {
      if (delay > Duration.zero) await Future<void>.delayed(delay);
      if (over()) return;
      await _pull(chatId());
      // A disposal under way waits only for what was out as it began.
      if (over()) return;
      // No answer to wait for (a failed turn's): one pull is all it gets.
      if (answerId == null || await _hasAnswer(chatId(), answerId)) break;
    }
    if (!over()) _announce(chatId());
  }

  Future<void> _pull(String chatId) => _synced(() async {
    try {
      await _container.read(syncEngineProvider.notifier).pullChatNow(chatId);
    } on Object catch (error) {
      DebugLogger.error(
        'post-turn-pull-failed',
        scope: 'daemon/turns',
        error: error,
      );
    }
    _container.invalidate(loadConversationProvider(chatId));
  });

  Future<bool> _hasAnswer(String chatId, String answerId) => _synced(() async {
    try {
      // The copy the pull stored. Opening the chat would schedule a pull of
      // its own, which nothing waits for.
      final stored = await readStoredConversation(_container, chatId);
      // Nothing stored to look in: announce what there is.
      if (stored == null) return true;
      return stored.messages.any(
        (message) => message.id == answerId && message.content.isNotEmpty,
      );
    } on Object {
      // Unreadable is not the same as missing, and retrying would not make
      // it readable. Announce what there is.
      return true;
    }
  });

  /// [work], which [dispose] waits for while it runs.
  Future<T> _synced<T>(Future<T> Function() work) async {
    final done = Completer<void>();
    _syncing.add(done.future);
    try {
      return await work();
    } finally {
      _syncing.remove(done.future);
      done.complete();
    }
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  /// The citation numbering of [turn]'s chat. The turns before its answer
  /// stay as they are while it streams, so it is built once.
  static ConversationCitations _citations(_ChatSession session, _Turn turn) =>
      turn.citations ??= ConversationCitations(session.scope.messages);

  static ChatMessage? _answerOf(
    _ChatSession session,
    _Turn turn, [
    String? companionId,
  ]) {
    if (session.scope.isDisposed) return null;
    final id = companionId ?? turn.messageId;
    final messages = session.scope.messages;
    final row = _find(session, messages, id);
    if (turn.companions.isEmpty) return row;

    // A pull can fold the live rows into one answer and its versions before
    // the turn settles. Either column can be the row the server kept.
    final current =
        row ??
        messages.lastWhereOrNull(
          (m) =>
              turn.answers.contains(m.id) && m.versions.any((v) => v.id == id),
        );
    if (current == null) return null;
    final unfinished = current.metadata?[kMessageUnfinishedAnswersMetadataKey];
    final writing = unfinished is List && unfinished.contains(id);
    if (row != null) {
      return writing && !row.isStreaming
          ? row.copyWith(isStreaming: true)
          : row;
    }
    final version = current.versions.firstWhere((v) => v.id == id);
    return ChatMessage(
      id: id,
      role: 'assistant',
      content: version.content,
      timestamp: version.timestamp,
      isStreaming: writing,
      model: version.model,
      files: version.files,
      output: version.output,
      embeds: version.embeds,
      sources: version.sources,
      followUps: version.followUps,
      codeExecutions: version.codeExecutions,
      usage: version.usage,
      error: version.error,
    );
  }

  /// The message the windows know as [id] in [messages]. A LibreChat turn's
  /// messages start with ids minted here and take the server's once it
  /// names them; the windows keep the id the turn was announced with, and
  /// the transcript is searched under the server's.
  static ChatMessage? _find(
    _ChatSession session,
    List<ChatMessage> messages,
    String id,
  ) {
    final found = messages.where((m) => m.id == id).lastOrNull;
    if (found != null) return found;
    final current = _currentId(session, id);
    if (current == id) return null;
    return messages.where((m) => m.id == current).lastOrNull;
  }

  /// The answer [pending] is writing in [messages], as its turn takes it:
  /// the one it named, else the one [sentAnswerAtTail] finds.
  static ChatMessage? _pendingAnswer(
    _ChatSession session,
    _PendingTurn pending,
    List<ChatMessage> messages,
  ) {
    final expected = pending.assistantMessageId;
    return expected != null
        ? _find(session, messages, expected)
        : sentAnswerAtTail(
            messages,
            before: pending.baseline,
            settled: pending.sendSettled,
          );
  }

  static String _currentId(_ChatSession session, String id) =>
      session.scope.isDisposed
      ? id
      : session.scope.container
            .read(libreChatRunRegistryProvider)
            .currentMessageId(id);

  static bool _changed(ChatMessage? before, ChatMessage after) =>
      before == null ||
      before.content != after.content ||
      before.versions.length != after.versions.length ||
      before.timestamp != after.timestamp;

  static Map<String, int>? _usageOf(Map<String, dynamic>? usage) {
    if (usage == null || usage.isEmpty) return null;
    final counts = <String, int>{
      for (final entry in usage.entries)
        if (entry.value is num) entry.key: (entry.value as num).toInt(),
    };
    return counts.isEmpty ? null : counts;
  }

  /// What [answer]'s error says on screen, never its stored text, which can
  /// be the server's as it came.
  static String? _shownError(ChatMessage? answer) {
    final error = answer?.error;
    final text = error == null ? '' : answerErrorText(error);
    return text.isEmpty ? null : text;
  }

  RpcError _rpcErrorFor(Object error) {
    if (error is EarlierMessagesNotSent) {
      return _notAgreed(error.earlier);
    }
    if (error is TemporaryChatNeedsConnectionException) {
      return const RpcError(
        code: ConduitErrorCodes.offline,
        debugMessage: 'a temporary chat needs a live connection to its server',
      );
    }
    if (error is ChatSendNotSent) {
      return RpcError(
        code: ConduitErrorCodes.conflict,
        args: const <String, String>{'reason': 'changed'},
        debugMessage: error.message,
      );
    }
    if (_toldRefusal(error) case final told?) return told;
    if (fileRefusalOf(error) case final refusal?) {
      return OpenChatSend.fileRefused(refusal);
    }
    if (error is ChatSettingsUnread) return OpenChatSend.settingsUnread;
    if (error is DirectChatInputException) {
      return RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'detail': error.message},
        debugMessage: error.message,
      );
    }
    // LibreChat keeps every chat: a temporary one is refused before anything
    // is sent, as on the phone.
    if (error is LibreChatTemporaryChatException) {
      return const RpcError(
        code: ConduitErrorCodes.unsupported,
        args: <String, String>{'reason': 'libreChatTemporaryChat'},
        debugMessage: 'LibreChat keeps every chat; temporary chat is on',
      );
    }
    if (error is TemporaryChatCannotGoOnException) return _cannotGoOn;
    if (error is TemporaryChatNotAllowedException) {
      return const RpcError(
        code: ConduitErrorCodes.unsupported,
        args: <String, String>{'reason': 'temporaryChatNotAllowed'},
        debugMessage: 'the account may not have temporary chats',
      );
    }
    if (error is ContinueAnswerNeedsConnection) {
      return const RpcError(
        code: ConduitErrorCodes.offline,
        debugMessage: 'continuing an answer needs a live connection',
      );
    }
    if (error is ContinueAnswerStopped) {
      return const RpcError(
        code: ConduitErrorCodes.conflict,
        args: <String, String>{'reason': 'stopped'},
        debugMessage: 'the continuation was stopped before it went out',
      );
    }
    if (error is ContinueAnswerUnsupported) {
      return const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'this server cannot continue a stored answer',
      );
    }
    final detail = _describe(error);
    return RpcError(
      code: ConduitErrorCodes.serverError,
      args: <String, String>{'detail': detail},
      debugMessage: detail,
    );
  }
}

/// One chat's scope and the turn running in it.
final class _ChatSession {
  _ChatSession(this.scope, {required this.requestedChatId, this.root = false});

  final ChatSessionScope scope;

  /// The id the scope was opened for; null for a new chat.
  String? requestedChatId;

  /// The app's own open chat, over the root ([TurnsService._appChat]): the
  /// chat it follows is [requestedChatId], whatever the root opens next.
  final bool root;

  /// The account in charge while the app's open chat is followed
  /// ([TurnsService._accountNow]); null for a scope's chat.
  Object? account;

  /// Answers in the app's open chat that another session was telling, while
  /// the app still shows them streaming as they were
  /// ([TurnsService._followAppTurn]).
  final Set<String> toldElsewhere = <String>{};

  _PendingTurn? pending;
  _Turn? turn;
  Object? stoppedToSend; // See [_StoppedWordless.noteStopToSend].
  Timer? linger;

  /// Since when the transcript has ended with a question the server holds:
  /// the scope is kept past its linger for that question's answer, which
  /// comes on its socket ([TurnsService._scheduleLinger]). Null otherwise.
  DateTime? heldSince;

  /// A held request's end was told while its empty answers still showed:
  /// the chat is announced once they go.
  bool heldUnannounced = false;

  /// The wait for that answer now running ([TurnsService._waitForHeld]).
  Object? heldWait;

  /// Save Chat is making this temporary chat a stored one.
  bool saving = false;

  /// Messages in this chat are being deleted.
  bool deleting = false;

  /// A Hermes restore took turns off this chat but its transcript could
  /// not be read again: the scope's messages are not current until a read
  /// from the same connection ([TurnsService.adoptHermesRead]) installs
  /// the gateway's.
  ({String sessionId, String connection, int revision})? staleHermes;

  /// Requests preparing a turn in this chat; it is not let go meanwhile.
  int holds = 0;

  /// Changes to a temporary chat's settings under way
  /// ([TurnsService.inTemporary]).
  final Set<Future<void>> changes = <Future<void>>{};

  /// An account change ended this temporary chat: its transcript goes with
  /// its scope rather than being kept for the next account.
  bool forgetsTemporary = false;

  /// Requests a window made that [TurnsService._requireIdle] let through and
  /// that have not yet started their turn or ended: a queued batch waits for
  /// them ([TurnsService._untilQuiet]).
  int claims = 0;

  /// The last turn's post-turn sync, while it runs.
  Future<void>? settling;

  /// The last turn's final blocks and terminal event, for a window that adds
  /// this chat after they went out.
  _Ended? ended;
  final List<ProviderSubscription<Object?>> subscriptions =
      <ProviderSubscription<Object?>>[];

  /// Approvals already put to the user, so each is asked once.
  final Set<String> asked = <String>{};

  /// The app's open chat's approvals put to the windows, each with what
  /// takes its request back ([OpenChatApprovals]).
  final Map<String, Completer<void>> appApprovals = <String, Completer<void>>{};

  /// Those of [appApprovals]' keys asked again because a window's Always
  /// could not be saved: the next request says so ([OpenChatApprovals]).
  final Set<String> appApprovalsSaveFailed = <String>{};

  /// Those Tailscale held an answer back for, and why.
  final Map<String, Map<String, String>> appApprovalsHeldBack = {};

  /// Completes once a window's own Hermes approval gives way to the next.
  Completer<void>? hermesApprovalGone;

  /// Those a window's answer is out for. The core has one wait again before it
  /// tells that its answer failed: put again only then, with why.
  final Set<String> appApprovalsAnswering = <String>{};

  /// The LibreChat pause a card waits on: the answer it paused, and how to
  /// take its card back, at once, once that answer no longer waits on it.
  ({String messageId, String? actionId, void Function() withdraw})?
  libreChatPause;

  /// The queue as `queue.changed` last published it.
  QueueState? lastQueue;

  /// A merge (Merge Responses) writing in this chat.
  _Merge? merge;

  /// A call in a new chat: the window's temporary and folder choices, for
  /// the turn that makes the chat.
  ({ChatOwner owner, bool temporary, String? folderId})? callNewChat;

  /// Tells the call in the chat that its scope closed under it.
  void Function()? callClosed;

  /// The last send asked for, until its turn has started (or it failed): a
  /// send that comes meanwhile waits for it ([TurnsService._run]).
  Future<void>? admitting;

  String? get chatId {
    if (root) return requestedChatId ?? turn?.chatId;
    if (!scope.isDisposed) {
      final id = scope.conversation?.id;
      if (id != null) return id;
    }
    return turn?.chatId ?? requestedChatId;
  }
}

/// A window's request that [TurnsService._requireIdle] let through: it has
/// [session] until [end], which its `finally` calls once.
final class _Claim {
  _Claim(this.session) {
    session.claims++;
  }

  final _ChatSession session;
  bool _ended = false;

  void end() {
    if (_ended) return;
    _ended = true;
    session.claims--;
  }
}

/// A turn asked for whose answer has not appeared yet.
/// A queued batch admitted while the chat had stopped being quiet: it lets
/// admission go and waits again ([TurnsService._queuedSend]).
final class _NotQuietYet implements Exception {
  const _NotQuietYet();
}

/// Whether a chat's answer arrives through the active account's address,
/// so an address change has to wait for it, or stop it: an Open WebUI one,
/// running ([running]) or sent and not yet started ([sending]), unlike a
/// direct or Hermes one, which this process talks to the provider for
/// itself, or a LibreChat one, which its own server writes. [transport] is
/// the answer's; a send whose answer is not there yet has none, and counts,
/// so a change waits the moment it takes to show.
/// The answer a send that named none is writing, as its turn takes it: the
/// one streaming at the end of [messages] that was not streaming before the
/// send ([before]), or, once the send has returned ([settled]), the last
/// answer it changed (a quick provider's, over before it was seen
/// streaming). A regenerate may stream into the answer it replaces, keeping
/// its id and moving the old text into its versions, as the core does for a
/// direct chat.
ChatMessage? sentAnswerAtTail(
  List<ChatMessage> messages, {
  required Map<String, ChatMessage> before,
  required bool settled,
}) {
  final tail = messages.where((m) => m.role == 'assistant').lastOrNull;
  if (tail == null) return null;
  if (tail.isStreaming && !(before[tail.id]?.isStreaming ?? false)) {
    return tail;
  }
  if (settled && TurnsService._changed(before[tail.id], tail)) return tail;
  return null;
}

bool answersThroughAddress({
  required bool running,
  required bool sending,
  required Object? transport,
}) =>
    (running || sending) &&
    transport != kDirectTransport &&
    transport != kHermesTransport &&
    transport != kLibreChatTransport;

/// A chat session's own holds on its chat, as the core's turn gate reads
/// them ([ChatTurnHostHolds]); [session] is read when asked, as the scope is
/// opened before its session is made.
final class _SessionHolds implements ChatTurnHostHolds {
  _SessionHolds(this._session);

  final _ChatSession Function() _session;

  @override
  bool get closed => _session().scope.isDisposed;

  @override
  Future<void>? answer({required bool ownPending}) {
    final session = _session();
    final pending = session.pending;
    if (!ownPending && pending != null && !pending.started.isCompleted) {
      return pending.started.future.then((_) {}, onError: (Object _) {});
    }
    final turn = session.turn;
    if (turn != null && !turn.finished) return turn.ended.future;
    return null;
  }

  @override
  Future<void>? get storedCopy => _session().settling;

  /// A merge, a delete or a Save Chat out, or (unless the turn is already
  /// admitted, [ownPending]) a window's request on its way.
  @override
  bool held({required bool ownPending}) {
    final session = _session();
    return session.merge != null ||
        session.deleting ||
        session.saving ||
        (!ownPending && session.claims > 0);
  }
}

/// A `turns.continue` from its arrival until its turn has started: a Stop
/// meanwhile marks it ([TurnsService.stop]).
final class _ContinueAsk {
  _ContinueAsk(this.messageId);

  final String messageId;
  bool stopped = false;
}

/// Who a new chat's settings were checked for.
/// A chat scope a voice call holds ([TurnsService.holdForCall]).
final class CallScopeHold {
  CallScopeHold._(
    this.scope, {
    required String? Function() chatId,
    required void Function() release,
    this.agreed,
  }) : _chatId = chatId,
       _release = release;

  final ChatSessionScope scope;

  /// The person's yes to what the call takes to the account's server: the
  /// call's own, gone with it.
  final EarlierMessagesYes? agreed;
  final String? Function() _chatId;
  final void Function() _release;

  /// Called when the scope closes while the call still holds it, as a change
  /// of account closes its chats: the call can go on no more.
  void Function()? onClosed;

  /// The chat's id now: null for a new chat until its first turn made it.
  String? get chatId => _chatId();

  /// Lets the scope go; it lingers as any finished chat's does.
  void release() => _release();
}
