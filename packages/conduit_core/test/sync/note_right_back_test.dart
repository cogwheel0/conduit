/// An edit of a shared note, refused as the right to edit had gone, goes out
/// once the right is back.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/notes/providers/unsent_note_draft.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/note_adapter.dart';
import 'package:conduit_core/sync/note_sync.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _t1 = 1718000000000000000;
const _me = 'user-1';
const _id = 'shared-1';

/// Refuses a save as the server does, and can have the right to edit change
/// between the look at the note and the save.
class _Client extends FakeSyncApiClient {
  _Client(super.server);

  void Function()? beforeSave;

  int failingReads = 0;
  int reads = 0;

  /// Runs once, when a read was answered and before the answer arrives.
  Future<void> Function()? late;
  bool refusesSaves = false;
  int saves = 0;

  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) async {
    reads++;
    if (failingReads > 0) {
      failingReads--;
      throw const SocketException('not reached');
    }
    final note = await super.getNoteRaw(id);
    final meanwhile = late;
    late = null;
    await meanwhile?.call();
    return note;
  }

  @override
  Future<Map<String, dynamic>?> updateNote(
    String id,
    Map<String, dynamic> patch,
  ) async {
    beforeSave?.call();
    beforeSave = null;
    saves++;
    if (refusesSaves || server.getNoteById(id)!['write_access'] != true) {
      throw SyncTerminalException(statusCode: 403, message: 'forbidden');
    }
    return super.updateNote(id, patch);
  }
}

/// Runs [refused] between the refusal of an edit and its being parked.
class _Adapter extends NoteAdapter {
  _Adapter({required super.pull, required super.push, this.refused});

  Future<void> Function()? refused;

  @override
  Future<void> pushOp(OutboxOp op) async {
    try {
      await super.pushOp(op);
    } on SyncTerminalException {
      final then = refused;
      refused = null;
      await then?.call();
      rethrow;
    }
  }
}

final class _NoChats implements RequestCompletionRunner {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late FakeOpenWebUiServer server;
  late _Client client;
  late AppDatabase db;
  late NoteLocks locks;
  late IdRemapper remapper;
  late String reader;

  /// Runs once, after the account was asked for.
  void Function()? asked;

