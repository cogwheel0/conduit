import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/note_adapter.dart';
import 'package:conduit_core/sync/note_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/interrupted_send.dart';
import '../support/on_fake_time.dart';

const _t1 = 1718000000000000000;
const _hour = 3600 * 1000 * 1000 * 1000;
const _me = FakeOpenWebUiServer.userId;

class _EndedSession extends FakeSyncApiClient {
  _EndedSession(super.server);

  @override
  Future<bool> deleteNote(String id) async =>
      throw const SyncTerminalException(statusCode: 401, message: 'ended');
}

/// Answers for a note only once its entry in [held] is done; [reached] is
/// when one was.
class _HoldsReads extends FakeSyncApiClient {
  _HoldsReads(super.server);

  /// Names a note's owner only as its `user`.
  var ownerAsUser = false;

  final held = <String, Completer<void>>{};
  final reached = Completer<void>();

  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) async {
    final raw = await super.getNoteRaw(id);
    if (ownerAsUser) raw?['user'] = {'id': raw.remove('user_id')};
    if (held[id] case final gate?) {
      if (!reached.isCompleted) reached.complete();
      await gate.future;
    }
    return raw;
  }
}

/// The person moves on while the server is asked to delete.
class _MovesOn extends FakeSyncApiClient {
  _MovesOn(super.server, this._signIn, {required this.leavesServer});

  final void Function() _signIn;
  final bool leavesServer;
  var _left = false;

  @override
  SyncApiClient? ownedBy(AppDatabase db) => _left ? null : super.ownedBy(db);

  @override
  Future<bool> deleteNote(String id) {
    _signIn();
    _left = leavesServer;
    return super.deleteNote(id);
  }
}

