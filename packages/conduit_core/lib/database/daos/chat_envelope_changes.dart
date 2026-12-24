/// When this device last pinned, archived, deleted or otherwise changed each
/// chat, for a read of the server whose answer may predate that.
mixin ChatEnvelopeChanges {
  int _clock = 0;
  final _changedAt = <String, int>{};

  int _observationClock = 0;
  final _foldersSetHere = <String, ({int at, String? folderId})>{};
  final _pinnedAt = <String, int>{};
  final _archivedAt = <String, int>{};
  final _deletedAt = <String, int>{};

  /// Starts a read of a chat on the server, and says when, for
  /// `mergeServerChat` to order it by. Open WebUI keeps the chat's date when
  /// its share link, folder, pin or archive changes, so nothing in the copies
  /// tells which is newer.
  int beginServerRead() => ++_observationClock;

  /// This device put chat [chatId] in [folderId] on the server, by moving it
  /// or by deleting its folder (null): a copy read before says nothing of
  /// the chat's folder. Called in the chat's lock, once the server took it.
  void noteFolderSetHere(String chatId, String? folderId) =>
      _foldersSetHere[chatId] = (at: beginServerRead(), folderId: folderId);

  /// The folder this device set after a copy of chat [chatId] was read at
  /// [readAt], or at a time not known; null when the copy's is the newer.
  ({int at, String? folderId})? folderSetAfterRead(String chatId, int? readAt) {
    final set = _foldersSetHere[chatId];
    return set != null && (readAt == null || readAt < set.at) ? set : null;
  }

  /// Advances whenever this device changes a chat's envelope
  /// (`updateEnvelope`, `updateEnvelopeWithOutbox`, [noteEnvelopeChanged]),
  /// deletes a chat (`hardDelete`, `purgeReconciledChat`) or a push of one
  /// lands (`notePushLanded`). A reader of the server's pins and archives
  /// takes it before its first request, and writes nothing over a chat
  /// [envelopeChangedSince] then: what it read may predate that change.
  int get localEnvelopeClock => _clock;

  /// This device changed chat [chatId], or asked the server to. What its row
  /// takes from that is named; a request that failed names nothing, as the
  /// row still holds what was before.
  void noteEnvelopeChanged(
    String chatId, {
    bool pinned = false,
    bool archived = false,
    bool deleted = false,
  }) {
    _changedAt[chatId] = ++_clock;
    final now = beginServerRead();
    if (pinned) _pinnedAt[chatId] = now;
    if (archived) _archivedAt[chatId] = now;
    if (deleted) _deletedAt[chatId] = now;
  }

  bool envelopeChangedSince(String chatId, int since) =>
      (_changedAt[chatId] ?? 0) > since;

  /// Whether a copy of chat [chatId] read at [readAt] predates a pin or an
  /// unpin made here, an archive or an unarchive, or a delete. False for a
  /// copy that does not say when it was read.
  bool pinnedAfterRead(String chatId, int? readAt) =>
      _isAfter(_pinnedAt[chatId], readAt);
  bool archivedAfterRead(String chatId, int? readAt) =>
      _isAfter(_archivedAt[chatId], readAt);
  bool deletedAfterRead(String chatId, int? readAt) =>
      _isAfter(_deletedAt[chatId], readAt);

  static bool _isAfter(int? changedAt, int? readAt) =>
      changedAt != null && readAt != null && changedAt > readAt;
}
