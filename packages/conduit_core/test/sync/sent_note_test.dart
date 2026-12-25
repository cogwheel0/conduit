/// A note whose creation reached the server while its reply was lost: the
/// order of requests that made two of it.
library;

import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/outbox_sent_creates.dart';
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
import 'package:test/test.dart';

const _seconds = 1718000000;
const _ns = _seconds * 1000 * 1000 * 1000;
const _minuteNs = 60 * 1000 * 1000 * 1000;

final class _Clock implements SyncClock {
  int now = _seconds;
  @override
  int nowEpochSeconds() => now;
}

final class _NoCompletion implements RequestCompletionRunner {
  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) => throw StateError('no completion is queued here');
}

/// A server that does what it is asked while its reply is lost, once.
final class _Client extends FakeSyncApiClient {
  _Client(super.server);

  /// What happens to the next creation.
  ({bool arrives})? lost;

  /// What goes on before the reply is lost, and while a note is read.
  Future<void> Function()? meanwhile;
  Future<void> Function()? whileRead;
  bool hidesNotes = false;

  @override
  Future<(List<Map<String, dynamic>>, bool)> getNoteListRaw({
    int? page,
  }) async => hidesNotes
      ? (const <Map<String, dynamic>>[], true)
      : await super.getNoteListRaw(page: page);

  Future<Map<String, dynamic>> _once(
    Future<Map<String, dynamic>> Function() make,
  ) async {
    final lost = this.lost;
    if (lost == null) return make();
    this.lost = null;
    if (lost.arrives) await make();
    await meanwhile?.call();
    throw StateError('the reply was lost');
  }

  @override
  Future<Map<String, dynamic>> createNote({
    required String title,
    required Map<String, dynamic> data,
    Map<String, dynamic>? meta,
  }) => _once(() => super.createNote(title: title, data: data, meta: meta));

  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) async {
    await whileRead?.call();
    return super.getNoteRaw(id);
  }
}

