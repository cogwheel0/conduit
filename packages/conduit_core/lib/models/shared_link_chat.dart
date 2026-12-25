/// A shared chat opened from its link (`https://server/s/{id}`): read once
/// and shown read-only, the reader's own share too. It is never one of the
/// account's chats: not stored, listed, marked, refreshed or sent to.
library;

/// The id prefix of a shared chat opened from its link. No server knows an id
/// with it.
const String kSharedLinkChatIdPrefix = 'shared:';

/// Whether [chatId] is a shared chat opened from its link.
bool isSharedLinkChatId(String? chatId) =>
    chatId != null && chatId.startsWith(kSharedLinkChatIdPrefix);
