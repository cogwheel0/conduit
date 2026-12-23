import 'package:clock/clock.dart';
import 'package:drift/drift.dart';

import '../app_database.dart';
import '../tables/sync_meta.dart';

part 'sync_meta_dao.g.dart';

/// Key-value sync bookkeeping accessor (CDT-RFC-001 §6).
///
/// Reserved keys: `pull_watermark`, `last_full_reconcile_at`,
/// `schema_fixture_hash`, and Phase 1 adds `hive_cache_purged` ('1' once the
/// §9.3 cleanup ran).
@DriftAccessor(tables: [SyncMeta])
class SyncMetaDao extends DatabaseAccessor<AppDatabase>
    with _$SyncMetaDaoMixin {
  SyncMetaDao(super.db);

  Future<String?> getValue(String key) async {
    final row = await (select(
      syncMeta,
    )..where((t) => t.key.equals(key))).getSingleOrNull();
    return row?.value;
  }

  Future<void> setValue(String key, String value) {
    return into(
      syncMeta,
    ).insertOnConflictUpdate(SyncMetaCompanion.insert(key: key, value: value));
  }

  /// Durable proof that a locally-created chat id was committed as
  /// [serverId]. Unlike a message-id lookup, this relation cannot be inferred
  /// from an unrelated chat that happens to contain the same message id.
  ///
  /// A local id is write-once. Replaying the same remap is idempotent, while a
  /// different destination is an integrity violation: silently overwriting it
  /// would let delayed work for the first chat jump to a newer destination.
  static String chatRemapKey(String localId) => 'chat_remap:$localId';

  Future<String?> getChatRemapTarget(String localId) {
    return getValue(chatRemapKey(localId));
  }

  Future<void> setChatRemapTarget(String localId, String serverId) async {
    await into(syncMeta).insert(
      SyncMetaCompanion.insert(key: chatRemapKey(localId), value: serverId),
      mode: InsertMode.insertOrIgnore,
    );
    await _forgetSentCreates(localId);
    final committed = await getChatRemapTarget(localId);
    if (committed == serverId) return;
    throw StateError(
      'Chat remap target is immutable once committed: '
      '$localId -> $committed',
    );
  }

  Future<void> deleteChatRemapTarget(String localId) {
    return (delete(
      syncMeta,
    )..where((t) => t.key.equals(chatRemapKey(localId)))).go();
  }

  Future<void> deleteChatRemapTargetsForServer(String serverId) {
    return (delete(syncMeta)..where(
          (t) =>
              t.key.like(r'chat\_remap:%', escapeChar: '\\') &
              t.value.equals(serverId),
        ))
        .go();
  }

  /// Drops every remap relation that starts at or ends at one of [chatIds], in
  /// bounded batches. For a bulk purge, where one statement per chat would be
  /// thousands of round trips.
  Future<void> deleteChatRemapTargetsInvolving(Iterable<String> chatIds) async {
    final ids = chatIds.toList(growable: false);
    for (var start = 0; start < ids.length; start += _remapBatchSize) {
      final batch = ids.sublist(
        start,
        start + _remapBatchSize > ids.length
            ? ids.length
            : start + _remapBatchSize,
      );
      await (delete(syncMeta)..where(
            (t) =>
                t.key.isIn([for (final id in batch) chatRemapKey(id)]) |
                (t.key.like(r'chat\_remap:%', escapeChar: '\\') &
                    t.value.isIn(batch)),
          ))
          .go();
    }
  }

  static const int _remapBatchSize = 400;

  Future<bool> hasChatRemapTargetForServer(String serverId) async {
    final row =
        await (select(syncMeta)
              ..where(
                (t) =>
                    t.key.like(r'chat\_remap:%', escapeChar: '\\') &
                    t.value.equals(serverId),
              )
              ..limit(1))
            .getSingleOrNull();
    return row != null;
  }

  static String _sentCreatesKey(String localId) => 'sent_creates:$localId';

  /// Notes that a create of chat [localId] is about to send the copy
  /// [contentHash] names (`createChatContentHash`): from then on the server
  /// may have it, even if no reply comes. Kept until the chat has its server
  /// id ([setChatRemapTarget]) or a delete here disowns what was sent
  /// ([disownSentCreates]).
  ///
  /// What is sent is wanted, also where a delete made the chat read again as a
  /// copy disowned before: a pull can meet the new chat before it has its row
  /// here, and must not delete it.
  Future<void> noteCreateSent(String localId, String contentHash) =>
      transaction(() async {
        final sent = {...await _sentCreates(localId), contentHash};
        await setValue(_sentCreatesKey(localId), sent.join(' '));
        await (delete(
          syncMeta,
        )..where((t) => t.key.equals('$_unwantedCopyPrefix$contentHash'))).go();
      });

  Future<Set<String>> _sentCreates(String localId) async =>
      {...?(await getValue(_sentCreatesKey(localId)))?.split(' ')};

  Future<void> _forgetSentCreates(String localId) => (delete(
    syncMeta,
  )..where((t) => t.key.equals(_sentCreatesKey(localId)))).go();

  static const String _unwantedCopyPrefix = 'unwanted_copy:';

  /// How long an unwanted copy is looked for at least: a server can finish a
  /// create long after this device gave up on it.
  static const int _unwantedCopySeconds = 3600;

  static int _now() => clock.now().millisecondsSinceEpoch ~/ 1000;

  /// What the creates of chat [localId] sent, and [alsoSent], holds something
  /// deleted here since: the pull that meets such a copy deletes it.
  Future<void> disownSentCreates(String localId, {String? alsoSent}) async {
    for (final hash in {...await _sentCreates(localId), ?alsoSent}) {
      await setValue('$_unwantedCopyPrefix$hash', '${_now()}');
    }
    await _forgetSentCreates(localId);
  }

  /// The fingerprints of the copies [disownSentCreates] disowned.
  Future<Set<String>> unwantedCopies() async {
    final rows =
        await (select(syncMeta)..where(
              // A range, which the key's index serves; `;` follows `:`.
              (t) =>
                  t.key.isBiggerOrEqualValue(_unwantedCopyPrefix) &
                  t.key.isSmallerThanValue('unwanted_copy;'),
            ))
            .get();
    return {
      for (final row in rows) row.key.substring(_unwantedCopyPrefix.length),
    };
  }

  /// A pull that began with [contentHashes] unwanted read everything: those
  /// disowned long enough ago are looked for no more.
  Future<void> forgetUnwantedCopies(Iterable<String> contentHashes) async {
    for (final hash in contentHashes) {
      final key = '$_unwantedCopyPrefix$hash';
      final since = int.tryParse(await getValue(key) ?? '') ?? 0;
      if (_now() - since < _unwantedCopySeconds) continue;
      await (delete(syncMeta)..where((t) => t.key.equals(key))).go();
    }
  }

  static String noteRemapKey(String localId) => 'note_remap:$localId';

  Future<String?> getNoteRemapTarget(String localId) {
    return getValue(noteRemapKey(localId));
  }

  Future<void> setNoteRemapTarget(String localId, String serverId) {
    return setValue(noteRemapKey(localId), serverId);
  }

  Future<void> deleteNoteRemapTarget(String localId) {
    return (delete(
      syncMeta,
    )..where((t) => t.key.equals(noteRemapKey(localId)))).go();
  }

  Future<void> deleteNoteRemapTargetsForServer(String serverId) {
    return (delete(syncMeta)
          ..where((t) => t.key.like('note_remap:%') & t.value.equals(serverId)))
        .go();
  }

  /// `int.tryParse(sync_meta['pull_watermark']) ?? 0` — epoch seconds,
  /// server clock.
  Future<int> getPullWatermark() async {
    final raw = await getValue('pull_watermark');
    return int.tryParse(raw ?? '') ?? 0;
  }

  Future<void> setPullWatermark(int epochSeconds) {
    return setValue('pull_watermark', '$epochSeconds');
  }

  /// Last full-ID deletion reconcile time (§7.5 throttle). `0` when never run.
  /// This is a SCHEDULING gate (device clock acceptable per the reconcile
  /// contract); it never feeds `serverUpdatedAt` or any merge timestamp.
  Future<int> getLastFullReconcileAt() async {
    final raw = await getValue('last_full_reconcile_at');
    return int.tryParse(raw ?? '') ?? 0;
  }

  Future<void> setLastFullReconcileAt(int epochSeconds) {
    return setValue('last_full_reconcile_at', '$epochSeconds');
  }

  // ---- Phase 5 NOTES watermark (CDT-RFC-001 D-11, R-09) ----
  //
  // The note watermark is stored under a DEDICATED key and is in NANOSECONDS
  // (`time.time_ns()`, vendored `models/notes.py`), NEVER seconds. It is a
  // SEPARATE clock domain from [getPullWatermark] (chats, seconds): the two are
  // never read against each other and never unit-converted (R-09). The
  // seconds-vs-nanoseconds separation is guaranteed by the dedicated
  // [kNotesPullWatermarkKey] constant — used both by these typed accessors and
  // by `NoteAdapter.watermarkKey` on the generic adapter read/write path — so a
  // caller cannot accidentally feed it the chat watermark.

  /// Reserved `sync_meta` key for the note pull watermark (nanoseconds). Public
  /// so a test can assert it differs from the chat `pull_watermark` key (R-09:
  /// per-entity-type watermarks, never cross-compared).
  static const String kNotesPullWatermarkKey = 'notes_pull_watermark';

  /// `int.tryParse(sync_meta['notes_pull_watermark']) ?? 0` — server
  /// NANOSECONDS. NEVER comparable to [getPullWatermark] (seconds).
  Future<int> getNotesPullWatermark() async {
    final raw = await getValue(kNotesPullWatermarkKey);
    return int.tryParse(raw ?? '') ?? 0;
  }

  /// Stores the note pull watermark in NANOSECONDS (R-09: no unit conversion).
  Future<void> setNotesPullWatermark(int nanoseconds) {
    return setValue(kNotesPullWatermarkKey, '$nanoseconds');
  }

  /// Last note deletion-reconcile time (§7.5 throttle), SECONDS device clock —
  /// a SCHEDULING gate only, distinct from the chat reconcile gate and from the
  /// nanosecond note watermark (it never feeds merge math, so the unit here is
  /// device-wall-clock seconds, matching [getLastFullReconcileAt]).
  Future<int> getNotesLastFullReconcileAt() async {
    final raw = await getValue('notes_last_full_reconcile_at');
    return int.tryParse(raw ?? '') ?? 0;
  }

  Future<void> setNotesLastFullReconcileAt(int epochSeconds) {
    return setValue('notes_last_full_reconcile_at', '$epochSeconds');
  }
}