void main() {
  late FakeOpenWebUiServer server;
  late _Client client;
  late AppDatabase db;
  late _Clock clock;
  late IdRemapper remapper;
  late NoteAdapter notes;
  late OutboxDrainer drainer;
  late NoteLocks noteLocks;
  late String account;

  setUp(() {
    account = FakeOpenWebUiServer.userId;
    clock = _Clock();
    server = FakeOpenWebUiServer(nowEpochSeconds: () => clock.now)
      ..tickNoteNs(_ns);
    client = _Client(server);
    db = AppDatabase(NativeDatabase.memory());
    remapper = IdRemapper(db);
    noteLocks = NoteLocks();
    notes = NoteAdapter(
      pull: NotePullSync(
        client: client,
        db: db,
        locks: noteLocks,
        remapper: remapper,
        readerAccountId: () => account,
      ),
      push: NotePushSync(
        client: client,
        db: db,
        noteLocks: noteLocks,
        remapper: remapper,
        currentAccountId: () => account,
      ),
    );
    drainer = OutboxDrainer(
      db: db,
      clock: clock,
      backoff: Backoff(jitter: () => 0),
      isOnline: () => true,
      completion: _NoCompletion(),
      adapters: [notes],
    );
  });

  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  Future<void> tryAgain() async {
    clock.now += 3600;
    server.tickNoteNs(60 * _minuteNs);
    await drainer.drain();
  }

  Future<List<OutboxOp>> waiting() => db.select(db.outboxOps).get();

  group('a note', () {
    const localId = 'local:heron';

    String data(String text) => jsonEncode({
      'content': {'md': text},
    });

    Future<void> write(String id, String title, String text, {int at = _ns}) =>
        noteLocks.runExclusive(
          id,
          () => db.notesDao.insertLocalNoteWithCreateOp(
            note: NotesCompanion.insert(
              id: id,
              title: title,
              data: Value(data(text)),
              createdAt: at,
              updatedAt: at,
            ),
          ),
        );

    Future<void> edit({String? title, String? text}) => noteLocks.runExclusive(
      localId,
      () => db.notesDao.updateNoteWithOutbox(
        localId,
        title: Value.absentIfNull(title),
        data: text == null ? const Value.absent() : Value(data(text)),
        localUpdatedAtNs: _ns + 1,
        enqueue: true,
      ),
    );

    void editThere() => server
      ..tickNoteNs(_minuteNs)
      ..updateNote(server.getNotes().single['id'] as String, {
        'title': 'Herons',
        'data': {
          'content': {'md': 'Two, and an egret'},
        },
      });

    List<String> onServer() => [
      for (final note in server.getNotes())
        '${note['title']}: ${((note['data'] as Map)['content'] as Map)['md']}',
    ];

    Future<List<String>> here() async => [
      for (final note in await db.select(db.notes).get())
        '${note.title}: '
            '${((jsonDecode(note.data) as Map)['content'] as Map)['md']}',
    ];

    Future<void> replyLost({bool arrives = true}) async {
      await write(localId, 'Herons', 'Two by the weir');
      client.lost = (arrives: arrives);
      await drainer.drain();
      check(await waiting()).length.equals(1);
      check(server.getNotes()).length.equals(arrives ? 1 : 0);
    }

    test('is found by the second try, not created again', () async {
      await replyLost();
      await tryAgain();

      check(client.createNoteCalls).equals(1);
      check(onServer()).deepEquals(['Herons: Two by the weir']);
      final row = (await db.select(db.notes).get()).single;
      check(row.id).equals(server.getNotes().single['id'] as String);
      check(row.dirtyData).isFalse();
      check(await waiting()).isEmpty();
    });

    test(
      'that never arrived is created, and a first try looks for nothing',
      () async {
        await write(localId, 'Herons', 'Two by the weir');
        client.lost = (arrives: false);
        await drainer.drain();
        check(client.noteListRequests).equals(0);
        await tryAgain();
        check(onServer()).deepEquals(['Herons: Two by the weir']);
        check(await waiting()).isEmpty();
      },
    );

    for (final (how, pulls, paged) in [
      ('the second try', false, false),
      ('the second try, on a server with pages', false, true),
      ('a sync in between', true, false),
      ('a sync in between, on a server with pages', true, true),
    ]) {
      test(
        'edited after the lost reply is known by $how, and the edit follows',
        () async {
          server.notePagesEnabled = paged;
          await replyLost();
          await edit(text: 'Three by the weir');
          if (pulls) await runPullFor(notes, db: db);
          await tryAgain();
          await tryAgain();

          check(client.createNoteCalls).equals(1);
          check(onServer()).deepEquals(['Herons: Three by the weir']);
          check(await here()).deepEquals(['Herons: Three by the weir']);
          check(await waiting()).isEmpty();
        },
      );
    }

    for (final stored in [false, true]) {
      test('edited here and elsewhere after the lost reply keeps both texts'
          '${stored ? ', also when a sync stored its copy' : ''}', () async {
        await replyLost();
        await edit(text: 'Three by the weir');
        editThere();
        if (stored) {
          // As a sync does while the second try is under way.
          await db.notesDao.mergeServerNote(
            serverRaw: server.getNotes().single,
          );
        }
        await tryAgain();
        await tryAgain();

        check(onServer()).unorderedEquals([
          'Herons: Two, and an egret',
          'Herons (conflict copy): Three by the weir',
        ]);
        check(await here()).unorderedEquals(onServer());
        check(await waiting()).isEmpty();
      });
    }

    test(
      'renamed here and written in elsewhere has both, in one note',
      () async {
        await replyLost();
        await edit(title: 'Herons, May');
        editThere();
        await tryAgain();
        await tryAgain();

        check(onServer()).deepEquals(['Herons, May: Two, and an egret']);
        check(await here()).deepEquals(onServer());
        check(await waiting()).isEmpty();
      },
    );

    test('is found whatever the date on this device', () async {
      await db.syncMetaDao.setNotesPullWatermark(_ns - 1);
      await write(
        localId,
        'Herons',
        'Two',
        at: _ns + 1000 * 24 * 60 * _minuteNs,
      );
      client.lost = (arrives: true);
      await drainer.drain();
      await tryAgain();
      check(client.createNoteCalls).equals(1);
      check(await waiting()).isEmpty();
    });

    test('is not taken for another that reads the same', () async {
      await replyLost(arrives: false);
      server.seedNote(
        id: 'other',
        title: 'Herons',
        data: {
          'content': {'md': 'Two by the weir'},
        },
        createdAt: _ns,
        updatedAt: _ns,
      );
      await tryAgain();
      check(server.getNotes()).length.equals(2);
    });

    for (final tried in [false, true]) {
      test('${tried ? 'that never arrived' : 'not sent yet'} stays beside a '
          'shared one that reads the same', () async {
        if (tried) {
          await replyLost(arrives: false);
        } else {
          await write(localId, 'Herons', 'Two by the weir');
        }
        server.seedNote(
          id: 'shared',
          title: 'Herons',
          data: {
            'content': {'md': 'Two by the weir'},
          },
          createdAt: _ns,
          updatedAt: _ns,
        );
        await runPullFor(notes, db: db);
        check(await here()).length.equals(2);
        check(await waiting()).length.equals(1);
      });
    }

    test('is looked for after the app was closed in the middle of it, and '
        'waits while nobody can look', () async {
      await replyLost();
      await db.customStatement('UPDATE outbox_ops SET attempts = 0');
      client.failNoteList = true;
      await tryAgain();
      check(client.createNoteCalls).equals(1);
      client.failNoteList = false;
      await tryAgain();
      check(client.createNoteCalls).equals(1);
      check(await waiting()).isEmpty();
    });

    test('tried by an earlier version is not taken for somebody else\'s that '
        'reads the same', () async {
      await write(localId, 'Herons', 'Two by the weir');
      await db.customStatement('UPDATE outbox_ops SET attempts = 1');
      server.seedNote(
        id: 'shared',
        extra: {'user_id': 'robin'},
        title: 'Herons',
        data: {
          'content': {'md': 'Two by the weir'},
        },
        createdAt: _ns,
        updatedAt: _ns,
      );
      await runPullFor(notes, db: db);
      check(await here()).length.equals(2);
      await tryAgain();
      check(client.createNoteCalls).equals(1);
      check(await waiting()).isEmpty();
    });

    test('tried by an earlier version is known by what it says', () async {
      await write(localId, 'Herons', 'Two by the weir');
      await db.customStatement('UPDATE outbox_ops SET attempts = 1');
      server.createNote(
        title: 'Herons',
        data: {
          'content': {'md': 'Two by the weir'},
        },
      );
      await runPullFor(notes, db: db);
      check(client.createNoteCalls).equals(0);
      check(await waiting()).isEmpty();
    });

    Future<void> pull() => runPullFor(notes, db: db);
    Future<void> settle() async {
      await tryAgain();
      await tryAgain();
      check(await waiting()).isEmpty();
      check(await here()).unorderedEquals(onServer());
    }

    // The list has the texts only.
    String onlyId() => server.getNotes().single['id'] as String;
    Map<String, dynamic> withPictures(List<String> ids) => {
      'content': {'md': 'Two by the weir'},
      'files': [
        for (final id in ids) {'type': 'image', 'id': id},
      ],
    };
    Future<void> store(String id, {String? title, Object? data}) =>
        noteLocks.runExclusive(
          id,
          () => db.notesDao.updateNoteWithOutbox(
            id,
            title: Value.absentIfNull(title),
            data: Value.absentIfNull(data == null ? null : jsonEncode(data)),
            localUpdatedAtNs: _ns + 2,
            enqueue: true,
          ),
        );

    for (final (what, onCopy, onOwn, title, texts) in [
      ('here', null, 'Three', null, ['Herons: Three']),
      ("in the server's copy", 'Four', null, null, ['Herons: Four']),
      (
        'in both',
        'Four',
        'Three',
        null,
        ['Herons: Four', 'Herons (conflict copy): Three'],
      ),
      ('in both, one its title', 'Four', null, 'Egrets', ['Egrets: Four']),
    ]) {
      for (final pulls in [false, true]) {
        test('that a sync stored before the reply was lost, edited $what, '
            'loses nothing (${pulls ? 'a sync' : 'the second try'})', () async {
          client.meanwhile = pull;
          await replyLost();
          client.meanwhile = null;
          final copy = server.getNotes().single['id'] as String;
          if (onCopy != null) {
            await store(copy, data: jsonDecode(data(onCopy)));
          }
          if (onOwn != null || title != null) {
            await edit(text: onOwn, title: title);
          }
          if (pulls) await pull();
          await settle();
          check(onServer()).unorderedEquals(texts);
          check(client.createNoteCalls).equals(texts.length);
        });
      }
    }

    test('sent again with the edit, whose reply is lost too, is known by what '
        'was sent then', () async {
      await replyLost(arrives: false);
      await edit(text: 'Three');
      client.lost = (arrives: true);
      await tryAgain();
      await pull();
      await settle();
      check(onServer()).deepEquals(['Herons: Three']);
      check(client.createNoteCalls).equals(1);
    });

    test('that arrived after all, while the edit was sent again in vain, has '
        'the edit', () async {
      await replyLost(arrives: false);
      await edit(text: 'Three');
      client.lost = (arrives: false);
      await tryAgain();
      server.createNote(
        title: 'Herons',
        data: jsonDecode(data('Two by the weir')) as Map<String, dynamic>,
        meta: {'conduit_id': localId},
      );
      await pull();
      await settle();
      check(onServer()).deepEquals(['Herons: Three']);
    });

    test('that arrived only after it was looked for and sent again is there '
        'twice, with the words of both', () async {
      await replyLost(arrives: false);
      await edit(text: 'Three');
      await tryAgain();
      server.createNote(
        title: 'Herons',
        data: jsonDecode(data('Two by the weir')) as Map<String, dynamic>,
        meta: {'conduit_id': localId},
      );
      await pull();
      await settle();
      check(onServer())
          .unorderedEquals(['Herons: Three', 'Herons: Two by the weir']);
    });

    test('written on here and renamed elsewhere keeps the text and the other '
        'title', () async {
      await replyLost();
      await edit(text: 'Three');
      server
        ..tickNoteNs(_minuteNs)
        ..updateNote(server.getNotes().single['id'] as String, {
          'title': 'Egrets',
        });
      await pull();
      await settle();
      check(onServer()).deepEquals(['Egrets: Three']);
    });

    for (final later in [Duration.zero, const Duration(minutes: 1)]) {
      test('renamed here keeps a picture added elsewhere '
          '${later == Duration.zero ? 'at once' : 'later'}', () async {
        await write(localId, 'Herons', 'Two by the weir');
        await store(localId, data: withPictures(['weir']));
        client.lost = (arrives: true);
        await drainer.drain();
        await edit(title: 'Herons, May');
        server
          ..tickNoteNs(later.inMicroseconds * 1000)
          ..updateNote(server.getNotes().single['id'] as String, {
            'data': withPictures(['weir', 'pier']),
          });
        await pull();
        await settle();
        check(onServer()).deepEquals(['Herons, May: Two by the weir']);
        check(jsonEncode(server.getNoteById(onlyId()))).contains('pier');
        check((await db.select(db.notes).get()).single.data).contains('pier');
      });
    }

    test(
      'gets a picture that was added here since, and nothing else',
      () async {
        await replyLost();
        await store(localId, data: withPictures(['pier']));
        await pull();
        await settle();
        check(onServer()).deepEquals(['Herons: Two by the weir']);
        check(jsonEncode(server.getNoteById(onlyId()))).contains('pier');
      },
    );

    test('found with an edit still to send keeps its words when another '
        'device writes first', () async {
      await replyLost();
      await edit(text: 'Three');
      await pull();
      editThere();
      await pull();
      await settle();
      check(onServer()).unorderedEquals([
        'Herons: Two, and an egret',
        'Herons (conflict copy): Three',
      ]);
    });

    test('found while an edit is being saved has the edit', () async {
      await replyLost();
      final saving = Completer<void>();
      final saved = noteLocks.runExclusive(localId, () async {
        await saving.future;
        await db.notesDao.updateNoteWithOutbox(
          localId,
          data: Value(data('Three')),
          localUpdatedAtNs: _ns + 1,
          enqueue: true,
        );
      });
      final pulled = pull();
      await pumpEventQueue();
      saving.complete();
      await Future.wait([saved, pulled]);
      await settle();
      check(onServer()).deepEquals(['Herons: Three']);
    });

    test('sent again with the edit and answered waits for nothing: what is '
        'written elsewhere then makes no copy', () async {
      await replyLost(arrives: false);
      await edit(text: 'Three');
      await tryAgain();
      editThere();
      await pull();
      await settle();
      check(onServer()).deepEquals(['Herons: Two, and an egret']);
    });

    test(
      'is known by a sync that was reading it as its send was given up',
      () async {
        await write(localId, 'Herons', 'Two by the weir');
        client
          ..lost = (arrives: true)
          ..meanwhile = () async {
            final givenUp = Completer<void>();
            client.whileRead = () => givenUp.future;
            final pulled = pull();
            unawaited(
              pulled.then((_) async => check(await here()).length.equals(1)),
            );
            unawaited(
              db
                  .select(db.outboxOps)
                  .watchSingle()
                  .firstWhere((op) => op.status == OutboxStatus.pending)
                  .then((_) => givenUp.complete()),
            );
          };
        await drainer.drain();
        await pumpEventQueue();
        client.whileRead = null;
        check(await here()).length.equals(1);
        check(await waiting()).isEmpty();
        check(client.createNoteCalls).equals(1);
      },
    );

    test('whose finding fails is sent again at the time it had', () async {
      await replyLost();
      final then = (await waiting()).single.nextAttemptAt;
      await db.customStatement(
        "CREATE TRIGGER stuck BEFORE DELETE ON notes "
        "BEGIN SELECT RAISE(ABORT, 'stuck'); END",
      );
      await pull().catchError((Object _) {});
      check(then).isNotNull().isGreaterThan(0);
      check((await waiting()).single.nextAttemptAt).equals(then);
      check(await here()).deepEquals(['Herons: Two by the weir']);
      await db.customStatement('DROP TRIGGER stuck');
      await settle();
      check(client.createNoteCalls).equals(1);
    });

    test('has a new id for the app only once that is stored', () async {
      final told = <String>[];
      remapper.remapEvents.listen((event) => told.add(event.toId));
      await replyLost();
      // What comes after its new id fails, and takes that back.
      await db.customStatement(
        'CREATE TRIGGER stuck BEFORE UPDATE ON notes '
        "BEGIN SELECT RAISE(ABORT, 'stuck'); END",
      );
      await pull().catchError((Object _) {});
      check((await db.select(db.notes).get()).single.id).equals(localId);
      check(told).isEmpty();
      await db.customStatement('DROP TRIGGER stuck');
      await settle();
      final id = (await db.select(db.notes).get()).single.id;
      check(id).equals(server.getNotes().single['id'] as String);
      check(told).deepEquals([id]);
    });

    test('is not joined for another account that has signed in while it was '
        'looked for', () async {
      await replyLost();
      client.whileRead = () async => account = 'robin';
      await tryAgain();
      client.whileRead = null;
      final row = (await db.select(db.notes).get()).single;
      check(row.id).equals(localId);
      check(row.rawExtra).not((it) => it.contains('robin'));
      check(await waiting()).length.equals(1);

      account = FakeOpenWebUiServer.userId;
      await settle();
      check(client.createNoteCalls).equals(1);
    });

    for (final (what, refuse) in <(String, void Function(bool))>[
      ('the list is refused', (on) => client.notesFeatureEnabled = !on),
      (
        'the sign-in has run out as it is read',
        (on) => client.whileRead = on
            ? () async => throw const SyncTerminalException(
                statusCode: 401,
                message: 'signed out',
              )
            : null,
      ),
    ]) {
      test('waits, and is not sent again, while $what', () async {
        await replyLost();
        refuse(true);
        await tryAgain();
        check(client.createNoteCalls).equals(1);
        check((await waiting()).single.status).equals(OutboxStatus.pending);
        refuse(false);
        await settle();
        check(client.createNoteCalls).equals(1);
      });
    }

    test(
      'known by its words only is not taken once it was written on',
      () async {
        await write(localId, 'Herons', 'Two by the weir');
        final dao = db.outboxDao;
        final found = (await dao.waitingCreations(OutboxKind.noteCreate))
            .single;
        await edit(text: 'Three');
        check(await dao.claimWaiting(found.seq, contentHash: found.contentHash))
            .isFalse();
        check(await dao.claimWaiting(found.seq)).isTrue();
      },
    );

    test(
      'whose text went into a copy does not send what the server had then',
      () async {
        await replyLost();
        await edit(text: 'Three');
        editThere();
        await pull();
        server
          ..tickNoteNs(_minuteNs)
          ..updateNote(onlyId(), {'data': jsonDecode(data('Five'))});
        await tryAgain();
        await pull();
        await settle();
        check(onServer())
            .unorderedEquals(['Herons: Five', 'Herons (conflict copy): Three']);
        check(await here()).unorderedEquals(onServer());
      },
    );

    for (final (what, text, kept) in [
      ('only there', null, ['Egrets: Four']),
      (
        'on both sides',
        'Three',
        ['Egrets: Four', 'Herons (conflict copy): Three'],
      ),
    ]) {
      test(
        'changed $what in the moment it was made keeps every text',
        () async {
          await replyLost();
          server.updateNote(onlyId(), {
            'title': 'Egrets',
            'data': jsonDecode(data('Four')),
          });
          if (text != null) await edit(text: text);
          await pull();
          await settle();
          check(onServer()).unorderedEquals(kept);
        },
      );
    }

    test(
      'whose first try arrived after all gets the picture of the second',
      () async {
        await replyLost(arrives: false);
        await store(localId, data: withPictures(['pier']));
        client.lost = (arrives: false);
        await tryAgain();
        server.createNote(
          title: 'Herons',
          data: jsonDecode(data('Two by the weir')) as Map<String, dynamic>,
          meta: {'conduit_id': localId},
        );
        await pull();
        await settle();
        check(jsonEncode(server.getNoteById(onlyId()))).contains('pier');
      },
    );

    test(
      'is looked for since its first try, however far syncs have come',
      () async {
        await replyLost(arrives: false);
        server.createNote(
          title: 'Herons',
          data: jsonDecode(data('Two by the weir')) as Map<String, dynamic>,
          meta: {'conduit_id': localId},
        );
        // A look that came too early, and a sync since.
        client.hidesNotes = true;
        await db.syncMetaDao.setNotesPullWatermark(_ns + _minuteNs);
        client.lost = (arrives: false);
        await tryAgain();
        client.hidesNotes = false;
        await settle();
        check(server.getNotes()).length.equals(1);
      },
    );

    test('pinned elsewhere is pinned here', () async {
      await replyLost();
      server.togglePinNote(onlyId());
      await pull();
      await settle();
      check((await db.select(db.notes).get()).single.isPinned).isTrue();
    });

    for (final (what, first, second, made, elsewhere, copy) in [
      (
        'renamed as the first try was',
        (title: 'Herons', data: jsonDecode(data('Two'))),
        (title: 'Herons, May', data: jsonDecode(data('Three'))),
        2,
        {'title': 'Herons'},
        'Herons, May (conflict copy): Three',
      ),
      (
        'given the title of the first try and a new text',
        (title: 'Herons', data: jsonDecode(data('Two'))),
        (title: 'Herons, May', data: jsonDecode(data('Three'))),
        2,
        {'title': 'Herons', 'data': jsonDecode(data('Four'))},
        'Herons, May (conflict copy): Three',
      ),
      (
        'given another picture',
        (title: 'Herons', data: withPictures([])),
        (title: 'Herons', data: withPictures(['weir'])),
        2,
        {
          'data': withPictures(['weir', 'pier']),
        },
        'Herons (conflict copy): Two by the weir',
      ),
      (
        'renamed, without the picture of the second try',
        (title: 'Herons', data: withPictures(['weir'])),
        (title: 'Herons', data: withPictures(['weir', 'pier'])),
        1,
        {'title': 'Egrets'},
        'Herons (conflict copy): Two by the weir',
      ),
    ]) {
      test('$what elsewhere, by whichever try it was made, stays so there, and '
          'what is here is kept in a copy', () async {
        await write(localId, 'Herons', '');
        await store(localId, title: first.title, data: first.data);
        client.lost = (arrives: false);
        await drainer.drain();
        await store(localId, title: second.title, data: second.data);
        client.lost = (arrives: made == 2);
        await tryAgain();
        if (made == 1) {
          server.createNote(
            title: first.title,
            data: Map<String, dynamic>.from(first.data as Map),
            meta: {'conduit_id': localId},
          );
        }
        final id = onlyId();
        server
          ..tickNoteNs(_minuteNs)
          ..updateNote(id, elsewhere);
        final there = server.getNoteById(id)!;
        final (title, saved) = (there['title'], jsonEncode(there['data']));
        await pull();
        await settle();

        final after = server.getNoteById(id)!;
        check(after['title']).equals(title);
        check(jsonEncode(after['data'])).equals(saved);
        check(onServer()).length.equals(2);
        check(onServer()).contains(copy);
        final kept = (await db.select(db.notes).get()).singleWhere(
          (note) => note.id != id,
        );
        check(jsonDecode(kept.data)).isA<Map>().deepEquals(second.data as Map);
      });
    }
  });
}
