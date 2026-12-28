/// What is written in an open note is stored at once, and sent when the note
/// has rested (#1856).
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/outbox_timed_deferral.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/sync/sync_triggers.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';

class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => clock.now().millisecondsSinceEpoch ~/ 1000;
}

class _Lifecycle implements AppLifecyclePort {
  @override
  AppLifecyclePhase? current = AppLifecyclePhase.resumed;

  @override
  Stream<AppLifecyclePhase> get changes => _changes.stream;
  final _changes = StreamController<AppLifecyclePhase>.broadcast();

  void go(AppLifecyclePhase phase) => _changes.add(current = phase);
}

typedef _App = ({
  ProviderContainer container,
  SyncEngine engine,
  FakeSyncApiClient client,
});

void main() {
  void noteTest(
    String name,
    Future<void> Function(
      AppDatabase db,
      _App Function() open,
      _Lifecycle lifecycle,
    )
    body,
  ) => test(
    name,
    () => onFakeTime(() async {
      final db = AppDatabase(NativeDatabase.memory());
      final server = FakeOpenWebUiServer();
      final lifecycle = _Lifecycle();
      final opened = <ProviderContainer>[];
      try {
        server.seedNote(
          id: 'n1',
          title: 'Herons',
          data: {
            'content': {'json': null, 'html': '', 'md': 'One'},
          },
          createdAt: 1,
          updatedAt: 1,
          extra: {'user_id': FakeOpenWebUiServer.userId, 'write_access': true},
        );
        await db.notesDao.mergeServerNote(
          serverRaw: server.getNoteById('n1')!,
          readerId: FakeOpenWebUiServer.userId,
        );
        await body(db, () {
          final client = FakeSyncApiClient(server);
          final container = ProviderContainer(
            overrides: [
              ...openWebUiStorageOpenOverrides(database: db),
              isAuthenticatedProvider2.overrideWithValue(true),
              reviewerModeProvider.overrideWithValue(false),
              currentUserProvider2.overrideWithValue(
                const User(
                  id: FakeOpenWebUiServer.userId,
                  username: 'ada',
                  email: 'ada@example.test',
                  role: 'user',
                ),
              ),
              socketServiceProvider.overrideWithValue(null),
              syncApiClientProvider.overrideWith((ref) => client),
              syncClockProvider.overrideWithValue(_Clock()),
              isOnlineProvider.overrideWith((ref) => true),
              appLifecycleProvider.overrideWithValue(lifecycle),
              legacyConversationCachePurgerProvider.overrideWith(
                (ref) => () async {},
              ),
            ],
          );
          opened.add(container);
          container.listen(syncEngineProvider, (_, _) {});
          return (
            container: container,
            engine: container.read(syncEngineProvider.notifier),
            client: client,
          );
        }, lifecycle);
      } finally {
        for (final container in opened) {
          container.dispose();
        }
        await Future<void>.delayed(Duration.zero);
        await db.close();
      }
    }),
  );

  Future<void> seconds(int n) => Future<void>.delayed(Duration(seconds: n));

  /// The save of an open editor.
  Future<void> write(
    _App app,
    AppDatabase db,
    String md, {
    String? shown,
  }) async {
    await durableUpdateNote(
      app.container,
      db,
      id: 'n1',
      title: 'Herons',
      data: {
        'content': {'json': null, 'html': '', 'md': md},
      },
      seen: NoteSeen(title: 'Herons', text: shown ?? await _stored(db)),
    );
  }

  noteTest('a note is sent once it was left alone for five seconds', (
    db,
    open,
    _,
  ) async {
    final app = open();
    for (final md in ['Two', 'Two and', 'Two and three']) {
      await write(app, db, md);
      await seconds(2);
      check(await _stored(db)).equals(md);
    }
    // Two seconds after the last words, then four, then six.
    check(app.client.updateNoteCalls).equals(0);
    await seconds(2);
    check(app.client.updateNoteCalls).equals(0);
    await seconds(2);
    check(app.client.updateNoteCalls).equals(1);
    check(_onServer(app)).equals('Two and three');
  });

  noteTest('while somebody writes on, it is sent every thirty seconds', (
    db,
    open,
    _,
  ) async {
    final app = open();
    final sent = <int>[];
    for (var at = 0; at < 90; at += 2) {
      await write(app, db, 'Written at $at');
      await seconds(2);
      if (app.client.updateNoteCalls > sent.length) sent.add(at + 2);
    }
    // Thirty seconds after the first words that waited, seen at the next.
    check(sent).deepEquals([32, 64]);
    await seconds(6);
    check(_onServer(app)).equals('Written at 88');
  });

  noteTest('leaving it sends it at once', (db, open, _) async {
    final app = open();
    await write(app, db, 'Two');
    await seconds(1);
    check(app.client.updateNoteCalls).equals(0);
    await sendRestingNotes(app.container);
    check(app.client.updateNoteCalls).equals(1);
    await sendRestingNotes(app.container);
    await seconds(40);
    check(app.client.updateNoteCalls).equals(1);
  });

  noteTest('an app that leaves the screen sends it at once', (
    db,
    open,
    lifecycle,
  ) async {
    final app = open();
    app.container.listen(syncTriggersProvider, (_, _) {});
    await seconds(10);
    await write(app, db, 'Two');
    lifecycle.go(AppLifecyclePhase.inactive);
    await seconds(1);
    check(app.client.updateNoteCalls).equals(0);
    lifecycle.go(AppLifecyclePhase.hidden);
    await seconds(1);
    check(app.client.updateNoteCalls).equals(1);
  });

  noteTest('an app that is not on screen does not wait', (
    db,
    open,
    lifecycle,
  ) async {
    final app = open();
    lifecycle.current = AppLifecyclePhase.paused;
    await write(app, db, 'Two');
    await seconds(1);
    check(app.client.updateNoteCalls).equals(1);
  });

  noteTest('nor does what is stored only once the app has left the screen', (
    db,
    open,
    lifecycle,
  ) async {
    final app = open();
    app.container.listen(syncTriggersProvider, (_, _) {});
    await seconds(10);
    final gate = Completer<void>();
    final holds = app.container
        .read(noteLocksProvider)
        .runExclusive('n1', () => gate.future);
    final writes = write(app, db, 'Two');
    await seconds(1);
    lifecycle.go(AppLifecyclePhase.hidden);
    await seconds(1);
    gate.complete();
    await holds;
    await writes;
    await seconds(1);
    check(_onServer(app)).equals('Two');
  });

  /// 'Two here' written in the open note, and 'Two there' on the server before
  /// it is sent.
  Future<_App> overlap(AppDatabase db, _App Function() open) async {
    final app = open();
    await write(app, db, 'Two here');
    app.client.server
      ..tickNoteNs()
      ..updateNote('n1', {
        'title': 'Herons',
        'data': {
          'content': {'json': null, 'html': '', 'md': 'Two there'},
        },
      });
    return app;
  }

  /// The conflict copies on the server, and here.
  Future<(List<String>, List<String>)> copies(_App app, AppDatabase db) async {
    final here = [
      for (final note in await db.select(db.notes).get())
        if (note.isConflictCopy) note,
    ];
    String text(Map<String, dynamic> data) =>
        notePageMarkdown(data, kNoteMainPageId);
    return (
      [
        for (final note in here)
          if (app.client.server.getNoteById(note.id) case final there?)
            text(there['data'] as Map<String, dynamic>),
      ],
      [for (final note in here) text(decodeNoteData(note.data))],
    );
  }

  noteTest('an overlap in the open note leaves one copy, though it is written '
      'on for ten seconds and closed', (db, open, _) async {
    final app = await overlap(db, open);
    await seconds(6);
    check(await _stored(db)).equals('Two there');
    final (sent, kept) = await copies(app, db);
    check(sent).isEmpty();
    check(kept).deepEquals(['Two here']);

    var shown = 'Two here';
    for (var at = 0; at < 10; at += 2) {
      final next = '$shown, $at';
      await write(app, db, next, shown: shown);
      shown = next;
      await seconds(2);
    }
    await sendRestingNotes(app.container);
    await seconds(1);

    check(_onServer(app)).equals('Two here, 0, 2, 4, 6, 8');
    final (there, here) = await copies(app, db);
    check(there).deepEquals(['Two there']);
    check(here).deepEquals(['Two there']);
  });

  noteTest('a copy waits thirty seconds at most', (db, open, _) async {
    final app = await overlap(db, open);
    await seconds(33);
    check((await copies(app, db)).$1).isEmpty();
    await seconds(4);
    check((await copies(app, db)).$1).deepEquals(['Two here']);
  });

  noteTest('a copy that waits goes no later than its note, however long that '
      'is written on in', (db, open, _) async {
    final app = await overlap(db, open);
    await seconds(6);
    var shown = 'Two here';
    for (var at = 0; at < 8; at += 2) {
      await write(app, db, '$shown, $at', shown: shown);
      shown = '$shown, $at';
      await seconds(2);
    }
    check((await copies(app, db)).$1).deepEquals(['Two there']);
  });

  for (final (what, leave)
      in <(String, Future<void> Function(_App, _Lifecycle))>[
        ('the note is left', (app, _) => sendRestingNotes(app.container)),
        (
          'the app leaves the screen',
          (_, lifecycle) async {
            lifecycle.go(AppLifecyclePhase.hidden);
          },
        ),
      ]) {
    for (final met in [false, true]) {
      noteTest('a copy goes at once when $what '
          '${met ? 'after' : 'before'} the overlap is met', (
        db,
        open,
        lifecycle,
      ) async {
        final app = await overlap(db, open);
        app.container.listen(syncTriggersProvider, (_, _) {});
        if (met) {
          await seconds(6);
          check((await copies(app, db)).$1).isEmpty();
        }
        await leave(app, lifecycle);
        await seconds(1);
        check((await copies(app, db)).$1).deepEquals(['Two here']);
      });
    }
  }

  noteTest('a copy goes at once when it is opened', (db, open, _) async {
    final app = await overlap(db, open);
    await seconds(6);
    final copy = (await db.select(db.notes).get()).firstWhere(
      (note) => note.isConflictCopy,
    );
    await app.container.read(noteByIdProvider(copy.id).future);
    await seconds(1);
    check((await copies(app, db)).$1).deepEquals(['Two here']);
  });

  noteTest('an app that was killed sends it at the next start', (
    db,
    open,
    _,
  ) async {
    final first = open();
    await write(first, db, 'Two');
    first.container.dispose();
    await seconds(60);
    check(first.client.updateNoteCalls).equals(0);

    final next = open();
    await next.engine.drainOutbox();
    check(next.client.updateNoteCalls).equals(1);
    check(_onServer(next)).equals('Two');
  });

  noteTest('a save beside an update whose push was cut short is stored, and '
      'waits as any other', (db, open, _) async {
    final app = open();
    await write(app, db, 'Two');
    // The queue takes back what the last run left under way, once.
    await seconds(1);
    await db
        .update(db.outboxOps)
        .write(const OutboxOpsCompanion(status: Value(OutboxStatus.inFlight)));
    await write(app, db, 'Two and three');
    await db.outboxDao.resetInFlightToPending();
    check(await db.select(db.outboxOps).get()).length.equals(2);

    await write(app, db, 'Two and three and four');
    check(await _stored(db)).equals('Two and three and four');
    await seconds(6);
    check(_onServer(app)).equals('Two and three and four');
    check(await db.select(db.outboxOps).get()).isEmpty();
  });

  for (final (what, kind, then) in [
    (
      'a pin given up',
      OutboxKind.notePin,
      const OutboxOpsCompanion(status: Value(OutboxStatus.failed)),
    ),
    (
      'tried again later',
      OutboxKind.noteUpdate,
      const OutboxOpsCompanion(
        status: Value(OutboxStatus.pending),
        attempts: Value(1),
        lastError: Value('refused'),
        nextAttemptAt: Value(1 << 40),
      ),
    ),
    (
      'a pin that waits offline',
      OutboxKind.notePin,
      const OutboxOpsCompanion(
        status: Value(OutboxStatus.pending),
        lastError: Value('offline'),
        nextAttemptAt: Value(1 << 40),
      ),
    ),
  ]) {
    noteTest('an update behind one that is $what wakes nothing by itself', (
      db,
      open,
      _,
    ) async {
      final app = open();
      await write(app, db, 'Two');
      await seconds(1);
      final first = (await db.select(db.outboxOps).get()).single;
      Future<void> put(OutboxOpsCompanion as) => (db.update(
        db.outboxOps,
      )..where((t) => t.seq.equals(first.seq))).write(as);
      await put(const OutboxOpsCompanion(status: Value(OutboxStatus.inFlight)));
      await write(app, db, 'Two and three');
      check(await db.outboxDao.earliestTimedDeferral()).isNotNull();
      await put(then.copyWith(kind: Value(kind.name)));
      check(await db.outboxDao.earliestTimedDeferral()).isNull();
    });
  }

  noteTest('an update behind one that is given up goes at its time', (
    db,
    open,
    _,
  ) async {
    final app = open();
    await write(app, db, 'Two');
    await seconds(1);
    await db
        .update(db.outboxOps)
        .write(const OutboxOpsCompanion(status: Value(OutboxStatus.failed)));
    await write(app, db, 'Two and three');
    await seconds(6);
    check(_onServer(app)).equals('Two and three');
    check(await db.select(db.outboxOps).get()).isEmpty();
  });

  noteTest('one that failed keeps the time of its next try', (
    db,
    open,
    _,
  ) async {
    final app = open();
    app.client.failNoteWriteIds.add('n1');
    await write(app, db, 'Two');
    await seconds(6);
    check(app.client.updateNoteCalls).equals(1);
    final due = (await db.select(db.outboxOps).get()).single.nextAttemptAt;
    await write(app, db, 'Two and three');
    check((await db.select(db.outboxOps).get()).single.nextAttemptAt)
        .equals(due);
  });
}

Future<String> _stored(AppDatabase db) async => notePageMarkdown(
  decodeNoteData((await db.notesDao.getNote('n1'))!.data),
  kNoteMainPageId,
);

String _onServer(_App app) => notePageMarkdown(
  app.client.server.getNoteById('n1')!['data'] as Map<String, dynamic>,
  kNoteMainPageId,
);
