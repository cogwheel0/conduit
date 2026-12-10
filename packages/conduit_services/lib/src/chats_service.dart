import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart' show DioException, DioExceptionType;

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        archiveConversation,
        archiveOpenWebUiConversation,
        copyLibreChatConversation,
        pinConversation,
        OpenWebUiAccountChangedException,
        renameLibreChatConversation,
        renameOpenWebUiConversation,
        captureChatMutationOwner,
        chatActionAvailability,
        chatMenuAvailability,
        deleteConversationShareLink,
        exportOpenWebUiChat,
        exportOpenWebUiChatTranscript,
        forkChatAtMessage,
        cloneChatOnServer,
        editChatAnswer,
        editableChatAnswerText,
        addChatMessagePair,
        isReasoningEffortRejection,
        markAllConversationsRead,
        markAllConversationsReadOffered,
        markAllConversationsReadRetryable,
        markConversationUnread,
        isChatStreamingProvider,
        openWebUiChatActionAllowedProvider,
        selectChatBranch,
        shareConversationLink,
        lookUpChatShareLink,
        ChatShareLinkState,
        ShareLinkUnavailable;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatCapabilitiesProvider;
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart'
    show libreChatSyncEngineProvider;
import 'package:conduit_core/features/librechat/services/librechat_errors.dart'
    show LibreChatApiException;
import 'package:conduit_core/features/librechat/services/librechat_sync_engine.dart'
    show LibreChatSyncEngine;
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/features/chat/providers/conversation_title_generation.dart';
import 'package:conduit_core/features/chat/services/chat_branch_service.dart'
    show ChatBranchException, ChatBranchFailure;
import 'package:conduit_core/features/chat/utils/chat_share_url.dart';
import 'package:conduit_core/features/chat/utils/chat_export_file_name.dart';
import 'package:conduit_core/features/chat/utils/server_written_messages.dart'
    show
        serverWrittenChatsOf,
        serverWrittenKindOf,
        serverWrittenRows,
        serverWrittenRowsOf;
import 'package:conduit_core/features/chat/utils/conversation_unread.dart';
import 'package:conduit_core/features/chat/views/assistant_message_blocks.dart'
    show stripAssistantContentPlaceholders;
import 'package:conduit_core/features/chat/views/transcript_actions.dart'
    show messageCopyText;
import 'package:conduit_core/features/chat/views/transcript_rows.dart'
    show transcriptRowIsSkipped;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directContextLengthOverridesProvider;
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show directModelAdvertisedContextLength;
import 'package:conduit_core/features/navigation/providers/drawer_section_notifiers.dart'
    show expandedFoldersProvider;
import 'package:conduit_core/features/sharing/models/resource_access.dart';
import 'package:conduit_core/features/sharing/providers/resource_access_controller.dart';
import 'package:conduit_core/features/workspace/models/workspace_common.dart'
    show
        WorkspaceAccessGrantInput,
        WorkspaceGrantPermission,
        WorkspacePrincipalType;
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart' as core;
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    as mutations;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/folder_icons.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart'
    show kChatParamSystem;
import 'package:conduit_core/providers/answering_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart'
    show connectivityPortProvider;
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart'
    show contextSummariesOfBlob;
import 'package:conduit_core/models/openwebui_compaction.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_search.dart'
    show
        ChatSearchAnswer,
        RecentServerSearch,
        TagSearchUnavailable,
        searchChats;
import 'package:conduit_core/services/conversation_parsing.dart'
    show kMessageRatingMetadataKey;
import 'package:conduit_core/sync/chat_locks.dart' show chatLocksProvider;
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart'
    show libreChatFileBaseUrlProvider;
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageIdentity, ChatStorageKind;
import 'package:conduit_core/utils/conversation_citations.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/usage_summary.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesApiServiceProvider;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show isNativeHermesConversation;
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/features/chat/services/code_execution.dart'
    show
        CodeRunOutput,
        chatRunsCode,
        codeExecutionAvailableProvider,
        runCodeOnServer;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'account_scope.dart';
import 'block_parser_worker.dart';
import 'chat_settings_service.dart';
import 'direct_files_service.dart';
import 'event_bus.dart';
import 'message_blocks.dart';
import 'queued_completions_service.dart';
import 'server_rules.dart';
import 'settled.dart';
import 'shared_link_chats.dart';
import 'temporary_chats.dart';
import 'hermes_service.dart';

/// [conversation] as the windows list it, for the account whose signed-in
/// user is [currentUserId].
///
/// Another user's chat, reached through a folder shared with this account,
/// is read-only, as the core decides it for a phone
/// ([isReadOnlySharedConversation]): the server refuses every write to it.
///
/// [menu] is what its menus offer (the core's `chatMenuAvailability`); a
/// caller without a container leaves them all off. [generating] says an
/// answer is being written in it, and [awaitingApproval] that it waits for
/// a tool call's approval.
ChatSummary chatSummaryOf(
  Conversation conversation, {
  required String? currentUserId,
  bool generating = false,
  bool awaitingApproval = false,
  ChatMenuAbilities menu = const ChatMenuAbilities(),
}) => ChatSummary(
  id: conversation.id,
  title: conversation.title,
  updatedAtMs: conversation.updatedAt.millisecondsSinceEpoch,
  pinned: conversation.pinned,
  archived: conversation.archived,
  folderId: conversation.folderId,
  model: conversation.model,
  tags: conversation.tags,
  // Whether, not what: a share id is a public URL, and the sidebar only
  // needs to show a badge.
  shared: (conversation.shareId ?? '').isNotEmpty,
  readOnly: isReadOnlySharedConversation(conversation, currentUserId),
  unread: isConversationUnread(conversation, generating: generating),
  onDevice: isDirectLocalConversation(conversation),
  answering: generating,
  awaitingApproval: awaitingApproval,
  menu: menu,
);

/// [conversation]'s menus, by the core's rule for its backend
/// ([chatMenuAvailability]); all off when it cannot be read.
ChatMenuAbilities chatMenuAbilitiesOf(
  ProviderContainer container,
  Conversation conversation,
) {
  try {
    final offered = chatMenuAvailability(container, conversation);
    return ChatMenuAbilities(
      share: offered.share,
      duplicate: offered.duplicate,
      move: offered.move,
      markUnread: offered.markUnread,
      generateTitle: offered.generateTitle,
      export: offered.export,
      tags: offered.tags,
    );
  } on Object {
    return const ChatMenuAbilities();
  }
}

/// What a chat's answers are doing, as the turns service knows it: which
/// chats are answering (no unread dot while they are), whether one is, or
/// is merging, and a way to let go of an idle chat's scope after its stored
/// copy changed under it.
abstract interface class ChatTurns {
  Iterable<String> get activeChatIds;
  bool isRunning(String chatId);
  bool mergeRunning(String chatId);
  void forgetIdle(String chatId);

  /// Waits (briefly) for [chatId]'s last answer to reach the stored copy, so
  /// nothing it pulls lands over a change made after.
  Future<void> settled(String chatId);

  /// The messages of [chatId]'s open scope, as its turns left them, or the
  /// app's own when it is the chat the app has open; null when it has none.
  List<core.ChatMessage>? openMessages(String chatId);

  /// [chatId] as the app has it open, transcript and all; null for any
  /// chat the app does not have open.
  Conversation? appConversation(String chatId);

  /// Whether [chatId] is the app's open chat and a temporary one, as the
  /// app's own page tells it: stored nowhere, with temporary chat on.
  bool appChatTemporary(String chatId);

  /// The mark a restore left on Hermes chat [chatId]'s stale scope (null
  /// when it is current): a read is adopted only under the mark it began
  /// under.
  int? staleHermesRevision(String chatId);

  /// [messages], Hermes chat [chatId]'s transcript as read from
  /// [connection], for a scope whose copy a restore left stale.
  void adoptHermesRead(
    String chatId,
    List<core.ChatMessage> messages, {
    required String connection,
    required int revision,
  });

  /// Updates [chatId]'s open scope when older pages are fetched remotely.
  /// [wholeWindow] marks a reply that is every row the chat holds, whose
  /// scope-only messages stay where the chat shows them.
  void prependOpenMessages(
    String chatId,
    List<core.ChatMessage> messages, {
    bool reset = false,
    bool wholeWindow = false,
  });
}

/// [folder] as the sidebar shows it, with whose it is when it is another
/// user's folder shared with this account (issue #710), and whether chats
/// may be put in it ([Folder.canWrite]).
FolderSummary folderSummaryOf(Folder folder) => FolderSummary(
  id: folder.id,
  name: folder.name,
  parentId: folder.parentId,
  expanded: folder.isExpanded,
  shared: folder.shared,
  ownerName: folder.shared ? folder.ownerName : null,
  canWrite: folder.canWrite,
  // A curated icon, or any shortcode Open WebUI knows (one chosen on the
  // web, such as `fire`).
  icon: folderIconEmoji(folder.meta?['icon']?.toString()),
);

/// [chats] as `chats.folder` lists the folder [folderId]: each in it (the
/// server's shared-chats route does not always name the folder) and, when
/// it is another user's, read-only.
List<ChatSummary> folderChatSummaries(
  Iterable<Conversation> chats, {
  required String folderId,
  required String? currentUserId,
  ChatMenuAbilities Function(Conversation chat)? menu,
}) => <ChatSummary>[
  for (final chat in chats)
    chatSummaryOf(
      chat.folderId == null ? chat.copyWith(folderId: folderId) : chat,
      currentUserId: currentUserId,
      menu: menu?.call(chat) ?? const ChatMenuAbilities(),
    ),
];

/// Implements `chats.*` over the core's conversation providers.
///
/// Reads `conversationsProvider` rather than the DAO directly. That provider
/// is what merges the Open WebUI chats with the direct-local ones, applies
/// the archived/pinned ordering and owns the paging cursor -- reimplementing
/// any of that here would give the desktop a list that disagrees with the
/// mobile app's for the same account.
final class ChatsService {
  ChatsService(
    this._container, {
    EventBus? events,
    DateTime Function()? now,
    Future<void> Function(Duration)? pause,
    TemporaryChats? temporary,
    HermesService? hermes,
    MessageBlocks? blocks,
    BlockParser? blockParser,
    QueuedCompletionsService? queued,
  }) : _events = events,
       _hermes = hermes,
       _queued = queued,
       blocks = blocks ?? MessageBlocks(),
       _blockParser = blockParser ?? BlockParserWorker(),
       _ownsBlockParser = blockParser == null,
       _now = now ?? DateTime.now,
       _pause = pause ?? Future<void>.delayed,
       _temporary = temporary ?? TemporaryChats() {
    if (events != null) {
      _announceListChanges();
      _announceSync();
      _announceConnectivity();
      _announceRemaps();
    }
  }

  /// Hermes sessions, which open as chats.
  /// Answers waiting in the outbox, shown on the messages they fill.
  final QueuedCompletionsService? _queued;

  final HermesService? _hermes;

  /// The turns service, once the daemon has made it.
  ChatTurns? turns;

  /// Files held on this computer for a chat, let go when it is deleted.
  DirectFilesService? directFiles;

  /// Each assistant message's display blocks, kept between `chats.get`s.
  final MessageBlocks blocks;
  final BlockParser _blockParser;
  final bool _ownsBlockParser;

  /// Whether this computer has a network at all, as the port last said.
  bool _online = true;

  /// The sync engine's state, as the protocol carries it.
  SyncState syncState() => _describe(_container.read(syncEngineProvider));

  SyncState _describe(SyncStatus status) => SyncState(
    running: status.phase == SyncPhase.running,
    progress: status.progress,
    everCompleted: status.lastSuccessUpdatedAtWatermark != null,
    lastError: status.lastError,
    online: _online,
  );

  /// Republishes `sync.status` when the network comes or goes, so
  /// a window can say it is offline rather than letting a send fail.
  void _announceConnectivity() {
    final port = _container.read(connectivityPortProvider);
    void apply(bool online) {
      if (online == _online) return;
      _online = online;
      _events?.emit(ConduitEventSpecs.syncStatus, syncState());
    }

    unawaited(port.hasNetworkInterface().then(apply, onError: (Object _) {}));
    _connectivity = port.onChanged.listen(apply);
  }

  StreamSubscription<bool>? _connectivity;

  /// Stops listening to the network port.
  void dispose() {
    unawaited(_connectivity?.cancel());
    unawaited(_remaps?.cancel());
    if (_ownsBlockParser) _blockParser.close();
  }

  StreamSubscription<RemapEvent>? _remaps;

  /// Publishes `route.remap` when a chat made here gets its server id,
  /// so a window showing the `local:` chat follows it instead of losing it.
  void _announceRemaps() {
    _remaps = _container
        .read(syncEngineProvider.notifier)
        .remapEvents
        .where((event) => event.entityKind == 'chat')
        .listen((event) {
          // Stored there now, it no longer counts as made here: the server's
          // last search answer, from before, does not have it.
          _recentSearch.forget();
          _events?.emit(
            ConduitEventSpecs.routeRemap,
            RouteRemap(fromId: event.fromId, toId: event.toId),
          );
        });
  }

  /// Publishes `sync.status` when a cycle starts or ends, and on progress
  /// in steps a person would notice.
  ///
  /// Declared in the protocol from the start and long never sent. It matters
  /// because a list answered from the database can be ahead of the search
  /// index: a sync that writes message bodies changes the index without
  /// changing the list, so nothing told a search typed during the first sync
  /// to look again. It sat on "Still syncing" with no results indefinitely.
  void _announceSync() {
    var last = syncState();
    _container.listen<SyncStatus>(syncEngineProvider, (_, next) {
      final now = _describe(next);
      final progressed =
          ((now.progress ?? 0) - (last.progress ?? 0)).abs() >= 0.05;
      if (now.running == last.running &&
          now.everCompleted == last.everCompleted &&
          now.lastError == last.lastError &&
          !progressed) {
        return;
      }
      last = now;
      _events?.emit(ConduitEventSpecs.syncStatus, now);
    });
  }

