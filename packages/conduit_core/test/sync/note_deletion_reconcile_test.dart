/// CDT-RFC-001 §7.5 NOTE deletion reconcile: a note absent from the server list
/// is purged ONLY after a probe confirms it gone; pagination/transient/feature
/// flaps never false-delete; a token-expiry storm trips the safety valve or the
/// session-liveness guard. Mirrors the chat reconcile contract over notes.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/deletion_reconcile.dart'
    show ReconcileReason, ReconcileResult;
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/note_adapter.dart';
import 'package:conduit_core/sync/missing_chat_bodies.dart'
    show kMostUnreadable;
import 'package:conduit_core/sync/note_deletion_reconcile.dart';
import 'package:conduit_core/sync/note_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import 'package:conduit_core/testing.dart';

class _Clock implements SyncClock {
  int now = 1000000;
  @override
  int nowEpochSeconds() => now;
}

/// A client whose note session dies the instant the probe loop starts:
/// enumeration succeeds, then the first probe sees a terminal auth failure.
class _NoteSessionDyingClient extends FakeSyncApiClient {
  _NoteSessionDyingClient(super.server);
  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) {
    throw const SyncTerminalException(statusCode: 401, message: 'expired');
  }
}

/// A client whose first gone-note probe succeeds, then whose session dies
/// before the second gone-note probe.
class _NoteSessionDiesAfterFirstPurgeClient extends FakeSyncApiClient {
  _NoteSessionDiesAfterFirstPurgeClient(super.server);

  var rawFetches = 0;

  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) {
    rawFetches++;
    if (rawFetches > 1) {
      throw const SyncTerminalException(statusCode: 401, message: 'expired');
    }
    return super.getNoteRaw(id);
  }
}

class _TerminalNoteProbeClient extends FakeSyncApiClient {
  _TerminalNoteProbeClient(super.server);

  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) {
    throw const SyncTerminalException(statusCode: 401, message: 'expired');
  }
}

/// A client whose first note probe is held open and then answered with the
/// server's refusal for a note the signed-in account may no longer read.
class _HeldRefusalClient extends FakeSyncApiClient {
  _HeldRefusalClient(super.server);

  final probeStarted = Completer<void>();
  final release = Completer<void>();

  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) async {
    if (!probeStarted.isCompleted) probeStarted.complete();
    await release.future;
    throw const SyncTerminalException(statusCode: 403, message: 'forbidden');
  }
}

/// A client whose note list leaves out [hiddenIds] although the server still
/// holds those notes, as a truncated or racing list would.
class _NoteListGapClient extends FakeSyncApiClient {
  _NoteListGapClient(super.server, this.hiddenIds);

  final Set<String> hiddenIds;

  @override
  Future<(List<Map<String, dynamic>>, bool)> getNoteListRaw({int? page}) async {
    final (items, enabled) = await super.getNoteListRaw(page: page);
    return (
      [
        for (final item in items)
          if (!hiddenIds.contains(item['id'])) item,
      ],
      enabled,
    );
  }
}

/// A client whose note probes all fail with [statusCode].
class _RefusingNoteProbeClient extends FakeSyncApiClient {
  _RefusingNoteProbeClient(super.server, this.statusCode);

  final int statusCode;

  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) async {
    noteFetchStarts.add(id);
    throw SyncTerminalException(statusCode: statusCode, message: 'refused');
  }
}

/// A client whose note is gone, and whose session ends as it says so.
class _LeavingClient extends FakeSyncApiClient {
  _LeavingClient(super.server, this._leave);

  final void Function() _leave;

  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) async {
    _leave();
    return null;
  }
}

class _FeatureDisabledExpiredSessionClient extends FakeSyncApiClient {
  _FeatureDisabledExpiredSessionClient(super.server);

  @override
  Future<(List<Map<String, dynamic>>, bool)> getNoteListRaw({int? page}) async {
    return (const <Map<String, dynamic>>[], false);
  }

  @override
  Future<List<Map<String, dynamic>>> getChatListPage(int page) {
    throw const SyncTerminalException(statusCode: 401, message: 'expired');
  }
}

/// A client whose reads of a note fail as [failures] says, or take a while.
class _Reads extends FakeSyncApiClient {
  _Reads(super.server);

  final failures = <String, Object Function()>{};
  int Function() turns = () => 0;

  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) async {
    for (var left = turns(); left > 0; left--) {
      await Future<void>.delayed(Duration.zero);
    }
    if (failures[id] case final failure?) {
      noteFetchStarts.add(id);
      throw failure();
    }
    return super.getNoteRaw(id);
  }
}

Map<String, dynamic> serverNote(String id, int ns) => <String, dynamic>{
  'id': id,
  'title': 'Note $id',
  'data': {
    'content': {'md': 'body $id'},
  },
  'meta': <String, dynamic>{},
  'is_pinned': false,
  'created_at': ns,
  'updated_at': ns,
};

