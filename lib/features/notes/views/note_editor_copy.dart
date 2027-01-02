part of 'note_editor_page.dart';

/// A page somebody writes in while the note changes elsewhere: the text stays
/// until the writing rests, and what became of both texts is said.
extension _NoteCopies on _NoteEditorPageState {
  /// The text shown is being worked on, as a save goes by the words it was given.
  bool get _busy =>
      _isRecording || _dictationStarting || _isEnhancing || _removingFile;

  bool get _tellsCopy => _copy.shown || _copy.holdsShown;

  void _wroteNow({bool forWork = false}) {
    _rest?.cancel();
    _restsForWork = forWork;
    _rest = Timer(kNoteRest, () {
      _rest = null;
      if (_awaitsRest) unawaited(_takeRested());
    });
  }

  /// The text shown is the note's.
  void _endRest() {
    _rest?.cancel();
    _rest = null;
    _awaitsRest = false;
  }

  /// Takes in [note], as it is stored now, or, while somebody writes here, leaves
  /// the text until that rests.
  void _meet(Note note, NoteCopyFill copy) {
    final known = _persistence.known;
    final apart = _pageMarkdown(note) != known.text;
    if ((apart || note.title != known.title) &&
        (_rest != null || _busy) &&
        noteEditorHasPage(note, _pageId) &&
        noteWriteAccess(note, accountId: _openUserId) ==
            NoteWriteAccess.allowed) {
      _awaitsRest = true;
      _copy.namedWhileWritten(copy, apart: apart);
      if (_rest == null) _wroteNow(forWork: true);
      return;
    }
    _takeAnswer(note);
    _copy.named(copy);
  }

  /// Meets the note as a sync left it, whose text may be in a copy by now. Looked at
  /// again after a save, or the server's answer, that is under way.
  Future<void> _followStored() async {
    final db = _openDb;
    final id = _note?.id;
    bool follows() =>
        _isOpenHere &&
        _note?.id == id &&
        !_isLoading &&
        !_readingBehind &&
        !_persistence.isSaving &&
        !_unsent &&
        !_persistence.writeRefused &&
        !_persistence.pageMissing;
    if (db == null || id == null || !follows()) return;
    // The work on the text can have ended since.
    if (_restsForWork && !_busy) _endRest();
    try {
      final (row, copy) = await db.notesDao.getNoteWithCopy(id);
      // One that is gone is followed where the store says so.
      if (row == null || row.deleted || !follows()) return;
      final note = Note.fromJson(noteRowToServer(row));
      if (_persistence.known == (text: _pageMarkdown(note), title: note.title)) {
        // The copy can have gone elsewhere, or got its server's id. Or it has the text
        // that was shown until now.
        if (copy.id != _copy.id || _copy.holdsShown) {
          _rebuild(() => _copy.named(copy));
        }
        return;
      }
      _rebuild(() => _meet(note, copy));
    } catch (error, stackTrace) {
      _logFailure('note-not-followed', error, stackTrace);
    }
  }

  /// Some work on the text has ended, which another text may have waited for.
  void _workEnded() {
    if (mounted && _awaitsRest) unawaited(_followStored());
  }

  Future<void> _takeRested() async {
    final db = _openDb;
    final id = _note?.id;
    final page = _pageId;
    if (db == null || id == null || !_isOpenHere) return;
    bool rests() => _rest == null && !_persistence.dirty && !_isSaving;
    if (!rests()) return _wroteNow(forWork: _restsForWork);
    try {
      final note = await readLocalNote(db, id);
      final copy = await db.notesDao.conflictCopyOf(id);
      if (!_isOpenHere || _note?.id != id || _pageId != page) return;
      // One that is gone is followed where the store says so.
      if (note == null || !_awaitsRest || !rests()) return;
      _rebuild(() => _meet(note, copy));
    } catch (error, stackTrace) {
      _logFailure('note-rest-failed', error, stackTrace);
    }
  }

  /// A save went through with [copy] as it is since. [wroteText]: the text shown
  /// is the note's now.
  void _savedBeside(NoteCopyFill copy, {required bool wroteText}) {
    if (wroteText || !_awaitsRest) {
      _awaitsRest = false;
      _copy.named(copy);
    } else {
      _copy.namedWhileWritten(copy, apart: true);
    }
  }

  /// The copy of note [id], whose text is shown.
  Future<void> _nameCopy(String id) async {
    final db = _openDb;
    if (db == null) return;
    try {
      final copy = await db.notesDao.conflictCopyOf(id);
      if (mounted) _rebuild(() => _copy.named(copy));
    } catch (error, stackTrace) {
      _logFailure('note-copy-unread', error, stackTrace);
    }
  }

  void _dismissCopy() => _rebuild(_copy.told);

  Future<void> _openCopy() async {
    final route = NavigationService.currentRoute;
    final routeRevision = NavigationService.currentRouteRevision;
    if (_copy.id == null || !await _saveBeforeLeaving()) return;
    final id = _copy.id;
    // Somebody who has gone elsewhere meanwhile stays there.
    if (!mounted ||
        !_isOpenHere ||
        id == null ||
        NavigationService.currentRoute != route ||
        NavigationService.currentRouteRevision != routeRevision) {
      return;
    }
    _dismissCopy();
    context.go(widget.fromChat ? Routes.chatNotePath(id) : Routes.notePath(id));
  }
}
