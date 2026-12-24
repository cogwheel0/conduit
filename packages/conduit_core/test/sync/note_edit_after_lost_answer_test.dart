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

class _Client extends FakeSyncApiClient {
  _Client(super.server);

  /// Whether the answer to a new note is lost, once the server has it.
  bool losesAnswer = false;

  /// Runs while a note is read.
  Future<void> Function()? whileRead;

  @override
  Future<Map<String, dynamic>> createNote({
    required String title,
    required Map<String, dynamic> data,
    Map<String, dynamic>? meta,
  }) async {
    final answer = await super.createNote(title: title, data: data, meta: meta);
    if (losesAnswer) throw TimeoutException('the answer');
    return answer;
  }

  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) async {
    await whileRead?.call();
    return super.getNoteRaw(id);
  }
}

/// A new note reached the server, whose answer was lost, and the user wrote
/// on before it was sent again.
void main() {
  late FakeOpenWebUiServer server;
  late _Client client;
  late AppDatabase db;
  late IdRemapper remapper;
  late NoteAdapter adapter;
  late NoteLocks locks;

  setUp(() {
    server = FakeOpenWebUiServer();
    client = _Client(server);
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
  Future<void> send({
    Future<void> Function()? meanwhile,
    bool arrives = true,
    bool fails = true,
  }) async {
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
    if (arrives) onServer('Three');
    await meanwhile?.call();
    if (!fails) return;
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

    expect(await texts(), ['Three, one adrift']);
  });

  test('an edit being saved while a pull finds the note here is not '
      'lost', () async {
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
    await sendAll();
    expect(await texts(), ['Three, one adrift']);
  });

  test('with both copies edited here, neither loses its words', () async {
    await send(meanwhile: pull);
    await writeOn(md: 'Three, one adrift');
    await db.notesDao.updateNoteWithOutbox(
      'buoys',
      data: Value(jsonEncode(words('Three, repainted'))),
      localUpdatedAtNs: _t + 1,
      enqueue: true,
    );
    await pull();
    await sendAll();
    expect(
      await texts(),
      unorderedEquals(['Three, one adrift', 'Three, repainted']),
    );
  });

  test('a picture added since is sent to the same note', () async {
    await send();
    await db.notesDao.updateNoteWithOutbox(
      'local:buoys',
      data: Value(
        jsonEncode({
          ...words('Three'),
          'files': [
            {'type': 'image', 'id': 'pier'},
          ],
        }),
      ),
      localUpdatedAtNs: _t + 1,
      enqueue: true,
    );
    await pull();
    await sendAll();
    expect(await texts(), ['Three']);
    expect(jsonEncode(server.getNoteById('buoys')), contains('pier'));
  });

  /// The note is sent again with the edit, as the first time never arrived.
  Future<void> sendAgain({required bool answerLost}) async {
    await send(arrives: false);
    await writeOn(md: 'Three, one adrift');
    final op = await db.outboxDao.claimNextRunnable(
      nowEpochSeconds: _retryAt,
      busyChatIds: {},
    );
    client.losesAnswer = answerLost;
    try {
      await adapter.pushOp(op!);
      await db.outboxDao.markDone(op.seq);
    } on TimeoutException {
      await db.outboxDao.markFailedRetryable(
        op!.seq,
        error: 'timeout',
        nextAttemptAt: _retryAt,
      );
    }
  }

  test('sent again with the edit, it is found by what was sent then', () async {
    await sendAgain(answerLost: true);
    await pull();
    await sendAll();
    expect(await texts(), ['Three, one adrift']);
    expect(client.createNoteCalls, 1);
  });

  test('sent again with the edit, nothing waits: what another device writes '
      'makes no copy', () async {
    await sendAgain(answerLost: false);
    final id = (await db.select(db.notes).get()).single.id;
    server.seedNote(
      id: id,
      title: 'Buoys',
      data: words('Three, seen from the pier'),
      createdAt: _t,
      updatedAt: 4 * _t,
    );
    await pull();
    await sendAll();
    expect(await texts(), ['Three, seen from the pier']);
  });

  test('a send that is given up while the note is read is found too', () async {
    client.whileRead = () => db.outboxDao.markFailedRetryable(
      1,
      error: 'timeout',
      nextAttemptAt: _retryAt,
    );
    await send(fails: false);
    await pull();
    expect(await texts(), ['Three']);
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
