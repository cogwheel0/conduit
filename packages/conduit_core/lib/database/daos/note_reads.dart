part of 'notes_dao.dart';

/// Tells a copy of a note that is older than what the server took from here, which
/// can be stored any time after.
mixin _NoteReads {
  int _clock = 0;
  final _deletedAt = <String, int>{};
  final _pinnedAt = <String, int>{};

  /// Starts a read of the server's notes, and says when.
  int beginServerRead() => ++_clock;

  /// The server took the delete of note [id] from here. Called in the note's lock.
  void noteDeletedHere(String id) => _deletedAt[id] = beginServerRead();

  /// The server has the pin of note [id] as it was pressed here, or told what it is.
  void notePinnedHere(String id) => _pinnedAt[id] = beginServerRead();

  /// Whether a list read at [readAt] predates that.
  bool pinnedAfterRead(String id, int readAt) => (_pinnedAt[id] ?? 0) > readAt;

  /// Whether a copy of note [id] read at [readAt] predates its delete here. False
  /// for one that does not say when it was read.
  bool deletedAfterRead(String id, int? readAt) =>
      readAt != null && (_deletedAt[id] ?? 0) > readAt;
}