/// A note whose delete the server refuses.
void main() {
  late FakeOpenWebUiServer server;
  late _HoldsReads client;
  late AppDatabase db;
  late NoteLocks locks;
  late IdRemapper remapper;

  /// The refusals told, each with the title when it is to be said.
  late List<String?> told;
  late String signedInAs;

  setUp(() {
    server = FakeOpenWebUiServer();
    client = _HoldsReads(server);
    db = AppDatabase(NativeDatabase.memory());
    locks = NoteLocks();
    remapper = IdRemapper(db);
    told = [];
    signedInAs = _me;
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
      readerAccountId: () => signedInAs,
    ),
    push: NotePushSync(
      client: client,
      db: db,
      noteLocks: locks,
      remapper: remapper,
      currentAccountId: () => signedInAs,
      onDeleteRefused: told.add,
    ),
  );

  Future<AdapterPullResult> pull() => runPullFor(adapterFor(client), db: db);

  Future<List<OutboxOp>> ops() => db.select(db.outboxOps).get();

  /// Three notes of the server's pulled, n1 the middle one; n1 edited here,
  /// then deleted before the edit was sent.
  Future<OutboxOp> deletedHere({
    String? askedBy = _me,
    String owner = _me,
  }) async {
    for (final (id, at) in [('n0', -_hour), ('n1', 0), ('n2', _hour)]) {
      server.seedNote(
        id: id,
        title: id == 'n1' ? 'Buoy list' : id,
        data: {
          'content': {'md': 'Three buoys'},
        },
        createdAt: _t1 - _hour,
        updatedAt: _t1 + at,
        extra: {'user_id': owner},
      );
    }
    await pull();
    await db.notesDao.updateNoteWithOutbox(
      'n1',
      title: const Value('Buoys, mine'),
      localUpdatedAtNs: _t1 + 1,
      enqueue: true,
    );
    await db.notesDao.pinNoteWithOutbox('n1', desiredPinned: true);
    await db.notesDao.tombstoneWithOutbox('n1', askedBy: askedBy);
    client.noteFetchStarts.clear();
    return (await ops()).single;
  }

  Future<void> park(OutboxOp op, int status) => db.outboxDao.markParked(
    op.seq,
    error: SyncTerminalException(
      statusCode: status,
      message: 'deleteNote n1 forbidden',
    ).toString(),
  );

  Future<void> expectBackAsOnServer() async {
    final note = (await db.notesDao.getNoteForUser('n1', userId: _me))!;
    expect(note.title, 'Buoy list');
    expect((note.dirtyTitle, note.isPinned), (false, false));
    expect((jsonDecode(note.data) as Map)['content'], {'md': 'Three buoys'});
    // Not the older one, which has not changed.
    expect(client.noteFetchStarts, unorderedEquals(['n1', 'n2']));
  }

  test('is let go here with the edit and the pin, and the next pull brings it '
      'as the server has it', () async {
    final op = await deletedHere();
    client.terminalNoteWriteIds.add('n1');

    await adapterFor(client).pushOp(op);

    expect(await db.notesDao.getNote('n1'), isNull);
    expect(await ops(), isEmpty);
    expect(told, ['Buoys, mine']);

    await pull();
    await expectBackAsOnServer();
  });

  // Older than the last pull's newest, or itself the newest.
  for (final newest in [false, true]) {
    test('a pull already running does not keep the next one from looking back '
        'for ${newest ? 'the newest note' : 'it'}', () async {
      final op = await deletedHere();
      if (newest) await db.syncMetaDao.setNotesPullWatermark(_t1);
      client.terminalNoteWriteIds.add('n1');
      server.seedNote(
        id: 'n3',
        title: 'n3',
        createdAt: _t1,
        updatedAt: _t1 + 2 * _hour,
      );
      // It has gone past the note when that is let go, and still reads n3.
      final held = client.held['n3'] = Completer<void>();
      final running = pull();
      await client.reached.future;
      await pumpEventQueue();
      await adapterFor(client).pushOp(op);
      held.complete();
      expect((await running).watermarkAdvanced, isFalse);
      expect(await db.notesDao.getNote('n1'), isNull);

      client.noteFetchStarts.clear();
      await pull();
      expect((await db.notesDao.getNote('n1'))!.title, 'Buoy list');
    });
  }

  for (final (what, askedBy, signsInAs, leaves) in [
    ('another account of the server asked for it', 'user-b', _me, false),
    ('nobody knows who asked for it', null, _me, false),
    ('another account signs in meanwhile', _me, 'user-b', false),
    ('another server is chosen meanwhile', _me, _me, true),
  ]) {
    test('is let go, and not named, when $what', () async {
      final op = await deletedHere(askedBy: askedBy);
      final moving = _MovesOn(
        server,
        () => signedInAs = signsInAs,
        leavesServer: leaves,
      )..terminalNoteWriteIds.add('n1');

      await adapterFor(moving).pushOp(op);

      expect(await db.notesDao.getNote('n1'), isNull);
      expect(told, [null]);
    });
  }

  test('an ended session is no refusal', () async {
    final op = await deletedHere();

    await expectLater(
      adapterFor(_EndedSession(server)).pushOp(op),
      throwsA(
        isA<SyncTerminalException>().having((e) => e.statusCode, 'status', 401),
      ),
    );
    expect((await db.notesDao.getNote('n1'))!.deleted, isTrue);
    expect(told, isEmpty);
  });

  // A note with the same words, waiting to be created, was taken for it.
  for (final (what, tried, owner, asUser, taken) in [
    ('never sent', false, _me, false, false),
    ('sent before', true, _me, false, true),
    ('sent before, with its owner named as its user', true, _me, true, true),
    ("sent before, when it is somebody else's", true, 'user-b', false, false),
  ]) {
    test('coming back, it is ${taken ? '' : 'not '}taken for a new note with '
        'the same words that was $what', () async {
      client.ownerAsUser = asUser;
      final op = await deletedHere(owner: owner);
      client.terminalNoteWriteIds.add('n1');
      await adapterFor(client).pushOp(op);
      await db.notesDao.insertLocalNoteWithCreateOp(
        note: NotesCompanion.insert(
          id: 'local:mine',
          title: 'Buoy list',
          data: Value(
            jsonEncode({
              'content': {'md': 'Three buoys'},
            }),
          ),
          createdAt: _t1,
          updatedAt: _t1,
        ),
      );
      if (tried) await interruptNextSend(db.outboxDao);

      await pull();

      expect(await db.notesDao.getNote('n1'), isNotNull);
      final mine = await db.notesDao.getNote('local:mine');
      expect(mine, taken ? isNull : isNotNull);
      expect(await ops(), hasLength(taken ? 0 : 1));
    });
  }

  group('one an earlier version left refused', () {
    test('is asked for again though letting go of a later one fails', () async {
      await park(await deletedHere(), 403);
      await db.notesDao.tombstoneWithOutbox('n2', askedBy: _me);
      await park((await ops()).last, 403);
      await db.customStatement(
        "CREATE TRIGGER stuck BEFORE DELETE ON notes WHEN old.id = 'n2' "
        "BEGIN SELECT RAISE(ABORT, 'stuck'); END",
      );

      await expectLater(
        adapterFor(client).rearmRecoverable(nowEpochSeconds: 0),
        throwsA(anything),
      );

      expect(await db.notesDao.getNote('n1'), isNull);
      expect(told, [null]);
    });

    test('is let go and comes with the next pull, not named, and not deleted '
        'though it could be now', () async {
      await park(await deletedHere(), 403);

      await adapterFor(client).rearmRecoverable(nowEpochSeconds: 0);

      expect(client.deleteNoteCalls, 0);
      expect(await ops(), isEmpty);
      expect(told, [null]);
      await pull();
      await expectBackAsOnServer();
    });

    test('stays when it was deleted again since, or not refused', () async {
      await park(await deletedHere(), 403);
      await db.notesDao.tombstoneWithOutbox('n1');
      await adapterFor(client).rearmRecoverable(nowEpochSeconds: 0);
      expect(await ops(), hasLength(2));

      for (final op in await ops()) {
        await park(op, 400);
      }
      await adapterFor(client).rearmRecoverable(nowEpochSeconds: 0);
      expect(await ops(), hasLength(2));
      expect(told, isEmpty);
    });
  });

  test('deleted in the app: the refusal is said, a pull brings the note, and '
      'opening it asks the server again', () {
    onFakeTime(() async {
      await deletedHere();
      await db.outboxDao.purgeFor(['n1'], OutboxKind.noteDelete);
      await db.notesDao.purgeReconciledNote('n1');
      await db.syncMetaDao.setNotesPullWatermark(0);
      await pull();
      client.terminalNoteWriteIds.add('n1');
      final said = <String>[];
      var opened = 0;
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          currentUserProvider2.overrideWithValue(
            const User(
              id: _me,
              username: 'ada',
              email: 'ada@example.com',
              role: 'user',
            ),
          ),
          socketServiceProvider.overrideWithValue(null),
          syncApiClientProvider.overrideWithValue(client),
          isOnlineProvider.overrideWithValue(true),
          legacyConversationCachePurgerProvider.overrideWith(
            (ref) => () async {},
          ),
          hostNoteDeleteRefusedProvider.overrideWithValue(said.add),
          noteByIdProvider('n1').overrideWith((ref) async {
            ref.keepAlive();
            opened++;
            return null;
          }),
        ],
      );
      try {
        await container.read(noteByIdProvider('n1').future);
        container.listen(syncEngineProvider, (_, _) {});

        expect(await durableDeleteNote(container, db, id: 'n1'), isTrue);
        expect((await db.notesDao.getNote('n1'))?.deleted ?? true, isTrue);
        await Future<void>.delayed(const Duration(seconds: 5));

        expect(said, ['Buoy list']);
        expect((await db.notesDao.getNote('n1'))!.deleted, isFalse);
        await container.read(noteByIdProvider('n1').future);
        expect(opened, 2);
      } finally {
        container.dispose();
        await Future<void>.delayed(Duration.zero);
      }
    });
  });
}
