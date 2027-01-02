import 'accounts.dart';
import 'automations.dart';
import 'chat_prompts.dart';
import 'channels.dart';
import 'chat_refusals.dart';
import 'chats.dart';
import 'composer.dart';
import 'events.dart';
import 'handoff.dart';
import 'hermes.dart';
import 'hermes_rooms.dart';
import 'hermes_work.dart';
import 'mcp.dart';
import 'mcp_apps.dart';
import 'messages.dart';
import 'spec_types.dart';
import 'notes.dart';
import 'notifications.dart';
import 'queue.dart';
import 'servers.dart';
import 'settings_pages.dart';
import 'system.dart';
import 'tailscale.dart';
import 'terminal.dart';
import 'turns.dart';
import 'speech.dart';
import 'apple.dart';
import 'location.dart';
import 'calls.dart';
import 'folders.dart';
import 'voice.dart';
import 'workspace.dart';

/// Every event, with its payload and whether it is scoped.
///
/// [all] lists each one exactly once; the protocol tests hold it equal to
/// [ConduitEvents.all].
abstract final class ConduitEventSpecs {
  static const turnStarted = ConduitEventSpec<TurnStarted>(
    ConduitEvents.turnStarted,
    payload: TurnStarted.fromJson,
    scoped: true,
  );
  static const turnDelta = ConduitEventSpec<TurnDelta>(
    ConduitEvents.turnDelta,
    payload: TurnDelta.fromJson,
    scoped: true,
  );

  static const turnBlocks = ConduitEventSpec<TurnBlocks>(
    ConduitEvents.turnBlocks,
    payload: TurnBlocks.fromJson,
    scoped: true,
  );
  static const turnCompleted = ConduitEventSpec<TurnCompleted>(
    ConduitEvents.turnCompleted,
    payload: TurnCompleted.fromJson,
    scoped: true,
  );
  static const turnFailed = ConduitEventSpec<TurnFailed>(
    ConduitEvents.turnFailed,
    payload: TurnFailed.fromJson,
    scoped: true,
  );
  static const turnFinished = ConduitEventSpec<TurnFinished>(
    ConduitEvents.turnFinished,
    payload: TurnFinished.fromJson,
    scoped: false,
  );
  static const chatsChanged = ConduitEventSpec<ChatsChanged>(
    ConduitEvents.chatsChanged,
    payload: ChatsChanged.fromJson,
    scoped: false,
  );
  static const chatsChangeRefused = ConduitEventSpec<ChatChangeRefused>(
    ConduitEvents.chatsChangeRefused,
    payload: ChatChangeRefused.fromJson,
    scoped: false,
  );
  static const foldersChangeRefused = ConduitEventSpec<FolderChangeRefused>(
    ConduitEvents.foldersChangeRefused,
    payload: FolderChangeRefused.fromJson,
    scoped: false,
  );
  static const chatsOpenChanged = ConduitEventSpec<OpenChat>(
    ConduitEvents.chatsOpenChanged,
    payload: OpenChat.fromJson,
    scoped: false,
  );
  static const accountsChanged = ConduitEventSpec<AccountsChanged>(
    ConduitEvents.accountsChanged,
    payload: AccountsChanged.fromJson,
    scoped: false,
  );
  static const serversChanged = ConduitEventSpec<ServersChanged>(
    ConduitEvents.serversChanged,
    payload: ServersChanged.fromJson,
    scoped: false,
  );
  static const notesChanged = ConduitEventSpec<NotesChanged>(
    ConduitEvents.notesChanged,
    payload: NotesChanged.fromJson,
    scoped: false,
  );
  static const channelsMessage = ConduitEventSpec<ChannelMessagesChanged>(
    ConduitEvents.channelsMessage,
    payload: ChannelMessagesChanged.fromJson,
    scoped: true,
  );
  static const channelsTyping = ConduitEventSpec<ChannelTypingUsers>(
    ConduitEvents.channelsTyping,
    payload: ChannelTypingUsers.fromJson,
    scoped: true,
  );
  static const channelsChanged = ConduitEventSpec<void>(
    ConduitEvents.channelsChanged,
    scoped: false,
  );
  static const channelsAppReply = ConduitEventSpec<ChannelAppReplyEvent>(
    ConduitEvents.channelsAppReply,
    payload: ChannelAppReplyEvent.fromJson,
    scoped: true,
  );
  static const channelsAnswerGone = ConduitEventSpec<ChannelAnswerChanged>(
    ConduitEvents.channelsAnswerGone,
    payload: ChannelAnswerChanged.fromJson,
    scoped: true,
  );
  static const channelsPosted = ConduitEventSpec<ChannelPosted>(
    ConduitEvents.channelsPosted,
    payload: ChannelPosted.fromJson,
    scoped: false,
  );
  static const syncStatus = ConduitEventSpec<SyncState>(
    ConduitEvents.syncStatus,
    payload: SyncState.fromJson,
    scoped: false,
  );

