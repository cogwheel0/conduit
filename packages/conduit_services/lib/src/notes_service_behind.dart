part of 'notes_service.dart';

/// The server's read of a note that was shown as it is stored here.
extension _ReadBehind on NotesService {
  Future<bool> _readableHere(AppDatabase db, NoteRow row) async {
    final userId = _container.read(currentUserProvider2)?.id;
    return userId != null &&
        userId.isNotEmpty &&
        await db.notesDao.getNoteForUser(row.id, userId: userId) != null;
  }

  /// Reads the note of [shown], just answered as it is stored, from its server.
  /// The windows hear of it only when it is another one by then: its words, the
  /// right to edit it, or that it is there at all.
  void _readBehind(AccountScope account, AppDatabase db, NoteRow shown) {
    final id = shown.id;
    if (id.startsWith('local:')) return;
    final key = (account.stay, id);
    if (_behind.containsKey(key)) return;
    _shownBehind[key] = _saidRow(shown);
    _behind[key] =
        () async {
              var there = true;
              try {
                _container.invalidate(noteByIdProvider(id));
                there =
                    await readSettled(
                      _container,
                      noteByIdProvider(id).future,
                    ) !=
                    null;
              } on Object catch (error) {
                // Not reached, or failing: the stored one stands.
                if (!NotesService._notFound(error) && !_forbidden(error)) {
                  return;
                }
                there = false;
              }
              if (!account.isCurrent) return;
              final now = await db.notesDao.getNote(id);
              if (!account.isCurrent) return;
              if (!there) _askFirst.add((account.preferenceAccount, id));
              if (!there ||
                  now == null ||
                  now.deleted ||
                  _saidRow(now) != _shownBehind[key]) {
                _changed(id);
              }
            }()
            .catchError((Object error) {
              DebugLogger.error(
                'note-not-read-behind',
                scope: 'daemon/notes',
                error: error,
              );
            })
            .whenComplete(() {
              _behind.remove(key);
              _shownBehind.remove(key);
            });
  }

  /// Note [id] was saved here as [saved]: while its server is still asked, that is
  /// no change of the server's.
  void _savedMeanwhile(AccountScope account, Note saved) {
    final key = (account.stay, saved.id);
    if (_behind.containsKey(key)) _shownBehind[key] = _said(saved);
  }

  String _saidRow(NoteRow row) => _said(Note.fromJson(noteRowToServer(row)));

  /// What a window shows of [note].
  String _said(Note note) => jsonEncode([
    note.title,
    note.data.toJson(),
    for (final page in note.data.pages) page.toJson(),
    noteWriteAccess(
      note,
      accountId: _container.read(currentUserProvider2)?.id,
    ).name,
  ]);

  bool _forbidden(Object error) => switch (error) {
    ApiError(type: ApiErrorType.authorization) => true,
    DioException(response: Response(statusCode: 403)) => true,
    DioException(error: ApiError(type: ApiErrorType.authorization)) => true,
    _ => false,
  };
}
