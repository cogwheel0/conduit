part of 'chats_dao.dart';

/// Chats that Mark All as Read read here before the server took it.
final class ChatsReadAhead {
  ChatsReadAhead._(this._dao, this._chatIds);

  final ChatsDao _dao;
  final List<String> _chatIds;

  /// The server refuses: each chat is what it was again, unless something here
  /// changed its read state since.
  Future<void> takeBack() async {
    await _dao.transaction(() async {
      for (final id in _chatIds) {
        final was = _dao._unreadMarks.takeAheadBack(
          id,
          at: _dao._readStateTouchedAt[id],
        );
        if (was == null) continue;
        _dao._touchReadState(id, pressed: false);
        await _dao._putBack(id, was);
      }
    });
    _dao._readStateStored();
  }

  /// The server's answer is dealt with. Every one must end: until then no list
  /// changes the read state of its chats.
  void end() => _dao._unreadMarks.endAhead(_chatIds);
}

extension ChatsDaoReadAhead on ChatsDao {
  /// [markAllRead] before the server is asked.
  Future<ChatsReadAhead> markAllReadAhead(AllReadBoundary boundary) async {
    final read = <String>[];
    try {
      await transaction(() async {
        for (final MapEntry(key: id, value: seen) in boundary.chats.entries) {
          final was = await getChat(id);
          if (was == null || _readStateChangedSince(id, boundary.began)) {
            continue;
          }
          if (!was.heldUnread && (was.lastReadAt ?? 0) >= seen.through) {
            continue;
          }
          _touchReadState(id, pressed: false);
          _unreadMarks.readAhead(id, (
            lastReadAt: was.lastReadAt,
            heldUnread: was.heldUnread,
          ), at: _readStateClock);
          read.add(id);
          await _readThrough(id, seen);
        }
      });
    } catch (_) {
      _unreadMarks.endAhead(read);
      rethrow;
    }
    _readStateStored();
    return ChatsReadAhead._(this, read);
  }

  /// Stores [was] again for chat [chatId], [onlyUnread]: where it is marked
  /// unread. A hold made since stays.
  Future<void> _putBack(
    String chatId,
    StoredReadState was, {
    bool onlyUnread = false,
  }) => customUpdate(
    'UPDATE chats SET last_read_at = ?1, held_unread = held_unread OR ?2 '
    'WHERE id = ?3 AND (NOT ?4 OR last_read_at = 0)',
    variables: [
      Variable<int>(was.lastReadAt),
      Variable.withBool(was.heldUnread),
      Variable.withString(chatId),
      Variable.withBool(onlyUnread),
    ],
    updates: {chats},
    updateKind: UpdateKind.update,
  );
}