  /// Reserved; not published yet.
  static const socketHealth = ConduitEventSpec<void>(
    ConduitEvents.socketHealth,
    scoped: false,
  );
  static const notifyShow = ConduitEventSpec<Notice>(
    ConduitEvents.notifyShow,
    payload: Notice.fromJson,
    scoped: false,
  );
  static const routeRemap = ConduitEventSpec<RouteRemap>(
    ConduitEvents.routeRemap,
    payload: RouteRemap.fromJson,
    scoped: false,
  );
  static const uiRequest = ConduitEventSpec<UiRequest>(
    ConduitEvents.uiRequest,
    payload: UiRequest.fromJson,
    scoped: false,
  );
  static const uiSettled = ConduitEventSpec<UiSettled>(
    ConduitEvents.uiSettled,
    payload: UiSettled.fromJson,
    scoped: false,
  );

  /// What the active account can use changed: another account, a server
  /// whose features or permissions changed, Hermes switched on or off. A
  /// window refetches `system.capabilities`.
  static const capabilitiesChanged = ConduitEventSpec<void>(
    ConduitEvents.capabilitiesChanged,
    scoped: false,
  );
  static const modelsChanged = ConduitEventSpec<void>(
    ConduitEvents.modelsChanged,
    scoped: false,
  );
  static const modelsRenamed = ConduitEventSpec<void>(
    ConduitEvents.modelsRenamed,
    scoped: false,
  );
  static const openUrl = ConduitEventSpec<OpenUrl>(
    ConduitEvents.openUrl,
    payload: OpenUrl.fromJson,
    scoped: false,
  );
  static const workspaceChanged = ConduitEventSpec<WorkspaceChanged>(
    ConduitEvents.workspaceChanged,
    payload: WorkspaceChanged.fromJson,
    scoped: false,
  );
  static const hermesChanged = ConduitEventSpec<HermesChanged>(
    ConduitEvents.hermesChanged,
    payload: HermesChanged.fromJson,
    scoped: false,
  );
  static const authChanged = ConduitEventSpec<void>(
    ConduitEvents.authChanged,
    scoped: false,
  );
  static const voiceChanged = ConduitEventSpec<VoiceModels>(
    ConduitEvents.voiceChanged,
    payload: VoiceModels.fromJson,
    scoped: false,
  );
  static const terminalDisplayFile = ConduitEventSpec<TerminalDisplayFile>(
    ConduitEvents.terminalDisplayFile,
    payload: TerminalDisplayFile.fromJson,
    scoped: true,
  );
  static const terminalChanged = ConduitEventSpec<TerminalChanged>(
    ConduitEvents.terminalChanged,
    payload: TerminalChanged.fromJson,
    scoped: false,
  );
  static const settingsChanged = ConduitEventSpec<void>(
    ConduitEvents.settingsChanged,
    scoped: false,
  );
  static const settingsInterfaceChanged = ConduitEventSpec<void>(
    ConduitEvents.settingsInterfaceChanged,
    scoped: false,
  );
  static const notificationsChanged = ConduitEventSpec<void>(
    ConduitEvents.notificationsChanged,
    scoped: false,
  );
  static const notificationsAnswered = ConduitEventSpec<AnswerNotice>(
    ConduitEvents.notificationsAnswered,
    payload: AnswerNotice.fromJson,
    scoped: false,
  );
  static const notificationsWaiting = ConduitEventSpec<WaitingNotice>(
    ConduitEvents.notificationsWaiting,
    payload: WaitingNotice.fromJson,
    scoped: false,
  );

  static const queueChanged = ConduitEventSpec<QueueState>(
    ConduitEvents.queueChanged,
    payload: QueueState.fromJson,
    scoped: true,
  );
  static const messagesMerge = ConduitEventSpec<MergeProgress>(
    ConduitEvents.messagesMerge,
    payload: MergeProgress.fromJson,
    scoped: true,
  );
  static const handoffRequested = ConduitEventSpec<HandoffRequest>(
    ConduitEvents.handoffRequested,
    payload: HandoffRequest.fromJson,
    scoped: false,
  );
  static const handoffSettled = ConduitEventSpec<HandoffSettled>(
    ConduitEvents.handoffSettled,
    payload: HandoffSettled.fromJson,
    scoped: false,
  );

  static const chatPromptsChanged = ConduitEventSpec<ChatPromptState>(
    ConduitEvents.chatPromptsChanged,
    payload: ChatPromptState.fromJson,
    scoped: true,
  );

  static const mcpAppsEvent = ConduitEventSpec<McpAppEvent>(
    ConduitEvents.mcpAppsEvent,
    payload: McpAppEvent.fromJson,
    scoped: true,
  );

