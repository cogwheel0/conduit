import 'package:conduit_core/features/chat/providers/chat_data_session.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show accountOfThisStart;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show composerDraftContextProvider;
import 'package:conduit_core/features/web_embed/web_embed_document.dart'
    show WebEmbedNetwork;
import 'package:conduit_core/ports/paths_port.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show chatRefusalOwnerProvider;
import 'package:conduit_protocol/conduit_protocol.dart' show ChatsChanged, ConduitEventSpecs, HostNamespace;
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:stream_channel/stream_channel.dart';

import 'access_service.dart';
import 'account_scope.dart' show movedChatId;
import 'accounts_service.dart';
import 'apple_models_service.dart';
import 'auth_service.dart';
import 'block_parser_worker.dart';
import 'automations_service.dart';
import 'calendar_service.dart';
import 'calls_service.dart';
import 'capabilities_service.dart';
import 'channels_service.dart';
import 'chat_pictures.dart';
import 'chat_prompts_service.dart';
import 'chat_settings_service.dart';
import 'chats_service.dart';
import 'composer_service.dart';
import 'computer_rpc_service.dart';
import 'core_settings_service.dart';
import 'data_service.dart';
import 'chat_speech.dart' show speechOfStoredChat;
import 'dictation_service.dart';
import 'direct_service.dart';
import 'draft_items_service.dart';
import 'drafts_service.dart';
import 'event_bus.dart';
import 'files_service.dart';
import 'direct_files_service.dart';
import 'hermes_files_service.dart';
import 'folder_settings_service.dart';
import 'handoff_service.dart';
import 'hermes_admin_service.dart';
import 'hermes_cards_service.dart';
import 'hermes_rooms_service.dart';
import 'hermes_service.dart';
import 'integrations_service.dart';
import 'librechat_files_service.dart';
import 'librechat_service.dart';
import 'local_transcriber.dart';
import 'mcp_apps_service.dart';
import 'mcp_service.dart';
import 'memories_service.dart';
import 'models_service.dart';
import 'notes_service.dart';
import 'notifications_service.dart';
import 'admin_service.dart';
import 'profile_service.dart';
import 'prompts_service.dart';
import 'queued_completions_service.dart';
import 'recordings_service.dart';
import 'release_notes_rpc_service.dart';
import 'rpc_session.dart';
import 'saved_artifacts_service.dart';
import 'servers_service.dart';
import 'settings_service.dart';
import 'speech_service.dart';
import 'system_service.dart';
import 'settings_pages_service.dart';
import 'tailscale_service.dart';
import 'time_zone_sync.dart';
import 'temporary_chats.dart';
import 'terminals_service.dart';
import 'turns_service.dart';
import 'ui_requests_service.dart';
import 'valves_service.dart';
import 'voice_service.dart';
import 'waiting_messages.dart';
import 'web_search_service.dart';
import 'webhooks_service.dart';
import 'window_ports.dart';
import 'workspace_service.dart';

/// What the protocol's services need from their host besides the
/// container.
final class ProtocolHostPorts {
  const ProtocolHostPorts({
    required this.window,
    this.paths,
    this.localTranscriber,
    this.chatScopeOverrides,
    this.sharesAppContainer = false,
    this.offersAppleModels = false,
    this.offersSettingsPages = false,
    this.chatDataFiles = const ChatDataFiles(),
    this.embedNetwork = WebEmbedNetwork.blocked,
    this.embedReady,
    this.namesChatPictures = false,
  });

  /// The ports the windows answer; the container must hold the overrides
  /// they made ([WindowPorts.overrides]).
  final WindowPorts window;

  /// Where a note's recordings wait for their upload; none without it.
  final PathsPort? paths;

  /// Transcription on this device; none without it.
  final LocalTranscriber? localTranscriber;

  /// What the host adds to every chat's scope: its own ports, such as
  /// `flushSchedulerProvider` and `postFrameSchedulerProvider`.
  ///
  /// Never a provider the scope already overrides, those of
  /// `chatSessionScopeOverrides` and the ones [TurnsService] binds there
  /// (`chatVoiceSendProvider`, `chatDraftQueueSendProvider`,
  /// `chatTurnGateSettingsProvider`, `chatTurnHostHoldsProvider`,
  /// `composerTextInsertionProvider`):
  /// Riverpod refuses a provider overridden twice in one container.
  final List<Override> Function()? chatScopeOverrides;

