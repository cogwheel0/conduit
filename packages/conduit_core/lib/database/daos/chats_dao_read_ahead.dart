part of 'chats_dao.dart';

extension ChatsReadAhead on ChatsDao {
  /// [markAllRead] before the server is asked. What it returns takes that
  /// back, for when the server refuses: a chat whose read state changed since
  /// stays as it is.
  Future<Future<void> Function()> markAllReadAhead(
    AllReadBoundary boundary,
  ) async {
    final read = <(ChatRow was, ChatRow now)>[];
    await transaction(() async {
      for (final MapEntry(key: id, value: seen) in boundary.chats.entries) {
        final was = await getChat(id);
        if (was == null || _readStateChangedSince(id, boundary.began)) continue;
        if (!was.heldUnread && (was.lastReadAt ?? 0) >= seen.through) continue;
        _touchReadState(id, pressed: false);
        await _readThrough(id, seen);
        if (await getChat(id) case final now?) read.add((was, now));
      }
    });
    _readStateStored();
    return () async {
      await transaction(() async {
        for (final (was, now) in read) {
          _touchReadState(was.id, pressed: false);
          await customUpdate(
            'UPDATE chats SET last_read_at = ?1, held_unread = ?2 '
            'WHERE id = ?3 AND last_read_at IS ?4 AND held_unread = ?5',
            variables: [
              Variable<int>(was.lastReadAt),
              Variable.withBool(was.heldUnread),
              Variable.withString(was.id),
              Variable<int>(now.lastReadAt),
              Variable.withBool(now.heldUnread),
            ],
            updates: {chats},
            updateKind: UpdateKind.update,
          );
        }
      });
      _readStateStored();
    };
  }
}
