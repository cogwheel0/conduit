import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/note_adapter.dart';
import 'package:conduit_core/sync/note_sync.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Holds an answer, which is as the server was when it was asked.
final class _HeldAnswers extends FakeSyncApiClient {
  _HeldAnswers(super.server);

  ({Completer<void> asked, Completer<void> go})? held;

  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) async {
    final raw = await super.getNoteRaw(id);
    final answer = raw == null ? null : {...raw};
    if (held case final held?) {
      this.held = null;
      held.asked.complete();
      await held.go.future;
    }
    return answer;
  }
}

/// A read of the server's notes that ends after a change made here.
void main() {
  late FakeOpenWebUiServer server;
  late _HeldAnswers client;
  late AppDatabase db;
  late NoteLocks locks;
  late IdRemapper remapper;

  void seed() => server.seedNote(
    id: 'tides',
    title: 'Tides',
    data: {
      'content': {'md': 'High at six.'},
    },
    createdAt: 1718000000000000000,
    updatedAt: 1718000000000000000,
  );

  setUp(() {
    server = FakeOpenWebUiServer();
    seed();
    client = _HeldAnswers(server);
    db = AppDatabase(NativeDatabase.memory());
    locks = NoteLocks();
    remapper = IdRemapper(db);
  });
  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  NotePushSync push() => NotePushSync(
    client: client,
    db: db,
    noteLocks: locks,
    remapper: remapper,
  );
  Future<void> pull() => runPullFor(
    NoteAdapter(
      pull: NotePullSync(
        client: client,
        db: db,
        locks: locks,
        remapper: remapper,
        readerAccountId: () => 'ada',
      ),
      push: push(),
    ),
    db: db,
  );
  Future<NoteRow?> note() => db.notesDao.getNote('tides');

  /// A pull whose answer is held until what is returned is called.
  Future<Future<void> Function()> pullHeld() async {
    final held = client.held = (asked: Completer(), go: Completer());
    final pulling = pull();
    await held.asked.future;
    return () {
      held.go.complete();
      return pulling;
    };
  }

  test('a note deleted here meanwhile stays so, until one asked for later has '
      'it', () async {
    await pull();
    for (final sent in [false, true]) {
      final letIn = await pullHeld();
      await locks.runExclusive(
        'tides',
        () => db.notesDao.tombstoneWithOutbox('tides'),
      );
      if (sent) {
        await push().pushNoteDelete('tides');
        await letIn();
        check(await note()).isNull();
      } else {
        // Still to be sent: the read that ends says nothing either.
        await letIn();
        check((await note())!.deleted).isTrue();
      }
    }

    seed();
    await pull();
    check((await note())!.deleted).isFalse();
  });
}