void main() {
  late FakeOpenWebUiServer server;
  late AppDatabase db;
  late NoteLocks locks;
  late _Clock clock;

  setUp(() {
    server = FakeOpenWebUiServer();
    db = AppDatabase(NativeDatabase.memory());
    locks = NoteLocks();
    clock = _Clock();
  });
  tearDown(() => db.close());

  // Seeds a note both locally (server-keyed, clean) and on the fake server.
  Future<void> seedSyncedNote(String id) async {
    const ns = 1718000000000000000;
    await db.notesDao.mergeServerNote(serverRaw: serverNote(id, ns));
    server.seedNote(
      id: id,
      title: 'Note $id',
      data: {
        'content': {'md': 'body $id'},
      },
      createdAt: ns,
      updatedAt: ns,
    );
  }

  // Seeds a note locally only (absent from the server → a reconcile candidate).
  Future<void> seedLocalOnly(String id) async {
    const ns = 1718000000000000000;
    await db.notesDao.mergeServerNote(serverRaw: serverNote(id, ns));
  }

  NoteDeletionReconcile reconcileWith(
    FakeSyncApiClient client, {
    String? Function()? reader,
  }) => NoteDeletionReconcile(
    client: client,
    db: db,
    locks: locks,
    clock: clock,
    goneOnce: {},
    readerAccountId: reader,
  );

  test('a note still on the server is never purged (pagination/race gap)', () async {
    final client = FakeSyncApiClient(server);
    for (final id in ['a', 'b', 'c']) {
      await seedSyncedNote(id);
    }
    // 'a' is locally present AND on the server but we force the probe to still
    // see it as existing — it must NOT be purged just for being a candidate.
    final result = await reconcileWith(client)
        .run(ReconcileReason.manualRefresh);
    check(result.purged).equals(0);
    check(result.candidates).equals(0); // all three are on the server list
  });

  test('a note just found gone leaves at once, what was written in it as a '
      'copy, before any other is asked for; one that is listed stays', () async {
    final client = _Reads(server);
    for (final id in ['clean', 'written', 'listed']) {
      await (id == 'listed' ? seedSyncedNote(id) : seedLocalOnly(id));
    }
    await seedLocalOnly('other');
    await db.notesDao.updateNoteWithOutbox(
      'written',
      data: const Value('{"content":{"md":"High water at six."}}'),
      localUpdatedAtNs: 1718000000000000001,
      enqueue: true,
    );
    // No note is answered for: what leaves did not wait for one.
    for (final id in ['clean', 'written', 'other']) {
      client.failures[id] = () => DioException(
        requestOptions: RequestOptions(),
        type: DioExceptionType.connectionError,
      );
    }
    for (final (id, stays) in [
      ('clean', false),
      ('written', false),
      ('listed', true),
    ]) {
      client.noteFetchStarts.clear();
      await reconcileWith(
        client,
      ).run(ReconcileReason.manualRefresh, foundGone: id);
      check(await db.notesDao.getNote(id) != null).equals(stays);
      check(client.noteFetchStarts).not((it) => it.contains(id));
    }
    check(await db.notesDao.getNote('other')).isNotNull();
    final copy = (await db.notesDao.copyLeftOf('written'))!;
    check(copy.data).isNotNull().contains('High water at six.');
  });

  test('an old note shared with the account since is read and stored; one '
      'deleted here is not, and a failed read is tried again', () async {
    final client = FakeSyncApiClient(server);
    await seedSyncedNote('waits');
    await db.notesDao.tombstoneWithOutbox('waits', askedBy: 'reader');
    server.seedNote(
      id: 'waits',
      title: 'Changed since',
      createdAt: 1,
      updatedAt: 1718000000000000001,
    );
    server.seedNote(
      id: 'shared',
      title: 'Tide tables',
      data: {
        'content': {'md': 'High water at six.'},
      },
      createdAt: 1,
      updatedAt: 1,
    );
    Future<ReconcileResult> run() => NoteDeletionReconcile(
      client: client,
      db: db,
      locks: locks,
      clock: clock,
      goneOnce: {},
      adapter: NoteAdapter(
        pull: NotePullSync(client: client, db: db, locks: locks),
        push: NotePushSync(
          client: client,
          db: db,
          noteLocks: locks,
          remapper: IdRemapper(db),
        ),
      ),
    ).run(ReconcileReason.background);

    client.failNoteIds.add('shared');
    await run();
    check(await db.notesDao.getNote('shared')).isNull();

    client.failNoteIds.clear();
    await run();
    check((await db.notesDao.getNote('shared'))!.title).equals('Tide tables');
    check((await db.notesDao.getNote('waits'))!.deleted).isTrue();
    check(client.noteFetchStarts).not((it) => it.contains('waits'));
    // Without the list: the day's pass is done.
    check(client.noteListRequests).equals(1);
  });

  group('listed notes that are not here', () {
    late _Reads client;
    late Set<String> goneOnce;
    NoteDeletionReconcile reconcile({String reader = 'reader'}) =>
        NoteDeletionReconcile(
          client: client,
          db: db,
          locks: locks,
          clock: clock,
          readerAccountId: () => reader,
          goneOnce: goneOnce,
          adapter: NoteAdapter(
            pull: NotePullSync(
              client: client,
              db: db,
              locks: locks,
              readerAccountId: () => reader,
            ),
            push: NotePushSync(
              client: client,
              db: db,
              noteLocks: locks,
              remapper: IdRemapper(db),
            ),
          ),
        );

    /// What a sync asks for.
    Future<List<String>> asked({String reader = 'reader'}) async {
      client.noteFetchStarts.clear();
      await reconcile(reader: reader).run(ReconcileReason.background);
      return client.noteFetchStarts.toList();
    }

    Future<Set<String>> held() async =>
        (await db.notesDao.heldNoteDates()).keys.toSet();

    setUp(() {
      client = _Reads(server);
      goneOnce = {};
      for (var i = 0; i < 40; i++) {
        server.seedNote(
          id: 'n$i',
          title: 'Note $i',
          data: const <String, dynamic>{},
          createdAt: 1,
          updatedAt: 1000 - i,
        );
      }
    });

    test('one that always fails is asked for alone, and the list is read once '
        'a day', () async {
      client.failures['n0'] = () => StateError('broken');
      check(await asked()).length.equals(40);
      check(await held()).length.equals(39);
      check(client.noteListRequests).equals(1);

      check(await asked()).deepEquals(['n0']);
      check(await asked()).deepEquals(['n0']);
      check(client.noteListRequests).equals(1);

      clock.now += 25 * 60 * 60;
      await asked();
      check(client.noteListRequests).equals(2);

      client.failures.clear();
      check(await asked()).deepEquals(['n0']);
      check(await held()).length.equals(40);
      check(await asked()).isEmpty();
      check(client.noteListRequests).equals(2);
    });

    test('without a connection the rest waits, and comes with the next syncs '
        'whatever fails first', () async {
      for (var i = 0; i < 40; i++) {
        client.failures['n$i'] = () => DioException.connectionError(
          requestOptions: RequestOptions(),
          reason: 'offline',
        );
      }
      final first = await asked();
      check(first.length).isLessThan(2 * kAdapterPullFetchConcurrency);

      client.failures.removeWhere((id, _) => !first.contains(id));
      final second = await asked();
      check(second.take(40 - first.length).toSet().intersection(first.toSet()))
          .isEmpty();
      check(await held()).length.equals(40 - first.length);
      check(client.noteListRequests).equals(1);
    });

    test("a 404 is asked about once more, and a refusal is the server's word",
        () async {
      client
        ..nullNoteIds.addAll(['n0', 'n1'])
        ..forbiddenNoteReadIds.add('n2');
      check(await asked()).length.equals(40);
      client.nullNoteIds.remove('n1');
      check((await asked()).toSet()).deepEquals({'n0', 'n1'});
      check(await held()).contains('n1');
      check(await asked()).isEmpty();

      // Read since: the next 404 is a first one again.
      server.seedNote(
        id: 'n1',
        title: 'Changed',
        data: const <String, dynamic>{},
        createdAt: 1,
        updatedAt: 5000,
      );
      client.nullNoteIds.add('n1');
      clock.now += 25 * 60 * 60;
      check((await asked()).toSet()).deepEquals({'n0', 'n1', 'n2'});
      check((await asked()).toSet()).deepEquals({'n0', 'n1'});
      check(await asked()).isEmpty();
    });

    for (final (between, answer) in <(String, Future<void> Function())>[
      (
        'an ordinary pull read it',
        () => db.notesDao.mergeServerNote(serverRaw: serverNote('n0', 1000)),
      ),
      (
        'it was refused',
        () async {
          client.forbiddenNoteReadIds.add('n0');
          check(await asked()).deepEquals(['n0']);
          client.forbiddenNoteReadIds.remove('n0');
        },
      ),
    ]) {
      test('a 404 says nothing of a later version once $between', () async {
        client.nullNoteIds.add('n0');
        check(await asked()).length.equals(40);
        client.nullNoteIds.remove('n0');
        await answer();
        server.seedNote(
          id: 'n0',
          title: 'Changed',
          data: const <String, dynamic>{},
          createdAt: 1,
          updatedAt: 5000,
        );
        client.nullNoteIds.add('n0');
        clock.now += 25 * 60 * 60;
        check(await asked()).deepEquals(['n0']);
        client.nullNoteIds.remove('n0');
        check(await asked()).deepEquals(['n0']);
        check((await db.notesDao.getNote('n0'))!.title).equals('Changed');
      });
    }

    test('a 404 after a restart is a first one', () async {
      client.nullNoteIds.add('n0');
      check(await asked()).length.equals(40);
      goneOnce = {};
      check(await asked()).deepEquals(['n0']);
      check(await asked()).deepEquals(['n0']);
      check(await asked()).isEmpty();
    });

    // The first 404 of a note that failed otherwise before is its first.
    test('a note that failed before is not gone at its first 404', () async {
      client.failures['n0'] = () => StateError('broken');
      check(await asked()).length.equals(40);
      client.failures.clear();
      client.nullNoteIds.add('n0');
      check(await asked()).deepEquals(['n0']);
      // A failure in between says nothing about it.
      client.failures['n0'] = () => StateError('broken');
      check(await asked()).deepEquals(['n0']);
      client.failures.clear();
      check(await asked()).deepEquals(['n0']);
      check(await asked()).isEmpty();
    });

    test('a server that has none of the notes it lists is not asked for all of '
        'them at once', () async {
      client.nullNoteIds.addAll([for (var i = 0; i < 40; i++) 'n$i']);
      // Twice each, so four times the most of one pass.
      var asks = 0;
      for (var pass = 0; pass < 4; pass++) {
        final now = (await asked()).length;
        check(because: 'pass $pass', now)
            .isLessThan(kMostUnreadable + kAdapterPullFetchConcurrency);
        asks += now;
      }
      check(asks).equals(80);
      check(await asked()).isEmpty();
    });

    test("another account's sync neither asks for them nor forgets them",
        () async {
      client.failures['n0'] = () => StateError('broken');
      await asked();
      check(await asked(reader: 'other')).isEmpty();
      check(await asked()).deepEquals(['n0']);
    });

    test('in whatever order the answers come, only what failed is asked for '
        'again', () async {
      final failing = {for (var i = 0; i < 40; i += 3) 'n$i'};
      for (final id in failing) {
        client.failures[id] = () => StateError('broken');
      }
      for (var seed = 0; seed < 30; seed++) {
        final random = Random(seed);
        client.turns = () => random.nextInt(5);
        await db.customStatement('DELETE FROM notes');
        clock.now += 25 * 60 * 60;
        check(because: 'seed $seed', await asked()).length.equals(40);
        check(because: 'seed $seed', (await asked()).toSet())
            .deepEquals(failing);
        check(await held()).length.equals(40 - failing.length);
      }
    });
  });

  // Sharing leaves a note's date alone, so the pull stops before both.
  for (final (before, changed) in [
    ('it was refused in between', false),
    ('it was refused in between, and changed since,', true),
    ('reading was recorded', false),
  ]) {
    test('a note shared with the account that was stored before $before is '
        'shown again once the server lists it', () async {
      const reader = 'reader';
      final client = _NoteListGapClient(server, {});
      final adapter = NoteAdapter(
        pull: NotePullSync(
          client: client,
          db: db,
          locks: locks,
          readerAccountId: () => reader,
        ),
        push: NotePushSync(
          client: client,
          db: db,
          noteLocks: locks,
          remapper: IdRemapper(db),
        ),
      );
      Future<List<String>> shown() async => [
        for (final note in await db.notesDao.watchNotes(userId: reader).first)
          note.id,
      ];
      Future<void> run() => NoteDeletionReconcile(
        client: client,
        db: db,
        locks: locks,
        clock: clock,
        goneOnce: {},
        readerAccountId: () => reader,
        adapter: adapter,
      ).run(ReconcileReason.manualRefresh);

      server.seedNote(
        id: 'old',
        title: 'Tide tables',
        data: {
          'content': {'md': 'High water at six.'},
        },
        createdAt: 1,
        updatedAt: 1,
        extra: const {'user_id': 'friend'},
      );
      // Newer ones, for two pages of the list.
      for (var i = 0; i < 130; i++) {
        server.seedNote(
          id: 'mine-$i',
          title: 'Mine $i',
          data: const <String, dynamic>{},
          createdAt: 1000 + i,
          updatedAt: 1718000000000000000 + i * 1000000000000,
          extra: const {'user_id': reader},
        );
      }
      if (before == 'reading was recorded') {
        client.hiddenIds.add('old');
        await runPullFor(adapter, db: db);
        await db.notesDao.mergeServerNote(
          serverRaw: {
            ...serverNote('old', 1),
            'title': 'Tide tables',
            'user_id': 'friend',
          },
        );
      } else {
        await runPullFor(adapter, db: db);
        check(await shown()).contains('old');
        // No longer shared: the pass hears a 403 for it.
        client.hiddenIds.add('old');
        client.forbiddenNoteReadIds.add('old');
        await run();
      }
      client.hiddenIds.clear();
      client.forbiddenNoteReadIds.clear();
      await runPullFor(adapter, db: db);
      check(await shown()).not((it) => it.contains('old'));
      if (changed) {
        server.seedNote(
          id: 'old',
          title: 'Tide tables of March',
          data: const <String, dynamic>{},
          createdAt: 1,
          updatedAt: 2,
          extra: const {'user_id': 'friend'},
        );
      }
      client.noteFetchStarts.clear();

      await run();
      check(await shown()).contains('old');
      check((await db.notesDao.getNote('old'))!.title)
          .equals(changed ? 'Tide tables of March' : 'Tide tables');
      // Read only where the list has a newer one.
      check(client.noteFetchStarts).deepEquals([if (changed) 'old']);
    });
  }

  test('a confirmed-gone note is purged after probe', () async {
    final client = FakeSyncApiClient(server);
    for (final id in ['s1', 's2', 's3']) {
      await seedSyncedNote(id);
    }
    await seedLocalOnly('ghost');
    client.nullNoteIds.add('ghost'); // probe → null → gone

    final result = await reconcileWith(client)
        .run(ReconcileReason.manualRefresh);
    check(result.candidates).equals(1);
    check(result.purged).equals(1);
    check(await db.notesDao.getNote('ghost')).isNull();
    check(await db.notesDao.getNote('s1')).isNotNull();
  });

  test(
    'confirmed-gone candidates reuse the initial note list liveness check',
    () async {
      final client = FakeSyncApiClient(server);
      await seedLocalOnly('ghost-1');
      await seedLocalOnly('ghost-2');
      await seedLocalOnly('ghost-3');
      client.nullNoteIds.addAll(['ghost-1', 'ghost-2', 'ghost-3']);

      final result = await reconcileWith(client)
          .run(ReconcileReason.manualRefresh);

      check(result.purged).equals(3);
      check(client.noteListRequests).equals(1);
    },
  );

  test('a transient probe error SKIPS (does not purge)', () async {
    final client = FakeSyncApiClient(server);
    for (final id in ['s1', 's2', 's3']) {
      await seedSyncedNote(id);
    }
    await seedLocalOnly('flaky');
    client.failNoteIds.add('flaky'); // probe throws → skip

    final result = await reconcileWith(client)
        .run(ReconcileReason.manualRefresh);
    check(result.purged).equals(0);
    check(result.skipped).equals(1);
    check(await db.notesDao.getNote('flaky')).isNotNull();
  });

  group('a bulk delete above the safety valve', () {
    // 8 cached notes, all missing from the list: above both the absolute
    // floor (5) and half the cache.
    final ids = List.generate(8, (i) => 'n$i');

    test('is purged once every sampled probe answers 404', () async {
      final client = FakeSyncApiClient(server);
      for (final id in ids) {
        await seedLocalOnly(id);
      }
      client.nullNoteIds.addAll(ids);

      final result = await reconcileWith(client)
          .run(ReconcileReason.manualRefresh);

      check(result.aborted).isFalse();
      check(result.candidates).equals(8);
      check(result.purged).equals(8);
      for (final id in ids) {
        check(await db.notesDao.getNote(id)).isNull();
      }
      check(await db.syncMetaDao.getNotesLastFullReconcileAt())
          .equals(clock.now);
    });

    test('is not purged when a sampled note is still on the server', () async {
      // Half are gone and half are still on the server, so any sample of
      // five out of eight meets at least one that still exists.
      final present = ids.sublist(0, 4).toSet();
      final client = _NoteListGapClient(server, present);
      for (final id in ids) {
        if (present.contains(id)) {
          await seedSyncedNote(id);
        } else {
          await seedLocalOnly(id);
          client.nullNoteIds.add(id);
        }
      }

      final result = await reconcileWith(client)
          .run(ReconcileReason.manualRefresh);

      check(result.aborted).isTrue();
      check(result.candidates).equals(8);
      check(result.purged).equals(0);
      for (final id in ids) {
        check(await db.notesDao.getNote(id)).isNotNull();
      }
      check(await db.syncMetaDao.getNotesLastFullReconcileAt()).equals(0);
    });

    test('is not purged when a sampled probe answers 401', () async {
      final client = _RefusingNoteProbeClient(server, 401);
      for (final id in ids) {
        await seedLocalOnly(id);
      }

      final result = await reconcileWith(
        client,
        reader: () => 'reader-1',
      ).run(ReconcileReason.manualRefresh);

      check(result.aborted).isTrue();
      check(result.purged).equals(0);
      check(client.noteFetchStarts).length.equals(1);
      for (final id in ids) {
        check(await db.notesDao.getNote(id)).isNotNull();
      }
      check(await db.syncMetaDao.getNotesLastFullReconcileAt()).equals(0);
    });

    test('is purged when some sampled notes answer 403: the user lost '
        'access to those, which says nothing about the rest', () async {
      // n0 and n3 are among the notes sampled first.
      final refused = {'n0', 'n3'};
      final client = FakeSyncApiClient(server);
      for (final id in ids) {
        await seedLocalOnly(id);
        if (refused.contains(id)) {
          client.forbiddenNoteReadIds.add(id);
        } else {
          client.nullNoteIds.add(id);
        }
      }

      final result = await reconcileWith(
        client,
        reader: () => 'reader-1',
      ).run(ReconcileReason.manualRefresh);

      check(result.aborted).isFalse();
      check(result.purged).equals(6);
      check(result.skipped).equals(2);
      for (final id in ids) {
        final row = await db.notesDao.getNote(id);
        refused.contains(id) ? check(row).isNotNull() : check(row).isNull();
      }
      check(await db.syncMetaDao.getNotesLastFullReconcileAt())
          .equals(clock.now);
    });

    test(
      'runs to the end without purging when every note answers 403',
      () async {
        final client = FakeSyncApiClient(server);
        for (final id in ids) {
          await seedLocalOnly(id);
        }
        client.forbiddenNoteReadIds.addAll(ids);

        final result = await reconcileWith(
          client,
          reader: () => 'reader-1',
        ).run(ReconcileReason.manualRefresh);

        check(result.aborted).isFalse();
        check(result.purged).equals(0);
        for (final id in ids) {
          check(await db.notesDao.getNote(id)).isNotNull();
        }
        check(await db.syncMetaDao.getNotesLastFullReconcileAt())
            .equals(clock.now);
      },
    );

    test('is not purged when, past the 403s, a note is still on the '
        'server', () async {
      // Four gone can never make five confirmations, so the sample meets a
      // note that still exists whatever the order.
      final present = {'n1', 'n2', 'n3'};
      final client = _NoteListGapClient(server, present);
      for (final id in ids) {
        if (present.contains(id)) {
          await seedSyncedNote(id);
        } else {
          await seedLocalOnly(id);
          client.nullNoteIds.add(id);
        }
      }
      client.forbiddenNoteReadIds.add('n0');

      final result = await reconcileWith(client)
          .run(ReconcileReason.manualRefresh);

      check(result.aborted).isTrue();
      check(result.purged).equals(0);
      check(await db.syncMetaDao.getNotesLastFullReconcileAt()).equals(0);
    });

    test('is not purged when a sampled probe fails', () async {
      final client = FakeSyncApiClient(server);
      for (final id in ids) {
        await seedLocalOnly(id);
      }
      client.failNoteIds.addAll(ids);

      final result = await reconcileWith(client)
          .run(ReconcileReason.manualRefresh);

      check(result.aborted).isTrue();
      check(result.purged).equals(0);
      check(await db.notesDao.getNote('n0')).isNotNull();
      check(await db.syncMetaDao.getNotesLastFullReconcileAt()).equals(0);
    });
  });

  test('a SMALL library is NOT blocked: a single deleted note is purged '
      '(regression — fraction valve must not trip below the floor)', () async {
    final client = FakeSyncApiClient(server);
    await seedLocalOnly('only');
    client.nullNoteIds.add('only'); // probe -> gone

    final result = await reconcileWith(client)
        .run(ReconcileReason.manualRefresh);
    check(result.aborted).isFalse();
    check(result.purged).equals(1);
    check(await db.notesDao.getNote('only')).isNull();
  });

  test(
    'a dead session aborts without purging or advancing the throttle',
    () async {
      final client = _NoteSessionDyingClient(server);
      for (final id in ['s1', 's2', 's3']) {
        await seedSyncedNote(id);
      }
      await seedLocalOnly('ghost');
      client.nullNoteIds.add('ghost');

      final result = await reconcileWith(client)
          .run(ReconcileReason.manualRefresh);
      check(result.aborted).isTrue();
      check(result.purged).equals(0);
      check(await db.notesDao.getNote('ghost')).isNotNull();
      check(await db.syncMetaDao.getNotesLastFullReconcileAt()).equals(0);
    },
  );

  test(
    'a session that dies mid-loop does not purge later null probes',
    () async {
      final client = _NoteSessionDiesAfterFirstPurgeClient(server);
      await seedLocalOnly('ghost-1');
      await seedLocalOnly('ghost-2');
      client.nullNoteIds.addAll(['ghost-1', 'ghost-2']);

      final result = await reconcileWith(client)
          .run(ReconcileReason.manualRefresh);

      check(result.aborted).isTrue();
      check(result.purged).equals(1);
      check(result.skipped).equals(1);
      final remaining = [
        await db.notesDao.getNote('ghost-1'),
        await db.notesDao.getNote('ghost-2'),
      ].whereType<NoteRow>().toList();
      check(remaining.length).equals(1);
      check(await db.syncMetaDao.getNotesLastFullReconcileAt()).equals(0);
    },
  );

  test('a terminal 401 probe aborts without advancing the throttle', () async {
    final client = _TerminalNoteProbeClient(server);
    await seedLocalOnly('forbidden');

    final result = await reconcileWith(client)
        .run(ReconcileReason.manualRefresh);

    check(result.aborted).isTrue();
    check(result.purged).equals(0);
    check(result.skipped).equals(1);
    check(await db.notesDao.getNote('forbidden')).isNotNull();
    check(await db.syncMetaDao.getNotesLastFullReconcileAt()).equals(0);
  });

  test(
    'notes feature disabled is a throttled no-op, not a mass-delete signal',
    () async {
      final client = FakeSyncApiClient(server)..notesFeatureEnabled = false;
      await seedLocalOnly('ghost');
      final result = await reconcileWith(client)
          .run(ReconcileReason.manualRefresh);
      check(result.ran).isTrue();
      check(await db.notesDao.getNote('ghost')).isNotNull();
      check(await db.syncMetaDao.getNotesLastFullReconcileAt())
          .equals(clock.now);
    },
  );

  test(
    'feature-disabled note list does not throttle when session is dead',
    () async {
      final client = _FeatureDisabledExpiredSessionClient(server);
      await seedLocalOnly('ghost');

      final result = await reconcileWith(client)
          .run(ReconcileReason.manualRefresh);

      check(result.ran).isFalse();
      check(await db.notesDao.getNote('ghost')).isNotNull();
      check(await db.syncMetaDao.getNotesLastFullReconcileAt()).equals(0);
    },
  );

  group('a shared note the server no longer lets the account read', () {
    const ns = 1718000000000000000;
    const creator = 'owner-1';
    const sharedId = 'shared-1';

    // The creator's note, cached with read evidence for each of [readers]; the
    // server list no longer carries it, so it is a reconcile candidate.
    Future<void> seedShared(List<String> readers) async {
      for (final reader in readers) {
        await db.notesDao.mergeServerNote(
          serverRaw: {...serverNote(sharedId, ns), 'user_id': creator},
          readerId: reader,
        );
      }
    }

    Future<List<String>> listedFor(String account) async => [
      for (final n in await db.notesDao.watchNotes(userId: account).first) n.id,
    ];

    Future<List<String>> searchedBy(String account) async => [
      for (final n in await db.notesDao.searchNotesByQuery(
        sharedId,
        userId: account,
      ))
        n.id,
    ];

    // Queues a local edit, parks it as the drainer does after a refusal, then
    // queues a second one behind it.
    Future<void> draftBehindRefusedEdit() async {
      Future<void> edit(String md, int at) => locks.runExclusive(
        sharedId,
        () => db.notesDao.updateNoteWithOutbox(
          sharedId,
          data: Value(
            jsonEncode({
              'content': {'md': md},
            }),
          ),
          localUpdatedAtNs: at,
          enqueue: true,
        ),
      );
      await edit('first draft', ns + 1);
      for (final op in await db.outboxDao.pendingForChat(sharedId)) {
        await db.outboxDao.markParked(op.seq, error: 'read-only');
      }
      await edit('my draft', ns + 2);
    }

    test('a 403 retires only the signed-in reader, keeping the note, its '
        'draft and queue, and carries on with the other candidates', () async {
      await seedShared(['reader-1', 'reader-2']);
      await seedLocalOnly('gone-1');
      await draftBehindRefusedEdit();
      final client = FakeSyncApiClient(server)
        ..forbiddenNoteReadIds.add(sharedId)
        ..nullNoteIds.add('gone-1');
      for (final account in ['reader-1', 'reader-2', creator]) {
        check(await listedFor(account)).contains(sharedId);
      }

      final result = await reconcileWith(
        client,
        reader: () => 'reader-1',
      ).run(ReconcileReason.manualRefresh);

      check(await listedFor('reader-1')).isEmpty();
      check(await searchedBy('reader-1')).isEmpty();
      check(result.aborted).isFalse();
      check(result.candidates).equals(2);
      check(result.purged).equals(1);
      check(result.skipped).equals(1);
      check(await db.syncMetaDao.getNotesLastFullReconcileAt())
          .equals(clock.now);
      check(await listedFor('reader-2')).deepEquals([sharedId]);
      check(await searchedBy('reader-2')).deepEquals([sharedId]);
      check(await listedFor(creator)).deepEquals([sharedId]);
      final row = (await db.notesDao.getNote(sharedId))!;
      check(row.dirtyData).isTrue();
      check(decodeNoteData(row.data)['content'])
          .isA<Map>()
          .deepEquals({'md': 'my draft'});
      check(await db.outboxDao.pendingForChat(sharedId)).length.equals(1);
      check(await db.outboxDao.watchParkedForChat(sharedId).first).length
          .equals(1);
      check(await db.notesDao.getNote('gone-1')).isNull();
    });

    test('a 401 is an expired session: nothing is retired', () async {
      await seedShared(['reader-1']);
      final client = _TerminalNoteProbeClient(server);

      final result = await reconcileWith(
        client,
        reader: () => 'reader-1',
      ).run(ReconcileReason.manualRefresh);

      check(result.aborted).isTrue();
      check(await listedFor('reader-1')).deepEquals([sharedId]);
      check(await db.syncMetaDao.getNotesLastFullReconcileAt()).equals(0);
    });

    test('a reconcile built for no account retires nothing', () async {
      await seedShared(['reader-1']);
      final client = FakeSyncApiClient(server)
        ..forbiddenNoteReadIds.add(sharedId);

      final result = await reconcileWith(client)
          .run(ReconcileReason.manualRefresh);

      check(result.aborted).isFalse();
      check(await listedFor('reader-1')).deepEquals([sharedId]);
    });

    test(
      'a refusal answered after the account changed retires no one',
      () async {
        await seedShared(['reader-1', 'reader-2']);
        final client = _HeldRefusalClient(server);
        String? reader = 'reader-1';

        final run = reconcileWith(
          client,
          reader: () => reader,
        ).run(ReconcileReason.manualRefresh);
        await client.probeStarted.future;
        reader = 'reader-2';
        client.release.complete();
        await run;

        check(await listedFor('reader-1')).deepEquals([sharedId]);
        check(await listedFor('reader-2')).deepEquals([sharedId]);
      },
    );

    test('an account that changed while the note lock was awaited retires '
        'no one', () async {
      await seedShared(['reader-1', 'reader-2']);
      final client = FakeSyncApiClient(server)
        ..forbiddenNoteReadIds.add(sharedId);
      String? reader = 'reader-1';
      final held = Completer<void>();
      final holder = locks.runExclusive(sharedId, () => held.future);

      final run = reconcileWith(
        client,
        reader: () => reader,
      ).run(ReconcileReason.manualRefresh);
      while (client.noteListRequests == 0) {
        await Future<void>.delayed(Duration.zero);
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
      check(client.noteFetchStarts).isEmpty();
      reader = null;
      held.complete();
      await holder;
      await run;

      check(await listedFor('reader-1')).deepEquals([sharedId]);
      check(await listedFor('reader-2')).deepEquals([sharedId]);
    });
  });

  test('background reason honors the 24h throttle', () async {
    final client = FakeSyncApiClient(server);
    await db.syncMetaDao.setNotesLastFullReconcileAt(clock.now - 100);
    final result = await reconcileWith(client).run(ReconcileReason.background);
    check(result.ran).isFalse();
  });

  test(
    'an account change while a note is asked about leaves it, and its unsent '
    'words, to the next run',
    () async {
      await seedLocalOnly('ghost');
      await db.notesDao.updateNoteWithOutbox(
        'ghost',
        data: Value(
          jsonEncode({
            'content': {'md': 'my words'},
          }),
        ),
        localUpdatedAtNs: 2,
        enqueue: false,
      );
      String? reader = 'user-1';
      final client = _LeavingClient(server, () => reader = null);
      final result = await reconcileWith(
        client,
        reader: () => reader,
      ).run(ReconcileReason.manualRefresh);

      check(result.aborted).isTrue();
      check(result.purged).equals(0);
      check((await db.select(db.notes).get()).single.id).equals('ghost');
      check(await db.select(db.outboxOps).get()).isEmpty();
      check(await db.syncMetaDao.getNotesLastFullReconcileAt()).equals(0);
    },
  );

  // The account could write in another's shared note once. Its words are in a
  // copy, which is its own, whatever became of the note.
  for (final (how, note) in [
    ('deleted there', null),
    (
      'changed there',
      {
        ..._sharedNote,
        'data': {
          'content': {'md': 'their words'},
        },
        'write_access': false,
        'updated_at': 3,
      },
    ),
  ]) {
    test('the copy of a shared note $how is the own note of the account that '
        'wrote in it', () async {
      await db.notesDao.mergeServerNote(
        serverRaw: _sharedNote,
        readerId: 'reader',
      );
      await db.notesDao.updateNoteWithOutbox(
        'shared',
        data: Value(
          jsonEncode({
            'content': {'md': 'my words'},
          }),
        ),
        localUpdatedAtNs: 2,
        enqueue: true,
      );
      // The right to write and to read is taken away before.
      await db.notesDao.storeNoteAccessProjection('shared', writeAccess: false);
      await db.notesDao.retireNoteReadEvidence('shared', accountId: 'reader');
      if (note == null) {
        final client = FakeSyncApiClient(server)..nullNoteIds.add('shared');
        await reconcileWith(
          client,
          reader: () => 'reader',
        ).run(ReconcileReason.manualRefresh);
      } else {
        await db.notesDao.mergeServerNote(serverRaw: note, readerId: 'reader');
      }

      final copy = (await db.select(db.notes).get()).singleWhere(
        (row) => row.isConflictCopy,
      );
      check(copy.data).contains('my words');
      check(jsonDecode(copy.rawExtra))
          .isA<Map>()
          .deepEquals({'user_id': 'reader'});
      check(noteRowWriteAccess(copy, accountId: 'reader'))
          .equals(NoteWriteAccess.allowed);
      final listed = await db.notesDao.watchNotes(userId: 'reader').first;
      check(listed.map((entry) => entry.id)).contains(copy.id);
      final others = await db.notesDao.watchNotes(userId: 'owner').first;
      check(others.map((entry) => entry.id)).not((it) => it.contains(copy.id));
    });
  }
}

const _sharedNote = <String, dynamic>{
  'id': 'shared',
  'user_id': 'owner',
  'user': {'id': 'owner', 'name': 'Ada'},
  'title': 'Tides',
  'data': {
    'content': {'md': 'the start'},
  },
  'access_grants': [
    {'principal_type': 'user', 'principal_id': 'reader', 'permission': 'read'},
  ],
  'write_access': true,
  'created_at': 1,
  'updated_at': 1,
};
