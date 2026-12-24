import 'package:conduit_core/database/app_database.dart';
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
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _t1 = 1718000000000000000;

class _EndedSession extends FakeSyncApiClient {
  _EndedSession(super.server);

  @override
  Future<bool> deleteNote(String id) async =>
      throw const SyncTerminalException(statusCode: 401, message: 'ended');
}

class _AnotherSignsIn extends FakeSyncApiClient {
  _AnotherSignsIn(super.server, this._signIn);

  final void Function() _signIn;

  @override
  Future<bool> deleteNote(String id) {
    _signIn();
    return super.deleteNote(id);
  }
}

/// A note whose delete the server refuses.
void main() {
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late AppDatabase db;
  late NoteLocks locks;
  late IdRemapper remapper;
  late List<(String, String?)> told;
  late String signedInAs;

  setUp(() {
    server = FakeOpenWebUiServer();
    client = FakeSyncApiClient(server);
    db = AppDatabase(NativeDatabase.memory());
    locks = NoteLocks();
    remapper = IdRemapper(db);
    told = [];
    signedInAs = FakeOpenWebUiServer.userId;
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
      currentAccountId: () => signedInAs,
      onDeleteRefused: (id, title) => told.add((id, title)),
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

  Future<List<OutboxOp>> ops() => db.select(db.outboxOps).get();

  test('is back at once with nothing asked, found by search, and told; the '
      'next answer has the server\'s text', () async {
    await db.buildFtsIfNeeded();
    final op = await deletedHere(client);
    client.terminalNoteWriteIds.add('n1');

    await adapterFor(client).pushOp(op);

    expect((await db.notesDao.getNote('n1'))!.deleted, isFalse);
    expect(await ops(), isEmpty);
    expect(client.noteFetchStarts, isEmpty);
    expect(told, [('n1', 'Buoys, mine')]);
    for (final word in ['buoys', 'three']) {
      expect(await db.searchDao.searchNotes(word), hasLength(1), reason: word);
    }

    await adapterFor(client).mergeServer(server.getNoteById('n1')!);
    expect((await db.notesDao.getNote('n1'))!.title, 'Buoy list');
    expect(await db.searchDao.searchNotes('mine'), isEmpty);
  });

  test('the engine reads it again as an opened note is read, and has the host '
      'say it', () async {
    client.terminalNoteWriteIds.add('n1');
    await deletedHere(client);
    final said = <String>[];
    var reads = 0;
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        currentUserProvider2.overrideWithValue(
          const User(
            id: FakeOpenWebUiServer.userId,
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
        // Kept alive: what the editor it was deleted from last showed.
        noteByIdProvider('n1').overrideWith((ref) async {
          ref.keepAlive();
          reads++;
          return null;
        }),
      ],
    );
    addTearDown(container.dispose);
    await container.read(noteByIdProvider('n1').future);
    container.listen(syncEngineProvider, (_, _) {});

    await container.read(syncEngineProvider.notifier).drainOutbox();
    await pumpEventQueue();

    expect((await db.notesDao.getNote('n1'))!.deleted, isFalse);
    expect(reads, 2);
    expect(said, ['Buoys, mine']);
  });

  test('an edit made once it is back is kept over that answer', () async {
    final op = await deletedHere(client);
    client.terminalNoteWriteIds.add('n1');
    await adapterFor(client).pushOp(op);

    await db.notesDao.updateNoteWithOutbox(
      'n1',
      title: const Value('Buoys, again'),
      localUpdatedAtNs: _t1 + 2,
      enqueue: true,
    );
    await adapterFor(client).mergeServer(server.getNoteById('n1')!);
    final note = (await db.notesDao.getNote('n1'))!;
    expect((note.title, note.dirtyTitle), ('Buoys, again', true));
  });

  // Pinned here, and not on the server, or the other way round.
  for (final pinnedThere in [false, true]) {
    for (final pinnedAgain in [false, true]) {
      test(
        'is ${pinnedThere ? '' : 'not '}pinned, as on the server, once '
        'that answers${pinnedAgain ? ', unless the pin was changed since' : ''}',
        () async {
          final op = await deletedHere(client);
          await db.notesDao.storeNotePinMirror('n1', isPinned: !pinnedThere);
          client.terminalNoteWriteIds.add('n1');
          await adapterFor(client).pushOp(op);
          expect((await db.notesDao.getNote('n1'))!.isPinned, !pinnedThere);

          if (pinnedAgain) {
            await db.notesDao.pinNoteWithOutbox(
              'n1',
              desiredPinned: !pinnedThere,
            );
          }
          await adapterFor(client).mergeServer({
            ...server.getNoteById('n1')!,
            'is_pinned': pinnedThere,
          });
          expect(
            (await db.notesDao.getNote('n1'))!.isPinned,
            pinnedAgain ? !pinnedThere : pinnedThere,
          );
        },
      );
    }
  }

  // Its row belongs to an account that left it, or to one that left since.
  for (final before in [true, false]) {
    test('is back, but its title is not told, when another account signed in '
        '${before ? 'before' : 'while'} the server answered', () async {
      final moving = _AnotherSignsIn(server, () => signedInAs = 'user-b')
        ..terminalNoteWriteIds.add('n1');
      final op = await deletedHere(moving);
      if (before) signedInAs = 'user-b';

      await adapterFor(moving).pushOp(op);

      expect((await db.notesDao.getNote('n1'))!.deleted, isFalse);
      expect(told, [('n1', null)]);
      expect(await db.notesDao.getNoteForUser('n1', userId: 'user-b'), isNull);
    });
  }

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
    expect(told, isEmpty);
  });

  group('one an earlier version left refused is back', () {
    test('with nothing asked or told, and is not deleted again though it '
        'could be now', () async {
      await park(await deletedHere(client), 403);

      expect(
        await adapterFor(client).rearmRecoverable(nowEpochSeconds: 0),
        isFalse,
      );

      expect((await db.notesDao.getNote('n1'))!.deleted, isFalse);
      expect(client.deleteNoteCalls, 0);
      expect(client.noteFetchStarts, isEmpty);
      expect(await ops(), isEmpty);
      expect(told, isEmpty);
    });

    test('but not when it was deleted again since, or not refused', () async {
      await park(await deletedHere(client), 403);
      await db.notesDao.tombstoneWithOutbox('n1');
      expect(await ops(), hasLength(2));
      await adapterFor(client).rearmRecoverable(nowEpochSeconds: 0);
      expect((await db.notesDao.getNote('n1'))!.deleted, isTrue);
      expect(await ops(), hasLength(2));

      for (final op in await ops()) {
        await park(op, 400);
      }
      await adapterFor(client).rearmRecoverable(nowEpochSeconds: 0);
      expect((await db.notesDao.getNote('n1'))!.deleted, isTrue);
    });
  });
}
