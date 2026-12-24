import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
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
  late FakeSyncApiClient client;
  late AppDatabase db;
  late NoteLocks locks;
  late IdRemapper remapper;
  late List<(String, String)> told;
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
    final note = (await db.notesDao.getNote('n1'))!;
    expect((note.title, note.updatedAt), ('Buoy list', _t1));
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

  /// The note back again, then changed here as [change] does.
  Future<void> backThen([Future<void> Function()? change]) async {
    final op = await deletedHere(client);
    client.terminalNoteWriteIds.add('n1');
    await adapterFor(client).pushOp(op);
    await change?.call();
  }

  Future<void> edit({String? title, String? text}) =>
      db.notesDao.updateNoteWithOutbox(
        'n1',
        title: Value.absentIfNull(title),
        data: text == null
            ? const Value.absent()
            : Value(
                jsonEncode({
                  'content': {'md': text},
                }),
              ),
        localUpdatedAtNs: _t1 + 3,
        enqueue: true,
      );

  /// The server's answer, with [pinned], changed there since if [newer].
  Future<void> answer({bool pinned = false, bool newer = false}) {
    if (newer) {
      server.seedNote(
        id: 'n1',
        title: 'Buoys of June',
        data: {
          'content': {'md': 'Four buoys'},
        },
        createdAt: _t1,
        updatedAt: _t1 + 2,
      );
    }
    return adapterFor(client)
        .mergeServer({...server.getNoteById('n1')!, 'is_pinned': pinned});
  }

  String text(NoteRow note) =>
      ((jsonDecode(note.data) as Map)['content'] as Map)['md'] as String;

  test('its text edited since is kept, without a copy, when the server\'s is '
      'as before; what was not edited is the server\'s', () async {
    await backThen(() => edit(text: 'Three buoys and a bell'));
    await answer(pinned: true);

    final note = (await db.select(db.notes).get()).single;
    expect((text(note), note.dirtyData), ('Three buoys and a bell', true));
    expect((note.title, note.dirtyTitle), ('Buoy list', false));
    expect(note.isPinned, isTrue);
  });

  test('its text edited since goes to a copy when the server\'s changed '
      'too', () async {
    await backThen(() => edit(text: 'Three buoys and a bell'));
    await answer(newer: true);

    final notes = await db.select(db.notes).get();
    expect(text(notes.singleWhere((n) => n.id == 'n1')), 'Four buoys');
    expect(
      text(notes.singleWhere((n) => n.id != 'n1')),
      'Three buoys and a bell',
    );
  });

  test('its title edited since is kept', () async {
    await backThen(() => edit(title: 'Buoys, again'));
    await answer();
    final note = (await db.notesDao.getNote('n1'))!;
    expect((note.title, note.dirtyTitle), ('Buoys, again', true));
  });

  for (final pinned in [false, true]) {
    test('its pin is the server\'s: ${pinned ? 'pinned' : 'not pinned'}; '
        'one changed since stays, also when it was sent before that answer '
        'came', () async {
      await backThen(
        () => db.notesDao.storeNotePinMirror('n1', isPinned: true),
      );
      await db.notesDao.tombstoneWithOutbox('n1');
      await db.notesDao.undeleteRefused('n1');
      await answer(pinned: pinned);
      expect((await db.notesDao.getNote('n1'))!.isPinned, pinned);

      for (final sent in [false, true]) {
        await db.notesDao.tombstoneWithOutbox('n1');
        await db.notesDao.undeleteRefused('n1');
        await db.notesDao.pinNoteWithOutbox('n1', desiredPinned: !pinned);
        if (sent) {
          await (db.update(db.notes)..where((t) => t.id.equals('n1'))).write(
            const NotesCompanion(dirtyPinned: Value(false)),
          );
        }
        await answer(pinned: pinned);
        expect(
          (await db.notesDao.getNote('n1'))!.isPinned,
          !pinned,
          reason: 'sent: $sent',
        );
      }
    });
  }

  test('only the first answer has that word', () async {
    await backThen();
    await answer();
    await db.notesDao.storeNotePinMirror('n1', isPinned: true);
    await answer();
    final note = (await db.notesDao.getNote('n1'))!;
    expect(note.isPinned, isTrue);
    expect(note.rawExtra, isNot(contains(kNoteAwaitsServerKey)));
  });

  // Its row belongs to an account that left it, or to one that left since.
  for (final (what, left) in [
    ('another account signed in before', 'before'),
    ('another account signed in while', 'account'),
    ('another server was chosen while', 'server'),
  ]) {
    test('is back, but neither told nor read again, when $what the server '
        'answered', () async {
      final moving = _MovesOn(
        server,
        () => signedInAs = left == 'account' ? 'user-b' : signedInAs,
        leavesServer: left == 'server',
      )..terminalNoteWriteIds.add('n1');
      final op = await deletedHere(moving);
      if (left == 'before') signedInAs = 'user-b';

      await adapterFor(moving).pushOp(op);

      expect((await db.notesDao.getNote('n1'))!.deleted, isFalse);
      expect(told, isEmpty);
    });
  }

  test('stays refused, not asked again, when it could not be put back here; '
      'the next look at the queue does it', () async {
    final op = await deletedHere(client);
    client.terminalNoteWriteIds.add('n1');
    await db.customStatement(
      "CREATE TRIGGER full BEFORE DELETE ON outbox_ops "
      "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    );
    await expectLater(
      adapterFor(client).pushOp(op),
      throwsA(
        isA<SyncTerminalException>().having((e) => e.statusCode, 'status', 403),
      ),
    );
    expect((await db.notesDao.getNote('n1'))!.deleted, isTrue);
    expect(told, isEmpty);

    await db.customStatement('DROP TRIGGER full');
    await park(op, 403);
    await adapterFor(client).rearmRecoverable(nowEpochSeconds: 0);
    expect((await db.notesDao.getNote('n1'))!.deleted, isFalse);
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
