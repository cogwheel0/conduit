import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/note_adapter.dart';
import 'package:conduit_core/sync/note_sync.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

const _t = 1718000000000000000;
const _hour = 3600 * 1000 * 1000 * 1000;

/// When the note is sent again.
const _retryAt = 60;

/// A new note reached the server, whose answer was lost, and the user wrote
/// on before it was sent again.
void main() {
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late AppDatabase db;
  late IdRemapper remapper;
  late NoteAdapter adapter;
  late NoteLocks locks;

  setUp(() {
    server = FakeOpenWebUiServer();
    client = FakeSyncApiClient(server);
    db = AppDatabase(NativeDatabase.memory());
    remapper = IdRemapper(db);
    locks = NoteLocks();
    adapter = NoteAdapter(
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
    );
  });
  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  Map<String, dynamic> words(String md) => {
    'content': {'md': md},
  };

  Future<void> pull() => runPullFor(adapter, db: db);

  void onServer(String md, {String title = 'Buoys', int at = _t}) =>
      server.seedNote(
        id: 'buoys',
        title: title,
        data: words(md),
        createdAt: _t,
        updatedAt: at,
      );

  /// The first send, whose answer is lost once [meanwhile] is over.
  Future<void> send({Future<void> Function()? meanwhile}) async {
    await db.notesDao.insertLocalNoteWithCreateOp(
      note: NotesCompanion.insert(
        id: 'local:buoys',
        title: 'Buoys',
        data: Value(jsonEncode(words('Three'))),
        createdAt: _t,
        updatedAt: _t,
      ),
    );
    final op = await db.outboxDao.claimNextRunnable(
      nowEpochSeconds: _retryAt,
      busyChatIds: {},
    );
    onServer('Three');
    await meanwhile?.call();
    await db.outboxDao.markFailedRetryable(
      op!.seq,
      error: 'timeout',
      nextAttemptAt: _retryAt,
    );
  }

  Future<void> writeOn({String? title, String? md}) =>
      db.notesDao.updateNoteWithOutbox(
        'local:buoys',
        title: Value.absentIfNull(title),
        data: Value.absentIfNull(md == null ? null : jsonEncode(words(md))),
        localUpdatedAtNs: _t + 1,
        enqueue: true,
      );

  Future<void> sendAndWriteOn({Future<void> Function()? meanwhile}) async {
    await send(meanwhile: meanwhile);
    await writeOn(md: 'Three, one adrift');
  }

  Future<void> sendAll() async {
    Future<OutboxOp?> next() => db.outboxDao.claimNextRunnable(
      nowEpochSeconds: _retryAt,
      busyChatIds: {},
    );
    for (var op = await next(); op != null; op = await next()) {
      await adapter.pushOp(op);
      await db.outboxDao.markDone(op.seq);
    }
  }

  Future<List<String>> texts() async => [
    for (final note in await db.select(db.notes).get())
      '${((jsonDecode(note.data) as Map)['content'] as Map)['md']}',
  ];

  test('a pull finds it, and the edit goes to the same note', () async {
    await sendAndWriteOn();
    await pull();
    await sendAll();

    expect(await texts(), ['Three, one adrift']);
    expect(client.createNoteCalls, 0);
    expect(
      server.getNoteById('buoys')!['data'],
      containsPair('content', containsPair('md', 'Three, one adrift')),
    );
  });

  test('an edit made elsewhere before that one is sent does not replace '
      'it', () async {
    await sendAndWriteOn();
    await pull();
    onServer('Three, seen from the pier', at: _t + _hour);
    await pull();
    await sendAll();

    expect(await texts(), contains('Three, one adrift'));
  });

  test('a pull that brought it before the answer was lost does not cost the '
      'edit', () async {
    await sendAndWriteOn(meanwhile: pull);
    await pull();
    await sendAll();

    expect(await texts(), contains('Three, one adrift'));
  });

  test('an edit being saved while a pull finds the note here is not lost, and '
      'the note waits for its time to be sent again', () async {
    await send(meanwhile: pull);
    final saving = Completer<void>();
    final edit = locks.runExclusive('local:buoys', () async {
      await saving.future;
      await writeOn(md: 'Three, one adrift');
    });
    final pulling = pull();
    await pumpEventQueue();
    saving.complete();
    await Future.wait([edit, pulling]);

    final create = (await db.outboxDao.pendingForChat('local:buoys')).first;
    expect(create.nextAttemptAt, _retryAt);
    await sendAll();
    expect(await texts(), contains('Three, one adrift'));
  });

  for (final (what, title, md, elsewhereTitle, elsewhereMd) in [
    ('text', null, 'Three, one adrift', 'Buoys, north', 'Three'),
    ('title', 'Buoys, mine', null, 'Buoys', 'Three, seen from the pier'),
  ]) {
    test('only the $what edited here is kept over what changed '
        'elsewhere', () async {
      await send();
      await writeOn(title: title, md: md);
      await pull();
      onServer(elsewhereMd, title: elsewhereTitle, at: _t + _hour);
      await pull();
      await sendAll();

      expect(server.getNoteById('buoys')!['title'], title ?? elsewhereTitle);
      // As ever, a text changed on both sides is kept twice, a title is not.
      expect(await texts(), unorderedEquals([elsewhereMd, ?md]));
    });
  }
}