  /// The services run over a container an app's own interface also uses
  /// (the phone). By default the app keeps read-aloud, calls, Apple models and
  /// location, so none of their window bridges is built, nothing the app
  /// installed process-wide is replaced, and [sharedContainerNotOffered]
  /// answer `rpc.unsupported`. The host applies no [WindowPorts.overrides]
  /// to that container either.
  final bool sharesAppContainer;

  /// An embedded client can serve Apple commands when it owns the window
  /// whose Apple bridge is already installed in the runtime's container.
  final bool offersAppleModels;

  /// The host serves `settingsPages.*`, whose text the core words in the
  /// app's language. A standalone host uses the window's handshake locale
  /// when no language is selected.
  final bool offersSettingsPages;

  /// Only hosts with a native picker and access to its selections opt in.
  final ChatDataFiles chatDataFiles;

  /// Whether the page `embeds.document` gives may reach the network: the
  /// phones allow it, as their own embeds do; the Mac's pages block it.
  final WebEmbedNetwork embedNetwork;

  /// Waits until an embed may load, and answers whether it may: the web page
  /// at the address given, or, without one, HTML that may ask for any
  /// address. A host whose web views take the Tailscale rule asks for it
  /// here; null for one that asks elsewhere.
  final Future<bool> Function([Uri? page])? embedReady;

  /// A chat's own pictures go by name ([ChatPictures]), not inside its
  /// messages. For a host all of whose windows read them so.
  final bool namesChatPictures;
}

/// What a host that shares an app's container does not serve: the app does
/// these itself ([ProtocolHostPorts.sharesAppContainer]).
const List<HostNamespace> sharedContainerNotOffered = <HostNamespace>[
  HostNamespace.speech,
  HostNamespace.calls,
  HostNamespace.apple,
  HostNamespace.location,
];

/// The protocol's services over one container: built, wired to each other
/// and to the host's ports, and stopped in the order they depend on.
///
/// No transport and no process here. A host opens sessions over any
/// [StreamChannel] ([openSession]) and serves the byte routes from the
/// services it needs.
final class ProtocolServices {
  ProtocolServices({
    required this.events,
    required this.system,
    required ProtocolHostPorts ports,
  }) : _ports = ports;

  /// What these services tell the windows; [dispose] closes it.
  final EventBus events;
  final SystemService system;
  final ProtocolHostPorts _ports;

  /// Whether [attach] has built every service.
  bool get isAttached => _attached;
  bool _attached = false;

