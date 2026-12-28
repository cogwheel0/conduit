/// An edit of a shared note, refused as the right to edit had gone, goes out
/// once the right is back.
library;

import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/note_adapter.dart';
import 'package:conduit_core/sync/note_sync.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

const _t1 = 1718000000000000000;
const _me = 'user-1';
const _id = 'shared-1';

final class _NoChats implements RequestCompletionRunner {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late AppDatabase db;
  late NoteLocks locks;
  late IdRemapper remapper;

  setUp(() {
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

  void share({required bool write}) => server.seedNote(
    id: _id,
    title: 'Rope list',
    data: {
      'content': {'md': 'Two ropes.'},
    },
    createdAt: _t1,
    updatedAt: _t1,
    extra: {'user_id': 'owner-1', 'write_access': write},
  );

  NoteAdapter adapter() => NoteAdapter(
    pull: NotePullSync(
      client: client,
      db: db,
      locks: locks,
      remapper: remapper,
      readerAccountId: () => _me,
    ),
    push: NotePushSync(
      client: client,
      db: db,
      noteLocks: locks,
      remapper: remapper,
      currentAccountId: () => _me,
    ),
  );

  /// One cycle of an app just started: the pull, what it asks again, the outbox.
  Future<void> cycle() async {
    final notes = adapter();
    await runPullFor(notes, db: db);
    await notes.readRefusedAgain();
    await OutboxDrainer(
      db: db,
      clock: const SystemSyncClock(),
      backoff: Backoff(jitter: () => 0),
      isOnline: () => true,
      completion: _NoChats(),
      adapters: [notes],
    ).drain();
  }

  Future<void> write(String md) => locks.runExclusive(
    _id,
    () => db.notesDao.updateNoteWithOutbox(
      _id,
      data: Value(
        jsonEncode({
          'content': {'md': md},
        }),
      ),
      localUpdatedAtNs: _t1 + 1,
      enqueue: true,
    ),
  );

  String there() =>
      ((server.getNoteById(_id)!['data'] as Map)['content'] as Map)['md']
          as String;

  /// Words refused, past the time in which a pull reads the note anyway.
  Future<void> refused() async {
    share(write: true);
    await cycle();
    await db.syncMetaDao.setNotesPullWatermark(_t1 * 2);
    share(write: false);
    await write('Two ropes. A lamp.');
    await cycle();
    check(client.updateNoteCalls).equals(0);
    check((await db.notesDao.getNote(_id))!.dirtyData).isTrue();
  }

  test('the words go out, once', () async {
    await refused();
    await cycle();
    check(client.updateNoteCalls).equals(0);

    share(write: true);
    await cycle();
    await cycle();

    check(there()).equals('Two ropes. A lamp.');
    check(client.updateNoteCalls).equals(1);
    check((await db.notesDao.getNote(_id))!.dirtyData).isFalse();
    check(await db.select(db.outboxOps).get()).isEmpty();
  });

  test(
    'they do too when the right was back before they were refused',
    () async {
      share(write: true);
      await cycle();
      share(write: false);
      await write('Two ropes. A lamp.');
      share(write: true);
      await cycle();
      await cycle();

      check(there()).equals('Two ropes. A lamp.');
      check(client.updateNoteCalls).equals(1);
      check(await db.select(db.outboxOps).get()).isEmpty();
    },
  );

  test('so do later ones, also where the right was known to be back', () async {
    await refused();
    share(write: true);
    await db.notesDao.storeNoteAccessProjection(_id, writeAccess: true);
    await write('Two ropes. A lamp. Nails.');
    await cycle();

    check(there()).equals('Two ropes. A lamp. Nails.');
    check(client.updateNoteCalls).equals(1);
    check(await db.select(db.outboxOps).get()).isEmpty();
  });

  test('words that were given up do not', () async {
    await refused();
    await locks.runExclusive(_id, () => db.notesDao.dropRefusedDelete(_id));
    share(write: true);
    await cycle();

    check(there()).equals('Two ropes.');
    check(client.updateNoteCalls).equals(0);
    final row = await db.notesDao.getNote(_id);
    check(decodeNoteData(row!.data)['content'])
        .isA<Map>()
        .deepEquals({'md': 'Two ropes.'});
  });

  test('an edit the server refuses for another reason stays refused', () async {
    await refused();
    final op = (await db.select(db.outboxOps).get()).single;
    await db.outboxDao.requeueParked(op.seq, nowEpochSeconds: 0);
    await db.outboxDao.markParked(op.seq, error: 'updateNote refused (403)');
    share(write: true);
    await adapter().readRefusedAgain();
    check((await db.select(db.outboxOps).get()).single.seq).equals(op.seq);
  });
}