  /// Publishes `chats.changed` whenever the list itself changes.
  ///
  /// Keyed on the projection rather than on whatever caused the change.
  /// Rows arrive from the post-sign-in sync, a list-prompted pull, a turn's
  /// snapshot pull, or another device, and announcing only the pulls this
  /// class started is what left a fresh install on "No conversations yet":
  /// the sync that followed sign-in filled the database and nothing said
  /// so. `conversationsProvider` already drops emissions identical to the
  /// last one, so a change here is a real change.
  ///
  /// Debounced. An initial sync writes rows in batches, and one refetch per
  /// batch would have every window list two hundred conversations a dozen
  /// times in a row.
  void _announceListChanges() {
    Timer? pending;
    _container.listen<AsyncValue<List<Conversation>>>(conversationsProvider, (
      previous,
      next,
    ) {
      if (!next.hasValue || identical(previous?.value, next.value)) return;
      pending?.cancel();
      pending = Timer(const Duration(milliseconds: 250), () {
        _events?.emit(ConduitEventSpecs.chatsChanged, const ChatsChanged());
      });
    });
    // What each chat's menus offer reads the account's permissions and
    // LibreChat's capabilities as loaded when it is listed: list again
    // when they change (a permission that loads after the list did).
    void relist() {
      pending?.cancel();
      pending = Timer(const Duration(milliseconds: 250), () {
        _events?.emit(ConduitEventSpecs.chatsChanged, const ChatsChanged());
      });
    }

    void follow<T>(ProviderListenable<T> provider, {bool foundBy = false}) {
      try {
        _container.listen<T>(provider, (previous, next) {
          if (previous == next) return;
          // The server's last search answer predates it.
          if (foundBy) _recentSearch.forget();
          relist();
        });
      } on Object catch (error) {
        DebugLogger.error(
          'chat-menu-follow-failed',
          scope: 'daemon/chats',
          error: error,
        );
      }
    }

    follow(openWebUiChatActionAllowedProvider('export'));
    follow(libreChatCapabilitiesProvider);
    follow(chatMarkUnreadSupportedProvider);
    follow(foldersAvailableProvider);
    follow(isOnlineProvider);
    // A chat that starts or stops answering, or waiting for an approval: an
    // answer that lands, whichever host or backend wrote it, changes what a
    // search finds.
    follow(answeringChatIdsProvider, foundBy: true);
    follow(awaitingApprovalChatIdsProvider, foundBy: true);
  }

  final ProviderContainer _container;

  /// Where a background refresh announces that it landed. Optional so a test
  /// that only reads the list does not have to build one.
  final EventBus? _events;
  final DateTime Function() _now;

  /// How the branch check waits ([_confirmBranch]), and how a version
  /// choice's wait for a chat being stored is capped ([_createWait]).
  final Future<void> Function(Duration) _pause;

  /// How long a version choice waits for a chat made here that another
  /// drain is storing: one request's worth, not that drain's other work.
  static const Duration _createWait = Duration(seconds: 5);

  /// The same memory `TurnsService` writes temporary conversations to.
  final TemporaryChats _temporary;

  /// Shared chats opened from their links, read-only.
  final SharedLinkChats _sharedLinks = SharedLinkChats();

  /// The server's last search answer, reused for a few seconds.
  late final RecentServerSearch _recentSearch = RecentServerSearch(now: _now);

  Conversations get _conversations =>
      _container.read(conversationsProvider.notifier);

  /// The conversation list, as the local database has it right now.
  ///
  /// `conversationsProvider` projects the *local database*, which only holds
  /// what the sync engine has pulled. On mobile the pull is driven by
  /// `syncTriggers`. The sidecar has no equivalent, so a list call is what
  /// prompts one.
  ///
  /// Prompts, but does not wait for it: a full pull takes seconds with a
  /// couple of hundred conversations, and the renderer lists again on every
  /// `chats.changed`, faster than a pull finishes during a conversation. The
  /// database answers at once; if the pull changes the list, the projection
  /// listener publishes another `chats.changed`.
  Future<ChatList> list() {
    _refreshInBackground();
    return _listed();
  }

  /// The list as this device has it now, asking for no pull.
  Future<ChatList> _listed() async {
    final results = await Future.wait<Object?>(<Future<Object?>>[
      readSettled(_container, conversationsProvider.future),
      _folders(),
    ]);
    return _project(
      results[0]! as List<Conversation>,
      results[1]! as List<FolderSummary>,
    );
  }

  /// How long a list-prompted pull suppresses the next.
  ///
  /// This is what stops a loop. The pull ends by announcing `chats.changed`,
  /// the renderer answers that by listing again, and without a floor that
  /// list would pull again, forever.
  static const Duration _refreshFloor = Duration(seconds: 30);

  /// How long a failed pull suppresses the next: past the list its own
  /// announcement prompts, well short of [_refreshFloor].
  static const Duration _retryFloor = Duration(seconds: 3);

  DateTime? _lastRefresh;
  bool _refreshing = false;

  void _refreshInBackground() {
    final now = _now();
    if (_refreshing) return;
    if (_lastRefresh case final last?
        when now.difference(last) < _refreshFloor) {
      return;
    }
    _refreshing = true;
    _lastRefresh = now;
    // No announcement of its own. If the pull changes the list, the
    // projection listener above says so, and if it changes nothing there is
    // nothing to say.
    unawaited(_pullForList());
  }

  Future<void> _pullForList() async {
    try {
      final result = await _pull('chats.list');
      // A pull that failed, with the server out of reach, holds the next one
      // back only briefly. The daemon has no trigger of its own for "the
      // server is back", so the window's next list after that is what
      // catches up; with the whole floor it had to wait 30 s after the
      // failed pull at launch. Briefly rather than not at all: a pull that
      // failed in part may still have stored chats and announced them, and
      // the list that announcement prompts must not pull again.
      if (result?.success == false) {
        _lastRefresh = _now().subtract(_refreshFloor - _retryFloor);
      }
    } finally {
      _refreshing = false;
    }
  }

  /// The account's folders, or none.
  ///
  /// Empty rather than an error when they will not load: a server without
  /// the folders feature, or a sync that has not landed yet, should leave
  /// the sidebar a flat list, not a broken one.
  Future<List<FolderSummary>> _folders() async {
    try {
      final folders = await readSettled(_container, foldersProvider.future);
      // Open or closed as the phone's sidebar shows it now, where one is.
      final shown = _container.read(expandedFoldersProvider);
      return <FolderSummary>[
        for (final folder in folders)
          folderSummaryOf(folder)
              .copyWith(expanded: shown[folder.id] ?? folder.isExpanded),
      ];
    } on Object catch (error) {
      DebugLogger.error('folders-failed', scope: 'daemon/chats', error: error);
      return const <FolderSummary>[];
    }
  }

  /// Pages archived chats into the list, or out of it.
  Future<ChatList> setArchivedVisible({required bool visible}) async {
    await _conversations.setArchivedChatsVisible(visible);
    return list();
  }

  /// Asks the sync engine to catch up, and tolerates it declining.
  ///
  /// `requestPull` returns null when the engine is inert -- no database, no
  /// server, reviewer mode -- and that is a legitimate state, not an error:
  /// the local list is then simply what there is.
  Future<PullResult?> _pull(String reason) async {
    try {
      // The account that owns the chats: Open WebUI's engine, or the
      // LibreChat account's.
      return await _container
          .read(primarySyncProvider)
          .requestPull(reason: reason);
    } on Object catch (error) {
      DebugLogger.error('pull-failed', scope: 'daemon/chats', error: error);
      return null;
    }
  }

  Future<ChatList> loadMore() async {
    await _conversations.loadMore();
    return list();
  }

  /// The next page of archived chats, once they are included.
  Future<ChatList> loadMoreArchived() async {
    await _conversations.loadMoreArchived();
    return list();
  }

  /// What the phone's pull to refresh does: a pull now, with the check for
  /// chats deleted elsewhere, whatever pulled a moment ago.
  Future<ChatList> refresh() async {
    await _conversations.refresh(includeFolders: true);
    // That was the pull: the list answered here asks for no other. The
    // lists' own throttle is left as it was, whichever account pulled and
    // whether or not it reached its server.
    return _listed();
  }

  /// Fetches the next older page of messages for a remotely paged chat.
  Future<ChatOlderResult> loadOlder(String id) async {
    if (_moved(id) case final moved?) id = await moved;
    if (hermesSessionOf(id) case final sessionId? when _hermes != null) {
      final page = await _hermes.loadOlder(sessionId);
      turns?.prependOpenMessages(
        id,
        page.messages,
        reset: page.reset,
        wholeWindow: !page.hasOlder,
      );
      // A reset replaces the window's messages: the scope's, which keep what
      // only this chat holds (a prompt kept off a declined model switch, its
      // note, the turn running here), not the server's rows alone.
      final messages = page.reset
          ? turns?.openMessages(id) ?? page.messages
          : page.messages;
      return ChatOlderResult(
        messages: await _messages(messages),
        hasOlder: page.hasOlder,
        reset: page.reset,
      );
    }
    return const ChatOlderResult();
  }

  /// The account in charge now, for a request that checks it again after
  /// its wait.
  AccountScope captureAccount() => AccountScope.capture(_container);

  /// One conversation with its transcript.
  ///
  /// Returns null rather than throwing for an unknown id: a window restored
  /// onto a chat that has since been deleted elsewhere is an ordinary thing,
  /// not an error worth a banner.
  Future<ChatDetail?> get(String id) async {
    // A shared chat opened from its link: what was read then, read-only.
    if (mutations.isSharedLinkChatId(id)) {
      final account = captureAccount();
      final shared = _sharedLinks.read(id);
      if (shared == null) return null;
      final conversation = shared.conversation;
      final parsedMessages = await _messages(
        conversation.messages,
        conversation: conversation,
      );
      if (!account.isCurrent || _sharedLinks.read(id) == null) return null;
      return ChatDetail(
        summary: ChatSummary(
          id: id,
          title: conversation.title,
          updatedAtMs: conversation.updatedAt.millisecondsSinceEpoch,
          readOnly: true,
        ),
        messages: parsedMessages,
        readOnly: true,
        // Open WebUI's shared page offers Run as a chat does.
        abilities: ChatAbilities(runCode: _runsCode(conversation)),
        sharedLink: SharedLinkChatDto(
          url: shared.url,
          canClone: shared.canClone,
        ),
      );
    }
    if (_moved(id) case final moved?) id = await moved;
    // A Hermes session: its transcript is Hermes's, not the database's.
    if (hermesSessionOf(id) case final sessionId? when _hermes != null) {
      final hermes = _hermes;
      // While its scope is open (a window follows its agent's work there,
      // or a turn just ran), the chat is what the scope holds: an answer a
      // turn, with all it showed, under the names the scope answers to.
      // Hermes's record has a row a tool step, which a turn's last row
      // only partly says.
      while (true) {
        final connection = hermes.connection.gateway;
        final List<core.ChatMessage> messages;
        final int forgotten;
        final int? revision;
        final open = turns?.openMessages(id);
        if (open != null && open.isNotEmpty) {
          forgotten = hermes.forgets(sessionId);
          revision = turns?.staleHermesRevision(id);
          messages = open;
        } else {
          final staleRevision = turns?.staleHermesRevision(id);
          if (staleRevision == null) {
            forgotten = hermes.forgets(sessionId);
            final read = await hermes.transcript(sessionId);
            // A restore or undo while this read was out: it may hold turns
            // that one took off. The chat is read again as it is now.
            if (hermes.forgets(sessionId) != forgotten) continue;
            revision = null;
            messages = read;
          } else {
            // A chat a restore or undo left stale is shown only as the
            // gateway has it: a read that failed, or one no client was there
            // to make, shows nothing of what it held before.
            final List<core.ChatMessage>? read;
            try {
              read = await hermes.gatewayTranscript(sessionId);
            } on Object catch (error) {
              throw _staleNotRead(error);
            }
            if (read == null) throw _staleNotRead(null);
            // Another restore or undo since this read began: it may hold turns
            // that one took off, so it is neither installed nor shown. The chat
            // is read again as it is now.
            if (turns?.staleHermesRevision(id) != staleRevision) continue;
            turns?.adoptHermesRead(
              id,
              read,
              connection: connection,
              revision: staleRevision,
            );
            forgotten = hermes.forgets(sessionId);
            revision = turns?.staleHermesRevision(id);
            messages = read;
          }
        }
        final window = hermes.pagedWindow(sessionId);
        final title =
            await hermes.titleOf(sessionId) ??
            (messages.isEmpty ? '' : messages.first.content.split('\n').first);
        final parsedMessages = await _messages(messages);
        // A restore, undo, or gateway reconnect while title or parsing ran:
        // the transcript read above may include removed turns, so read again.
        // So too an older page that came in meanwhile: what this answer says
        // of older rows is the window's as it is now.
        if (hermes.forgets(sessionId) != forgotten ||
            turns?.staleHermesRevision(id) != revision ||
            hermes.connection.gateway != connection ||
            !identical(hermes.pagedWindow(sessionId), window)) {
          continue;
        }
        return ChatDetail(
          summary: ChatSummary(
            id: id,
            title: title,
            updatedAtMs: DateTime.now().millisecondsSinceEpoch,
          ),
          messages: parsedMessages,
          // Its history's actions, its agent's work, and its context
          // window and usage.
          abilities: hermes.abilities(sessionId),
          hermes: hermes.chatState(sessionId),
          hasOlder: hermes.hasOlder(sessionId),
        );
      }
    }
    // Never in the database, so never in the list. The transcript lives
    // only in the daemon's memory. Known by membership rather than by the
    // `local:` prefix, which a direct chat awaiting its first sync to Open
    // WebUI also carries -- and that one *is* in the database.
    if (_temporary.contains(id)) {
      final account = captureAccount();
      final messages = _temporary.transcript(id);
      final now = DateTime.now();
      final title = messages.isEmpty
          ? ''
          : messages.first.content.split('\n').first;
      final conversation = Conversation(
        id: id,
        title: title,
        createdAt: now,
        updatedAt: now,
        messages: messages,
      );
      final parsedMessages = await _messages(
        messages,
        conversation: conversation,
      );
      final abilities = await _abilities(conversation, temporary: true);
      if (!account.isCurrent || !_temporary.contains(id)) return null;
      return ChatDetail(
        summary: ChatSummary(
          id: id,
          title: title,
          updatedAtMs: now.millisecondsSinceEpoch,
        ),
        messages: parsedMessages,
        temporary: true,
        abilities: abilities,
      );
    }
    final account = captureAccount();
    final conversations = await readSettled(
      _container,
      conversationsProvider.future,
    );
    if (!account.isCurrent) return null;
    // Only the pages the sidebar has loaded. A conversation further back --
    // a search hit, a `conduit://` link, a notification -- is still one to
    // open, so its absence here only means loading it without an envelope.
    final summary = conversations
        .where((candidate) => candidate.id == id)
        .firstOrNull;

    // The list carries envelopes only -- `conversationFromListEntry` builds
    // a summary with no message bodies, deliberately, because the sidebar
    // does not need them and loading 200 transcripts to draw a list would
    // be absurd. Reading `summary.messages` here therefore returned an
    // empty transcript for every conversation that was not created in this
    // session: the app could list two hundred chats and open none of them.
    //
    // `loadConversationProvider` is the loader that assembles a full
    // conversation from the database, with the network as a fallback.
    // The chat the app has open is what the app shows: its answer still
    // running, or a temporary chat stored nowhere.
    final open = turns?.appConversation(id);
    final appTemporary = turns?.appChatTemporary(id) ?? false;
    Conversation? full = open;
    try {
      full ??= await readSettled(
        _container,
        loadConversationProvider(id).future,
      );
    } on Object catch (error, stackTrace) {
      // A transcript that will not load is worth showing the envelope for
      // rather than pretending the conversation does not exist.
      DebugLogger.error(
        'chat-load-failed',
        scope: 'daemon/chats',
        error: error,
        stackTrace: stackTrace,
        data: <String, Object?>{'id': id},
      );
    }
    final conversation = full ?? summary;
    if (conversation == null) return null;

    // The chat's own prompt: `params.system` when set, an empty one
    // included (it replaces every other prompt, as a turn sends it), else
    // the legacy `chat.system` (what mobile's request sends ahead of the
    // user's own).
    final saved = conversation.chatParams[kChatParamSystem];
    final prompt = saved is String
        ? saved.trim()
        : conversation.systemPrompt?.trim();
    final opened = _summarize(conversation);
    final shareId = conversation.shareId;
    final queued =
        await _queued?.forChat(id) ?? const <String, QueuedCompletionDto>{};
    final parsedMessages = await _messages(
      conversation.messages,
      conversation: conversation,
      queued: queued,
    );
    var abilities = await _abilities(conversation, temporary: appTemporary);
    // The app's chat not stored yet has a `local:` id, as a temporary chat
    // does; only a temporary one is saved with Save Chat.
    if (open != null && !appTemporary) {
      abilities = abilities.copyWith(saveTemporary: false);
    }
    if (!account.isCurrent) return null;
    return ChatDetail(
      summary: opened,
      messages: parsedMessages,
      systemPrompt: prompt == null || prompt.isEmpty ? null : prompt,
      readOnly: opened.readOnly,
      abilities: abilities,
      temporary: appTemporary,
      shareId: shareId == null || shareId.isEmpty ? null : shareId,
      tasks: chatTaskDtos(conversation.metadata),
    );
  }