  /// Builds every service over [container] and wires them together.
  ///
  /// [system] answers the handshake; it may have served sessions before
  /// now, and from now on carries what the account can use. If this throws
  /// part-way, [closeTransports] and [dispose] still stop what was built.
  /// Once either of those has begun, nothing is built.
  void attach(ProviderContainer container) {
    if (_transportsClosed || _disposed) {
      throw StateError('the protocol services are closing');
    }
    if (_servers != null) throw StateError('the services are already built');
    // An app's own interface waits for its account itself.
    if (!_ports.sharesAppContainer) {
      _accountStands = accountOfThisStart(
        container,
      ).whenComplete(() => _accountStands = null);
    }
    final ports = _ports;
    final shared = ports.sharesAppContainer;
    _servers = ServersService(container, events: events);
    _auth = AuthService(container, events: events);
    _settings = SettingsService(container);
    final temporary = TemporaryChats();
    _queuedCompletions = QueuedCompletionsService(container, events);
    _hermes = HermesService(container, events: events);
    // Bot Mode and Group Chats; a bot's Bot Chat opens as its session.
    _hermesRooms = HermesRoomsService(
      container,
      events,
      connection: hermes.connection,
    );
    hermes.botChats = hermesRooms;
    _hermesAdmin = HermesAdminService(
      container,
      events: events,
      hermes: hermes,
      dashboardCookies: ports.window.dashboardCookies,
    );
    _chats = ChatsService(
      container,
      events: events,
      temporary: temporary,
      hermes: hermes,
      blockParser: _blockParser,
      queued: queuedCompletions,
      // The native phone pages can't draw one yet.
      listsFoldersBeingMade: !shared,
    );
    _files = FilesService(container);
    _hermesFiles = HermesFilesService(container);
    // The model is the turns service's to find; it is asked only once a
    // file arrives, after both are built.
    _directFiles = DirectFilesService(
      container,
      resolveModel: (id) => turns.modelForTurn(id),
      readChat: (id) => turns.readChat(id),
    );
    _libreChatFiles = LibreChatFilesService(
      container,
      resolveModel: (id) => turns.modelForTurn(id),
    );
    _uiRequests = UiRequestsService(events);
    // The core's own prompts, raised from any chat's turn, reach the windows
    // through the same broker.
    ports.window.uiRequests.attach(uiRequests);
    _chatPrompts = ChatPromptsService(events);
    _turns = TurnsService(
      container,
      events,
      temporary: temporary,
      uiRequests: uiRequests,
      hermes: hermes,
      files: files,
      hermesFiles: hermesFiles,
      directFiles: directFiles,
      chatPrompts: chatPrompts,
      queued: queuedCompletions,
      blockParser: _blockParser,
      scopeOverrides: ports.chatScopeOverrides,
      followsAppChat: shared,
    );
    // A Hermes model switch is asked as the question of the chat holding
    // its session.
    ports.window.uiRequests.hermesChatOf = turns.hermesChatOf;
    // The list's unread dots and a chat's abilities read the turns.
    chats.turns = turns;
    if (ports.namesChatPictures) {
      final pictures = chats.pictures = turns.pictures = ChatPictures();
      directFiles
        ..onReleased = pictures.forget
        ..onAccountChanged = pictures.forgetOthers;
      temporary.onForgotten = pictures.forget;
    }
    chats.directFiles = directFiles;
    // Changing the address in use asks first while one of them answers.
    servers.replies = turns;
    // A Hermes chat's agent cards: its work, its context, its questions.
    _hermesCards = HermesCardsService(
      container,
      events,
      hold: (chatId) => turns.holdScope(chatId),
      release: (chatId) => turns.releaseScope(chatId),
      uiRequests: uiRequests,
      connection: hermes.connection,
    );
    turns.hermesCards = hermesCards;
    // A server's `chat:handoff` for a chat the user is in: one answering
    // here, or one a window shows.
    _handoff = HandoffService(
      events,
      claims: (chatId) => turns.hasScope(chatId) || events.watches(chatId),
    );
    ports.window.handoff.attach(handoff);
    final waiting = shared
        ? null
        : WaitingMessages(
            chats: () => turns.chatsAnAccountChangeEnds,
            copied: turns.queuedCopiesMade,
          );
    _drafts = DraftsService(
      container,
      temporary: temporary,
      windowsPickModels: !shared,
      items: _draftItems = shared ? null : DraftItemsService(container),
      modelsChanged: () => events.emit(ConduitEventSpecs.modelsChanged, null),
    );
    turns
      ..keepsSent = drafts.keepSent
      ..keepsWords = drafts.keepWords
      ..draftItems = _draftItems;
    hermesCards.keepsWords = drafts.keepWords;
    drafts
      ..readsChat = turns.readChat
      ..hermesElsewhere = hermes.connection.elsewhere;
    _mcpApps = McpAppsService(
      container,
      events,
      uiRequests: uiRequests,
      embedNetwork: ports.embedNetwork,
      embedReady: ports.embedReady,
    );
    _accounts = AccountsService(
      container,
      events: events,
      turns: turns,
      waiting: waiting,
      sharesAppContainer: shared,
    );
    final temporaryChat = (
      read: turns.readTemporary,
      change: turns.inTemporary,
    );
    _models = ModelsService(
      container,
      events: events,
      temporary: temporaryChat,
      scopeOf: turns.scopeOf,
      hermesElsewhere: hermes.connection.elsewhere,
      windowsPickModels: !shared,
    );
    turns
      ..modelNow = models.modelFor
      ..pickedIn = models.pickedIn;
    final composer = _composer = ComposerService(
      container,
      readChat: turns.readChat,
      modelNow: models.modelFor,
      terminalKnown: (chatId) => events.emit(
        ConduitEventSpecs.chatsChanged,
        ChatsChanged(chatId: chatId),
      ),
    );
    _prompts = PromptsService(container);
    _direct = DirectService(
      container,
      modelsNamed: () => events.emit(ConduitEventSpecs.modelsChanged, null),
    );
    _mcp = McpService(container);
    _webSearch = WebSearchService(container);
    _tailscale = TailscaleService(container, events: events);
    if (ports.offersSettingsPages) {
      _settingsPages = SettingsPagesService(
        container,
        events: events,
        useWindowLocale: !shared,
        chatDataFiles: ports.chatDataFiles,
      );
    }
    final notes = _notes = NotesService(
      container,
      events: events,
      paths: ports.paths,
    );
    ports.window.noteRefusals.attach(notes.deleteRefused);
    ports.window.chatRefusals.attach(
      events,
      inCharge: () => container.read(chatRefusalOwnerProvider),
    );
    _channels = ChannelsService(
      container,
      events: events,
      keepsChannelList: !shared,
      announcesPosts: !shared,
    );
    _workspace = WorkspaceService(container, events: events);
    _terminals = TerminalsService(
      container,
      events: events,
      modelFor: models.modelFor,
      fixedMachineOf: composer.fixedMachineOf,
    );
    _computer = ComputerRpcService(
      container,
      modelFor: models.modelFor,
      fixedMachineOf: composer.fixedMachineOf,
      terminals: _terminals,
    );
    _voice = VoiceService(
      container,
      events: events,
      local: ports.localTranscriber,
    );
    _dictation = DictationService(container, voice: voice);
    _recordings = RecordingsService(
      drafts: drafts,
      dictation: dictation,
      // The app's composer's own draft, folder and all.
      appDraft: shared
          ? () => container.read(composerDraftContextProvider)
          : null,
    );
    _coreSettings = CoreSettingsService(container, events: events);
    _profile = ProfileService(container, accounts: accounts, auth: _auth);
    _admin = AdminService(container);
    _memories = MemoriesService(container);
    _notifications = NotificationsService(
      container,
      events: events,
      announced: turns.announced,
      announcesAnswers: !shared,
    );
    _webhooks = WebhooksService(container);
    _integrations = IntegrationsService(container);
    _libreChat = LibreChatService(
      container,
      events: events,
      accounts: accounts,
    );
    _calendar = CalendarService(container, events: events);
    _automations = AutomationsService(container, events: events);
    _artifacts = SavedArtifactsService(container);
    _releaseNotes = ReleaseNotesRpcService(container);
    _data = DataService(container, events: events, files: ports.chatDataFiles);
    _chatSettings = ChatSettingsService(
      container,
      scopeOf: (chatId) => turns.scopeOf(chatId),
      openChat: turns.openChat,
      temporary: temporaryChat,
      events: events,
    );
    chats.chatSettings = chatSettings;
    _valves = ValvesService(container);
    _access = AccessService(container, workspace: workspace);
    _folderSettings = FolderSettingsService(container, events: events);
    if (!shared) {
      _speech = SpeechService(
        container,
        events: events,
        voice: voice,
        answerFor: chats.answerFor,
      );
      _calls = CallsService(
        container,
        events: events,
        turns: turns,
        ports: ports.window.calls,
        speech: speech,
      );
      // `{{USER_LOCATION}}`: the window asks the device's location services.
      ports.window.location.bind(events);
      _timeZone = TimeZoneSync(container, system);
    }
    if (!shared || ports.offersAppleModels) {
      ports.window.apple.bind(events);
      _apple = AppleModelsService(container, bridge: ports.window.apple);
    }
    voice.speechOfChat = (chatId) async => speechOfStoredChat(
      container,
      await (movedChatId(container, chatId) ?? Future.value(chatId)),
    );
    // What the active account can use: answered by `system.capabilities`
    // and the handshake, announced on change.
    _capabilities = CapabilitiesService(
      container,
      events: events,
      notOffered: <HostNamespace>[
        if (shared)
          for (final namespace in sharedContainerNotOffered)
            if (namespace != HostNamespace.apple || _apple == null) namespace,
        if (!ports.offersSettingsPages) HostNamespace.settingsPages,
      ],
      // Not from inside the constructor: a host that refuses the first
      // answer must find the watcher already held, so [dispose] stops it.
      onChange: (capabilities) {
        if (_capabilities != null) system.capabilities = capabilities;
      },
    );
    // A host reusing a system service starts from what this account can
    // use, not what the last one could.
    system.capabilities = _capabilities!.current;
    // An MCP sign-in opens the provider's page through a window.
    ports.window.openUrl.attach(events);
    _core = _buildCore(transports: true);
    _attached = true;
  }

