part of 'sync_engine.dart';

extension _NoteSync on SyncEngine {
  /// Whether one of [userId]'s recordings is filed under any of the ids of a
  /// note; null on a host that records nothing. It throws while the account
  /// isn't known.
  Future<bool> Function(Set<String> noteIds)? _recordingWaits(
    Ref ref,
    String? userId,
  ) {
    final store = ref.read(noteAudioUploadStoreProvider);
    if (store == null) return null;
    final serverId = ref.read(apiServiceProvider)?.serverConfig.id;
    final accountId = noteAudioAccountId(userId);
    return (noteIds) async {
      if (serverId == null || accountId == null) {
        throw StateError('No account to look up recordings for');
      }
      return store.anyFiledUnder(
        noteIds,
        serverId: serverId,
        accountId: accountId,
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

  /// Asks for each held note whether the right to edit it is back, and sends
  /// its words where it is. Beside the sync cycle: nothing waits for the reads.
  Future<void> _askForHeldNotes(Ref ref) {
    final account = ref.read(currentUserProvider2)?.id;
    return _heldNotesAsked[account] ??= _askForThem(
      ref,
      account,
    ).whenComplete(() => _heldNotesAsked.remove(account)?.ignore());
  }

  Future<void> _askForThem(Ref ref, String? account) => _whileOpen(() async {
    if (!_refreshBoundDependencies() || _inert || !ref.read(isOnlineProvider)) {
      return;
    }
    final db = _boundDb;
    if (db == null || account == null) return;
    if ((await db.notesDao.heldNotes(account).get()).isEmpty) return;
    await _buildNotePullSync(ofSync: true)?.readHeld(serverAnswers: ref._serverAnswers);
    await _drainOutbox();
  });

  /// Those of the [listed] notes that are not held here.
  Future<Set<String>> _notesLacking(AppDatabase db, Set<String> listed) async {
    if (listed.isEmpty) return const {};
    final held = await db.notesDao.heldNoteDates();
    return listed.difference(held.keys.toSet());
  }

  /// Engine-internal: a [NoteAdapter] for the generic note PULL driver
  /// (`runPullFor`). A fresh instance per cycle is fine — the adapter is
  /// stateless over its injected pull/push/locks; the locks + remapper that
  /// carry cross-cycle state are the shared engine-owned singletons.
  NoteAdapter? _buildNoteAdapterForPull(int sessionEpoch) {
    final notePull = _buildNotePullSync(
      sessionEpoch: sessionEpoch,
      ofSync: true,
    );
    final notePush = _buildNotePushSync();
    if (notePull == null || notePush == null) return null;
    return NoteAdapter(pull: notePull, push: notePush);
  }
}
