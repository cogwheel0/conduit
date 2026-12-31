part of 'rpc_session.dart';

/// The services that need the core. The daemon swaps in a full set when the
/// core attaches; until then every one is null.
final class CoreServices {
  const CoreServices({
    this.accountStands,
    this.accounts,
    this.servers,
    this.auth,
    this.settings,
    this.chats,
    this.turns,
    this.files,
    this.libreChatFiles,
    this.models,
    this.uiRequests,
    this.chatPrompts,
    this.mcpApps,
    this.hermesCards,
    this.composer,
    this.prompts,
    this.direct,
    this.mcp,
    this.webSearch,
    this.tailscale,
    this.settingsPages,
    this.notes,
    this.chatRefusals,
    this.channels,
    this.workspace,
    this.terminals,
    this.computer,
    this.hermes,
    this.hermesAdmin,
    this.voice,
    this.dictation,
    this.recordings,
    this.coreSettings,
    this.profile,
    this.admin,
    this.memories,
    this.notifications,
    this.webhooks,
    this.integrations,
    this.libreChat,
    this.releaseNotes,
    this.data,
    this.drafts,
    this.draftItems,
    this.chatSettings,
    this.valves,
    this.access,
    this.folderSettings,
    this.speech,
    this.speechReports,
    this.callsReports,
    this.calls,
    this.apple,
    this.location,
    this.handoff,
    this.calendar,
    this.automations,
    this.artifacts,
    this.hermesRooms,
  });

  /// What ends once this process has opened its account, or knows that there is none
  /// to open; null where nothing is to be waited for.
  final Future<void>? Function()? accountStands;

  final AccountsService? accounts;
  final ServersService? servers;
  final AuthService? auth;
  final SettingsService? settings;
  final ChatsService? chats;
  final TurnsService? turns;

  /// The account's files on its Open WebUI server (`files.resolveLink`).
  final FilesService? files;

  /// The LibreChat copies of files a message did not send, let go with
  /// the files held on this computer (`files.releaseHeld`).
  final LibreChatFilesService? libreChatFiles;
  final ModelsService? models;
  final UiRequestsService? uiRequests;
  final ChatPromptsService? chatPrompts;
  final McpAppsService? mcpApps;
  final HermesCardsService? hermesCards;
  final ComposerService? composer;
  final PromptsService? prompts;
  final DirectService? direct;
  final McpService? mcp;
  final WebSearchService? webSearch;
  final TailscaleService? tailscale;

  /// `settingsPages.*`: Settings as the core describes it. Null on a host
  /// that does not offer it.
  final SettingsPagesService? settingsPages;
  final NotesService? notes;
  final ChatRefusalsPort? chatRefusals;
  final ChannelsService? channels;
  final WorkspaceService? workspace;
  final TerminalsService? terminals;
  final ComputerRpcService? computer;
  final HermesService? hermes;

  /// Hermes's connections, MCP servers, scheduled agents and catalog.
  final HermesAdminService? hermesAdmin;
  final VoiceService? voice;

  /// The rest of `settings.*` (core's `AppSettings` and the account's own).
  final CoreSettingsService? coreSettings;
  final ProfileService? profile;

  /// `admin.*`: the Admin Panel of the account in use.
  final AdminService? admin;
  final MemoriesService? memories;

  /// `notifications.*`, `webhooks.*` and `integrations.*`.
  final NotificationsService? notifications;
  final WebhooksService? webhooks;
  final IntegrationsService? integrations;

  /// `librechat.*`: LibreChat sign-in, composer tools, memories, Duplicate.
  final LibreChatService? libreChat;
  final ReleaseNotesRpcService? releaseNotes;
  final DataService? data;
  final DraftsService? drafts;
  final DraftItemsService? draftItems;
  final ChatSettingsService? chatSettings;
  final ValvesService? valves;
  final AccessService? access;
  final FolderSettingsService? folderSettings;

  /// `speech.*`: read aloud.
  final SpeechService? speech;

  /// Where `speech.report` goes. It outlives [speech] while transports
  /// close: stopping a reading asks the window, and waits for its answer.
  final SpeechService? speechReports;