  ServersService? _servers;
  ServersService get servers => _servers!;
  AuthService? _auth;
  AuthService get auth => _auth!;
  SettingsService? _settings;
  SettingsService get settings => _settings!;
  QueuedCompletionsService? _queuedCompletions;
  QueuedCompletionsService get queuedCompletions => _queuedCompletions!;
  HermesService? _hermes;
  HermesService get hermes => _hermes!;
  HermesRoomsService? _hermesRooms;
  HermesRoomsService get hermesRooms => _hermesRooms!;
  HermesAdminService? _hermesAdmin;
  HermesAdminService get hermesAdmin => _hermesAdmin!;
  ChatsService? _chats;
  ChatsService get chats => _chats!;
  FilesService? _files;
  FilesService get files => _files!;

  /// A Hermes chat's files, held until their message goes to the gateway
  /// (`POST /hermes-files`).
  HermesFilesService? _hermesFiles;
  HermesFilesService get hermesFiles => _hermesFiles!;
  DirectFilesService? _directFiles;
  DirectFilesService get directFiles => _directFiles!;
  LibreChatFilesService? _libreChatFiles;
  LibreChatFilesService get libreChatFiles => _libreChatFiles!;
  UiRequestsService? _uiRequests;
  UiRequestsService get uiRequests => _uiRequests!;
  ChatPromptsService? _chatPrompts;
  ChatPromptsService get chatPrompts => _chatPrompts!;
  TurnsService? _turns;
  TurnsService get turns => _turns!;
  HermesCardsService? _hermesCards;
  HermesCardsService get hermesCards => _hermesCards!;
  HandoffService? _handoff;
  HandoffService get handoff => _handoff!;
  DraftItemsService? _draftItems;

