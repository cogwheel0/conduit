part of 'note_editor_page.dart';

/// Opening the note: as it is stored here, with its server's answer behind it,
/// or from its server where nothing is stored.
extension _NoteOpening on _NoteEditorPageState {
  Future<void> _loadNote() async {
    _rebuild(() {
      _isLoading = true;
      _loadNotReached = false;
      _loadFailed = false;
    });

    try {
      // By the server's id, where a note made here has one by now.
      final stored = await noteStoredHere(
        _openDb,
        widget.noteId,
        userId: _openUserId,
      );
      if (stored != null && mounted) {
        await (_readStanding(stored.id), _nameCopy(stored.id)).wait;
      }
      if (!mounted) return;
      if (stored != null && _isOpenSessionCurrent) {
        _showNote(stored);
        if (!stored.id.startsWith('local:')) await _readBehind();
        return;
      }
      // The kept answer may be from before a change made elsewhere. A note
      // the server doesn't know yet has none but that.
      if (!widget.noteId.startsWith('local:')) {
        ref.invalidate(noteByIdProvider(widget.noteId));
      }
      final note = await _readNoteById(widget.noteId);
      if (mounted && note != null) {
        await (_readStanding(note.id), _nameCopy(note.id)).wait;
      }
      if (mounted) {
        // The provider may have rebuilt for another account while loading; its
        // note is not this page's to show.
        if (!_isOpenSessionCurrent) {
          _rebuild(() {
            _isLoading = false;
            _sessionChanged = true;
          });
          return;
        }
        if (note == null) {
          return await _showNoNote(reached: ref.read(isOnlineProvider));
        }
        _showNote(note);
      }
    } catch (e) {
      if (mounted) {
        // A refusal is not a deleted note: say so, and show nothing else.
        if (e is DioException && e.response?.statusCode == 403) {
          _rebuild(() {
            _isLoading = false;
            _loadForbidden = true;
          });
          return;
        }
        if (noteServerNotReached(e)) return _showNoNote(reached: false);
        final gone =
            e is DioException && e.response?.statusCode == 404 ||
            await noteDeletedHere(ref.read(appDatabaseProvider), widget.noteId);
        if (!mounted) return;
        _rebuild(() {
          _isLoading = false;
          _loadFailed = !gone;
        });
      }
    }
  }

  /// Read before the note is shown: what is said of it has its place then.
  Future<void> _readStanding(String id) async {
    final standing = storedNoteStandingProvider(id);
    _standingSub?.close();
    _standingSub = ref.listenManual(standing, (_, _) {});
    try {
      await ref.read(standing.future);
    } catch (_) {}
  }

  void _showNote(Note note) {
    _rebuild(() {
      _note = note;
      _unreadableId = null;
      _titleController.text = note.title;
      _settlePage(note);
      _installContentDocument(noteDocumentFromMarkdown(_pageMarkdown(note)));
      _persistence.tookStored(
        _contentMarkdown,
        title: note.title,
        stored: _pageMarkdown(note),
      );
      _linkBase = _pageMarkdown(note);
      _updateWordCount();
      _isLoading = false;
      _persistence.dirty = false;
    });
    unawaited(_attachments.loadPending());
    _standingSub?.close();
    _standingSub = ref.listenManual(
      storedNoteStandingProvider(note.id),
      (_, next) => _onStanding(next.value),
      fireImmediately: true,
    );
  }

  /// There is no note to show. With its server not [reached] it may be there
  /// all the same, unless it was deleted here.
  Future<void> _showNoNote({required bool reached}) async {
    final gone =
        reached ||
        await noteDeletedHere(ref.read(appDatabaseProvider), widget.noteId);
    if (!mounted) return;
    _rebuild(() {
      _isLoading = false;
      _loadNotReached = !gone;
    });
  }

  Future<Note?> _readNoteById(String noteId) {
    final provider = noteByIdProvider(noteId);
    // An invalidated provider keeps its previous value or error while it
    // recomputes (e.g. right after this note was saved), so only a state that
    // is no longer loading is the result for this opening.
    final current = ref.read(provider);
    if (!current.isLoading) {
      // A failure keeps the value before it, too.
      if (current.hasError) {
        return Future<Note?>.error(
          current.error ?? StateError('Failed to load note'),
        );
      }
      if (current.hasValue) {
        return Future<Note?>.value(current.value);
      }
    }

    final completer = Completer<Note?>();
    ProviderSubscription<AsyncValue<Note?>>? subscription;

    void completeFromState(AsyncValue<Note?> state) {
      if (completer.isCompleted || state.isLoading) return;
      if (state.hasError) {
        completer.completeError(
          state.error ?? StateError('Failed to load note'),
        );
      } else if (state.hasValue) {
        completer.complete(state.value);
      }
    }

    subscription = ref.listenManual<AsyncValue<Note?>>(
      provider,
      (_, next) => completeFromState(next),
      fireImmediately: true,
    );

    return completer.future.whenComplete(() => subscription?.close());
  }

