import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show OpenWebUiChatSettingsMenuEntry;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart' show isTemporaryChat;

/// Whether the chat page's top bar offers the temporary chat switch (or Save
/// Chat in its place) for [activeConversation].
bool shouldShowTemporaryChatAction({
  required bool isHermes,
  required Conversation? activeConversation,
  bool temporaryChatEnforced = false,
  bool temporaryChatAllowed = true,
  bool isLibreChat = false,
  bool isTemporary = false,
}) {
  // Temporary chats are Open WebUI's; Hermes keeps every chat, too, where the
  // account's server does not leave the switch on.
  if (isHermes) {
    return isTemporary && activeConversation == null && !temporaryChatEnforced;
  }
  // A LibreChat chat is always saved. A
  // new chat still set to temporary offers the switch only to turn it off,
  // since LibreChat will not send it as it is. So does one its account may
  // not have.
  if (isLibreChat) return isTemporary && activeConversation == null;
  if (!temporaryChatAllowed && activeConversation == null) return isTemporary;
  // The server keeps the chat temporary, and would refuse to save it.
  return !temporaryChatEnforced &&
      (activeConversation == null || isTemporaryChat(activeConversation.id));
}

/// What the chat page's top bar offers in the temporary switch's place.
enum ChatBarTemporaryAction {
  none,

  /// The switch: the next chat is kept, or not.
  toggle,

  /// Save Chat: a temporary chat with messages becomes a stored one.
  save,
}

/// Whether [conversation] is the chat's own: a server chat, or a local one
/// the user chose to keep temporary ([temporary]). A local placeholder for a
/// chat that is being stored is not settled yet, nor is no chat at all.
bool chatConversationSettled({
  required Conversation? conversation,
  required bool temporary,
}) => conversation != null && (temporary || !isTemporaryChat(conversation.id));

/// Whether the temporary chat switch is locked: the chat shows messages
/// whose chat is not settled ([chatConversationSettled]), so the first
/// send has read the switch already and it no longer changes that chat.
bool chatTemporarySwitchLocked({
  required Conversation? chat,
  required bool hasMessages,
  required bool temporary,
}) =>
    hasMessages &&
    !chatConversationSettled(conversation: chat, temporary: temporary);

/// The chat page's top bar beyond the sidebar, the title and More, as every
/// phone page shows it, and whether its temporary switch is locked
/// ([chatTemporarySwitchLocked]).
typedef ChatBarActions = ({
  ChatBarTemporaryAction temporary,
  bool computer,
  bool newChat,
  bool temporaryLocked,
});

/// [ChatBarActions] for the chat the bar shows: [chat] is open (null for a
/// new chat), [hasMessages] it shows any, [held] the bar keeps a new chat's
/// actions through its first send until that chat is settled, [temporary]
/// the switch is on, [temporaryChatEnforced] the server keeps every chat
/// temporary, [temporaryChatAllowed] a new chat with this model may be one
/// (`mayStartTemporaryChat`), [hermes] a Hermes model or chat, [libreChat] a
/// LibreChat model or chat, [reservedDirect] a Direct model whose identity is
/// reserved, and [computerAvailable] the chosen terminal offers a desktop or browser.
ChatBarActions chatBarActions({
  required Conversation? chat,
  required bool hasMessages,
  bool held = false,
  required bool temporary,
  required bool temporaryChatEnforced,
  required bool temporaryChatAllowed,
  required bool hermes,
  required bool libreChat,
  required bool reservedDirect,
  required bool computerAvailable,
}) {
  final locked = chatTemporarySwitchLocked(
    chat: chat,
    hasMessages: hasMessages,
    temporary: temporary,
  );
  // While held, the actions are a new chat's: no chat, no messages.
  final holds = held && locked;
  final shown = holds ? null : chat;
  final offersSwitch = shouldShowTemporaryChatAction(
    isHermes: hermes,
    activeConversation: shown,
    temporaryChatEnforced: temporaryChatEnforced,
    temporaryChatAllowed: temporaryChatAllowed,
    isLibreChat: libreChat,
    isTemporary: temporary,
  );
  return (
    temporary: !offersSwitch
        ? ChatBarTemporaryAction.none
        : temporary && hasMessages && shown != null
        ? ChatBarTemporaryAction.save
        : ChatBarTemporaryAction.toggle,
    // Discovering whether the terminal offers one never starts it.
    computer: computerAvailable && !hermes && !libreChat && !reservedDirect,
    newChat: shown != null || (hasMessages && !holds),
    temporaryLocked: locked,
  );
}

/// An item of the chat page's More menu or a Hermes session row.
enum ChatPageMoreItem {
  pin,
  unpin,
  archive,
  unarchive,
  share,
  rename,

  /// A Hermes session's read mark: Mark as Read, or Mark as Unread.
  markRead,
  markUnread,
  generateTitle,
  duplicate,
  move,

  /// Chat Settings: the editor.
  chatSettings,

  /// Chat Settings Applied: what applies, read only.
  chatSettingsApplied,
  hermesContext,

  /// Only in the session list.
  hermesHide,
  hermesFork,
  export,
  delete,
}

