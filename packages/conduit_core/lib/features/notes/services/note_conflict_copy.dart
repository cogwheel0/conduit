/// How long the text shown stays after somebody last wrote in it, though the
/// note has another one by then. The Mac app's `NOTE_REST` is the same.
const Duration kNoteRest = Duration(seconds: 30);

/// A note's conflict copy, as `NotesDao.conflictCopyOf` names it.
typedef NoteCopyFill = ({String? id, int? fill, int newest});

/// What an open note says of its conflict copy, which was filled while it was
/// open: the note was changed in two places, and the text not shown is in there.
final class NoteConflictCopy {
  String? id;
  int? _fill;
  int? _newest;

  /// The last fill of any copy as the note opened, or as the user was last told:
  /// only fills after it are news.
  int? _told;

  /// The copy was filled with the very text shown, which stays until it rests.
  bool get holdsShown => _holdsShown;
  bool _holdsShown = false;

  /// The text shown is the note's own.
  void named(NoteCopyFill copy) {
    id = copy.id;
    _fill = copy.fill;
    _newest = copy.newest;
    _told ??= copy.newest;
    _holdsShown = false;
  }

  /// The text shown stays for now, though the note's is another: [apart]. A
  /// copy filled with it is told of once that other text shows.
  void namedWhileWritten(NoteCopyFill copy, {required bool apart}) {
    final fill = copy.fill;
    // Deleted again, it holds nothing.
    final holds =
        apart && fill != null && fill > (_fill ?? 0) && fill > (_told ?? 0);
    if (_isNews && !holds) return named(copy);
    _holdsShown = holds;
  }

  /// The user knows of the copy.
  void told() => _told = _newest ?? _told;

  bool get shown => _isNews && !_holdsShown;

  bool get _isNews => switch ((_fill, _told)) {
    (final fill?, final told?) => fill > told,
    _ => false,
  };
}