  /// What [conversation] offers, as the core decides it for a phone; none
  /// when that cannot be read.
  Future<ChatAbilities> _abilities(
    Conversation conversation, {
    bool temporary = false,
  }) async {
    // A Hermes chat (or an Open WebUI chat a Hermes turn ran in): its
    // agent's work can be watched; a Hermes session's own context read.
    final hermes = _container.read(hermesApiServiceProvider) != null;
    final native = isNativeHermesConversation(conversation);
    final hermesWork =
        hermes &&
        (native ||
            conversation.messages.any(
              (m) => m.metadata?['transport'] == kHermesTransport,
            ));
    final hermesContext = hermes && native;
    // An Open WebUI chat, as Run tells it: a temporary one (no storage to
    // tell by) is one when no answer came to it as a Direct or Hermes one.
    final openWebUiChat = _runsCode(conversation, temporary: temporary);
    final openWebUi =
        _container.read(apiServiceProvider) != null && !native && openWebUiChat;
    try {
      final offered = await chatActionAvailability(
        _container,
        conversation,
        temporary: temporary,
        mergeRunning: turns?.mergeRunning(conversation.id) ?? false,
      );
      return ChatAbilities(
        fork: offered.fork,
        export: offered.export,
        merge: offered.merge,
        branch: offered.branch,
        deleteMessages: offered.deleteMessages,
        markUnread: offered.markUnread,
        generateTitle: offered.generateTitle,
        share: offered.share,
        saveTemporary: offered.saveTemporary,
        compare: offered.compare,
        continueResponse: offered.continueResponse,
        stopAnswer: offered.stopAnswer,
        compact: offered.compact,
        hermesWork: hermesWork,
        hermesContext: hermesContext,
        openWebUi: openWebUi,
        runCode: openWebUiChat,
      );
    } on Object catch (error) {
      DebugLogger.error(
        'chat-abilities-failed',
        scope: 'daemon/chats',
        error: error,
      );
      return ChatAbilities(
        hermesWork: hermesWork,
        hermesContext: hermesContext,
        openWebUi: openWebUi,
      );
    }
  }

