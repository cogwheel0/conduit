/// When this device last had each chat's title from somewhere surer than a copy
/// of the chat.
mixin ChatTitleClock {
  int _titleClock = 0;
  final _titleWrittenAt = <String, int>{};
  final _titlesWrittenHere = <String, String>{};

  /// Advances whenever this device writes a chat's title on the server
  /// ([noteTitleWritten]). A reader of the server's chats, one chat or a
  /// whole list, takes it before its request, and keeps the stored title of
  /// a chat whose title was written since ([titleWrittenSince]): what it
  /// read may be the title the server held before.
  int get localTitleClock => _titleClock;

  bool titleWrittenSince(String chatId, int since) =>
      (_titleWrittenAt[chatId] ?? 0) > since;

  /// This device wrote [title] as chat [chatId]'s title on the server: a
  /// rename, or a title it had generated. Called in the chat's lock, once
  /// the server took the title.
  void noteTitleWritten(String chatId, String title) {
    _titleWrittenAt[chatId] = ++_titleClock;
    _titlesWrittenHere[chatId] = title;
  }

  final _titleListedAt = <String, int>{};

  /// A title the server's list told was stored for chat [chatId]. Nobody chose
  /// it here, so it isn't [titleWrittenSince] for one who asked for a title
  /// meanwhile; a copy of the chat read before then has the one it replaced.
  void noteTitleListed(String chatId) =>
      _titleListedAt[chatId] = ++_titleClock;

  /// Whether a copy of chat [chatId] read at [since] is older than its title.
  bool titleNewerThanRead(String chatId, int since) =>
      titleWrittenSince(chatId, since) ||
      (_titleListedAt[chatId] ?? 0) > since;

  /// Whether [title], from a copy of chat [chatId] read at a time not known
  /// here, would change [storedTitle] where this device's last title is one
  /// of the two: a copy older than that title, or one of that title older
  /// than what a pull stored since. A pull, which knows when it read,
  /// decides instead.
  bool replacesTitleWrittenHere(
    String chatId,
    String storedTitle,
    String title,
  ) {
    final writtenHere = _titlesWrittenHere[chatId];
    return title != storedTitle &&
        (writtenHere == storedTitle || writtenHere == title);
  }
}