  setUp(() {
    server = FakeOpenWebUiServer();
    client = _Client(server);
    db = AppDatabase(NativeDatabase.memory());
    locks = NoteLocks();
    remapper = IdRemapper(db);
    reader = _me;
    asked = null;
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

  NotePullSync pull() => NotePullSync(
    client: client,
    db: db,
    locks: locks,
    remapper: remapper,
    readerAccountId: () {
      final now = reader;
      final then = asked;
      asked = null;
      then?.call();
      return now;
    },
  );

  NoteAdapter adapter({Future<void> Function()? refused}) => _Adapter(
    refused: refused,
    pull: pull(),
    push: NotePushSync(
      client: client,
      db: db,
      noteLocks: locks,
      remapper: remapper,
      currentAccountId: () => _me,
    ),
  );

  /// One cycle of an app just started: the pull, what it asks again, the outbox.
  Future<void> cycle({Future<void> Function()? refused}) async {
    final notes = adapter(refused: refused);
    await runPullFor(notes, db: db);
    await notes.readHeld();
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
    check(client.saves).equals(0);
    check((await db.notesDao.getNote(_id))!.dirtyData).isTrue();
  }

  test('the words go out, once', () async {
    await refused();
    await cycle();
    check(client.saves).equals(0);

    share(write: true);
    await cycle();
    await cycle();

    check(there()).equals('Two ropes. A lamp.');
    check(client.saves).equals(1);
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
      check(client.saves).equals(1);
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
    check(client.saves).equals(1);
    check(await db.select(db.outboxOps).get()).isEmpty();
  });

  test('words that were given up do not', () async {
    await refused();
    await locks.runExclusive(_id, () => db.notesDao.dropRefusedDelete(_id));
    share(write: true);
    await cycle();

    check(there()).equals('Two ropes.');
    check(client.saves).equals(0);
    final row = await db.notesDao.getNote(_id);
    check(decodeNoteData(row!.data)['content'])
        .isA<Map>()
        .deepEquals({'md': 'Two ropes.'});
  });

  test('nor do words that are being kept in a note of one\'s own as the right '
      'comes back', () async {
    await refused();
    final container = ProviderContainer(
      overrides: [noteLocksProvider.overrideWithValue(locks)],
    );
    addTearDown(container.dispose);
    final making = Completer<void>();
    final made = Completer<void>();
    final keeping = takeNoteWordsOut<void>(container, db, _id, () async {
      making.complete();
      await made.future;
      return (
        null,
        (
          pageId: kNoteMainPageId,
          texts: ['Two ropes. A lamp.'],
          titles: const <String>[],
        ),
      );
    });
    await making.future;
    share(write: true);
    // As a note is opened: it doesn't wait for the note's lock.
    await db.notesDao.mergeServerNote(
      serverRaw: server.getNoteById(_id)!,
      readerId: _me,
    );
    var sent = false;
    final sending = NotePushSync(
      client: client,
      db: db,
      noteLocks: locks,
      remapper: remapper,
      currentAccountId: () => _me,
    ).pushNoteUpdate(_id, const {}).whenComplete(() => sent = true);
    await pumpEventQueue();
    check(sent).isFalse();
    made.complete();
    await keeping;
    await sending;
    await cycle();

    check(client.saves).equals(0);
    check(there()).equals('Two ropes.');
    check((await db.notesDao.getNote(_id))!.dirtyData).isFalse();
    check(await db.select(db.outboxOps).get()).isEmpty();
  });

  test('the right went only as they were sent', () async {
    share(write: true);
    await cycle();
    await db.syncMetaDao.setNotesPullWatermark(_t1 * 2);
    await write('Two ropes. A lamp.');
    client.beforeSave = () => share(write: false);
    await cycle();
    await cycle();
    check(client.saves).equals(1);

    share(write: true);
    await cycle();
    check(there()).equals('Two ropes. A lamp.');
    check(client.saves).equals(2);
  });

  test('the right came back as their refusal was being noted', () async {
    share(write: true);
    await cycle();
    await db.syncMetaDao.setNotesPullWatermark(_t1 * 2);
    share(write: false);
    await write('Two ropes. A lamp.');
    await cycle(
      refused: () async {
        share(write: true);
        // As a note is opened: it doesn't wait for the note's lock.
        await db.notesDao.mergeServerNote(
          serverRaw: server.getNoteById(_id)!,
          readerId: _me,
        );
      },
    );
    check(there()).equals('Two ropes. A lamp.');
    check(client.saves).equals(1);
  });

  test('the right went only as they were sent, and the look after that '
      'failed', () async {
    share(write: true);
    await cycle();
    await db.syncMetaDao.setNotesPullWatermark(_t1 * 2);
    await write('Two ropes. A lamp.');
    client.beforeSave = () {
      share(write: false);
      client.failingReads = 1;
    };
    await cycle();
    share(write: true);
    await cycle();
    await cycle();
    check(there()).equals('Two ropes. A lamp.');
    check(client.saves).equals(2);
  });

  test('the right went only as a new title was sent', () async {
    void pages({required bool write}) => server.seedNote(
      id: _id,
      title: 'Rope list',
      data: {
        'content': {'md': ''},
        'pages': [
          for (final id in ['main', 'p2'])
            {
              'id': id,
              'title': id,
              'content': {'md': 'Two ropes.'},
              'revision': 1,
            },
        ],
      },
      createdAt: _t1,
      updatedAt: _t1,
      extra: {'user_id': 'owner-1', 'write_access': write},
    );
    pages(write: true);
    await cycle();
    await db.syncMetaDao.setNotesPullWatermark(_t1 * 2);
    await locks.runExclusive(
      _id,
      () => db.notesDao.updateNoteWithOutbox(
        _id,
        title: const Value('Ropes'),
        localUpdatedAtNs: _t1 + 1,
        enqueue: true,
      ),
    );
    client.beforeSave = () => pages(write: false);
    await cycle();
    await cycle();
    check(client.saves).equals(1);
    pages(write: true);
    await cycle();
    check(server.getNoteById(_id)!['title']).equals('Ropes');
  });

  for (final (moment, watermark) in [
    ('while each pull reads the note', _t1),
    ('later', _t1 * 2),
  ]) {
    test('refused for another reason, they are not sent again and again, '
        '$moment', () async {
      share(write: true);
      await cycle();
      await db.syncMetaDao.setNotesPullWatermark(watermark);
      client.refusesSaves = true;
      await write('Two ropes. A lamp.');
      await cycle();
      await cycle();
      await cycle();
      check(client.saves).equals(1);
      check((await db.notesDao.getNote(_id))!.dirtyData).isTrue();

      client.refusesSaves = false;
      await write('Two ropes. Two lamps.');
      await cycle();
      check(there()).equals('Two ropes. Two lamps.');
    });
  }

  test('refused for another reason, and the look after that failed: they are '
      'sent once more', () async {
    share(write: true);
    await cycle();
    await db.syncMetaDao.setNotesPullWatermark(_t1 * 2);
    client.refusesSaves = true;
    client.beforeSave = () => client.failingReads = 1;
    await write('Two ropes. A lamp.');
    for (var i = 0; i < 5; i++) {
      await cycle();
    }
    check(client.saves).equals(2);
  });

  test('those of another account are neither read nor sent', () async {
    await refused();
    share(write: true);
    reader = 'user-2';
    final reads = client.reads;
    await adapter().readHeld();
    check(client.reads).equals(reads);
    check(await db.outboxDao.pendingForChat(_id)).isEmpty();
  });

  List<String> readers(NoteRow? row) =>
      noteReadAccounts(decodeJsonMap(row!.rawExtra));

  test('a note the account may not even read any more is no longer its own, '
      'and its words go out once it is shared again', () async {
    await refused();
    client.forbiddenNoteReadIds.add(_id);
    await pull().readHeld(serverAnswers: () async => false);
    check(
      because: 'a proxy refused',
      readers(await db.notesDao.getNote(_id)),
    ).deepEquals([_me]);

    await adapter().readHeld();
    final row = await db.notesDao.getNote(_id);
    check(readers(row)).isEmpty();
    check(row!.dirtyData).isTrue();

    client.forbiddenNoteReadIds.clear();
    share(write: true);
    await cycle();
    check(there()).equals('Two ropes. A lamp.');
    check(readers(await db.notesDao.getNote(_id))).deepEquals([_me]);
  });

  test('a refusal that comes late leaves the note to the account that asked '
      'and is gone', () async {
    await refused();
    client.forbiddenNoteReadIds.add(_id);
    await pull().readHeld(
      serverAnswers: () async {
        reader = 'user-2';
        return true;
      },
    );
    check(readers(await db.notesDao.getNote(_id))).deepEquals([_me]);
  });

  group('an answer that comes late counts for nothing once', () {
    Future<NoteRow?> after(Future<void> Function() meanwhile) async {
      await refused();
      share(write: true);
      client.late = meanwhile;
      await adapter().readHeld();
      check(await db.outboxDao.pendingForChat(_id)).isEmpty();
      return db.notesDao.getNote(_id);
    }

    test('another account is signed in while it is looked whether the note is '
        'still held', () async {
      final row = await after(() async => asked = () => reader = 'user-2');
      check(decodeJsonMap(row!.rawExtra)['write_access']).equals(false);
    });

    test('another account is signed in', () async {
      final row = await after(() async => reader = 'user-2');
      check(readers(row)).deepEquals([_me]);
    });

    test('the note was taken from the account', () async {
      final row = await after(
        () => db.notesDao.retireNoteReadEvidence(_id, accountId: _me),
      );
      check(readers(row)).isEmpty();
    });

    test('the note is gone, and its words are a note of their own', () async {
      await after(() => db.notesDao.purgeReconciledNote(_id));
      check(await db.notesDao.getNote(_id)).isNull();
    });
  });
}