  /// What unsent messages hold; none where the app's own composer stores it.
  DraftItemsService? get draftItems => _draftItems;
  DraftsService? _drafts;
  DraftsService get drafts => _drafts!;
  McpAppsService? _mcpApps;
  McpAppsService get mcpApps => _mcpApps!;
  AccountsService? _accounts;
  AccountsService get accounts => _accounts!;
  ModelsService? _models;
  ModelsService get models => _models!;
  ComposerService? _composer;
  ComposerService get composer => _composer!;
  PromptsService? _prompts;
  PromptsService get prompts => _prompts!;
  DirectService? _direct;
  DirectService get direct => _direct!;
  McpService? _mcp;
  McpService get mcp => _mcp!;
  WebSearchService? _webSearch;
  WebSearchService get webSearch => _webSearch!;
  TailscaleService? _tailscale;
  TailscaleService get tailscale => _tailscale!;
  SettingsPagesService? _settingsPages;
  NotesService? _notes;
  NotesService get notes => _notes!;
  ChannelsService? _channels;
  ChannelsService get channels => _channels!;
  WorkspaceService? _workspace;
  WorkspaceService get workspace => _workspace!;
  VoiceService? _voice;
  VoiceService get voice => _voice!;
  DictationService? _dictation;
  DictationService get dictation => _dictation!;
  RecordingsService? _recordings;
  RecordingsService get recordings => _recordings!;
  CoreSettingsService? _coreSettings;
  CoreSettingsService get coreSettings => _coreSettings!;
  ProfileService? _profile;
  TimeZoneSync? _timeZone;
  ProfileService get profile => _profile!;
  AdminService? _admin;
  AdminService get admin => _admin!;
  MemoriesService? _memories;
  MemoriesService get memories => _memories!;
  NotificationsService? _notifications;
  NotificationsService get notifications => _notifications!;
  WebhooksService? _webhooks;
  WebhooksService get webhooks => _webhooks!;
  IntegrationsService? _integrations;
  IntegrationsService get integrations => _integrations!;
  LibreChatService? _libreChat;
  LibreChatService get libreChat => _libreChat!;
  CalendarService? _calendar;
  CalendarService get calendar => _calendar!;
  SavedArtifactsService? _artifacts;
  AutomationsService? _automations;
  AutomationsService get automations => _automations!;
  ReleaseNotesRpcService? _releaseNotes;
  ReleaseNotesRpcService get releaseNotes => _releaseNotes!;
  DataService? _data;
  DataService get data => _data!;
  ChatSettingsService? _chatSettings;
  ChatSettingsService get chatSettings => _chatSettings!;
  ValvesService? _valves;
  ValvesService get valves => _valves!;
  AccessService? _access;
  AccessService get access => _access!;
  FolderSettingsService? _folderSettings;
  FolderSettingsService get folderSettings => _folderSettings!;
  SpeechService? _speech;
  SpeechService get speech => _speech!;
  CallsService? _calls;
  CallsService get calls => _calls!;
  AppleModelsService? _apple;
  AppleModelsService get apple => _apple!;
  CapabilitiesService? _capabilities;

