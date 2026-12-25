part of 'sync_engine.dart';

extension _NoteSync on SyncEngine {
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

  /// Engine-internal: a [NoteAdapter] for the generic note PULL driver
  /// (`runPullFor`). A fresh instance per cycle is fine — the adapter is
  /// stateless over its injected pull/push/locks; the locks + remapper that
  /// carry cross-cycle state are the shared engine-owned singletons.
  NoteAdapter? _buildNoteAdapterForPull(int sessionEpoch) {
    final notePull = _buildNotePullSync(sessionEpoch: sessionEpoch);
    final notePush = _buildNotePushSync();
    if (notePull == null || notePush == null) return null;
    return NoteAdapter(pull: notePull, push: notePush);
  }
}
