import '../../../database/app_database.dart';
import '../../../services/api_service.dart';
import '../../../utils/debug_logger.dart';

/// Takes in note [id] as its server has it, before something is added to it here: the
/// copy here can be from before somebody else wrote in it, and what is added to that
/// meets theirs as another edit. Caller holds the note's lock.
///
/// A copy with changes of its own stays as it is: the sender looks at the server's
/// before it sends those. Where the server's can't be read, the one here has to do.
Future<void> readNoteBeforeAttach(
  AppDatabase db,
  ApiService api,
  String id, {
  required String? accountId,
  required bool Function() stillWanted,
}) async {
  final note = await db.notesDao.getNote(id);
  if (note == null ||
      note.deleted ||
      note.dirtyTitle ||
      note.dirtyData ||
      note.serverUpdatedAt == null) {
    return;
  }
  final readAt = db.notesDao.beginServerRead();
  try {
    final there = await api.getNoteById(id);
    if (!stillWanted()) return;
    await db.notesDao.mergeServerNote(
      serverRaw: there,
      readerId: accountId,
      readAt: readAt,
    );
  } catch (error) {
    DebugLogger.warning(
      'note-not-read-before-attach',
      scope: 'notes/audio',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
}
