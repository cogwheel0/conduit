part of 'sync_engine.dart';

extension _NoteSync on SyncEngine {
  /// Whether one of [userId]'s recordings waits for a note; null on a host that
  /// records nothing. It throws while the account isn't known.
  Future<bool> Function(String noteId)? _recordingWaits(
    Ref ref,
    AppDatabase db,
    String? userId,
  ) {
    final store = ref.read(noteAudioUploadStoreProvider);
    if (store == null) return null;
    final serverId = ref.read(apiServiceProvider)?.serverConfig.id;
    return (noteId) async {
      if (serverId == null || userId == null || userId.isEmpty) {
        throw StateError('No account to look up recordings for');
      }
      return store.anyWaitsFor(
        db: db,
        serverId: serverId,
        accountId: noteAudioAccountId(userId),
        noteId: noteId,
      );
    };
  }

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
