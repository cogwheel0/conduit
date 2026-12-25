/// What is written in an open note is stored at once, and sent when the note
/// has rested (#1856).
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/sync/sync_triggers.dart';
import 'package:conduit_core/testing.dart';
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
  Future<void> write(_App app, AppDatabase db, String md) async {
    await durableUpdateNote(
      app.container,
      db,
      id: 'n1',
      title: 'Herons',
      data: {
        'content': {'json': null, 'html': '', 'md': md},
      },
      seen: NoteSeen(title: 'Herons', text: await _stored(db)),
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
    check(app.client.updateNoteCalls).equals(0);
    await seconds(5);
    check(app.client.updateNoteCalls).equals(1);
    check(_onServer(app)).equals('Two and three');
  });

  noteTest('while somebody writes on, it is sent every thirty seconds', (
    db,
    open,
    _,
  ) async {
    final app = open();
    for (var at = 0; at < 90; at += 2) {
      await write(app, db, 'Written at $at');
      await seconds(2);
    }
    check(app.client.updateNoteCalls)
      ..isGreaterOrEqual(2)
      ..isLessOrEqual(3);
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