  static const speechChanged = ConduitEventSpec<SpeechProgress>(
    ConduitEvents.speechChanged,
    payload: SpeechProgress.fromJson,
    scoped: false,
  );
  static const speechCommand = ConduitEventSpec<SpeechCommand>(
    ConduitEvents.speechCommand,
    payload: SpeechCommand.fromJson,
    scoped: false,
  );
  static const callsChanged = ConduitEventSpec<CallState>(
    ConduitEvents.callsChanged,
    payload: CallState.fromJson,
    scoped: false,
  );
  static const appleCommand = ConduitEventSpec<AppleCommand>(
    ConduitEvents.appleCommand,
    payload: AppleCommand.fromJson,
    scoped: false,
  );
  static const locationCommand = ConduitEventSpec<LocationCommand>(
    ConduitEvents.locationCommand,
    payload: LocationCommand.fromJson,
    scoped: false,
  );
  static const composerInsertText = ConduitEventSpec<ComposerInsertText>(
    ConduitEvents.composerInsertText,
    payload: ComposerInsertText.fromJson,
    scoped: true,
  );
  static const callsCommand = ConduitEventSpec<CallCommand>(
    ConduitEvents.callsCommand,
    payload: CallCommand.fromJson,
    scoped: false,
  );

  static const hermesWorkChanged = ConduitEventSpec<HermesWork>(
    ConduitEvents.hermesWorkChanged,
    payload: HermesWork.fromJson,
    scoped: true,
  );

  static const calendarChanged = ConduitEventSpec<void>(
    ConduitEvents.calendarChanged,
    scoped: false,
  );
  static const automationsChanged = ConduitEventSpec<void>(
    ConduitEvents.automationsChanged,
    scoped: false,
  );
  static const automationsRunProgress = ConduitEventSpec<AutomationRunProgress>(
    ConduitEvents.automationsRunProgress,
    payload: AutomationRunProgress.fromJson,
    scoped: false,
  );

  static const hermesRoomsChanged = ConduitEventSpec<HermesRoomView>(
    ConduitEvents.hermesRoomsChanged,
    payload: HermesRoomView.fromJson,
    scoped: true,
  );
  static const hermesRoomsListChanged = ConduitEventSpec<HermesRooms>(
    ConduitEvents.hermesRoomsListChanged,
    payload: HermesRooms.fromJson,
    scoped: false,
  );
  static const tailscaleChanged = ConduitEventSpec<TailscaleSnapshotDto>(
    ConduitEvents.tailscaleChanged,
    payload: TailscaleSnapshotDto.fromJson,
    scoped: false,
  );
  static const settingsPagesChanged = ConduitEventSpec<SettingsPage>(
    ConduitEvents.settingsPagesChanged,
    payload: SettingsPage.fromJson,
    scoped: false,
  );

  /// Every event, once.
  static const List<ConduitEventSpec<Object?>> all =
      <ConduitEventSpec<Object?>>[
        turnStarted,
        turnDelta,
        turnBlocks,
        turnCompleted,
        turnFailed,
        turnFinished,
        chatsChanged,
        chatsChangeRefused,
        foldersChangeRefused,
        chatsOpenChanged,
        accountsChanged,
        serversChanged,
        notesChanged,
        channelsMessage,
        channelsTyping,
        channelsChanged,
        channelsAppReply,
        channelsAnswerGone,
        channelsPosted,
        syncStatus,
        socketHealth,
        notifyShow,
        routeRemap,
        uiRequest,
        uiSettled,
        capabilitiesChanged,
        modelsChanged,
        modelsRenamed,
        openUrl,
        workspaceChanged,
        hermesChanged,
        authChanged,
        voiceChanged,
        terminalDisplayFile,
        terminalChanged,
        settingsChanged,
        settingsInterfaceChanged,
        notificationsChanged,
        notificationsAnswered,
        notificationsWaiting,
        queueChanged,
        messagesMerge,
        handoffRequested,
        handoffSettled,
        chatPromptsChanged,
        mcpAppsEvent,
        speechChanged,
        speechCommand,
        hermesWorkChanged,
        callsChanged,
        callsCommand,
        calendarChanged,
        automationsChanged,
        automationsRunProgress,
        hermesRoomsChanged,
        hermesRoomsListChanged,
        appleCommand,
        locationCommand,
        composerInsertText,
        tailscaleChanged,
        settingsPagesChanged,
      ];

  static final Map<String, ConduitEventSpec<Object?>> _byName =
      <String, ConduitEventSpec<Object?>>{
        for (final spec in all) spec.name: spec,
      };

  /// The spec for [name], or null for an event this protocol does not have.
  static ConduitEventSpec<Object?>? byName(String name) => _byName[name];
}
