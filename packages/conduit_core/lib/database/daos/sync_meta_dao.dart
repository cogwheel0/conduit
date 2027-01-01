import 'dart:convert';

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
    with _$SyncMetaDaoMixin, LastingWatches {
  SyncMetaDao(super.db);

  Future<String?> getValue(String key) async {
    final row = await (select(
      syncMeta,
    )..where((t) => t.key.equals(key))).getSingleOrNull();
    return row?.value;
  }

  /// Whether each of [keys] has a value, now and as that changes.
  Stream<bool> watchHasAll(Set<String> keys) =>
      (select(syncMeta)..where((t) => t.key.isIn(keys)))
          .watch()
          .map((rows) => rows.length == keys.length)
          .distinct();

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

  static String noteRemapKey(String localId) => 'note_remap:$localId';

  /// Holds the id of the conflict copy that is left of a note gone from the
  /// server.
  static String noteCopyKey(String goneId) => 'note_copy:$goneId';

  /// Names an answer whose question ran out on this device, by its chat: a copy
  /// of a chat has answers of the same ids. The value is the answer's id. Only
  /// here: no message, export or request is made of these rows. They stay as
  /// they are while their chat is stored, and mean nothing without the answer.
  static const String _ranOutPrefix = 'ran_out_question:';
  static String _ranOutKey(String chatId, String answerId) =>
      '$_ranOutPrefix$chatId/$answerId';

  /// The rows whose key begins with [prefix], found by the key's index.
  Expression<bool> _keyFrom($SyncMetaTable t, String prefix) {
    final last = prefix.codeUnitAt(prefix.length - 1);
    final end =
        prefix.substring(0, prefix.length - 1) + String.fromCharCode(last + 1);
    return t.key.isBiggerOrEqualValue(prefix) & t.key.isSmallerThanValue(end);
  }

  /// Keeps it for the chat stored as [chatId], or as the id that chat was given
  /// meanwhile. False when no such chat is stored here.
  Future<bool> keepRanOutQuestion(String chatId, String answerId) =>
      transaction(() async {
        Future<bool> stored(String id) async => await (select(
              attachedDatabase.chats,
            )..where((t) => t.id.equals(id))).getSingleOrNull() !=
            null;
        for (final id in [chatId, await getChatRemapTarget(chatId)]) {
          if (id == null || !await stored(id)) continue;
          await setValue(_ranOutKey(id, answerId), answerId);
          return true;
        }
        return false;
      });

  /// Chat [from] is stored as [to] from now on.
  Future<void> remapRanOutQuestions(String from, String to) async {
    final rows = await (select(
      syncMeta,
    )..where((t) => _keyFrom(t, _ranOutKey(from, '')))).get();
    for (final row in rows) {
      await (delete(syncMeta)..where((t) => t.key.equals(row.key))).go();
      await setValue(_ranOutKey(to, row.value), row.value);
    }
  }

  /// The answers kept so, now and whenever they change.
  Stream<Set<({String chatId, String answerId})>> watchRanOutQuestions() =>
      (select(syncMeta)..where((t) => _keyFrom(t, _ranOutPrefix))).watch().map(
        (rows) => {
          for (final row in rows)
            (
              chatId: row.key.substring(
                _ranOutPrefix.length,
                row.key.length - row.value.length - 1,
              ),
              answerId: row.value,
            ),
        },
      );

  /// The answers of chat [chatId] kept so.
  Future<Set<String>> ranOutQuestionsIn(String chatId) async => {
    for (final row
        in await (select(
          syncMeta,
        )..where((t) => _keyFrom(t, _ranOutKey(chatId, '')))).get())
      row.value,
  };

  /// Run as chats are deleted, and at start-up. An answer that isn't stored is
  /// no reason to: it may still be written. Those under `question_ran_out:`
  /// name the stream that took the question, not always the answer that asked.
  Future<void> dropRanOutQuestionsOfGoneChats() => customUpdate(
    "DELETE FROM sync_meta WHERE (key >= 'question_ran_out:' "
    "AND key < 'question_ran_out;') OR (key >= '$_ranOutPrefix' "
    "AND key < 'ran_out_question;' AND NOT EXISTS (SELECT 1 FROM chats "
    'WHERE id = substr(key, ${_ranOutPrefix.length + 1}, '
    'length(key) - ${_ranOutPrefix.length + 1} - length(value))))',
    updates: {syncMeta},
    updateKind: UpdateKind.delete,
  );

  /// Names a turn that a Hermes answers in a chat here, by that chat and its answer,
  /// until its end is stored: what Hermes calls it. Only here: no message, export or
  /// request is made of these rows.
  static const String _openHermesPrefix = 'open_hermes_turn:';
  static String _openHermesKey(String chatId, String answerId) =>
      '$_openHermesPrefix$chatId/$answerId';

  /// How many are kept, and for how long. Hermes can say nothing more of most by then.
  static const int maxOpenHermesTurns = 100;
  static const Duration openHermesTurnLife = Duration(days: 30);

  Future<void> keepOpenHermesTurn(
    String chatId,
    String answerId,
    Map<String, Object?> turn,
  ) => transaction(() async {
    await setValue(
      _openHermesKey(chatId, answerId),
      jsonEncode({
        'chat': chatId,
        'answer': answerId,
        'turn': turn,
        'at': clock.now().millisecondsSinceEpoch,
      }),
    );
    final kept = await _openHermesRows()
      ..sort((a, b) => b.at.compareTo(a.at));
    for (final (index, row) in kept.indexed) {
      if (index < maxOpenHermesTurns) continue;
      await (delete(syncMeta)..where((t) => t.key.equals(row.key))).go();
    }
  });

  static bool _isPast(int at) =>
      clock.now().millisecondsSinceEpoch - at >
      openHermesTurnLife.inMilliseconds;

  /// Forgets what is kept of chat [chatId]'s turns with [connection].
  Future<void> dropOpenHermesTurnsOf(
    String chatId, {
    required String connection,
  }) async {
    for (final kept in await openHermesTurns()) {
      if (kept.chatId == chatId && kept.turn['connection'] == connection) {
        await dropOpenHermesTurn(chatId, kept.answerId);
      }
    }
  }

  /// With [only], where that says yes to the turn that is kept by now.
  Future<void> dropOpenHermesTurn(
    String chatId,
    String answerId, {
    bool Function(Map<String, dynamic> turn)? only,
  }) => transaction(() async {
    for (final kept in await openHermesTurns()) {
      if (kept.answerId == answerId &&
          (only?.call(kept.turn) ?? true) &&
          await _isChat(kept.chatId, chatId)) {
        await (delete(syncMeta)..where(
              (t) => t.key.equals(_openHermesKey(kept.chatId, answerId)),
            ))
            .go();
      }
    }
  });

  /// Whether [chatId] is the chat kept as [keptId], which can have got its server id
  /// since.
  Future<bool> _isChat(String keptId, String chatId) async =>
      keptId == chatId || await getChatRemapTarget(keptId) == chatId;

  Future<Map<String, dynamic>?> openHermesTurn(
    String chatId,
    String answerId,
  ) async => [
    for (final kept in await openHermesTurns())
      if (kept.answerId == answerId && await _isChat(kept.chatId, chatId))
        kept.turn,
  ].firstOrNull;

  /// What is kept of chat [chatId], by its answers.
  Future<List<({String answerId, Map<String, dynamic> turn})>>
  openHermesTurnsOf(String chatId) async => [
    for (final kept in await openHermesTurns())
      if (await _isChat(kept.chatId, chatId))
        (answerId: kept.answerId, turn: kept.turn),
  ];

  Future<List<({String chatId, String answerId, Map<String, dynamic> turn})>>
  openHermesTurns() async => [
    for (final row in await _openHermesRows())
      if (row.turn case final turn?)
        (chatId: turn.chatId, answerId: turn.answerId, turn: turn.turn),
  ];

  /// The rows that stand, [turn] being null for one that says nothing to this version.
  /// One that is past, or no record at all, goes. Desktop 0.3.8 didn't note when: such a
  /// one is as old as its first reading here.
  Future<
    List<
      ({
        String key,
        int at,
        ({String chatId, String answerId, Map<String, dynamic> turn})? turn,
      })
    >
  >
  _openHermesRows() async {
    final now = clock.now().millisecondsSinceEpoch;
    Object? read(String value) {
      try {
        return jsonDecode(value);
      } on FormatException {
        return null;
      }
    }

    final rows =
        <
          ({
            String key,
            int at,
            ({String chatId, String answerId, Map<String, dynamic> turn})? turn,
          })
        >[];
    for (final row
        in await (select(
          syncMeta,
        )..where((t) => _keyFrom(t, _openHermesPrefix))).get()) {
      final kept = read(row.value);
      final noted = kept is Map<String, dynamic> ? kept['at'] : null;
      // Not where it is written or dropped meanwhile.
      Expression<bool> asRead($SyncMetaTable t) =>
          t.key.equals(row.key) & t.value.equals(row.value);
      if (kept is! Map<String, dynamic> || noted is int && _isPast(noted)) {
        await (delete(syncMeta)..where(asRead)).go();
        continue;
      }
      if (noted is! int) {
        await (update(syncMeta)..where(asRead))
            .write(
              SyncMetaCompanion(value: Value(jsonEncode({...kept, 'at': now}))),
            );
      }
      rows.add((
        key: row.key,
        at: noted is int ? noted : now,
        turn: switch (kept) {
          {
            'chat': final String chatId,
            'answer': final String answerId,
            'turn': final Map<String, dynamic> turn,
          } =>
            (chatId: chatId, answerId: answerId, turn: turn),
          _ => null,
        },
      ));
    }
    return rows;
  }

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

  /// The `local:` ids note [serverId] had.
  Future<List<String>> noteIdsRemappedTo(String serverId) async {
    final prefix = noteRemapKey('');
    final rows =
        await (select(syncMeta)..where(
              (t) => t.key.like('note_remap:%') & t.value.equals(serverId),
            ))
            .get();
    return [for (final row in rows) row.key.substring(prefix.length)];
  }

  /// Every id a recording that is note [noteId]'s can be filed under: its own,
  /// those it had, and all of the notes it is the copy of, or the copy of a
  /// copy ([noteCopyKey]).
  Future<Set<String>> noteIdsLeadingTo(String noteId) async {
    final prefix = noteCopyKey('');
    final found = <String>{};
    var next = [noteId];
    while (next.isNotEmpty) {
      final id = next.removeLast();
      if (!found.add(id)) continue;
      final copied = await (select(
        syncMeta,
      )..where((t) => t.key.like('note_copy:%') & t.value.equals(id))).get();
      next = [
        ...next,
        ...await noteIdsRemappedTo(id),
        for (final row in copied) row.key.substring(prefix.length),
      ];
    }
    return found;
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

  /// The last number given to a conflict copy ([Notes.conflictFill]).
  static const String kConflictFillKey = 'notes_conflict_fill';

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

  /// The notes the last full list named for [account] that are still to be
  /// read, in the order to ask for them.
  Future<List<String>> getNotesStillToRead(String? account) async =>
      switch (jsonDecode(
        await getValue('notes_still_to_read:${account ?? ''}') ?? '[]',
      )) {
        final List<dynamic> ids => ids.whereType<String>().toList(),
        _ => const [],
      };

  Future<void> setNotesStillToRead(String? account, List<String> ids) =>
      setValue('notes_still_to_read:${account ?? ''}', jsonEncode(ids));
}

/// What a device's own database holds for a session of Hermes's own list.
extension HermesSessionKept on AppDatabase {
  /// Forgets it, as the session was deleted: what its chat holds unsent for the owner
  /// [draftOwner], and the turns with [connection] whose ends weren't heard.
  Future<void> forgetSession(
    String draftOwner,
    String sessionId,
    String connection,
  ) async {
    final chatId = 'local:hermes_$sessionId';
    await composerDraftsDao.forgetHermesChat(draftOwner, chatId);
    await syncMetaDao.dropOpenHermesTurnsOf(chatId, connection: connection);
  }
}
