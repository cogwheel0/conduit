import '../../../database/app_database.dart';
import '../../../database/mappers/note_mapper.dart' show asNs;
import '../../../services/api_service.dart';
import '../../../sync/chat_locks.dart';
import '../../../utils/debug_logger.dart';

/// How long something added to a note waits for the server's copy of it.
const kNoteReadBeforeAttach = Duration(seconds: 5);

/// Runs [attach], which adds something to note [id] here, in the note's lock, on the
/// note as its server has it: the copy here can be from before somebody else wrote in
/// it, and what is added to that meets theirs as another edit.
///
/// The server is asked outside the lock, so a save never waits for it. A copy with
/// changes of its own, be it from while it was asked, stays as it is: the sender looks
/// at the server's before it sends those. Where the server's can't be read, or with no
/// [api], the one here has to do.
Future<void> attachToServersNote(
  AppDatabase db,
  NoteLocks locks,
  ApiService? api,
  String id, {
  required String? accountId,
  required bool Function() stillWanted,
  required Future<void> Function() attach,
}) async {
  void notTaken(Object error) => DebugLogger.warning(
    'note-not-read-before-attach',
    scope: 'notes/attach',
    data: {'errorType': error.runtimeType.toString()},
  );

  final readAt = db.notesDao.beginServerRead();
  Map<String, dynamic>? there;
  if (api != null &&
      stillWanted() &&
      _unchanged(await db.notesDao.getNote(id))) {
    try {
      there = await api.getNoteById(id).timeout(kNoteReadBeforeAttach);
    } catch (error) {
      notTaken(error);
    }
  }
  await locks.runExclusive(id, () async {
    final note = there == null ? null : await db.notesDao.getNote(id);
    // Sent from here while it was asked, the note is newer than the answer.
    if (there != null &&
        stillWanted() &&
        _unchanged(note) &&
        (asNs(there['updated_at']) ?? 0) >= note!.serverUpdatedAt!) {
      try {
        await db.notesDao.mergeServerNote(
          serverRaw: there,
          readerId: accountId,
          readAt: readAt,
        );
      } catch (error) {
        notTaken(error);
      }
    }
    await attach();
  });
}

bool _unchanged(NoteRow? note) =>
    note != null &&
    !note.deleted &&
    !note.dirtyTitle &&
    !note.dirtyData &&
    note.serverUpdatedAt != null;