  /// Run on a code block of [RunCode.chatId]: its code, as shown, runs once
  /// on the Open WebUI server's own engine (`chats.runCode`).
  ///
  /// Refused (`capability.unsupported`) unless the chat is an Open WebUI
  /// chat ([chatRunsCode]) and its server runs code
  /// ([codeExecutionAvailableProvider], the rule `capabilities.codeExecution`
  /// follows). Sent only with the sign-in in charge when it was asked; an
  /// answer that comes back once another account is in charge is refused
  /// (`auth.sessionExpired`, `reason: account`), never shown. A connection
  /// lost, or no answer at all, is `net.connectionFailed` with
  /// `outcome: unknown`: the code may have run.
  Future<CodeRunResult> runCode(RunCode request) async {
    final account = AccountScope.capture(_container);
    final api = _container.read(apiServiceProvider);
    final auth = api?.captureAuthSnapshot();
    final chatId = request.chatId;
    final Conversation? conversation;
    if (mutations.isSharedLinkChatId(chatId)) {
      conversation = _sharedLinks.read(chatId)?.conversation;
    } else if (_temporary.contains(chatId)) {
      final now = DateTime.now();
      conversation = Conversation(
        id: chatId,
        title: '',
        createdAt: now,
        updatedAt: now,
        messages: _temporary.transcript(chatId),
      );
    } else if (hermesSessionOf(chatId) != null) {
      conversation = null;
    } else {
      conversation = await _loadFor(account, chatId);
    }
    final offered = await readServerRule(
      _container,
      () => _container.read(codeExecutionAvailableProvider),
      stale: (offered) => !offered,
    );
    account.require('running the code');
    if (api == null || auth == null || !offered || !_runsCode(conversation)) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'this chat\'s server does not run code',
      );
    }
    final CodeRunOutput output;
    try {
      output = await runCodeOnServer(api, request.code, auth: auth);
    } on DioException catch (error) {
      account.require('showing the run');
      throw _runCodeError(error);
    }
    account.require('showing the run');
    return CodeRunResult(
      stdout: output.stdout,
      stderr: output.stderr,
      result: output.result,
      images: output.images,
      truncated: output.truncated,
    );
  }

  /// [chatRunsCode] for [conversation], as both the offer
  /// (`abilities.runCode`) and `chats.runCode` ask it: a temporary chat is
  /// one kept in memory here or with a `local:` id.
  bool _runsCode(Conversation? conversation, {bool temporary = false}) {
    final id = conversation?.id;
    return chatRunsCode(
      conversation,
      temporary:
          temporary ||
          (id != null && (_temporary.contains(id) || isTemporaryChat(id))),
    );
  }

  /// What a failed run says. The server refusing because its settings
  /// changed (code execution off, another engine) reads them again, so the
  /// offer follows.
  RpcError _runCodeError(DioException error) {
    final status = error.response?.statusCode;
    // A proxy in front of the server gave up waiting: the code may still
    // run there, so this is no refusal.
    if (status == 502 || status == 503 || status == 504) {
      return RpcError(
        code: ConduitErrorCodes.connectionFailed,
        args: <String, String>{'status': '$status', 'outcome': 'unknown'},
        debugMessage: error.message,
      );
    }
    if (status == 400 || status == 403) {
      unawaited(
        _container
            .read(backendConfigProvider.notifier)
            .refresh()
            .catchError((Object _) {}),
      );
    }
    if (status != null) {
      return RpcError(
        code: status == 401
            ? ConduitErrorCodes.sessionExpired
            : ConduitErrorCodes.serverError,
        args: <String, String>{'status': '$status'},
        debugMessage: error.message,
      );
    }
    return switch (error.type) {
      // A request held back for another sign-in never went out.
      DioExceptionType.cancel => const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: <String, String>{'reason': 'account'},
        debugMessage: 'the sign-in changed before the code was sent',
      ),
      // No answer came back. A connection reset after the code went out
      // reads as a connection error too, so it may have run.
      _ => RpcError(
        code: ConduitErrorCodes.connectionFailed,
        args: const <String, String>{'outcome': 'unknown'},
        debugMessage: error.message,
      ),
    };
  }

  /// The core's chat search ([searchChats]), as the phone's sidebar runs
  /// it: the account in charge's server while it answers, merged with the
  /// chats kept on this device; this device's copy without it.
  ///
  /// Each hit carries the chat's summary when the list holds it, for a
  /// row's menus and markers, and the list's title and time. A newer query
  /// does not cancel an older one here: several windows and the palette
  /// search at once, and each drops the answers it no longer wants.
  ///
  /// A window searches again on every `chats.changed` and sync step, which
  /// come a chat at a time during a pull: the server's answer to the same
  /// words is reused for a few seconds ([_recentSearch]).
  Future<ChatSearchResults> search(ChatSearchQuery query) async {
    final trimmed = query.query.trim();
    // An empty query is not a search for everything. Returning the whole
    // history here would look like a working search and be one of the
    // slowest things the app can do.
    if (trimmed.isEmpty) return const ChatSearchResults();

    final account = AccountScope.capture(_container);
    // Read, whole, before the search reads the stores: a pull that ends
    // after this did not fill what the search reads, and only makes this
    // say "not complete". A read that fails says so too.
    final copyComplete = await _storedCopyCompleteOrNot();
    // That read waits on the database: another account in charge since is
    // not asked these words.
    account.require('the search began');
    final ChatSearchAnswer answer;
    try {
      answer = await searchChats(
        _container.read(chatSearchSourcesProvider),
        trimmed,
        limit: query.limit,
        recent: _recentSearch,
      );
    } on TagSearchUnavailable {
      throw const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        debugMessage: 'sign in to Open WebUI to search by tag',
      );
    }
    // Asked again for a local-only answer: a pull that started after the
    // first check may still be bringing chats in. Before the account check
    // below, as it waits on the database.
    final complete =
        !answer.unreadStore &&
        (!answer.localOnly ||
            (copyComplete && await _storedCopyCompleteOrNot()));
    // Found for the account that was in charge, not this one.
    account.require('the search answered');
    final listed = <String, Conversation>{
      for (final conversation
          in _container.read(conversationsProvider).value ??
              const <Conversation>[])
        conversationScopedId(conversation): conversation,
    };
    return ChatSearchResults(
      complete: complete,
      hits: <ChatSearchHit>[
        for (final found in answer.chats)
          if (listed[conversationScopedId(found.conversation)]
              case final conversation?)
            // The list's own copy: a server answer reused for a few seconds
            // may predate a rename.
            ChatSearchHit(
              chatId: found.conversation.id,
              title: conversation.title,
              // As the index produced it. Re-deriving a snippet in the UI
              // would mean reimplementing the tokenizer to agree with it.
              snippet: found.snippet,
              updatedAtMs: conversation.updatedAt.millisecondsSinceEpoch,
              summary: _summarize(conversation),
            )
          else
            ChatSearchHit(
              chatId: found.conversation.id,
              title: found.conversation.title,
              snippet: found.snippet,
              updatedAtMs: found.conversation.updatedAt.millisecondsSinceEpoch,
            ),
      ],
    );
  }

  /// Tells the windows of a change made here to the account's chats, and
  /// forgets the server's last search answer, which predates it.
  void _announceChange(ChatsChanged changed) {
    _recentSearch.forget();
    _events?.emit(ConduitEventSpecs.chatsChanged, changed);
  }

  /// [_storedCopyComplete], a read that fails counting as "not complete".
  Future<bool> _storedCopyCompleteOrNot() =>
      _storedCopyComplete().catchError((Object error) {
        DebugLogger.error(
          'copy-complete-failed',
          scope: 'daemon/chats',
          error: error,
        );
        return false;
      });

  /// Whether this device's copy of the account's chats has had its first
  /// full pull: its store is open, a pull of every list it syncs (for
  /// LibreChat, the live list and the archive) has succeeded, and none runs
  /// now. Each list's watermark is only set by a successful pass. A chat a
  /// later pull could not fetch is not looked for here.
  Future<bool> _storedCopyComplete() async {
    final repository = _container.read(chatDatabaseRepositoryProvider);
    if (_container.read(primaryAccountKindProvider) ==
        PrimaryAccountKind.libreChat) {
      final database = repository.libreChatLocation?.database;
      if (database == null) return false;
      // The archive is listed and pulled apart, with a marker of its own.
      for (final key in const [
        LibreChatSyncEngine.watermarkKey,
        LibreChatSyncEngine.archivedWatermarkKey,
      ]) {
        if (await database.syncMetaDao.getValue(key) == null) return false;
      }
      // After the reads: a pull that started during them is seen.
      return !(_container.read(libreChatSyncEngineProvider)?.pulling ?? false);
    }
    if (repository.openWebUiLocation == null) return false;
    final sync = _container.read(syncEngineProvider);
    return sync.phase == SyncPhase.idle &&
        sync.lastSuccessUpdatedAtWatermark != null;
  }

  // -----------------------------------------------------------------------
  // Tags
  // -----------------------------------------------------------------------

  Future<TagList> allTags() async =>
      TagList(tags: _tagsFrom(await _api.getAllChatTags()));

  /// The chat's tags as its server keeps them: the list's rows carry
  /// none.
  Future<TagList> chatTags(String chatId) async {
    if (_moved(chatId) case final moved?) chatId = await moved;
    final session = _container.read(openWebUiAuthSessionEpochProvider);
    final api = _api;
    final rows = await api.getChatTags(chatId);
    _stillThe(session, api);
    return TagList(tags: _tagsFrom(rows));
  }

  /// Still the account [session] and [api] were read under: one that
  /// signed in since, even on the same client, gets nothing of it.
  void _stillThe(Object session, ApiService api) {
    if (!identical(_container.read(apiServiceProvider), api) ||
        !identical(
          _container.read(openWebUiAuthSessionEpochProvider),
          session,
        )) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'the account changed while it was read',
      );
    }
  }

  Future<TagList> addTag(ChatTagEdit edit) async {
    if (_moved(edit.chatId) case final moved?) {
      edit = edit.copyWith(chatId: await moved);
    }
    final name = edit.name.trim();
    // Open WebUI refuses "none" too: it is what its filter UI means by
    // "untagged".
    if (name.isEmpty || name.toLowerCase() == 'none') {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a tag needs a name, and not "none"',
      );
    }
    final tags = await _api.addChatTag(edit.chatId, name);
    await _afterEnvelopeChange(edit.chatId);
    return TagList(tags: _tagsFrom(tags));
  }

  Future<TagList> removeTag(ChatTagEdit edit) async {
    if (_moved(edit.chatId) case final moved?) {
      edit = edit.copyWith(chatId: await moved);
    }
    final tags = await _api.removeChatTag(edit.chatId, edit.name.trim());
    await _afterEnvelopeChange(edit.chatId);
    return TagList(tags: _tagsFrom(tags));
  }

  /// Pulls one chat after a change Open WebUI makes without moving its
  /// `updated_at` -- a tag, a share link, and (as of 0.13) a new title or
  /// folder. The incremental pull only fetches
  /// chats whose timestamp moved, so it would never look at this one; and
  /// the windows are told only afterwards, or they would refetch the old
  /// copy.
  /// [account] is the API client the change was made with, when it was
  /// read before an earlier wait; otherwise the one signed in now.
  Future<void> _afterEnvelopeChange(
    String chatId, {
    ApiService? account,
  }) async {
    final madeWith = account ?? _container.read(apiServiceProvider);
    // Another account in charge since: its sync, its chats and its windows
    // are not this change's. Asked after each wait.
    bool changedAccount() =>
        !identical(_container.read(apiServiceProvider), madeWith);
    chatId = await _current(chatId);
    if (changedAccount()) return;
    try {
      await _container.read(primarySyncProvider).pullChatNow(chatId);
    } on Object catch (error) {
      DebugLogger.error(
        'envelope-pull-failed',
        scope: 'daemon/chats',
        error: error,
      );
    }
    if (changedAccount()) return;
    _container.invalidate(loadConversationProvider(chatId));
    _announceChange(ChatsChanged(chatId: chatId));
  }

  static List<TagDto> _tagsFrom(List<Map<String, dynamic>> rows) => <TagDto>[
    for (final row in rows)
      if (row['id'] != null)
        TagDto(id: '${row['id']}', name: '${row['name'] ?? row['id']}'),
  ];

  // -----------------------------------------------------------------------
  // Mutations
  // -----------------------------------------------------------------------
  //
  // Each writes to the server and then republishes the conversation list,
  // because `conversationsProvider` is a projection of the local database
  // and the server write does not touch it. Without the refresh the sidebar
  // keeps showing the old title until something else happens to invalidate
  // it, which reads as the rename having failed.

  //
  // A direct chat kept on this computer (`direct-local:`) is not on the
  // server: it changes in the core's direct-local database, as mobile's
  // does, and needs no Open WebUI account.

  static bool _isDirectLocal(String id) => id.startsWith('direct-local:');

  Future<ChatList> rename(String id, String title) async {
    if (_moved(id) case final moved?) id = await moved;
    final trimmed = title.trim();
    if (trimmed.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a chat title must not be empty',
      );
    }
    if (_isDirectLocal(id)) {
      await mutations.renameDirectLocalConversation(_container, id, trimmed);
      return _refresh();
    }
    if (_isLibreChat(id)) {
      // Written here at once, and to the server through LibreChat's own
      // outbox, as the phone renames one.
      await renameLibreChatConversation(_container, id, trimmed);
      return _refresh();
    }
    // Refused while signed out, as the other Open WebUI writes here are.
    final api = _api;
    final bool current;
    try {
      // In the chat's lock, so a save of the chat under way cannot put back
      // the title it read before.
      current = await renameOpenWebUiConversation(_container, id, trimmed);
    } on OpenWebUiAccountChangedException {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: <String, String>{'reason': 'account'},
        debugMessage: 'the account changed before the chat was renamed',
      );
    }
    // Renamed in an account signed out of since: not one of these chats.
    if (current) await _afterEnvelopeChange(id, account: api);
    return _refresh();
  }

  Future<ChatList> setPinned(String id, {required bool value}) async {
    if (_moved(id) case final moved?) id = await moved;
    if (_isDirectLocal(id)) {
      await mutations.pinConversation(_container, id, value);
    } else if (_isLibreChat(id)) {
      await pinConversation(_container, _libreChatScoped(id), value);
    } else {
      final account = AccountScope.capture(_container);
      await _onServer(id, (api) => api.pinConversation(id, value));
      _onOpenChat(id, account, (open) => open.copyWith(pinned: value));
    }
    return _refresh();
  }

  Future<ChatList> setArchived(String id, {required bool value}) async {
    if (_moved(id) case final moved?) id = await moved;
    await _archive(id, value);
    return _refresh();
  }

  /// Direct's local chats and LibreChat's are archived where they are kept;
  /// the rest on the server. Each leaves the chat the app shows, by the
  /// core's rule, once archived.
  Future<void> _archive(String id, bool value) async {
    if (_isDirectLocal(id)) {
      return mutations.archiveConversation(_container, id, value);
    }
    if (_isLibreChat(id)) {
      return archiveConversation(_container, _libreChatScoped(id), value);
    }
    // The chat the app shows leaves the screen by the core's rule, as the
    // sidebar's archive leaves it; brought back, it stays, unarchived.
    final account = AccountScope.capture(_container);
    await archiveOpenWebUiConversation(
      _container,
      id,
      value,
      () => _onServer(id, (api) => api.archiveConversation(id, value)),
    );
    if (!value) {
      _onOpenChat(id, account, (open) => open.copyWith(archived: false));
    }
  }

  /// The chat the app shows, when it is [id], as [change] leaves it: the
  /// app's own pin, archive and move change it as well, and `chats.get`
  /// reads it for its envelope. A pull keeps the chat it holds as it was.
  /// Nothing once another account is in charge.
  void _onOpenChat(
    String id,
    AccountScope account,
    Conversation Function(Conversation open) change,
  ) {
    final open = _container.read(activeConversationProvider);
    if (!account.isCurrent ||
        open == null ||
        !conversationMatchesScopedId(open, id)) {
      return;
    }
    _container.read(activeConversationProvider.notifier).set(change(open));
  }

  /// Makes [change], a pin or archive of Open WebUI chat [id] that this
  /// daemon does not write to the chat's row, and notes it, under the
  /// chat's lock: a pull that read the server before then writes nothing
  /// over the chat. Noted even when the request fails, which may be after
  /// the server took it.
  ///
  /// It goes as the account that asked, to its server and its database: one
  /// that another account replaced while the chat was busy is refused.
  Future<void> _onServer(
    String id,
    Future<void> Function(ApiService api) change,
  ) async {
    final session = _container.read(openWebUiAuthSessionEpochProvider);
    final api = _api;
    final database = _container.read(appDatabaseProvider);
    await _container.read(chatLocksProvider).runExclusive(id, () async {
      if (!identical(
        session,
        _container.read(openWebUiAuthSessionEpochProvider),
      )) {
        throw const RpcError(
          code: ConduitErrorCodes.sessionExpired,
          debugMessage: 'the account changed',
        );
      }
      try {
        await change(api);
      } finally {
        database?.chatsDao.noteEnvelopeChanged(id);
      }
    });
  }

  /// Whether chat [id] is one of the LibreChat account's: its changes go
  /// through the core's LibreChat mutations, which write the account's own
  /// database and queue the server write, never to Open WebUI.
  bool _isLibreChat(String id) {
    final identity = ChatStorageIdentity.parse(id);
    if (identity.storage == ChatStorageKind.libreChat) return true;
    final listed = _container
        .read(conversationsProvider)
        .value
        ?.where((conversation) => conversation.id == id)
        .firstOrNull;
    if (listed != null) return isLibreChatConversation(listed);
    // Not listed yet (a copy just made, say): a server chat is the account
    // in charge's.
    return identity.storage == null &&
        !id.startsWith('local:') &&
        _container.read(primaryAccountKindProvider) ==
            PrimaryAccountKind.libreChat;
  }

  /// [id] as the core's mutations know a LibreChat chat whether or not the
  /// list holds it yet (a copy just made): a bare server id they would
  /// otherwise take for Open WebUI's.
  static String _libreChatScoped(String id) {
    final identity = ChatStorageIdentity.parse(id);
    if (identity.storage != null) return id;
    return ChatStorageIdentity(
      rawId: identity.rawId,
      storage: ChatStorageKind.libreChat,
    ).scopedId;
  }

  Future<ChatList> delete(String id) async {
    if (_moved(id) case final moved?) id = await moved;
    // Never on the server: forgetting it here is the whole delete.
    if (_temporary.contains(id)) {
      _temporary.delete(id);
      await directFiles?.releaseChat(id);
      _events?.emit(ConduitEventSpecs.chatsChanged, ChatsChanged(chatId: id));
      return _refresh();
    }
    await _deleteConversation(id);
    return _refresh();
  }

  /// Deletes through the core, with [id] scoped to LibreChat when this
  /// account would take it for one (a copy not listed yet).
  Future<void> _deleteConversation(String id) async {
    if (_isDirectLocal(id)) {
      await mutations.deleteConversation(_container, id);
    } else if (_isLibreChat(id)) {
      await mutations.deleteConversation(_container, _libreChatScoped(id));
    } else {
      // Refused while signed out, as the other Open WebUI writes here are.
      final _ = _api;
      await mutations.deleteConversation(_container, id);
    }
    await directFiles?.releaseChat(id);
  }

  /// Many conversations at once, one server call each -- Open
  /// WebUI has no bulk endpoints -- and one refresh at the end rather than
  /// a pull per conversation.
  ///
  /// Carries on past a failure and reports it: a conversation already
  /// deleted elsewhere is no reason to leave the other nineteen alone.
  Future<BulkChatsResult> bulk(BulkChats request) async {
    // Every id checked before any is looked up, so a refusal leaves no
    // lookup behind; then each looked up once, as the request arrives, and
    // waited for only when one may have moved: the batch acts for the
    // account it came under, or not at all.
    for (final id in request.chatIds) {
      refuseOtherAccountsChat(_container, id);
    }
    final lookups = <Future<String>?>[
      for (final id in request.chatIds) _moved(id),
    ];
    if (lookups.any((lookup) => lookup != null)) {
      final account = AccountScope.capture(_container);
      final ids = await Future.wait(<Future<String>>[
        for (var i = 0; i < lookups.length; i++)
          lookups[i] ?? Future<String>.value(request.chatIds[i]),
      ]);
      account.require('the chats\' ids were read');
      request = request.copyWith(chatIds: ids);
    }
    final failed = <String>[];
    for (final id in request.chatIds.toSet()) {
      try {
        switch (request.action) {
          case BulkChatAction.archive:
            await _archive(id, true);
          case BulkChatAction.unarchive:
            await _archive(id, false);
          case BulkChatAction.delete:
            await _deleteConversation(id);
          case BulkChatAction.move:
            await _api.moveConversationToFolder(id, request.folderId);
            await _afterEnvelopeChange(id);
        }
      } on Object catch (error) {
        DebugLogger.error(
          'bulk-item-failed',
          scope: 'daemon/chats',
          error: error,
          data: <String, Object?>{'id': id, 'action': request.action.name},
        );
        failed.add(id);
      }
    }
    return BulkChatsResult(list: await _refresh(), failed: failed);
  }

  /// Every message on every branch, for the overview, from the
  /// local copy -- which keeps the whole tree, not just the path shown.
  Future<ChatTree> tree(String chatId) async {
    if (_moved(chatId) case final moved?) chatId = await moved;
    final database = _isDirectLocal(chatId)
        ? _container.read(directLocalDatabaseProvider)
        : _container.read(appDatabaseProvider);
    if (database == null) return ChatTree(chatId: chatId);
    final chat = await database.chatsDao.getChat(chatId);
    final rows = await database.messagesDao.getForChat(chatId);
    return ChatTree(
      chatId: chatId,
      currentId: chat?.currentMessageId,
      nodes: <ChatTreeNode>[
        for (final row in rows)
          ChatTreeNode(
            id: row.id,
            parentId: row.parentId,
            role: row.role,
            preview: _preview(row.content),
            // Stored as Open WebUI sends it, in seconds.
            timestampMs: row.createdAt * 1000,
            model: row.model,
            serverRows: _storedServerRows(row.role, row.content, row.payload),
          ),
      ],
    );
  }

  /// The rows of a stored message Open WebUI's server wrote, from its
  /// stored `meta`; empty for any other message.
  static List<ServerWrittenRowDto> _storedServerRows(
    String role,
    String content,
    String payload,
  ) {
    // Most rows have no `meta`; skip decoding those.
    if (role != 'user' || !payload.contains('"internal"')) {
      return const <ServerWrittenRowDto>[];
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } on FormatException {
      return const <ServerWrittenRowDto>[];
    }
    final meta = decoded is Map ? decoded['meta'] : null;
    final kind = serverWrittenKindOf(role, meta);
    return kind == null
        ? const <ServerWrittenRowDto>[]
        : serverRowDtos(
            serverWrittenRowsOf(
              kind,
              content,
              chats: serverWrittenChatsOf(role, meta) ?? const {},
            ),
          );
  }

  /// Shows the branch through [ChatCurrent.messageId].
  ///
  /// The core's own branch switch, as a phone's version pager and version
  /// list make it: the newest reply down from there becomes the chat's
  /// current message, stored and queued for the server under the chat's lock,
  /// then sent. With [ChatCurrent.alternativeTo] the message must be another
  /// answer to the same message in the same role (Continue from This
  /// Response). Refused while the chat is answering.
  Future<ChatDetail?> setCurrent(ChatCurrent request) async {
    final account = AccountScope.capture(_container);
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    _refuseWhileAnswering(request.chatId);
    // The last answer's own pulls first: one that read the server before
    // this change and lands after it would put the old branch back. And a
    // scope left from that answer holds the branch it showed.
    await turns?.settled(request.chatId);
    turns?.forgetIdle(request.chatId);
    // A chat made here that a drain is storing goes as the chat it becomes,
    // for as long as a create takes; past that, as it is.
    final made = await _current(request.chatId);
    if (TemporaryChats.isTemporary(made)) {
      await Future.any<void>([
        _container
            .read(syncEngineProvider.notifier)
            .untilCreateTried(made)
            .catchError((Object _) {}),
        _pause(_createWait),
      ]);
    }
    var loadedAs = await _current(request.chatId);
    // An answer that started while this waited is one running, as at the
    // start: under the id asked for, or the one the chat has since.
    _refuseWhileAnswering(request.chatId);
    _refuseWhileAnswering(loadedAs);
    var conversation = await _loadFor(account, loadedAs);
    Future<String> select() async {
      // Made again after a drain, which moves a chat made here to its
      // server id: the chat as it goes now.
      final chatId = await _current(request.chatId);
      if (chatId != loadedAs) {
        loadedAs = chatId;
        conversation = await _loadFor(account, chatId);
      }
      try {
        return (await selectChatBranch(
          _container,
          conversation: conversation,
          messageId: request.messageId,
          alternativeTo: request.alternativeTo,
        )).leafId;
      } on ChatBranchException catch (error) {
        throw branchError(error);
      }
    }

    final leaf = await select();
    // Sent now, so the server's copy (and another device) has it before the
    // window reads the chat again.
    await _drain();
    // The drain stores a chat made here, which moves it to its server id.
    await _confirmBranch(request.chatId, leaf, select, account);
    // The choice stands. An account in charge since is told nothing of it,
    // and the chat is not read under it.
    if (!account.isCurrent) return null;
    final chatId = await _current(request.chatId);
    // Again after that lookup, which can wait on a drain.
    if (!account.isCurrent) return null;
    turns?.forgetIdle(chatId);
    _container.invalidate(loadConversationProvider(chatId));
    _events?.emit(ConduitEventSpecs.chatsChanged, ChatsChanged(chatId: chatId));
    return get(chatId);
  }

  /// Makes sure the server kept [leaf] as [chatId]'s current message.
  ///
  /// Open WebUI finishes writing an answer a moment after its stream ends,
  /// and that write can put the branch back to the answer just written; a
  /// pull that read the server before the switch can do the same here. So
  /// the server is asked, and the switch made again from what it now has,
  /// a few times at most.
  ///
  /// Asked of the account that chose ([account]) only: once another is in
  /// charge, the server is not asked through its client.
  Future<void> _confirmBranch(
    String chatId,
    String leaf,
    Future<String> Function() select,
    AccountScope account,
  ) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      await _pause(const Duration(milliseconds: 300));
      if (!account.isCurrent) return;
      final current = await _current(chatId);
      // Again after that lookup: the read below goes through whichever
      // account's client is in charge by then.
      if (!account.isCurrent) return;
      try {
        final raw = await _api.getChatRaw(current);
        final chat = raw?['chat'];
        final history = chat is Map ? chat['history'] : null;
        if (history is! Map || history['currentId'] == leaf) return;
      } on Object catch (error) {
        DebugLogger.error(
          'branch-check-failed',
          scope: 'daemon/chats',
          error: error,
        );
        return;
      }
      if (!account.isCurrent) return;
      try {
        await _container.read(syncEngineProvider.notifier).pullChatNow(current);
      } on Object catch (error) {
        DebugLogger.error('pull-failed', scope: 'daemon/chats', error: error);
      }
      // The choice is made again only for the account that made it: under
      // another, the chat is not there to choose in.
      if (!account.isCurrent) return;
      try {
        await select();
      } on Object {
        // The choice landed before this. Under another account the core
        // refuses to make it again, which is no failure of the choice.
        if (!account.isCurrent) return;
        rethrow;
      }
      await _drain();
    }
  }

  /// Sends what this account has queued for the server, for at most a few
  /// seconds; a slow server gets it with the next sync.
  Future<void> _drain() async {
    final database = _container.read(appDatabaseProvider);
    if (database == null) return;
    try {
      await _container
          .read(syncEngineProvider.notifier)
          .drainNowForDatabase(database)
          .timeout(const Duration(seconds: 5));
    } on Object catch (error) {
      DebugLogger.error('drain-failed', scope: 'daemon/chats', error: error);
    }
  }

  /// A stale Hermes chat whose gateway read failed (or found no client):
  /// the window clears what it showed of it (`reason: staleNotRead`).
  static RpcError _staleNotRead(Object? error) => RpcError(
    code: ConduitErrorCodes.connectionFailed,
    args: const <String, String>{'reason': 'staleNotRead'},
    debugMessage: error == null
        ? 'Hermes is off; this chat could not be read again'
        : 'this chat could not be read again: $error',
  );

  /// The text of answer [messageId] in [chatId] (or of the version with
  /// that id), with the model that wrote it: what Read Aloud reads. Read
  /// where `chats.get` reads it: a Hermes session's transcript is Hermes's,
  /// a temporary chat's is in this daemon's memory.
  Future<({String content, String? model})> answerFor(
    String chatId,
    String messageId,
  ) async {
    final List<core.ChatMessage> messages;
    if (hermesSessionOf(chatId) case final sessionId? when _hermes != null) {
      messages = await _hermes.transcript(sessionId);
    } else if (_temporary.contains(chatId)) {
      messages = _temporary.transcript(chatId);
    } else if (mutations.isSharedLinkChatId(chatId)) {
      messages = _sharedMessages(chatId);
    } else {
      messages = (await _load(chatId)).messages;
    }
    for (final message in messages) {
      if (message.id == messageId) {
        return (content: message.content, model: message.model);
      }
      for (final version in message.versions) {
        if (version.id == messageId) {
          return (content: version.content, model: version.model);
        }
      }
    }
    throw RpcError(
      code: ConduitErrorCodes.notFound,
      args: <String, String>{'messageId': messageId},
      debugMessage: 'no such message in that chat',
    );
  }

  /// The model [chatId] answers with.
  Future<String?> modelOf(String chatId) async => (await _load(chatId)).model;

  /// [chatId] as the core loads it, or not found.
  Future<Conversation> _load(String chatId) async {
    if (_moved(chatId) case final moved?) chatId = await moved;
    try {
      return await readSettled(
        _container,
        loadConversationProvider(chatId).future,
      );
    } on Object catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        args: <String, String>{'chatId': chatId},
        debugMessage: 'could not open that chat: $error',
      );
    }
  }

  Future<String>? _moved(String id) => movedChatId(_container, id);

  /// [_load] for [account]: refused once another account is in charge,
  /// before the read (nothing is asked under another account) and after it,
  /// even where the read itself failed because of the change.
  Future<Conversation> _loadFor(AccountScope account, String chatId) async {
    account.require('reading the chat');
    final Conversation conversation;
    try {
      conversation = await _load(chatId);
    } on RpcError {
      account.require('reading the chat');
      rethrow;
    }
    account.require('reading the chat');
    return conversation;
  }

  /// [chatId] as the chat goes now, read where it is used after a wait: a
  /// chat made here may have moved to its server id meanwhile. Not a check
  /// of who asked: the request already acted for its account.
  Future<String> _current(String chatId) async {
    final current = currentChatId(_container, chatId);
    return current is String ? current : await current;
  }

  void _refuseWhileAnswering(String chatId) {
    if (turns?.isRunning(chatId) ?? false) {
      throw RpcError(
        code: ConduitErrorCodes.conflict,
        args: const <String, String>{'reason': 'responseRunning'},
        debugMessage: 'that chat is still answering',
      );
    }
  }

  /// A branch operation the core refused, as the windows read it: the core's
  /// reason in `args.reason`.
  static RpcError branchError(ChatBranchException error) => RpcError(
    code: switch (error.reason) {
      ChatBranchFailure.responseRunning ||
      ChatBranchFailure.forkConflict => ConduitErrorCodes.conflict,
      ChatBranchFailure.messageNotFound ||
      ChatBranchFailure.notAnAlternative ||
      ChatBranchFailure.forkSourceMissing => ConduitErrorCodes.notFound,
      ChatBranchFailure.offline => ConduitErrorCodes.offline,
      ChatBranchFailure.ownerChanged => ConduitErrorCodes.sessionExpired,
      ChatBranchFailure.forkForbidden => ConduitErrorCodes.unauthorized,
      ChatBranchFailure.unavailable ||
      ChatBranchFailure.forkUnsupported => ConduitErrorCodes.unsupported,
      ChatBranchFailure.forkFailed => ConduitErrorCodes.serverError,
    },
    args: <String, String>{'reason': error.reason.name},
    debugMessage: 'the branch operation was refused: ${error.reason.name}',
  );

  // -----------------------------------------------------------------------
  // Fork, export, title, read state
  // -----------------------------------------------------------------------

  /// A new chat from the start of [ForkChat.chatId] to its message
  /// [ForkChat.messageId]: Open WebUI's fork, through the core, stored here
  /// as the server made it. Every window's sidebar lists it.
  Future<ChatForked> fork(ForkChat request) async {
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    _refuseWhileAnswering(request.chatId);
    if (_isLibreChat(request.chatId)) {
      // LibreChat's fork: the chat up to that message, copied on its
      // server, as the phone's Branch in New Chat does.
      final copy = await copyLibreChatConversation(
        _container,
        request.chatId,
        upToMessageId: request.messageId,
      );
      _announceChange(const ChatsChanged());
      return ChatForked(chatId: copy.id);
    }
    final conversation = await _load(request.chatId);
    final ({String chatId, bool opened}) outcome;
    try {
      outcome = await forkChatAtMessage(
        _container,
        conversation: conversation,
        messageId: request.messageId,
      );
    } on ChatBranchException catch (error) {
      throw branchError(error);
    }
    _announceChange(const ChatsChanged());
    return ChatForked(chatId: outcome.chatId);
  }

  /// Duplicate Chat: a copy of the whole of chat [chatId] on its server,
  /// stored here as the server made it -- Open WebUI's Clone ("Clone of …")
  /// through the core, or LibreChat's duplicate. Every window's sidebar
  /// lists it.
  Future<ChatForked> clone(String chatId) async {
    final account = AccountScope.capture(_container);
    if (_moved(chatId) case final moved?) chatId = await moved;
    if (_isLibreChat(chatId)) {
      if (_answersNow(await _loadFor(account, chatId))) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          args: <String, String>{'reason': 'responseRunning'},
          debugMessage: 'that chat is still answering',
        );
      }
      try {
        final copy = await copyLibreChatConversation(_container, chatId);
        // The copy is the asking account's: another in charge since hears
        // nothing of it.
        if (account.isCurrent) {
          _announceChange(const ChatsChanged());
        }
        return ChatForked(chatId: copy.id);
      } on LibreChatApiException catch (error) {
        throw RpcError(
          code: ConduitErrorCodes.serverError,
          args: <String, String>{'detail': error.message},
          debugMessage: 'the chat could not be duplicated: ${error.message}',
        );
      }
    }
    final conversation = await _loadFor(account, chatId);
    final String copyId;
    try {
      copyId = await cloneChatOnServer(
        _container,
        conversation: conversation,
        answering: () => _answersNow(conversation),
      );
    } on ChatBranchException catch (error) {
      throw branchError(error);
    }
    // The copy is the asking account's: another in charge since hears
    // nothing of it.
    if (account.isCurrent) {
      _announceChange(const ChatsChanged());
    }
    return ChatForked(chatId: copyId);
  }

  /// Whether [conversation] answers now: a turn of these services, a chat
  /// the core lists as answering (on the phone, the app runs its own turns,
  /// which these services never see), or the app's open chat while its
  /// answer streams, which a server may never report.
  bool _answersNow(Conversation conversation) {
    if (turns?.isRunning(conversation.id) ?? false) return true;
    if (conversationIsAmong(
      conversation,
      _container.read(answeringChatIdsProvider),
    )) {
      return true;
    }
    final open = _container.read(activeConversationProvider);
    return open != null &&
        conversationScopedId(open) == conversationScopedId(conversation) &&
        _container.read(isChatStreamingProvider);
  }

  /// A shared chat's link: read through the account in charge when its
  /// server is that account's, and kept to show read-only. A link to
  /// another account's server, or to one no account is on, is answered
  /// with that, and nothing is fetched.
  Future<SharedLinkOpened> openShared(SharedLinkRef request) async {
    final link = mutations.parseSharedChatLink(request.url);
    if (link == null) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'not a shared chat link',
      );
    }
    final account = AccountScope.capture(_container);
    final match = await mutations.sharedChatLinkAccount(_container, link);
    account.require('reading the link');
    final server = link.server.host;
    switch (match.kind) {
      case mutations.SharedLinkAccountKind.other:
        return SharedLinkOpened(
          outcome: SharedLinkOutcome.otherAccount,
          accountId: match.accountId,
          server: server,
        );
      case mutations.SharedLinkAccountKind.none:
        return SharedLinkOpened(
          outcome: SharedLinkOutcome.noAccount,
          server: server,
        );
      case mutations.SharedLinkAccountKind.inCharge:
        break;
    }
    final mutations.SharedChatRead read;
    try {
      read = await mutations.readSharedChatLink(_container, link);
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status == 401 || status == 403 || status == 404) {
        throw const RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'no shared chat this account may read at that link',
        );
      }
      final offline =
          error.type == DioExceptionType.connectionError ||
          error.type == DioExceptionType.connectionTimeout;
      throw RpcError(
        code: offline
            ? ConduitErrorCodes.offline
            : ConduitErrorCodes.serverError,
        debugMessage: 'the shared chat could not be read',
      );
    }
    account.require('opening the shared chat');
    if (read.ownChatId case final own?) {
      return SharedLinkOpened(
        outcome: SharedLinkOutcome.ownChat,
        chatId: own,
        server: server,
      );
    }
    bool canClone;
    try {
      canClone = await _container.read(
        mutations.openWebUiChatImportAllowedProvider.future,
      );
    } on Object {
      canClone = false;
    }
    account.require('opening the shared chat');
    _sharedLinks.keep(
      link.chatId,
      read.conversation!,
      url: link.url.toString(),
      canClone: canClone,
      account: account,
      storedWords: read.storedWords,
    );
    return SharedLinkOpened(
      outcome: SharedLinkOutcome.opened,
      chatId: link.chatId,
      server: server,
    );
  }

  /// The messages of the shared chat [chatId] opened from its link, for the
  /// account that opened it; not found otherwise.
  List<core.ChatMessage> _sharedMessages(String chatId) {
    final shared = _sharedLinks.read(chatId);
    if (shared == null) {
      throw const RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'no shared chat open under that id',
      );
    }
    return shared.conversation.messages;
  }

  /// Clone Chat on a shared chat opened from its link: a copy in the
  /// account's own chats; answers with its id.
  Future<ChatForked> cloneShared(String chatId) async {
    final account = AccountScope.capture(_container);
    if (_sharedLinks.read(chatId) == null) {
      throw const RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'no shared chat open under that id',
      );
    }
    final shareId = chatId.substring(mutations.kSharedLinkChatIdPrefix.length);
    final String copyId;
    try {
      copyId = await mutations.cloneSharedChatOnServer(_container, shareId);
    } on ChatBranchException catch (error) {
      throw branchError(error);
    }
    // The copy is the asking account's: another in charge since hears
    // nothing of it.
    if (account.isCurrent) {
      _announceChange(const ChatsChanged());
    }
    return ChatForked(chatId: copyId);
  }

  /// The words an edit of an answer starts from, as stored on this device:
  /// the core's [editableChatAnswerText], for the account that asked.
  Future<AnswerText> answerText(AnswerRef request) async {
    // A shared chat's words as its share stores them (never as drawn);
    // null leaves the window its own fallback.
    if (mutations.isSharedLinkChatId(request.chatId)) {
      final shared = _sharedLinks.read(request.chatId);
      if (shared == null) {
        throw const RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'no shared chat open under that id',
        );
      }
      return AnswerText(text: shared.storedWords[request.messageId]);
    }
    final account = AccountScope.capture(_container);
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    final conversation = await _loadFor(account, request.chatId);
    try {
      final text = await editableChatAnswerText(
        _container,
        conversation: conversation,
        messageId: request.messageId,
      );
      account.require('reading the answer');
      return AnswerText(text: text);
    } on ChatBranchException catch (error) {
      throw branchError(error);
    }
  }

  /// What Copy and Share give for a message, a version shown in an
  /// answer's place, or a grouped response's answers in order: the core's
  /// [messageCopyText] over the transcript [get] answers with, so a page
  /// copies what it was given to draw.
  Future<MessageCopyText> copyText(MessageCopyRef request) async {
    final ids = request.messageIds;
    final version = request.version;
    if (ids.isEmpty || (version != null && (ids.length > 1 || version < 0))) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage:
            'messages.copyText needs a message id, and a version only of '
            'one answer',
      );
    }
    final chat = await get(request.chatId);
    if (chat == null) {
      throw const RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'no chat under that id',
      );
    }
    final shown = <String, ChatMessageDto>{
      for (final message in chat.messages)
        if (!message.hidden) message.id: message,
    };
    final messages = <ChatMessageDto>[
      for (final id in ids)
        shown[id] ??
            (throw const RpcError(
              code: ConduitErrorCodes.notFound,
              debugMessage: 'no shown message under that id',
            )),
    ];
    if (messages case [final message] when message.role == 'user') {
      if (version != null) {
        throw const RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'a question has no versions to copy',
        );
      }
      return MessageCopyText(
        text: messageCopyText([message.content], question: true),
      );
    }
    if (messages case [final message]) {
      final String content;
      if (version == null) {
        content = message.content;
      } else if (version < message.versions.length) {
        content = message.versions[version].content;
      } else {
        throw const RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'that answer has no such version',
        );
      }
      return MessageCopyText(
        text: messageCopyText([stripAssistantContentPlaceholders(content)]),
      );
    }
    if (messages.any((message) => message.role != 'assistant')) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a grouped response holds answers only',
      );
    }
    return MessageCopyText(
      text: messageCopyText([for (final message in messages) message.content]),
    );
  }

  /// Save, or Save as Copy, on an answer edited in place: the core's
  /// [editChatAnswer], stored and queued under the chat's lock, then sent.
  /// Refused while the chat is answering. Answers with the chat afterwards.
  Future<ChatDetail?> editAnswer(EditAnswer request) async {
    final account = AccountScope.capture(_container);
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    if (request.text.trim().isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'messages.editAnswer needs a non-empty text',
      );
    }
    return _changeStoredTurns(account, request.chatId, (conversation) async {
      await editChatAnswer(
        _container,
        conversation: conversation,
        messageId: request.messageId,
        text: request.text,
        asCopy: request.asCopy,
      );
    });
  }

  /// Generate Message Pair: the core's [addChatMessagePair], stored and
  /// queued like [editAnswer]. Answers with the new ids and the chat.
  Future<MessagePairAdded> addPair(AddMessagePair request) async {
    final account = AccountScope.capture(_container);
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    if (request.text.trim().isEmpty || request.model.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'messages.addPair needs a text and a model',
      );
    }
    late final ({String questionId, String answerId}) ids;
    final chat = await _changeStoredTurns(account, request.chatId, (
      conversation,
    ) async {
      ids = await addChatMessagePair(
        _container,
        conversation: conversation,
        text: request.text,
        model: request.model,
      );
    });
    return MessagePairAdded(
      questionId: ids.questionId,
      answerId: ids.answerId,
      chat: chat,
    );
  }

  /// Runs [change] on the stored copy of [chatId] once no answer runs in it,
  /// sends what it queued, and answers with the chat afterwards: for
  /// [account], which asked, only (refused once another is in charge, and
  /// answered with no chat when one took charge after the change landed).
  Future<ChatDetail?> _changeStoredTurns(
    AccountScope account,
    String chatId,
    Future<void> Function(Conversation conversation) change,
  ) async {
    _refuseWhileAnswering(chatId);
    // The last answer's own pulls first: one that read the server before
    // this change and lands after it would put the old text back.
    await turns?.settled(chatId);
    account.require('changing the chat');
    turns?.forgetIdle(chatId);
    _refuseWhileAnswering(chatId);
    final conversation = await _loadFor(account, chatId);
    try {
      await change(conversation);
    } on ChatBranchException catch (error) {
      throw branchError(error);
    }
    await _drain();
    if (!account.isCurrent) return null;
    turns?.forgetIdle(chatId);
    _container.invalidate(loadConversationProvider(chatId));
    _announceChange(ChatsChanged(chatId: chatId));
    final chat = await get(chatId);
    // Read after a wait: another account in charge by then is not answered
    // with its chat of that id. The change landed; no chat says so.
    return account.isCurrent ? chat : null;
  }

  /// [ExportChat.chatId] as a file: the JSON backup Open WebUI imports, every
  /// branch, or the shown branch as Markdown, read from the stored copy.
  Future<ChatExportFile> export(ExportChat request) async {
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    // A Hermes session: the gateway's every message, as Hermes Desktop
    // exports it. It has no Markdown transcript.
    if (hermesSessionOf(request.chatId) case final sessionId?
        when _hermes != null) {
      if (request.format != ChatExportFormat.json) {
        throw const RpcError(
          code: ConduitErrorCodes.unsupported,
          debugMessage: 'a Hermes chat exports as JSON only',
        );
      }
      return _hermes.export(sessionId, now: _now());
    }
    final conversation = await _load(request.chatId);
    final owner = captureChatMutationOwner(_container, conversation);
    final now = _now();
    try {
      switch (request.format) {
        case ChatExportFormat.json:
          final export = await exportOpenWebUiChat(
            _container,
            conversation: conversation,
            owner: owner,
          );
          return ChatExportFile(
            fileName: chatExportFileName(
              export.title.isEmpty ? conversation.title : export.title,
              now,
              'json',
            ),
            content: export.toJson(),
            mimeType: 'application/json',
            hasUnsyncedChanges: export.hasUnsyncedChanges,
          );
        case ChatExportFormat.markdown:
          final markdown = await exportOpenWebUiChatTranscript(
            _container,
            conversation: conversation,
            owner: owner,
          );
          return ChatExportFile(
            fileName: chatExportFileName(conversation.title, now, 'md'),
            content: markdown,
            mimeType: 'text/markdown',
          );
      }
    } on ChatBranchException catch (error) {
      throw branchError(error);
    }
  }

  final Set<String> _titlesBeingGenerated = <String>{};

  /// Asks the server's model for a title, as the phone's Generate Title
  /// does, and saves it unless the chat was renamed meanwhile.
  Future<GeneratedTitle> generateTitle(String chatId) async {
    if (_moved(chatId) case final moved?) chatId = await moved;
    if (!_titlesBeingGenerated.add(chatId)) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        debugMessage: 'a title is already being made for that chat',
      );
    }
    try {
      final account = _container.read(apiServiceProvider);
      final GeneratedConversationTitle generated;
      try {
        generated = await generateConversationTitle(_container, chatId);
      } on RpcError {
        rethrow;
      } on Object catch (error) {
        throw RpcError(
          code: ConduitErrorCodes.serverError,
          debugMessage: 'the title could not be made: $error',
        );
      }
      // Saved in an account signed out of since: not one of these chats.
      if (generated.outcome == ConversationTitleOutcome.saved &&
          generated.current) {
        await _afterEnvelopeChange(chatId, account: account);
      }
      return GeneratedTitle(
        outcome: switch (generated.outcome) {
          ConversationTitleOutcome.saved => GenerateTitleOutcome.saved,
          ConversationTitleOutcome.none => GenerateTitleOutcome.none,
          ConversationTitleOutcome.unchanged ||
          ConversationTitleOutcome.kept => GenerateTitleOutcome.unchanged,
        },
        title: generated.title,
      );
    } finally {
      _titlesBeingGenerated.remove(chatId);
    }
  }

  /// Chats a Compact is running in: a second asks nothing of the server.
  final Set<String> _compacting = <String>{};

  /// Compact, as Open WebUI's web client runs `/compact`: the server
  /// summarizes the chat's messages before its last one and stores the
  /// summary on it, and the next request sends it in their place.
  ///
  /// The order, for the account that asked:
  /// 1. Refused while the chat answers, or where it no longer offers
  ///    Compact. This device's changes to the chat are sent.
  /// 2. Under the chat's lock, briefly: refused once another account is in
  ///    charge, while the chat answers, or while a change of this device's
  ///    has not reached the server (`reason: unsavedChanges`), as the server
  ///    would summarize a chat other than the one shown. The client is
  ///    taken there.
  /// 3. The call, with no lock held: the chat stays open to sends and saves,
  ///    as on the web, and a message sent meanwhile gets its answer at once.
  ///    It waits as long as the model takes (the web sets no limit; this
  ///    one stops at [_compactWait]). A 409 (an answer runs) is
  ///    `responseRunning`; a reply that never comes is settled by what the
  ///    server holds: a summary that appeared counts as compacted.
  /// 4. The summaries the server holds are read, and under the lock, for the
  ///    same account only, put on the stored rows by message id: every save
  ///    after carries them. The chat is then read again for the rest.
  ///
  /// On Open WebUI 0.13.4, which replaces a message whole on a save, a save
  /// of this device's that lands between the server writing the summary and
  /// step 4 can drop it, as one from the web client can; a failed read in
  /// step 4 leaves that window open until the next pull. 0.13.5 keeps the
  /// summary through any save.
  Future<ChatCompacted> compact(CompactChat request) async {
    final account = AccountScope.capture(_container);
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    final chatId = request.chatId;
    if (!_compacting.add(chatId)) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        debugMessage: 'that chat is already being compacted',
      );
    }
    try {
      _refuseWhileAnswering(chatId);
      await turns?.settled(chatId);
      account.require('compacting the chat');
      final conversation = await _loadFor(account, chatId);
      final offered = await chatActionAvailability(_container, conversation);
      if (!offered.compact) {
        throw const RpcError(
          code: ConduitErrorCodes.unsupported,
          debugMessage: 'that chat cannot be compacted',
        );
      }
      await _drain();
      account.require('compacting the chat');
      _refuseWhileAnswering(chatId);
      final current = await _current(chatId);
      final database = _container.read(appDatabaseProvider);
      if (database == null) {
        throw const RpcError(
          code: ConduitErrorCodes.daemonUnavailable,
          debugMessage: 'no database for the account',
        );
      }
      final locks = _container.read(chatLocksProvider);
      // Under the lock, so a write of the chat that holds it has finished
      // and queued what it changed: nothing of this device's may still be on
      // its way, and the account is the one that asked. The client and the
      // session are taken here, with no wait after the check.
      late final ApiService api;
      late final Object? session;
      await locks.runExclusive(current, () async {
        account.require('compacting the chat');
        _refuseWhileAnswering(chatId);
        if ((await database.outboxDao.pendingForChat(current)).isNotEmpty ||
            await database.outboxDao.hasUnconfirmedUpdate(current)) {
          throw const RpcError(
            code: ConduitErrorCodes.conflict,
            args: <String, String>{'reason': 'unsavedChanges'},
            debugMessage: 'changes to the chat have not reached the server',
          );
        }
        account.require('compacting the chat');
        api = _api;
        session = _container.read(openWebUiAuthSessionEpochProvider);
      });
      bool sameAccount() => identical(
        session,
        _container.read(openWebUiAuthSessionEpochProvider),
      );
      // The call, with no lock held: the chat stays open to sends and saves.
      final before = contextSummariesOfBlob(
        (await api.getChatRaw(current))?['chat'],
      );
      late final OpenWebUiCompaction result;
      try {
        result = await api.compactConversation(
          current,
          model: request.modelId,
          wait: _compactWait,
        );
      } on DioException catch (error) {
        if (error.response?.statusCode == 409) {
          throw const RpcError(
            code: ConduitErrorCodes.conflict,
            args: <String, String>{'reason': 'responseRunning'},
            debugMessage: 'that chat is still answering',
          );
        }
        if (error.response != null || !sameAccount()) {
          throw RpcError(
            code: ConduitErrorCodes.serverError,
            debugMessage: 'the chat could not be compacted: ${error.message}',
          );
        }
        // No reply: what the server holds now says how it went.
        final after = contextSummariesOfBlob(
          (await api.getChatRaw(current))?['chat'],
        );
        if (!after.entries.any((e) => before[e.key] != e.value)) {
          throw RpcError(
            code: ConduitErrorCodes.serverError,
            debugMessage: 'no reply to the compaction: ${error.message}',
          );
        }
        result = const OpenWebUiCompaction(compacted: true);
      }
      // The summaries the server holds, by message id, are put on the stored
      // rows under the lock, so every save after carries them. Another
      // account in charge by now: its client is closed and this chat is not
      // one of its chats, so nothing is stored.
      if (result.compacted && sameAccount()) {
        try {
          final summaries = contextSummariesOfBlob(
            (await api.getChatRaw(current))?['chat'],
          );
          await locks.runExclusive(current, () async {
            if (!sameAccount()) return;
            await database.chatsDao.adoptContextSummaries(current, summaries);
          });
        } on Object catch (error) {
          // The read below brings the summary in when it can.
          DebugLogger.error(
            'summary-read-failed',
            scope: 'daemon/chats',
            error: error,
          );
        }
      }
      final skipped = result.compacted
          ? null
          : switch (result.reason) {
              'too_short' => ChatCompactSkip.tooShort,
              'empty' => ChatCompactSkip.empty,
              'disabled' => ChatCompactSkip.disabled,
              _ => ChatCompactSkip.other,
            };
      if (!account.isCurrent) {
        return ChatCompacted(compacted: result.compacted, skipped: skipped);
      }
      if (result.compacted) {
        // The summary is stored already; this brings in the rest.
        try {
          await _container
              .read(syncEngineProvider.notifier)
              .pullChatNow(current);
        } on Object catch (error) {
          DebugLogger.error('pull-failed', scope: 'daemon/chats', error: error);
        }
        if (account.isCurrent) {
          turns?.forgetIdle(current);
          _container.invalidate(loadConversationProvider(current));
          _announceChange(ChatsChanged(chatId: current));
        }
      }
      final chat = account.isCurrent ? await get(current) : null;
      return ChatCompacted(
        compacted: result.compacted,
        skipped: skipped,
        chat: account.isCurrent ? chat : null,
      );
    } finally {
      _compacting.remove(chatId);
    }
  }

  /// How long Compact waits for the server's summary.
  static const Duration _compactWait = Duration(minutes: 10);

  /// Marks [MarkUnread.chatId] unread, as the web sidebar's Mark as Unread
  /// does, or read, as opening it does, or as the user's own Mark as Read
  /// does ([MarkUnread.explicit]).
  Future<ChatList> markUnread(MarkUnread request) async {
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    if (request.unread) {
      try {
        await markConversationUnread(_container, request.chatId);
      } on Object catch (error) {
        throw RpcError(
          code: ConduitErrorCodes.serverError,
          debugMessage: 'the chat could not be marked unread: $error',
        );
      }
    } else if (!await markConversationRead(
      _container,
      request.chatId,
      explicit: request.explicit,
    )) {
      // Stored before the answer, or answered as a failure: an app that
      // quits waits for the answer, and then stops the daemon.
      throw const RpcError(
        code: ConduitErrorCodes.serverError,
        debugMessage: 'the chat could not be marked read',
      );
    }
    _events?.emit(
      ConduitEventSpecs.chatsChanged,
      ChatsChanged(chatId: await _current(request.chatId)),
    );
    return list();
  }

  /// Mark All as Read for the account in charge
  /// ([markAllConversationsRead]): an Open WebUI server's own first, so a
  /// refused one marks nothing here. A failure that may pass if asked again
  /// (the server not reached, too slow, or failing) says so, for Try Again.
  /// Asked twice, both run: each write only raises a read.
  Future<ChatList> markAllRead() async {
    try {
      await markAllConversationsRead(_container);
    } on Object catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.serverError,
        retryable: markAllConversationsReadRetryable(error),
        debugMessage: 'the chats could not be marked read: $error',
      );
    }
    _announceChange(const ChatsChanged());
    return list();
  }

  /// The chat [ShownChat.view] of window [window] shows on screen now, or
  /// none: the core reads each change of its stored copy while it shows
  /// ([ShownChats]).
  void setShown(String window, ShownChat request) {
    final view = '$window/${request.view.name}';
    _container.read(shownChatsProvider.notifier).show(view, request.chatId);
    _hermes?.setShown(view, request.chatId);
  }

  /// A message on one line, without its reasoning and tool-call markup,
  /// short enough to read at a glance.
  static String _preview(String content) {
    final text = content
        .replaceAll(RegExp(r'<details[\s\S]*?</details>'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return text.length <= 80 ? text : '${text.substring(0, 79)}…';
  }

  /// Every conversation in a folder, for its page and the sidebar's open
  /// folder, as a phone's drawer lists it ([folderConversationSummariesProvider]):
  /// the account's own from the database, so older ones the sidebar has not
  /// paged in are there too, and other users' from the server, which keeps
  /// them out of the account's own list. A folder shared with the account
  /// holds only those.
  Future<FolderContents> folder(String folderId) async {
    final folder = (await _folders())
        .where((candidate) => candidate.id == folderId)
        .firstOrNull;
    if (folder == null) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'no folder $folderId',
      );
    }
    // Asked afresh each time it is opened: other users' chats reach this
    // account through no pull.
    _container.invalidate(folderConversationSummariesProvider(folderId));
    final chats = await readSettled(
      _container,
      folderConversationSummariesProvider(folderId).future,
    );
    return FolderContents(
      folder: folder,
      chats: folderChatSummaries(
        chats,
        folderId: folderId,
        currentUserId: _container.read(currentUserProvider2)?.id,
        menu: (chat) => chatMenuAbilitiesOf(_container, chat),
      ),
    );
  }

  /// Sets or clears a conversation's own system prompt. Open
  /// WebUI merges the chat's top-level keys, so sending `system` alone
  /// leaves the transcript as it was.
  Future<ChatDetail?> setSystemPrompt(ChatSystemPrompt request) async {
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    final settings = _chatSettings;
    if (settings == null) {
      // No settings service (tests): the legacy field, as before.
      await _api.updateConversation(
        request.chatId,
        systemPrompt: request.prompt.trim(),
      );
      await _afterEnvelopeChange(request.chatId);
      return get(request.chatId);
    }
    // The chat's own prompt is `params.system`, as mobile's Chat Settings
    // and Open WebUI's web client save it; the legacy `chat.system` still
    // reads back when no params prompt is set.
    if (await settings.setSystemPrompt(request.chatId, request.prompt)) {
      // The legacy prompt was cleared on the server: this device's copy
      // follows before the chat is read back.
      await _afterEnvelopeChange(request.chatId);
    }
    return get(request.chatId);
  }

  /// `chats.setSystemPrompt` writes through it once the daemon wires it.
  ChatSettingsService? _chatSettings;
  set chatSettings(ChatSettingsService? value) => _chatSettings = value;

  // -----------------------------------------------------------------------
  // Folders
  // -----------------------------------------------------------------------
  //
  // As a phone's drawer edits them: the write goes to the server through the
  // core's ApiService, the core's folders provider takes the confirmed
  // folder (memory and database together, so the list answers with it at
  // once), and `refreshConversationsCache` pulls whatever else moved. Every
  // window hears `chats.changed`.

  /// Makes a folder named [CreateFolder.name], at the top level or in
  /// [CreateFolder.parentId].
  Future<FolderCreated> createFolder(CreateFolder request) async {
    final name = _folderName(request.name);
    if (!_container.read(foldersAvailableProvider)) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'folders are off for this account or server',
      );
    }
    final folders = await _folders();
    final parentId = request.parentId;
    if (parentId != null) {
      final parent = folders.where((f) => f.id == parentId).firstOrNull;
      if (parent == null) {
        throw RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'no folder $parentId',
        );
      }
      // Another user's folder takes one only with a write grant.
      if (!parent.canWrite) {
        throw const RpcError(
          code: ConduitErrorCodes.unsupported,
          debugMessage: 'this shared folder is read-only',
        );
      }
    }
    _refuseTakenName(folders, name: name, parentId: parentId);
    final created = await _api.createFolder(name: name, parentId: parentId);
    final folder = Folder.fromJson(Map<String, dynamic>.from(created));
    _container.read(foldersProvider.notifier).upsertFolderFromRemote(folder);
    _afterFolderChange();
    return FolderCreated(folder: folderSummaryOf(folder), list: await list());
  }

  /// Renames a folder the account owns.
  Future<ChatList> renameFolder(RenameFolder request) async {
    final changed = await _folderAction(
      (folders) => folders.renameFolder(request.id, request.name),
    );
    if (changed) _folderChanged();
    return list();
  }

  /// Moves a folder the account owns into another of its own, or to the top
  /// level.
  Future<ChatList> moveFolder(MoveFolder request) async {
    final changed = await _folderAction(
      (folders) => folders.moveFolder(request.id, request.parentId),
    );
    if (changed) _folderChanged();
    return list();
  }

  /// Deletes a folder the account owns, and its subfolders with it. Their
  /// chats are kept, out of any folder (the core's `Folders.deleteFolder`).
  Future<ChatList> deleteFolder(String folderId) async {
    await _folderAction((folders) => folders.deleteFolder(folderId));
    _folderChanged();
    return list();
  }

  /// Opens or closes a folder, as the phone's sidebar does: on the phone's
  /// own host that sidebar follows, and the choice is kept on the server.
  Future<ChatList> setFolderExpanded(SetFolderExpanded request) async {
    await _folderAction((folders) async {
      // Loaded first, so a folder that is not there is refused.
      await _folders();
      await folders.setFolderExpanded(request.id, request.expanded);
    });
    _folderChanged();
    return list();
  }

  /// Runs a folder action of the core, with its refusals as the errors the
  /// other `folders.*` methods answer with.
  Future<T> _folderAction<T>(Future<T> Function(Folders folders) run) async {
    try {
      return await run(_container.read(foldersProvider.notifier));
    } on FolderActionException catch (error) {
      throw switch (error.reason) {
        FolderActionFailure.unavailable => const RpcError(
          code: ConduitErrorCodes.unsupported,
          debugMessage: 'folders are off for this account or server',
        ),
        FolderActionFailure.notFound => const RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'no such folder',
        ),
        FolderActionFailure.notOwner => const RpcError(
          code: ConduitErrorCodes.unsupported,
          debugMessage:
              "only a folder's owner may rename, move or delete it, "
              'and only into its own folders',
        ),
        FolderActionFailure.emptyName => const RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'a folder name must not be empty',
        ),
        FolderActionFailure.nameTaken => const RpcError(
          code: ConduitErrorCodes.conflict,
          debugMessage: 'a folder of that name is already there',
        ),
        FolderActionFailure.intoItself => const RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'a folder cannot go into itself or a subfolder',
        ),
      };
    }
  }

  /// [name] trimmed, or refused when that leaves nothing.
  static String _folderName(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a folder name must not be empty',
      );
    }
    return trimmed;
  }

  /// Open WebUI keeps one folder of a name (in any case) per parent, and
  /// answers a second with a bare 400; this says which.
  static void _refuseTakenName(
    List<FolderSummary> folders, {
    required String name,
    required String? parentId,
    String? except,
  }) {
    final lower = name.toLowerCase();
    final taken = folders.any(
      (f) =>
          f.id != except &&
          !f.shared &&
          f.parentId == parentId &&
          f.name.toLowerCase() == lower,
    );
    if (taken) {
      throw RpcError(
        code: ConduitErrorCodes.conflict,
        debugMessage: 'a folder named "$name" is already there',
      );
    }
  }

  /// After a folder write: the core refreshes what it caches (a pull, and
  /// each open folder's chats), and every window lists again.
  void _afterFolderChange() {
    refreshConversationsCache(_container, includeFolders: true);
    _events?.emit(ConduitEventSpecs.chatsChanged, const ChatsChanged());
  }

  /// After a folder action of the core, which refreshed what it caches:
  /// every window lists again.
  void _folderChanged() =>
      _events?.emit(ConduitEventSpecs.chatsChanged, const ChatsChanged());

  Future<ChatList> move(MoveChat request) async {
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    final account = AccountScope.capture(_container);
    await _api.moveConversationToFolder(request.chatId, request.folderId);
    _onOpenChat(
      request.chatId,
      account,
      (open) => open.copyWith(folderId: request.folderId),
    );
    await _afterEnvelopeChange(request.chatId);
    return _refresh();
  }

  /// The chat's link: made, or updated to the chat as it is now
  /// ([ShareChat.publish]), or only read as its server holds it; who may
  /// open it, set when [ShareChat.audience] says (the core's access grants
  /// for the chat); and whether this account may make one. A chat that
  /// cannot have a link here says why, and nothing more is done for it. A
  /// publish this account may not make is refused (`unauthorized`), and one
  /// that waited while another account took over is dropped
  /// (`auth.sessionExpired`, `reason: account`).
  Future<ChatShare> share(ShareChat request) async {
    if (_moved(request.id) case final moved?) {
      request = request.copyWith(id: await moved);
    }
    final id = request.id;
    // The link is made, and its audience set, with whichever client is in
    // charge when each runs: both are for the account that asked.
    final account = AccountScope.capture(_container);
    // The server is asked for the link only when nothing is published: a
    // LibreChat look-up records what it finds, and a publish would then
    // update a link made elsewhere that the person never saw.
    final state = await _shareState(id, askServer: !request.publish);
    account.require('sharing the chat');
    if (state.unavailable case final why?) {
      final unavailable = _shareUnavailable(why);
      if (request.publish || request.audience != null) {
        throw RpcError(
          code: ConduitErrorCodes.unsupported,
          args: <String, String>{'reason': unavailable.name},
          debugMessage: 'that chat has no link to share',
        );
      }
      return ChatShare(chatId: id, unavailable: unavailable);
    }
    if (request.audience != null && !state.audienceOffered) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'who may open that chat\'s link cannot be chosen',
      );
    }
    if (request.publish && !state.canPublish) {
      throw const RpcError(
        code: ConduitErrorCodes.unauthorized,
        debugMessage: 'this account may not make a link to that chat',
      );
    }
    String? shareId;
    String? url;
    var confirmed = state.confirmed;
    if (request.publish) {
      try {
        final link = await shareConversationLink(
          _container,
          id,
          unconfirmedShareId: request.unconfirmedShareId,
        );
        shareId = link.shareId;
        url = link.url;
        confirmed = true;
      } on Object catch (error) {
        throw RpcError(
          code: ConduitErrorCodes.serverError,
          debugMessage: 'the link could not be made: $error',
        );
      }
      await _afterEnvelopeChange(id);
      await _refresh();
      account.require('reading who may open the link');
    } else if (state.shareId.isNotEmpty) {
      shareId = state.shareId;
      url = _shareUrl(shareId);
    }
    ShareAudience? audience;
    final access = state.audienceOffered
        ? ResourceAccessController.open(
            _container,
            kind: ResourceKind.chat,
            resourceId: id,
          )
        : null;
    if (access != null) {
      try {
        var snapshot = await access.load();
        if (request.audience case final wanted?
            when _audienceOf(snapshot.audience) != wanted) {
          snapshot = await access.save(
            snapshot,
            _grantsFor(snapshot, wanted),
            audience: _resourceAudience(wanted),
          );
        }
        audience = _audienceOf(snapshot.audience);
      } on Object catch (error) {
        if (request.audience != null) {
          throw RpcError(
            code: ConduitErrorCodes.serverError,
            debugMessage: 'who may open the chat could not be changed: $error',
          );
        }
        DebugLogger.error(
          'share-audience-unread',
          scope: 'daemon/chats',
          error: error,
        );
      }
    }
    return ChatShare(
      chatId: id,
      shareId: shareId,
      url: url,
      audience: audience,
      confirmed: confirmed,
      canPublish: state.canPublish,
      audienceOffered: state.audienceOffered,
    );
  }

  /// What [id]'s share sheet starts from ([lookUpChatShareLink]), its
  /// link asked of its server unless [askServer] is false.
  Future<ChatShareLinkState> _shareState(
    String id, {
    required bool askServer,
  }) async {
    // Neither is loaded here: a Hermes session's chat is its gateway's, and
    // a temporary one lives in this service alone.
    if (hermesSessionOf(id) != null) {
      return _notShared(ShareLinkUnavailable.hermes);
    }
    // The app's own open temporary chat is its page's alone: no server has
    // it to load.
    if (_temporary.contains(id) || (turns?.appChatTemporary(id) ?? false)) {
      return _notShared(ShareLinkUnavailable.temporary);
    }
    final conversation = await _load(id);
    try {
      return await lookUpChatShareLink(
        _container,
        conversation,
        askServer: askServer,
      );
    } on OpenWebUiConversationOwnershipException {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: <String, String>{'reason': 'account'},
        debugMessage: 'the account changed while the link was read',
      );
    }
  }

  static ChatShareLinkState _notShared(ShareLinkUnavailable why) => (
    unavailable: why,
    shareId: '',
    confirmed: false,
    canPublish: false,
    audienceOffered: false,
  );

  static ChatShareUnavailable _shareUnavailable(ShareLinkUnavailable why) =>
      switch (why) {
        ShareLinkUnavailable.onDevice => ChatShareUnavailable.onDevice,
        ShareLinkUnavailable.temporary => ChatShareUnavailable.temporary,
        ShareLinkUnavailable.hermes => ChatShareUnavailable.hermes,
        ShareLinkUnavailable.readOnly => ChatShareUnavailable.readOnly,
      };

  /// The link for [shareId] on the account's server, as the core builds it.
  String? _shareUrl(String shareId) {
    // A LibreChat chat's link is under its web app, as the core builds it
    // when sharing.
    final libreChat = _container.read(libreChatFileBaseUrlProvider);
    if (libreChat != null) {
      final base = libreChat.endsWith('/')
          ? libreChat.substring(0, libreChat.length - 1)
          : libreChat;
      return '$base/share/$shareId';
    }
    final server = _container.read(apiServiceProvider)?.serverConfig.url;
    if (server == null) return null;
    try {
      return buildChatShareUrl(serverUrl: server, shareId: shareId);
    } on FormatException {
      return null;
    }
  }

  static ShareAudience _audienceOf(ResourceAudience audience) =>
      switch (audience) {
        ResourceAudience.private => ShareAudience.private,
        ResourceAudience.public => ShareAudience.public,
        ResourceAudience.open => ShareAudience.open,
      };

  static ResourceAudience _resourceAudience(ShareAudience audience) =>
      switch (audience) {
        ShareAudience.private => ResourceAudience.private,
        ShareAudience.public => ResourceAudience.public,
        ShareAudience.open => ResourceAudience.open,
      };

  /// The people and groups given access, kept, with the one wildcard read
  /// grant that makes the chat [ShareAudience.public] (Open WebUI's web
  /// editor's `setVisibility`; Open's `anyone` grant is added by the core).
  static List<WorkspaceAccessGrantInput> _grantsFor(
    ResourceAccessSnapshot snapshot,
    ShareAudience audience,
  ) => <WorkspaceAccessGrantInput>[
    for (final grant in snapshot.editableGrants)
      if (!(grant.principalType == WorkspacePrincipalType.user &&
          grant.principalId == '*'))
        grant,
    if (audience == ShareAudience.public)
      const WorkspaceAccessGrantInput(
        principalType: WorkspacePrincipalType.user,
        principalId: '*',
        permission: WorkspaceGrantPermission.read,
      ),
  ];

  /// The chats the account has made a link for, newest first, each with
  /// its link. Open WebUI answers a page at a time; they are read until a
  /// page comes back short.
  Future<SharedChatList> sharedChats() async {
    // LibreChat's links are listed on its own site; this is Open WebUI's.
    if (_container.read(primaryAccountKindProvider) ==
        PrimaryAccountKind.libreChat) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'shared chats are listed for Open WebUI accounts',
      );
    }
    final session = _container.read(openWebUiAuthSessionEpochProvider);
    final api = _api;
    final chats = <SharedChatDto>[];
    final seen = <String>{};
    for (var page = 1; ; page++) {
      final rows = await api.getSharedChats(page: page);
      _stillThe(session, api);
      var added = 0;
      for (final row in rows) {
        final chatId = '${row['chat_id'] ?? row['id'] ?? ''}';
        if (chatId.isEmpty || !seen.add(chatId)) continue;
        added++;
        final shareId = '${row['share_id'] ?? ''}';
        chats.add(
          SharedChatDto(
            chatId: chatId,
            title: '${row['title'] ?? ''}',
            url: shareId.isEmpty ? null : _shareUrl(shareId),
            // Epoch seconds from the server.
            updatedAtMs: ((row['updated_at'] as num?) ?? 0).toInt() * 1000,
          ),
        );
      }
      // A short page is the last; a page of nothing new means the server
      // ignored the page asked for.
      if (rows.length < _sharedPageSize || added == 0) break;
    }
    return SharedChatList(chats: chats);
  }

  /// Open WebUI's page of shared chats.
  static const int _sharedPageSize = 60;

  Future<ChatShare> unshare(String id) async {
    if (_moved(id) case final moved?) id = await moved;
    try {
      await deleteConversationShareLink(_container, id);
    } on Object catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.serverError,
        debugMessage: 'the link could not be deleted: $error',
      );
    }
    await _afterEnvelopeChange(id);
    await _refresh();
    // What the sheet offers next. A chat this device cannot read (one from
    // the shared links' list) is answered with its link gone alone.
    ChatShareLinkState? state;
    try {
      state = await _shareState(id, askServer: false);
    } on Object {
      state = null;
    }
    return ChatShare(
      chatId: id,
      confirmed: true,
      canPublish: state?.canPublish ?? false,
      audienceOffered: state?.audienceOffered ?? false,
    );
  }

  ApiService get _api {
    final api = _container.read(apiServiceProvider);
    if (api == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        debugMessage: 'sign in before changing a conversation',
      );
    }
    return api;
  }

  /// Re-reads the list after a server write.
  ///
  /// Pulls first: the write went to the server, and the list is a projection
  /// of the local database, so invalidating alone would re-read the same
  /// stale rows and report the rename as having done nothing.
  Future<ChatList> _refresh() async {
    // The server's answer to a search predates this change.
    _recentSearch.forget();
    await _pull('chats.mutation');
    _container.invalidate(conversationsProvider);
    return list();
  }

  ChatList _project(
    List<Conversation> conversations,
    List<FolderSummary> folders,
  ) => ChatList(
    chats: conversations.map(_summarize).toList(growable: false),
    hasMore: _conversations.hasMoreRegularChats(),
    archivedCount: _conversations.archivedChatCount(),
    archivedVisible: _conversations.archivedChatsVisible(),
    folders: folders,
    foldersEnabled: _foldersAvailable(),
    markAllRead: _markAllReadOffered(),
  );

  /// The core's own answer; a container that cannot say offers nothing.
  bool _markAllReadOffered() {
    try {
      return markAllConversationsReadOffered(_container);
    } on Object {
      return false;
    }
  }

  /// The core's own answer (an Open WebUI account, with the feature on);
  /// a container that cannot say leaves the sidebar offering folders.
  bool _foldersAvailable() {
    try {
      return _container.read(foldersAvailableProvider);
    } on Object {
      return true;
    }
  }

  /// On the phone the app runs its own turns, which the turns here never
  /// see: the core's answering chats say so for them.
  ChatSummary _summarize(Conversation conversation) => chatSummaryOf(
    conversation,
    currentUserId: _container.read(currentUserProvider2)?.id,
    generating:
        (turns?.isRunning(conversation.id) ?? false) ||
        conversationIsAmong(
          conversation,
          _container.read(answeringChatIdsProvider),
        ),
    awaitingApproval: conversationIsAmong(
      conversation,
      _container.read(awaitingApprovalChatIdsProvider),
    ),
    menu: chatMenuAbilitiesOf(_container, conversation),
  );

  /// [messages] as the windows draw them. [conversation], when given, is the
  /// chat they belong to, which decides whether a failed answer offers Retry
  /// Without Reasoning Effort. [queued] holds the answers waiting to go out,
  /// by id.
  Future<List<ChatMessageDto>> _messages(
    List<core.ChatMessage> messages, {
    Conversation? conversation,
    Map<String, QueuedCompletionDto> queued =
        const <String, QueuedCompletionDto>{},
  }) async {
    final byId = <String, core.ChatMessage>{
      for (final message in messages) message.id: message,
    };
    final models = _modelsById();
    final citations = ConversationCitations(messages);

    final carriedByMessage = <List<core.ChatSourceReference>>[];
    final versionCarriedByMessage = <List<List<core.ChatSourceReference>>>[];
    final entries = <PreparedBlockEntry>[];
    final messageEntryIndex = List<int>.filled(messages.length, -1);
    final versionEntryIndices = <List<int>>[];

    for (var i = 0; i < messages.length; i++) {
      final message = messages[i];
      final assistant = message.role == 'assistant';
      final carriedHere = assistant
          ? citations.carriedSources(message)
          : const <core.ChatSourceReference>[];
      carriedByMessage.add(carriedHere);
      final vCarried = <List<core.ChatSourceReference>>[
        for (final version in message.versions)
          assistant
              ? citations.carriedSources(
                  message,
                  content: version.content,
                  sources: version.sources,
                )
              : const <core.ChatSourceReference>[],
      ];
      versionCarriedByMessage.add(vCarried);
      final vIndices = List<int>.filled(message.versions.length, -1);
      if (assistant) {
        for (var v = 0; v < message.versions.length; v++) {
          vIndices[v] = entries.length;
          entries.add(
            MessageBlocks.entryForVersion(
              message,
              message.versions[v],
              carried: vCarried[v],
            ),
          );
        }
        messageEntryIndex[i] = entries.length;
        entries.add(
          MessageBlocks.entryForMessage(message, carried: carriedHere),
        );
      }
      versionEntryIndices.add(vIndices);
    }

    final prepared = await blocks.prepare(entries, _blockParser);

    return <ChatMessageDto>[
      for (var i = 0; i < messages.length; i++)
        _message(
          messages[i],
          parent: byId[messages[i].metadata?['parentId']?.toString()],
          conversation: conversation,
          models: models,
          queued: queued[messages[i].id],
          carriedHere: carriedByMessage[i],
          versionsCarried: versionCarriedByMessage[i],
          parsedMessage: messageEntryIndex[i] >= 0
              ? prepared[messageEntryIndex[i]]
              : null,
          parsedVersions: <ParsedBlocks?>[
            for (final idx in versionEntryIndices[i])
              idx >= 0 ? prepared[idx] : null,
          ],
        ),
    ];
  }

  /// The models on offer, by id, as the account last listed them.
  Map<String, Model> _modelsById() {
    try {
      final models = _container.read(modelsProvider).value ?? const <Model>[];
      return <String, Model>{for (final model in models) model.id: model};
    } on Object {
      return const <String, Model>{};
    }
  }

  /// The context window of [modelId], as the phone's usage card reads it:
  /// the one the model advertises, else the one set for a Direct model.
  int? _contextLength(String? modelId, Map<String, Model> models) {
    final model = models[modelId?.trim()];
    if (model == null) return null;
    try {
      return directModelAdvertisedContextLength(model) ??
          _container.read(directContextLengthOverridesProvider)[model.id];
    } on Object {
      return null;
    }
  }

  ChatMessageDto _message(
    core.ChatMessage message, {
    core.ChatMessage? parent,
    Conversation? conversation,
    Map<String, Model> models = const <String, Model>{},
    QueuedCompletionDto? queued,
    required List<core.ChatSourceReference> carriedHere,
    required List<List<core.ChatSourceReference>> versionsCarried,
    required ParsedBlocks? parsedMessage,
    required List<ParsedBlocks?> parsedVersions,
  }) {
    final assistant = message.role == 'assistant';
    // A question more than one model answered: its answers, by column.
    final group = assistant && message.versions.isNotEmpty
        ? ChatComparisonGroup.fromMessage(message)
        : null;
    final compared = group != null && group.isComparison;
    final unfinished = <String>{
      ...?(message.metadata?[kMessageUnfinishedAnswersMetadataKey] as List?)
          ?.whereType<String>(),
    };
    final merged = message.mergedResponse?.content.trim();
    return ChatMessageDto(
      id: message.id,
      role: message.role,
      content: message.content,
      timestampMs: message.timestamp.millisecondsSinceEpoch,
      model: message.model,
      modelName: answerModelNameOf(message),
      streaming: message.isStreaming,
      errorCode: message.error == null ? null : ConduitErrorCodes.serverError,
      contextSummary: message.contextSummary,
      serverRows: serverRowDtos(serverWrittenRows(message)),
      hidden: transcriptRowIsSkipped(message),
      versions: <ChatMessageVersionDto>[
        for (final (index, version) in message.versions.indexed)
          ChatMessageVersionDto(
            id: version.id,
            content: version.content,
            timestampMs: version.timestamp.millisecondsSinceEpoch,
            model: version.model,
            modelName: _nonEmpty(version.modelName),
            sources: chatSourceDtos([
              ...version.sources,
              ...versionsCarried[index],
            ]),
            usage: _usage(
              version.usage,
              contextLength: _contextLength(version.model, models),
            ),
            blocks: parsedVersions[index]?.blocks ?? const <MessageBlockDto>[],
            artifacts:
                parsedVersions[index]?.artifacts ?? const <ArtifactDto>[],
            slot: compared ? (version.modelIdx ?? 0) : null,
            merged: _mergedText(version.merged),
            streaming: unfinished.contains(version.id),
            errorCode: version.error == null
                ? null
                : ConduitErrorCodes.serverError,
          ),
      ],
      sources: chatSourceDtos([...message.sources, ...carriedHere]),
      usage: _usage(
        message.usage,
        contextLength: _contextLength(message.model, models),
      ),
      rating: switch (message.metadata?[kMessageRatingMetadataKey]) {
        final int rating => rating,
        _ => null,
      },
      files: chatFileDtos(message.files),
      blocks: parsedMessage?.blocks ?? const <MessageBlockDto>[],
      artifacts: parsedMessage?.artifacts ?? const <ArtifactDto>[],
      parentId: message.metadata?['parentId']?.toString(),
      slot: compared ? message.modelSlot : null,
      merged: merged == null || merged.isEmpty ? null : merged,
      retryWithoutEffort: _retryWithoutEffort(message, conversation, models),
      comparison: !compared
          ? const <ComparisonSlotDto>[]
          : <ComparisonSlotDto>[
              for (final slot in group.slots)
                ComparisonSlotDto(
                  index: slot.index,
                  answerIds: <String>[
                    for (final answer in slot.answers) answer.messageId,
                  ],
                  model: slot.current.model,
                ),
            ],
      mergeableIds: !compared
          ? const <String>[]
          : <String>[
              for (final answer in group.mergeableAnswers(shownId: message.id))
                answer.messageId,
            ],
      siblingIds: siblingIdsOf(message, parent),
      queued: assistant ? queued : null,
      held: message.isHeldByServer,
    );
  }

  /// A saved merge's text, from Open WebUI's `{status, content}`.
  static String? _mergedText(Map<String, dynamic>? raw) {
    final text = ChatMergedResponse.tryFrom(raw)?.content.trim();
    return text == null || text.isEmpty ? null : text;
  }

  /// Whether [message], a failed answer of [conversation], was refused over
  /// the reasoning effort the chat or the picker sent (the core's
  /// [isReasoningEffortRejection], as a phone's footer asks it).
  bool _retryWithoutEffort(
    core.ChatMessage message,
    Conversation? conversation,
    Map<String, Model> models,
  ) {
    if (message.role != 'assistant' || conversation == null) return false;
    final error = message.error?.content;
    final content = message.content;
    final failed =
        error != null ||
        content.contains('⚠️') ||
        content.contains('Error') ||
        content.contains('timeout') ||
        content.contains('retry options');
    if (!failed) return false;
    try {
      return isReasoningEffortRejection(
        _ConversationReader(_container, conversation),
        errorText: '${error ?? ''}\n$content',
        retryModel: models[message.model],
      );
    } on Object {
      return false;
    }
  }

  /// The core's reading of whatever shape the provider reported in; null
  /// when it reported nothing usable.
  static ChatUsageDto? _usage(
    Map<String, dynamic>? usage, {
    int? contextLength,
  }) {
    if (usage == null) return null;
    final summary = UsageSummary.fromUsage(usage);
    if (summary.isEmpty) return null;
    return ChatUsageDto(
      contextLength: contextLength,
      contextTokens: summary.contextTokens,
      incomplete: summary.incomplete,
      generationPerSecond: summary.generationPerSecond,
      generationTokens: summary.generationTokens,
      promptPerSecond: summary.promptPerSecond,
      promptTokens: summary.promptTokens,
      reasoningTokens: summary.reasoningTokens,
      totalTokens: summary.totalTokens,
      totalSeconds: summary.totalSeconds,
      queueSeconds: summary.queueSeconds,
      loadSeconds: summary.loadSeconds,
    );
  }
}

