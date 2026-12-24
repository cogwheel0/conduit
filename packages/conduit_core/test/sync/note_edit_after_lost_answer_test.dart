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

/// A new note reached the server, whose answer was lost, and the user wrote
/// on before it was sent again.
void main() {
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late AppDatabase db;
  late IdRemapper remapper;
  late NoteAdapter adapter;

  setUp(() {
    server = FakeOpenWebUiServer();
    client = FakeSyncApiClient(server);
    db = AppDatabase(NativeDatabase.memory());
    remapper = IdRemapper(db);
    final locks = NoteLocks();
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

  void onServer(String md, {int at = _t}) => server.seedNote(
    id: 'buoys',
    title: 'Buoys',
    data: words(md),
    createdAt: _t,
    updatedAt: at,
  );

  /// Its answer is lost once [meanwhile] is over.
  Future<void> sendAndWriteOn({Future<void> Function()? meanwhile}) async {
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
      nowEpochSeconds: 1,
      busyChatIds: {},
    );
    onServer('Three');
    await meanwhile?.call();
    await db.outboxDao.markFailedRetryable(
      op!.seq,
      error: 'timeout',
      nextAttemptAt: 0,
    );
    await db.notesDao.updateNoteWithOutbox(
      'local:buoys',
      data: Value(jsonEncode(words('Three, one adrift'))),
      localUpdatedAtNs: _t + 1,
      enqueue: true,
    );
  }

  Future<void> sendAll() async {
    Future<OutboxOp?> next() =>
        db.outboxDao.claimNextRunnable(nowEpochSeconds: 1, busyChatIds: {});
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
}