  /// Where `calls.report` goes. It outlives [calls] while transports close:
  /// a call still starting waits for the window's answer before it stops.
  final CallsService? callsReports;

  /// `calls.*`: voice calls.
  final CallsService? calls;

  /// `apple.*`: Apple's on-device model, run in the window.
  final AppleModelsService? apple;

  /// `location.*`: the window's location services, for `{{USER_LOCATION}}`.
  final WindowLocationBridge? location;

  /// A server's `chat:handoff`, put to the windows.
  final HandoffService? handoff;

  /// `calendar.*`: the account's calendars and agenda.
  final CalendarService? calendar;

  /// `automations.*`: the account's scheduled tasks.
  final AutomationsService? automations;

  /// `artifacts.*`: the artifacts the account's server keeps.
  final SavedArtifactsService? artifacts;

  /// `hermes.rooms.*` and `hermes.bots.*`: Bot Chats and Group Chats.
  final HermesRoomsService? hermesRooms;
  final DictationService? dictation;
  final RecordingsService? recordings;
}

/// What is an account's own: whole namespaces, and single methods of those that
/// have others, too. The rest tell a window who is in charge, or have nothing to
/// do with it.
const _ofTheAccount = <String>{
  'access',
  'admin',
  'artifacts',
  'automations',
  'calendar',
  'channels',
  'chatPrompts',
  'chatSettings',
  'chats',
  'composer',
  'computer',
  'context',
  'data',
  'dictation',
  'drafts',
  'embeds',
  'files',
  'folders',
  'integrations',
  'intents',
  'knowledge',
  'librechat.composer',
  'librechat.duplicate',
  'librechat.memories.delete',
  'librechat.memories.list',
  'librechat.memories.save',
  'librechat.memories.setEnabled',
  'mcpApps',
  'memories',
  'mentions',
  'messages',
  'models',
  'notes',
  'notifications.route',
  'profile',
  'prompts',
  'queue',
  'recordings.transcribe',
  'settings.getAccount',
  'settings.interface',
  'settings.modelPrompt',
  'settings.quickPills',
  'settings.setAccount',
  'settings.setInterface',
  'settings.setModelPrompt',
  'settingsPages.act',
  'settingsPages.open',
  'skills',
  'sync',
  'terminal',
  'turns',
  'valves',
  'voice.voices',
  'webhooks',
  'workspace',
};

extension on RpcSession {
  /// What [handler] answers to [method], once this process has its account if the
  /// method is about one: an account that is still being opened has no chat and no
  /// list yet, and an answer from it would say that they are gone.
  Future<R> _answer<R>(String method, FutureOr<R> Function() handler) {
    final stands =
        _ofTheAccount.contains(method) ||
            _ofTheAccount.contains(method.split('.').first)
        ? _services().accountStands?.call()
        : null;
    if (stands == null) return withTailscaleRefusals(handler);
    return withTailscaleRefusals(() async {
      await stands;
      try {
        return await handler();
      } finally {
        // The window may have gone meanwhile.
        if (_closing != null) _forgetWindow();
      }
    });
  }

  /// Lets go of what the closed window held.
  void _forgetWindow() {
    // The chats it showed are no longer on screen.
    for (final view in _shownViews) {
      _chats?.setShown(sessionId, ShownChat(view: view));
    }
    // If that was the last window, nobody is left to answer: questions
    // still waiting take their conservative default now rather than hang
    // the turn that asked them.
    _uiRequests?.onWindowsChanged();
    _handoff?.onWindowsChanged();
    _channels?.forgetWindow(sessionId);
    // The Hermes chats it watched are no longer shown here.
    _hermesCards?.forgetWindow(sessionId);
    // And the rooms it showed or listed.
    _hermesRooms?.forgetWindow(sessionId);
    // Its Apple engine runs nothing more; its commands are not answered.
    _apple?.forgetWindow(sessionId);
    // The Settings pages it had open are on no screen.
    _settingsPages?.forgetWindow(sessionId);
    _data?.forgetWindow(this);
    // The import it read, passwords and all, goes with it.
    _admin?.forgetWindow(sessionId);
    // What its open pages still wanted to save is not sent.
    _mcpApps?.forgetWindow(sessionId);
  }
}
