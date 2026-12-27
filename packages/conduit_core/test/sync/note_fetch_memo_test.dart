/// Notes as new as the newest one: the pull's overlap lists them in every
/// cycle, and [PullFetchMemo] keeps them from being read each time.
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/note_adapter.dart';
import 'package:conduit_core/sync/note_sync.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

const int _t = 1718000000000000000; // ns

void main() {
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late AppDatabase db;
  late NoteLocks locks;
  late IdRemapper remapper;
  late PullFetchMemo memo;
  late int elapsedMs;

  setUp(() {
    elapsedMs = 0;
    memo = PullFetchMemo(elapsedMs: () => elapsedMs);
    server = FakeOpenWebUiServer();
    client = FakeSyncApiClient(server);
    db = AppDatabase(NativeDatabase.memory());
    locks = NoteLocks();
    remapper = IdRemapper(db);
  });
  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  /// The notes one cycle read, a minute after the last.
  Future<List<String>> cycle({int afterMs = 60000}) async {
    elapsedMs += afterMs;
    client.noteFetchStarts.clear();
    final result = await runPullFor(
      NoteAdapter(
        pull: NotePullSync(
          client: client,
          db: db,
          locks: locks,
          remapper: remapper,
          readerAccountId: () => FakeOpenWebUiServer.userId,
        ),
        push: NotePushSync(
          client: client,
          db: db,
          noteLocks: locks,
          remapper: remapper,
          currentAccountId: () => FakeOpenWebUiServer.userId,
        ),
      ),
      db: db,
      memo: memo,
    );
    check(result.success).isTrue();
    return client.noteFetchStarts.toList()..sort();
  }

  void seed(String id, {int updatedAt = _t, String text = 'first'}) =>
      server.seedNote(
        id: id,
        title: id,
        data: {
          'content': {'json': null, 'html': '', 'md': text},
        },
        createdAt: _t,
        updatedAt: updatedAt,
      );

  for (final count in [12, 200]) {
    test('$count notes of one moment are read twice, then left', () async {
      for (var i = 0; i < count; i++) {
        seed('n$i');
      }
      check(await cycle()).length.equals(count);
      check(await cycle()).length.equals(count);
      check(await cycle()).isEmpty();
      check(await cycle()).isEmpty();
    });
  }

  test('a batch of one moment is confirmed however large', () {
    const count = 20000;
    for (var cycle = 0; cycle < 2; cycle++) {
      for (var i = 0; i < count; i++) {
        memo.recordFetched('n$i', _t);
      }
      elapsedMs += 60000;
    }
    check([
      for (var i = 0; i < count; i++)
        if (!memo.isConfirmed('n$i', _t)) i,
    ]).isEmpty();
  });

  test('of a batch with no room for all, those that fit are left', () async {
    memo = PullFetchMemo(elapsedMs: () => elapsedMs, maxEntries: 5);
    for (var i = 0; i < 8; i++) {
      seed('n$i');
    }
    check(await cycle()).length.equals(8);
    check(await cycle()).length.equals(8);
    check(await cycle()).length.equals(3);
    check(await cycle()).length.equals(3);
  });

  test('what no pull lists any more takes no room', () async {
    memo = PullFetchMemo(elapsedMs: () => elapsedMs, maxEntries: 5);
    for (var i = 0; i < 5; i++) {
      seed('old$i');
    }
    await cycle();
    await cycle();
    // A minute later: the old ones are past the overlap.
    const later = _t + 60 * 1000000000;
    for (var i = 0; i < 5; i++) {
      seed('new$i', updatedAt: later);
    }
    check(await cycle()).length.isGreaterOrEqual(5);
    check(await cycle()).length.equals(5);
    check(await cycle()).length.equals(5);
    check(await cycle()).isEmpty();
  });

  test('two cycles close together do not confirm a note', () async {
    seed('n');
    await cycle();
    check(await cycle(afterMs: 10)).deepEquals(['n']);
    check(await cycle()).deepEquals(['n']);
    check(await cycle()).isEmpty();
  });

  test('a note written again in the same second is read', () async {
    seed('n');
    seed('other');
    await cycle();
    await cycle();
    check(await cycle()).isEmpty();

    seed('n', updatedAt: _t + 1000, text: 'second');
    check(await cycle()).deepEquals(['n']);
    final note = (await db.notesDao.getNote('n'))!;
    check(note.serverUpdatedAt).equals(_t + 1000);
    check(note.data).contains('second');
  });

  final changes = <String, NotesCompanion>{
    'a title still to send': const NotesCompanion(dirtyTitle: Value(true)),
    'a text still to send': const NotesCompanion(dirtyData: Value(true)),
    'a pin still to send': const NotesCompanion(dirtyPinned: Value(true)),
    'a deletion still to send': const NotesCompanion(deleted: Value(true)),
    'another date': const NotesCompanion(serverUpdatedAt: Value(_t - 1)),
  };
  for (final MapEntry(:key, :value) in changes.entries) {
    test('a note held with $key is read', () async {
      seed('n');
      await cycle();
      await cycle();
      check(await cycle()).isEmpty();

      await (db.update(db.notes)..where((n) => n.id.equals('n'))).write(value);
      check(await cycle()).deepEquals(['n']);
    });
  }

  test('a note no longer held here is read', () async {
    seed('n');
    await cycle();
    await cycle();
    await (db.delete(db.notes)..where((n) => n.id.equals('n'))).go();
    check(await cycle()).deepEquals(['n']);
    check(await db.notesDao.getNote('n')).isNotNull();
  });
}