  /// Asks the server for the note shown as it is stored. What it says is taken
  /// in where it stands; an answer that says the same changes nothing.
  Future<void> _readBehind() async {
    final db = _openDb;
    final id = _note?.id;
    if (db == null || id == null) return;
    _rebuild(() => _readingBehind = true);
    var forbidden = false;
    var missing = false;
    Note? answer;
    NoteCopyFill? copy;
    var result = NoteRefreshResult.stale;
    try {
      result = await _persistence.refresh(
        hadDraft: false,
        session: () => _isOpenHere,
        target: () => _note?.id,
        save: _autoSave,
        pull: () async {
          ref.invalidate(noteByIdProvider(id));
          try {
            await _readNoteById(id);
          } on DioException catch (error) {
            forbidden = error.response?.statusCode == 403;
            missing =
                error.response?.statusCode == 404 &&
                isOpenWebUiError(error.response);
          }
        },
        reconcile: () async {},
        read: () async {
          answer = await readLocalNote(db, id);
          copy = await db.notesDao.conflictCopyOf(id);
          return answer;
        },
        recover: () => _recovery.followGone(_recoverySession),
        // One that is gone is followed where the store says so.
        publish: (stored) {
          if (stored == null || forbidden) return;
          _rebuild(() => _meet(stored, copy!));
        },
      );
    } catch (error, stackTrace) {
      _logFailure('note-read-behind-failed', error, stackTrace);
    } finally {
      _readingBehind = false;
      if (mounted) _rebuild(() {});
    }
    // Words typed until now meet the answer as any others: the save says what
    // becomes of them.
    final note = answer;
    if (forbidden) return _readRefused(db, id);
    if (missing && note != null && _isOpenHere && _note?.id == id) {
      // Whether or not the sync can let it go now.
      _rebuild(() => _goneId = id);
    }
    unawaited(_followStored());
    if (result != NoteRefreshResult.preserved ||
        note == null ||
        !mounted ||
        noteWriteAccess(note, accountId: _openUserId) ==
            NoteWriteAccess.allowed) {
      return;
    }
    _persistence.cancel();
    await _autoSave();
    if (_isOpenHere && !_persistence.dirty && _note?.id == note.id) {
      _rebuild(() => _setNote(note));
    }
  }

  /// The account may not read note [id] any more. Words written here stay in sight,
  /// with what can be done with them.
  Future<void> _readRefused(AppDatabase db, String id) async {
    final row = await db.notesDao.getNote(id);
    if (!_isOpenHere || _note?.id != id) return;
    final holdsStored =
        row != null &&
        StoredNoteStanding.of(row, accountId: _openUserId).holdsUnsent;
    _rebuild(() {
      if (!_persistence.dirty && !holdsStored) return _closeRefused();
      _unreadableId = id;
      _dropDictation();
      _persistence.refuseWrite();
    });
  }

  void _closeRefused() {
    _standingSub?.close();
    _standingSub = null;
    _dropDictation();
    _setNote(null);
    _titleController.text = '';
    _persistence.cancel();
    _persistence.dirty = false;
    _loadForbidden = true;
  }

  /// Takes in [note], the server's, with nothing unsaved here.
  void _takeAnswer(Note note) {
    // Its words are being worked on: a save goes by those it was given.
    final busy = _busy;
    if (noteWriteAccess(note, accountId: _openUserId) !=
        NoteWriteAccess.allowed) {
      _dropDictation();
    }
    _persistence.writeRefused = _draftStored;
    _awaitsRest = false;
    if (busy || !noteEditorHasPage(note, _pageId)) return _takeStoredNote(note);
    _setNote(note);
    final text = _pageMarkdown(note);
    if (_persistence.known == (text: text, title: note.title)) return;
    if (_titleController.text != note.title) {
      final caret = _titleController.selection;
      _titleController.value = TextEditingValue(
        text: note.title,
        selection: caret.isValid && caret.end <= note.title.length
            ? caret
            : TextSelection.collapsed(offset: note.title.length),
      );
    }
    if (text != _persistence.known.text) _replaceWords(text);
    _persistence.tookStored(_contentMarkdown, title: note.title, stored: text);
    _linkBase = text;
    // Taking the stored words is no edit to save.
    _persistence.dirty = false;
    _persistence.cancel();
    _endRest();
  }

  /// Puts [markdown] in the editor, the caret staying at the words it is at.
  void _replaceWords(String markdown) {
    final before = _contentController;
    final document = noteDocumentFromMarkdown(markdown);
    final caret = before?.selection;
    final change = before?.document.toDelta().diff(document.toDelta());
    if (change != null && change.isEmpty) return;
    _installContentDocument(document);
    if (caret != null && caret.isValid && change != null) {
      final last = document.length - 1;
      int moved(int offset) => math.min(change.transformPosition(offset), last);
      _contentController!.updateSelection(
        TextSelection(
          baseOffset: moved(caret.baseOffset),
          extentOffset: moved(caret.extentOffset),
        ),
      );
    }
    _updateWordCount();
  }
}
