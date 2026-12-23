import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/note_adapter.dart';
import 'package:conduit_core/sync/note_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

const _t1 = 1718000000000000000;

class _EndedSession extends FakeSyncApiClient {
  _EndedSession(super.server);

  @override
  Future<bool> deleteNote(String id) async =>
      throw const SyncTerminalException(statusCode: 401, message: 'ended');
}

/// A note whose delete the server refuses.
void main() {
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late AppDatabase db;
  late NoteLocks locks;
  late IdRemapper remapper;
  late List<String> told;

  setUp(() {
    server = FakeOpenWebUiServer();
    client = FakeSyncApiClient(server);
    db = AppDatabase(NativeDatabase.memory());
    locks = NoteLocks();
    remapper = IdRemapper(db);
    told = [];
  });
  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  NoteAdapter adapterFor(FakeSyncApiClient client) => NoteAdapter(
    pull: NotePullSync(
      client: client,
      db: db,
      locks: locks,
      remapper: remapper,
    ),
    push: NotePushSync(
      client: client,
      db: db,
      noteLocks: locks,
      remapper: remapper,
      onDeleteRefused: told.add,
    ),
  );

  /// The server's note, listed here, edited, then deleted before the edit
  /// was sent.
  Future<OutboxOp> deletedHere(FakeSyncApiClient client) async {
    server.seedNote(
      id: 'n1',
      title: 'Buoy list',
      data: {
        'content': {'md': 'Three buoys'},
      },
      createdAt: _t1,
      updatedAt: _t1,
    );
    await adapterFor(client).mergeServer(server.getNoteById('n1')!);
    await db.notesDao.updateNoteWithOutbox(
      'n1',
      title: const Value('Buoys, mine'),
      localUpdatedAtNs: _t1 + 1,
      enqueue: true,
    );
    await db.notesDao.tombstoneWithOutbox('n1');
    return (await db.select(db.outboxOps).get()).single;
  }

  Future<void> park(OutboxOp op, int status) => db.outboxDao.markParked(
    op.seq,
    error: SyncTerminalException(
      statusCode: status,
      message: 'deleteNote n1 forbidden',
    ).toString(),
  );

  test('comes back as the server has it, and is told', () async {
    final op = await deletedHere(client);
    client.terminalNoteWriteIds.add('n1');

    await adapterFor(client).pushOp(op);

    final note = (await db.notesDao.getNote('n1'))!;
    expect(note.deleted, isFalse);
    expect(note.title, 'Buoy list');
    expect((note.dirtyTitle, note.dirtyData), (false, false));
    expect((jsonDecode(note.data) as Map)['content'], {'md': 'Three buoys'});
    expect(await db.select(db.outboxOps).get(), isEmpty);
    expect(told, ['Buoy list']);

    // It can change here again as any other note does.
    server.seedNote(
      id: 'n1',
      title: 'Buoys of June',
      createdAt: _t1,
      updatedAt: _t1 + 2,
    );
    await adapterFor(client).mergeServer(server.getNoteById('n1')!);
    expect((await db.notesDao.getNote('n1'))!.title, 'Buoys of June');
  });

  test('stays deleted here when the account may not even read it, or a 403 is '
      'not the server\'s', () async {
    final op = await deletedHere(client);
    client.terminalNoteWriteIds.add('n1');
    client.forbiddenNoteReadIds.add('n1');

    await expectLater(
      adapterFor(client).pushOp(op),
      throwsA(
        isA<SyncTerminalException>().having((e) => e.statusCode, 'status', 403),
      ),
    );
    expect((await db.notesDao.getNote('n1'))!.deleted, isTrue);
    expect(told, isEmpty);
  });

  test('an ended session is no refusal', () async {
    final ended = _EndedSession(server);
    final op = await deletedHere(ended);

    await expectLater(
      adapterFor(ended).pushOp(op),
      throwsA(
        isA<SyncTerminalException>().having((e) => e.statusCode, 'status', 401),
      ),
    );
    expect((await db.notesDao.getNote('n1'))!.deleted, isTrue);
    expect(ended.noteFetchStarts, isEmpty);
    expect(told, isEmpty);
  });

  test('is purged when it is gone after all', () async {
    final op = await deletedHere(client);
    client.terminalNoteWriteIds.add('n1');
    client.nullNoteIds.add('n1');

    await adapterFor(client).pushOp(op);

    expect(await db.notesDao.getNote('n1'), isNull);
    expect(told, isEmpty);
  });

  group('one an earlier version left refused', () {
    test('comes back, and is not deleted again though it could be '
        'now', () async {
      await park(await deletedHere(client), 403);

      expect(
        await adapterFor(client).rearmRecoverable(nowEpochSeconds: 0),
        isFalse,
      );

      expect((await db.notesDao.getNote('n1'))!.deleted, isFalse);
      expect(client.deleteNoteCalls, 0);
      expect(server.getNoteById('n1'), isNotNull);
      expect(await db.select(db.outboxOps).get(), isEmpty);
      expect(told, ['Buoy list']);
    });

    test('is asked about again when it could not be read', () async {
      await park(await deletedHere(client), 403);
      client.failNoteIds.add('n1');

      expect(
        await adapterFor(client).rearmRecoverable(nowEpochSeconds: 0),
        isTrue,
      );

      expect((await db.notesDao.getNote('n1'))!.deleted, isTrue);
      final op = (await db.select(db.outboxOps).get()).single;
      expect(op.kind, OutboxKind.noteDelete.name);
    });
  });
}
