part of 'sync_engine.dart';

extension _NoteRests on SyncEngine {
  /// Sends what was written in an open note and waits for the note to rest
  /// (`OutboxTimedDeferral.letNoteRest`): the note is left, or the app is.
  Future<void> _sendRestingNotes(Ref ref) => _whileOpen(() async {
    if (!_refreshBoundDependencies() || _inert) return;
    final db = _boundDb;
    if (db == null) return;
    final waited = await db.outboxDao.endNoteRests(
      nowEpochSeconds: ref.read(syncClockProvider).nowEpochSeconds(),
    );
    if (waited) await _drainOutbox();
  });
}