  TerminalsService? _terminals;
  ComputerRpcService? _computer;
  bool _transportsClosed = false;
  bool _speechStopped = false;
  bool _callsStopped = false;
  bool _disposed = false;
  final BlockParser _blockParser = BlockParserWorker();

  /// Null once [closeTransports] has begun.
  TerminalsService? get terminals => _transportsClosed ? null : _terminals;
  ComputerRpcService? get computer => _transportsClosed ? null : _computer;

  /// What sessions see of the services: none until [attach] has built them,
  /// none of those [closeTransports] closes once it begins, and none at all
  /// once [dispose] begins.
  CoreServices get core => _core;
  CoreServices _core = const CoreServices();

  /// Null again once this process has its account ([accountOfThisStart]).
  Future<void>? _accountStands;

  CoreServices _buildCore({required bool transports}) => CoreServices(
    accountStands: () => _accountStands,
    accounts: _accounts,
    servers: _servers,
    auth: _auth,
    settings: _settings,
    chats: _chats,
    turns: _turns,
    files: _files,
    libreChatFiles: _libreChatFiles,
    models: _models,
    uiRequests: _uiRequests,
    chatPrompts: _chatPrompts,
    mcpApps: _mcpApps,
    hermesCards: _hermesCards,
    composer: _composer,
    prompts: _prompts,
    direct: _direct,
    mcp: _mcp,
    webSearch: _webSearch,
    tailscale: _tailscale,
    settingsPages: _settingsPages,
    notes: _notes,
    chatRefusals: _ports.window.chatRefusals,
    channels: _channels,
    workspace: _workspace,
    terminals: transports ? _terminals : null,
    computer: transports ? _computer : null,
    hermes: _hermes,
    hermesAdmin: _hermesAdmin,
    voice: _voice,
    dictation: _dictation,
    recordings: _recordings,
    coreSettings: _coreSettings,
    profile: _profile,
    admin: _admin,
    memories: _memories,
    notifications: _notifications,
    webhooks: _webhooks,
    integrations: _integrations,
    libreChat: _libreChat,
    releaseNotes: _releaseNotes,
    data: transports ? _data : null,
    drafts: _drafts,
    draftItems: _draftItems,
    chatSettings: _chatSettings,
    valves: _valves,
    access: _access,
    folderSettings: _folderSettings,
    speech: transports ? _speech : null,
    speechReports: _speechStopped ? null : _speech,
    callsReports: _callsStopped ? null : _calls,
    calls: transports ? _calls : null,
    apple: _apple,
    location: _ports.sharesAppContainer ? null : _ports.window.location,
    handoff: _handoff,
    calendar: _calendar,
    automations: _automations,
    artifacts: _artifacts,
    hermesRooms: _hermesRooms,
  );

