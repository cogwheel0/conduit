part of 'chat_providers.dart';

/// What one chat offers in its menus and on its messages, as the phone's
/// chat page and chat menus decide each one. For a host that shows a chat
/// without making it the active one (the desktop daemon answers for any
/// chat a window opens): every rule here reads the [Conversation] it is
/// given, never [activeConversationProvider].
@immutable
final class ChatActionAvailability {
  const ChatActionAvailability({
    this.fork = false,
    this.export = false,
    this.exportMarkdownOnly = false,
    this.merge = false,
    this.branch = false,
    this.deleteMessages = false,
    this.markUnread = false,
    this.generateTitle = false,
    this.share = false,
    this.saveTemporary = false,
    this.compare = false,
    this.continueResponse = false,
    this.stopAnswer = false,
    this.compact = false,
    this.editMessages = true,
    this.regenerate = true,
    this.readAloud = true,
    this.rate = false,
    this.takesReplies = false,
  });

  /// Another person's chat takes this account's messages ([takesRepliesOf]).
  final bool takesReplies;

  /// Fork Chat ([chatForkAvailabilityProvider] not hidden).
  final bool fork;

  /// Export ([chatExportAvailableProvider], or [hasReadableExport]).
  final bool export;

  /// Export is the readable file alone ([hasReadableExport]).
  final bool exportMarkdownOnly;

  /// Merge Responses may start ([comparisonMergeCommandAvailableProvider]).
  final bool merge;

  /// Branch controls ([chatBranchControlsProvider]).
  final bool branch;

  /// Deleting messages (the chat page's `_messagesDeletable`, never in
  /// another user's chat, nor where the account may not).
  final bool deleteMessages;

  /// Mark as Unread (the chat menu's `showMarkUnread`).
  final bool markUnread;

  /// Generate Title (the chat menu's `canGenerateTitle`).
  final bool generateTitle;

  /// Share (the chat menu's `canShare`).
  final bool share;

  /// Save Chat for a temporary chat with messages.
  final bool saveTemporary;

  /// Compare Models ([comparisonCommandAvailableProvider], the model left
  /// to the composer): never in a chat a coding agent answers
  /// ([conversationUsesTerminalAgent]), which Open WebUI keeps to that
  /// agent alone.
  final bool compare;

  /// Continue Response on the chat's last answer ([continuableAnswer] says
  /// which): the account's own stored Open WebUI chat, as Open WebUI offers
  /// it: an account with `chat.continue_response` (an admin always), a
  /// server that stores turns, never a coding agent's chat.
  final bool continueResponse;

  /// Stop This Response on one answer of a comparison
  /// ([comparisonAnswerStopPermittedProvider]): an admin's stored Open WebUI
  /// chat. Not gated on Advanced: a comparison already running keeps its
  /// stop controls.
  final bool stopAnswer;

  /// Compact: the server summarizes the chat's older messages
  /// (`POST /api/v1/chats/{id}/compact`), as Open WebUI's web client offers
  /// `/compact`: the account's own stored Open WebUI chat, on a server with
  /// `enable_context_compaction`, with a message to compact from. Whether
  /// an answer runs is checked when it is asked.
  final bool compact;

  /// False where the Open WebUI account may not edit messages, have an answer
  /// written again, or have one read aloud ([openWebUiChatPermissionsProvider]).
  /// The rules a message has of its own come on top.
  final bool editMessages;
  final bool regenerate;
  final bool readAloud;

  /// Rating an answer: the account's own stored Open WebUI chat, where the
  /// server takes ratings and the account may give them.
  final bool rate;
}

/// What a chat's menus offer for it -- a host's chat list menu and its
/// menu bar's Chat menu -- as the phone's conversation menu decides each one
/// (`buildConversationActionsWithFolders`), plus Export as the chat page
/// offers it. Read synchronously ([chatMenuAvailability]) so a host can list
/// it beside every chat; [chatActionAvailability] answers the same rule for
/// one open chat.
@immutable
final class ChatMenuAvailability {
  const ChatMenuAvailability({
    this.share = false,
    this.duplicate = false,
    this.move = false,
    this.markUnread = false,
    this.generateTitle = false,
    this.export = false,
    this.exportMarkdownOnly = false,
    this.tags = false,
    this.delete = false,
  });