/// The name [message]'s model went by when it answered, as the stored
/// answer keeps it (`modelName`, or `model_name` as some servers write it);
/// null when it kept none. The phone's header falls back to it when the
/// model is not among those on offer (a Hermes answer's agent id after a
/// confirmed model switch), and a window does the same.
String? answerModelNameOf(core.ChatMessage message) => _nonEmpty(
  (message.metadata?['modelName'] ?? message.metadata?['model_name'])
      ?.toString(),
);

String? _nonEmpty(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}

/// [message] and its versions, by id, in the order the server keeps them:
/// its parent's `childrenIds`, then any the parent does not list (the
/// versions, then the message, oldest first). Empty without versions.
List<String> siblingIdsOf(core.ChatMessage message, core.ChatMessage? parent) {
  if (message.versions.isEmpty) return const <String>[];
  final own = <String>[for (final version in message.versions) version.id];
  own.add(message.id);
  final wanted = own.toSet();
  final ordered = <String>[];
  final children = parent?.metadata?['childrenIds'];
  if (children is List) {
    for (final child in children) {
      final id = '$child';
      if (wanted.contains(id) && !ordered.contains(id)) ordered.add(id);
    }
  }
  for (final id in own) {
    if (!ordered.contains(id)) ordered.add(id);
  }
  return ordered;
}

/// A reader that answers [activeConversationProvider] with one chat and
/// everything else from the account's container: how the daemon asks a
/// core rule written for the open chat about any chat.
final class _ConversationReader {
  _ConversationReader(this._container, this._conversation);

  final ProviderContainer _container;
  final Conversation _conversation;

  T read<T>(ProviderListenable<T> provider) =>
      identical(provider, activeConversationProvider)
      ? _conversation as T
      : _container.read(provider);
}
