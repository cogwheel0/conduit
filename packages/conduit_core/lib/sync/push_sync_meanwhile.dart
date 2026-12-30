part of 'push_sync.dart';

/// What a save of a chat knows of its messages here, while turns write into
/// the chat each time it waits for the server ([ChatLocks.lend]).
///
/// Whether the server has a message is told by comparing alone: it says what
/// the save read, or what the save wrote itself since.
final class _Meanwhile {
  _Meanwhile(this._db, this._locks, this._chatId);

  final AppDatabase _db;
  final ChatLocks _locks;
  final String _chatId;
  Map<String, MessageRow> _known = const {};

  /// Waits for [request], and lets turns write until it is answered.
  Future<T> out<T>(Future<T> request) => _locks.lend(_chatId, request);

  void read(List<MessageRow> messages) =>
      _known = {for (final row in messages) row.id: row};

  /// The messages that still say what this save knows, and whether that is all
  /// there is in the chat, which a creation has moved to [chatId].
  Future<({Set<String> ids, bool all})> unchanged({String? chatId}) async {
    final now = await _db.messagesDao.getForChat(chatId ?? _chatId);
    final ids = {
      for (final row in now)
        if (_isKnown(row)) row.id,
    };
    return (
      ids: ids,
      all: ids.length == now.length && ids.length == _known.length,
    );
  }

  /// Runs [write], this save's own change of message [id], unless a turn wrote
  /// that message since: its words are newer.
  Future<void> write(String id, Future<void> Function() write) =>
      _db.transaction(() async {
        final before = await _db.messagesDao.getMessage(_chatId, id);
        if (before == null || !_isKnown(before)) return;
        await write();
        final after = await _db.messagesDao.getMessage(_chatId, id);
        if (after != null) _known = {..._known, id: after};
      });

  bool _isKnown(MessageRow row) {
    final known = _known[row.id];
    return known != null &&
        known.payload == row.payload &&
        known.content == row.content &&
        known.parentId == row.parentId;
  }
}