  /// Share Chat: not for an on-device or temporary chat, nor another
  /// user's; a LibreChat chat only where its server allows links, an Open
  /// WebUI one only where the account may share (or it has one already).
  final bool share;

  /// Duplicate Chat: a copy of the whole chat on its server, while online:
  /// a LibreChat chat's duplicate, or an Open WebUI chat's clone (the
  /// account's own, which needs `chat.import`).
  final bool duplicate;

  /// Move To a folder: an Open WebUI chat while folders are on.
  final bool move;

  /// Mark as Unread (or Read): an Open WebUI chat on a server that keeps
  /// the mark.
  final bool markUnread;

  /// Generate Title: a chat the server holds (not LibreChat's, not a native
  /// Hermes session's).
  final bool generateTitle;

  /// Export: an Open WebUI chat the account may export, or one saved as a
  /// readable file.
  final bool export;

  /// Export is the readable file alone ([hasReadableExport]).
  final bool exportMarkdownOnly;

  /// Tags: an Open WebUI chat the server holds (Open WebUI keeps a chat's
  /// tags; LibreChat and native Hermes sessions have none).
  final bool tags;

  /// Delete: every chat of the user's own, but not one on an Open WebUI server
  /// where the account may not delete chats: it refuses that.
  final bool delete;
}

/// Revoking a link remains possible after the role loses permission to
/// publish one. Duplicate is independent of link permission.
ChatMenuAvailability libreChatConversationMenu({
  required bool readOnly,
  required bool temporary,
  required bool online,
  required bool sharedLinks,
  required String? shareId,
}) => ChatMenuAvailability(
  share:
      !temporary &&
      !readOnly &&
      (sharedLinks || (shareId?.isNotEmpty ?? false)),
  duplicate: !readOnly && online,
  export: !temporary,
  exportMarkdownOnly: !temporary,
  delete: !readOnly,
);

/// A prompt or share sheet belongs to the account that opened it, even
/// when the next account happens to have a conversation with the same id.
bool libreChatActionAccountChanged({
  required String? openedFor,
  required String? active,
}) => openedFor != active;

/// A completed copy stays in the list if a later selection took over.
/// A fork also requires its source to still be the open chat.
bool chatCopyMayOpen({
  required bool sameAccount,
  required int startedSelection,
  required int currentSelection,
  String? forkSource,
  String? active,
}) =>
    sameAccount &&
    startedSelection == currentSelection &&
    (forkSource == null || forkSource == active);

/// The one rule behind [ChatMenuAvailability], from what the caller read.
ChatMenuAvailability _chatMenuRule(
  Conversation conversation, {
  required bool readOnly,
  required bool temporary,
  required bool apiPresent,
  required bool libreChatSharedLinks,
  required bool markUnreadSupported,
  required bool exportAllowed,
  required bool importAllowed,
  required bool online,
  required bool foldersAvailable,
  required OpenWebUiChatPermissions permissions,
}) {
  final onDevice = isDirectLocalConversation(conversation);
  if (isLibreChatConversation(conversation)) {
    return libreChatConversationMenu(
      readOnly: readOnly,
      temporary: temporary,
      online: online,
      sharedLinks: libreChatSharedLinks,
      shareId: conversation.shareId,
    );
  }
  final menu = !temporary && !readOnly && !onDevice;
  final unsent = !readOnly && isUnsentChat(conversation);
  final serverChat =
      menu && !isNativeHermesConversation(conversation) && apiPresent;
  return ChatMenuAvailability(
    // One the server does not have yet says that it waits for that
    // ([ShareLinkUnavailable.unsent]).
    share:
        (menu || unsent) &&
        (permissions.share || (conversation.shareId?.isNotEmpty ?? false)),
    duplicate:
        menu &&
        online &&
        apiPresent &&
        importAllowed &&
        !isNativeHermesConversation(conversation) &&
        chatMutationOwnerScopeForConversation(conversation) ==
            openWebUiChatMutationOwnerScope(conversation.id),
    // The folder of a chat the server does not have yet goes there with it.
    move: foldersAvailable && (menu || unsent),
    markUnread: menu && markUnreadSupported,
    generateTitle: serverChat,
    tags: serverChat,
    export:
        onDevice ||
        apiPresent &&
            !temporary &&
            !isSharedLinkChatId(conversation.id) &&
            chatMutationOwnerScopeForConversation(conversation) ==
                openWebUiChatMutationOwnerScope(conversation.id) &&
            exportAllowed,
    exportMarkdownOnly: onDevice,
    // One its server does not have is only here.
    delete: !readOnly && (temporary || permissions.delete),
  );
}