  /// A window's session over [channel]. The caller runs
  /// [RpcSession.listen], which closes the session when the channel ends.
  /// None opens once [dispose] has begun. [eventGate] is the transport's
  /// say over the events it is sent ([EventBus.attach]).
  RpcSession openSession(
    StreamChannel<String> channel, {
    required String sessionId,
    void Function(bool online)? reportNetwork,
    EventGate? eventGate,
  }) {
    if (_disposed) throw StateError('the protocol services are disposed');
    return RpcSession(
      sessionId: sessionId,
      channel: channel,
      system: system,
      events: events,
      services: () => core,
      reportNetwork: reportNetwork,
      eventGate: eventGate,
    );
  }

  /// Closes what holds sockets, streams or audio: calls, read-aloud,
  /// terminals, the computer view and data exports. First, before the
  /// host's own transport goes.
  Future<void> closeTransports() async {
    // Sessions lose these before the first wait, so a request meanwhile
    // cannot start again what is being closed.
    _transportsClosed = true;
    if (_attached && !_disposed) _core = _buildCore(transports: false);
    // The reading lets go before anything here waits (a call's stop can take
    // seconds), so a sentence ending meanwhile starts no next one. Its stop
    // asks the window, whose answer reaches it until the stop is done.
    final speechStopping = _speech?.dispose();
    try {
      // A call still starting finishes its start, on the window's answer,
      // before it stops.
      await _calls?.dispose();
    } finally {
      _callsStopped = true;
      await speechStopping;
    }
    _speechStopped = true;
    if (_attached && !_disposed) _core = _buildCore(transports: false);
    await _terminals?.dispose();
    await _computer?.dispose();
    await _data?.dispose();
  }

  /// Stops the services that hold chats and watches, all of them or those
  /// a failed [attach] built, while the core they read is still there:
  /// stopping an answer that is still running, and closing a chat that
  /// lingers after its answer, both read its container. The host disposes
  /// the core after this.
  Future<void> dispose() async {
    _disposed = true;
    // Sessions still open answer "unavailable" from here on.
    _core = const CoreServices();
    _accounts?.dispose();
    _servers?.dispose();
    _auth?.dispose();
    _notifications?.dispose();
    await _turns?.dispose();
    await _hermesFiles?.dispose();
    await _directFiles?.dispose();
    _draftItems?.dispose();
    _queuedCompletions?.dispose();
    _mcpApps?.dispose();
    _hermesCards?.dispose();
    _hermesRooms?.dispose();
    _hermesAdmin?.dispose();
    // After the services built on it: its connection and watches.
    _hermes?.dispose();
    _ports.window.uiRequests.hermesChatOf = null;
    if (_uiRequests != null) _ports.window.uiRequests.detach();
    _chats?.dispose();
    _models?.dispose();
    _channels?.dispose();
    _coreSettings?.dispose();
    _ports.window.handoff.detach();
    _ports.window.noteRefusals.detach();
    _ports.window.chatRefusals.detach();
    // The window ports the host keeps reach none of this aggregate's
    // windows once it is gone.
    if (_apple != null) _ports.window.apple.unbind();
    if (_timeZone != null) _ports.window.location.unbind();
    if (_attached) _ports.window.openUrl.detach();
    _calendar?.dispose();
    _automations?.dispose();
    _timeZone?.dispose();
    _capabilities?.dispose();
    _tailscale?.close();
    _settingsPages?.close();
    // What windows still open were recording is kept for the next launch,
    // as their closing would have kept it: they no longer reach the
    // recordings service.
    await _recordings?.closeAll();
    // Waits for the recordings' writers: nothing writes once the database
    // closes.
    await _notes?.close();
    await _blockParser.dispose();
    // Last, so what the services said while stopping still reached the
    // windows; work still in flight after this says nothing.
    events.close();
  }
}