/// The chat page's More menu, in order, for the chat it shows: [chat] a
/// chat is open, [temporary] it is never stored, [hermes] it is a Hermes
/// session's, [readOnly] it is another user's (for a Hermes chat, a session
/// another Hermes app owns). [share], [generateTitle], [duplicate], [move],
/// [delete] and [export] are what the core's menu rules offer it
/// (`chatMenuAvailability`, `ChatAbilities`); [chatSettings] the Chat
/// Settings entry the core gives; [hermesContext] its Context & Usage;
/// [unread] a Hermes session's read state (null: its server does not track
/// reading).
///
/// The chat's own actions, then its settings, its context, Export, and
/// Delete last. A temporary chat, or another user's Open WebUI chat, has
/// none of its own actions. A Hermes chat's own actions are its session's:
/// Pin (not while archived), Archive, its read mark and Rename. An Open
/// WebUI chat's Mark as Unread is never offered on the chat being read.
List<ChatPageMoreItem> chatPageMoreItems({
  required bool chat,
  bool temporary = false,
  bool hermes = false,
  bool readOnly = false,
  bool pinned = false,
  bool archived = false,
  bool share = false,
  bool generateTitle = false,
  bool duplicate = false,
  bool move = false,
  bool delete = true,
  bool export = false,
  OpenWebUiChatSettingsMenuEntry chatSettings =
      OpenWebUiChatSettingsMenuEntry.none,
  bool hermesContext = false,
  bool hermesSessionListed = true,
  bool? unread,
}) {
  // `readOnly` means something else for each: another user's Open WebUI
  // chat takes no changes (only Export), while a Hermes session another
  // Hermes app owns keeps every session command, as Hermes Desktop offers.
  final own = chat && !temporary && (hermes ? hermesSessionListed : !readOnly);
  return [
    if (own) ...[
      ..._chatFlags(
        pinned: pinned,
        archived: archived,
        hermes: hermes,
        unread: unread,
      ),
      if (share) ChatPageMoreItem.share,
      ChatPageMoreItem.rename,
      if (generateTitle) ChatPageMoreItem.generateTitle,
      if (duplicate) ChatPageMoreItem.duplicate,
      if (move) ChatPageMoreItem.move,
    ],
    ?switch (chatSettings) {
      OpenWebUiChatSettingsMenuEntry.editor => ChatPageMoreItem.chatSettings,
      OpenWebUiChatSettingsMenuEntry.applied =>
        ChatPageMoreItem.chatSettingsApplied,
      OpenWebUiChatSettingsMenuEntry.none => null,
    },
    if (hermesContext) ChatPageMoreItem.hermesContext,
    if (chat && export) ChatPageMoreItem.export,
    if (own && delete) ChatPageMoreItem.delete,
  ];
}

List<ChatPageMoreItem> _chatFlags({
  required bool pinned,
  required bool archived,
  required bool hermes,
  bool? unread,
}) => [
  if (!(hermes && archived))
    pinned ? ChatPageMoreItem.unpin : ChatPageMoreItem.pin,
  archived ? ChatPageMoreItem.unarchive : ChatPageMoreItem.archive,
  if (hermes && unread != null)
    unread ? ChatPageMoreItem.markRead : ChatPageMoreItem.markUnread,
];

/// The drawer offers Hide and Fork. Read marks belong to the open chat.
List<ChatPageMoreItem> hermesSessionRowItems({
  required bool pinned,
  required bool archived,
}) => [
  ..._chatFlags(pinned: pinned, archived: archived, hermes: true),
  ChatPageMoreItem.hermesHide,
  ChatPageMoreItem.hermesFork,
  ChatPageMoreItem.rename,
  ChatPageMoreItem.delete,
];

/// A row of a chat's share sheet.
enum ChatShareSheetRow {
  /// Makes a link and copies it.
  copyLink,

  /// Updates the link to the chat as it is now, and copies it.
  updateAndCopyLink,

  /// Copies the link there is as it is (this account may not update it).
  copyLinkAsIs,

  /// Makes or updates the link, then the system share sheet.
  shareLink,

  /// The system share sheet with the link there is, as it is.
  shareLinkAsIs,

  /// Who may open the link.
  audience,

  /// Deletes the link.
  deleteLink,
}

/// The share sheet's rows for a chat whose link is [linked], where this
/// account [canPublish] and the audience can be chosen ([audienceOffered]).
/// A chat that cannot have a link ([unavailable]) has none: the sheet says
/// why.
List<ChatShareSheetRow> chatShareSheetRows({
  required bool unavailable,
  required bool linked,
  required bool canPublish,
  required bool audienceOffered,
}) => [
  if (!unavailable) ...[
    if (canPublish) ...[
      linked ? ChatShareSheetRow.updateAndCopyLink : ChatShareSheetRow.copyLink,
      ChatShareSheetRow.shareLink,
    ] else if (linked) ...[
      ChatShareSheetRow.copyLinkAsIs,
      ChatShareSheetRow.shareLinkAsIs,
    ],
    if (linked && audienceOffered) ChatShareSheetRow.audience,
    if (linked) ChatShareSheetRow.deleteLink,
  ],
];