/// What the account's server lets it do with [conversation]: nothing is
/// switched off in a chat the Open WebUI account doesn't keep.
OpenWebUiChatPermissions chatPermissionsFor(
  dynamic ref,
  Conversation conversation, {
  bool temporary = false,
}) => chatIsOpenWebUis(conversation, temporary: temporary)
    ? ref.read(openWebUiChatPermissionsProvider) as OpenWebUiChatPermissions
    : kEveryChatPermission;

/// [chatPermissionsFor] the chat on show; nothing is switched off without one.
final activeChatPermissionsProvider = Provider<OpenWebUiChatPermissions>((ref) {
  final chat = ref.watch(activeConversationProvider);
  if (chat == null) return kEveryChatPermission;
  final temporary = openChatIsTemporary(ref.watch);
  return chatIsOpenWebUis(chat, temporary: temporary)
      ? ref.watch(openWebUiChatPermissionsProvider)
      : kEveryChatPermission;
});

// A cached transcript can open before the server answers. Hosts already
// refresh chat menus when capabilities arrive. What was loaded last holds
// while a later read fails: hosts hear of none of that.
bool _libreChatSharedLinks(dynamic ref) {
  try {
    final loaded =
        ref.read(libreChatCapabilitiesProvider) as AsyncValue<Object?>;
    final dynamic capabilities = loaded.value;
    return capabilities?.sharedLinks == true;
  } catch (_) {
    return false;
  }
}

/// [ChatMenuAvailability] for [conversation] from what is loaded now: an
/// account permission still loading, or that can't be read, counts as given,
/// LibreChat's capabilities still loading as not there (a host lists again
/// once they load). [temporary] marks a chat the server never stores (besides
/// a `local:` id).
ChatMenuAvailability chatMenuAvailability(
  dynamic ref,
  Conversation conversation, {
  bool temporary = false,
}) {
  bool read(Object? Function() value) {
    try {
      return value() == true;
    } catch (_) {
      return false;
    }
  }

  // Nothing stores the demo's chats.
  if (demoIsOn((provider) => ref.read(provider))) {
    return const ChatMenuAvailability();
  }
  final userId = (ref.read(currentUserProvider2) as User?)?.id;
  return _chatMenuRule(
    conversation,
    readOnly: isReadOnlySharedConversation(conversation, userId),
    temporary: temporary || isTemporaryChat(conversation.id),
    apiPresent: ref.read(apiServiceProvider) != null,
    libreChatSharedLinks: _libreChatSharedLinks(ref),
    markUnreadSupported: read(() => ref.read(chatMarkUnreadSupportedProvider)),
    exportAllowed: read(
      () => ref.read(openWebUiChatActionOfferedProvider('export')),
    ),
    importAllowed: read(() => ref.read(openWebUiChatImportOfferedProvider)),
    online: read(() => ref.read(isOnlineProvider)),
    foldersAvailable: read(() => ref.read(foldersAvailableProvider)),
    permissions: chatPermissionsFor(
      ref,
      conversation,
      temporary: temporary || isTemporaryChat(conversation.id),
    ),
  );
}

/// Whether the branch controls apply to [conversation]: the signed-in
/// user's own durable Open WebUI chat, outside reviewer mode, as
/// [chatBranchControlsProvider] decides for the active chat.
bool chatBranchControlsFor(dynamic ref, Conversation conversation) {
  if (ref.read(reviewerModeProvider) == true) return false;
  if (ref.read(apiServiceProvider) == null) return false;
  return _conversationIsBranchableByUser(
    conversation,
    (ref.read(currentUserProvider2) as User?)?.id,
  );
}

