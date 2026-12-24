/// Exactly the fields the conversation-list UI uses plus `createdAt`
/// (required by `Conversation`) and [heldTextUnstored]. REQ §10.2: never
/// message bodies.
class ChatListEntry {
  const ChatListEntry({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    required this.pinned,
    required this.archived,
    this.folderId,
    this.lastReadAt,
    this.heldTextUnstored = false,
    this.readStatesStored = 0,
    this.shareId,
  });

  final String id;
  final String title;

  /// Epoch seconds.
  final int createdAt;
  final int updatedAt;
  final bool pinned;
  final bool archived;
  final String? folderId;

  /// Epoch seconds: the read shown ([shownLastReadAt]).
  final int? lastReadAt;

  /// Held unread for the server's text no pull has stored here yet
  /// ([Chats.heldTextAt]): a read here now leaves it unread.
  final bool heldTextUnstored;

  /// [ChatsDao.readStatesStored] when this row was read: it shows that many
  /// of this device's reads, unreads and deletes.
  final int readStatesStored;

  /// The chat's share link, as stored here: null for none known.
  final String? shareId;
}