/// [ChatActionAvailability] for [conversation]. [temporary] marks a chat the
/// server never stores (besides a `local:` id); [mergeRunning] says a merge
/// is already writing in it.
Future<ChatActionAvailability> chatActionAvailability(
  dynamic ref,
  Conversation conversation, {
  bool temporary = false,
  bool mergeRunning = false,
}) async {
  final userId = (ref.read(currentUserProvider2) as User?)?.id;
  final readOnly = isReadOnlySharedConversation(conversation, userId);
  final isTemporary = temporary || isTemporaryChat(conversation.id);
  final api = ref.read(apiServiceProvider);
  final reviewer = ref.read(reviewerModeProvider) == true;
  final libreChat = isLibreChatConversation(conversation);
  final branch = !isTemporary && chatBranchControlsFor(ref, conversation);

  Future<bool> allowed(FutureOr<bool> Function() read) async {
    try {
      return await read();
    } catch (_) {
      return false;
    }
  }

  final bool fork;
  if (libreChat) {
    fork = !readOnly && ref.read(libreChatSyncEngineProvider) != null;
  } else {
    fork =
        branch &&
        await allowed(
          () =>
              ref.read(openWebUiChatImportAllowedProvider.future)
                  as Future<bool>,
        );
  }
  final advanced =
      (ref.read(appSettingsProvider) as AppSettings).advancedFeaturesEnabled;
  final durableOpenWebUi =
      api != null &&
      _readAppDatabaseOrNull(ref) != null &&
      ref.read(isAuthenticatedProvider2) == true &&
      !reviewer &&
      !isTemporary &&
      conversationUsesOpenWebUiStorage(conversation);
  // Share, Mark as Unread, Generate Title and Export: the menus' rule
  // ([chatMenuAvailability]), with Open WebUI permissions awaited, each
  // only when the rule would use it.
  final shareId = conversation.shareId;
  final permissions = chatPermissionsFor(
    ref,
    conversation,
    temporary: isTemporary,
  );
  final menu = _chatMenuRule(
    conversation,
    readOnly: readOnly,
    temporary: isTemporary,
    apiPresent: api != null,
    libreChatSharedLinks:
        libreChat &&
        !isTemporary &&
        !readOnly &&
        !isDirectLocalConversation(conversation) &&
        (shareId == null || shareId.isEmpty) &&
        _libreChatSharedLinks(ref),
    markUnreadSupported: ref.read(chatMarkUnreadSupportedProvider) == true,
    exportAllowed:
        api != null &&
        !isTemporary &&
        chatMutationOwnerScopeForConversation(conversation) ==
            openWebUiChatMutationOwnerScope(conversation.id) &&
        await allowed(
          () =>
              ref.read(openWebUiChatActionAllowedProvider('export').future)
                  as Future<bool>,
        ),
    // Read above for Fork, which the same permission allows.
    importAllowed: fork,
    online: true,
    foldersAvailable: true,
    permissions: permissions,
  );
  final continueResponse =
      branch &&
      durableOpenWebUi &&
      !readOnly &&
      ref.read(continueResponseSupportedProvider) == true &&
      !conversationUsesTerminalAgent(null, conversation) &&
      await allowed(
        () => ref.read(
          openWebUiChatActionAllowedProvider('continue_response').future,
        ) as Future<bool>,
      );
  return ChatActionAvailability(
    continueResponse: continueResponse,
    takesReplies: !isTemporary && takesRepliesOf(conversation, userId),
    fork: fork,
    export: menu.export,
    exportMarkdownOnly: menu.exportMarkdownOnly,
    merge: advanced && durableOpenWebUi && !readOnly && !mergeRunning,
    branch: branch,
    deleteMessages: !readOnly && !libreChat && permissions.deleteMessage,
    editMessages: permissions.edit,
    regenerate: permissions.regenerate,
    readAloud: permissions.readAloud,
    rate: durableOpenWebUi && !readOnly && permissions.rate,
    markUnread: menu.markUnread,
    generateTitle: menu.generateTitle,
    share: menu.share,
    saveTemporary:
        isTemporary &&
        conversation.messages.isNotEmpty &&
        api != null &&
        !isNativeHermesConversation(conversation) &&
        ref.read(temporaryChatEnforcedProvider) != true,
    compare:
        advanced &&
        durableOpenWebUi &&
        !readOnly &&
        !conversationUsesTerminalAgent(null, conversation),
    stopAnswer:
        durableOpenWebUi &&
        !readOnly &&
        ref.read(comparisonAnswerStopPermittedProvider) == true,
    compact:
        branch &&
        durableOpenWebUi &&
        !readOnly &&
        conversation.messages.isNotEmpty &&
        ref.read(contextCompactionEnabledProvider) == true,
  );
}
