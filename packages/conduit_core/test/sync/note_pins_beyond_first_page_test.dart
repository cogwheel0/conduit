import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

const _minute = 60 * 1000 * 1000 * 1000;

final class _Clock implements SyncClock {
  int now = 1780000000;
  @override
  int nowEpochSeconds() => now;
}

final class _Said implements LogSink {
  final said = <String>[];

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) => said.add(message);
}

/// Pinning moves no date, and the sync reads no more pages than it needs: it asks for
/// the pins of the notes further down by themselves.
void main() {
  late AppDatabase db;
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late _Clock clock;
  late Future<void> Function() pull;

  void start(int notes, {required bool namesPins}) {
    db = AppDatabase(NativeDatabase.memory());
    server = FakeOpenWebUiServer();
    clock = _Clock();
    client = FakeSyncApiClient(server)..noteListNamesPins = namesPins;
    for (var at = 1; at <= notes; at++) {
      server.seedNote(
        id: 'note-$at',
        title: 'Note $at',
        data: {
          'content': {'md': 'Note $at'},
        },
        createdAt: at * _minute,
        updatedAt: at * _minute,
      );
    }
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
        syncApiClientProvider.overrideWith((ref) => client),
        syncClockProvider.overrideWithValue(clock),
        isOnlineProvider.overrideWith((ref) => true),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
      ],
    );
    addTearDown(db.close);
    addTearDown(container.dispose);
    container.listen(syncEngineProvider, (_, _) {});
    pull = () async {
      final result = await container
          .read(syncEngineProvider.notifier)
          .requestPull(reason: 'test');
      check(result).isNotNull().has((r) => r.success, 'success').isTrue();
    };
  }

  Future<bool> pinned(String id) async =>
      (await db.notesDao.getNote(id))!.isPinned;

  void run(
    String name,
    Future<void> Function() body, {
    int notes = FakeOpenWebUiServer.notePageSize + 10,
    bool namesPins = true,
  }) => test(name, () {
    onFakeTime(() async {
      start(notes, namesPins: namesPins);
      await pull();
      await body();
    });
  });

  run('a pin set or taken off elsewhere comes also for the oldest note', () async {
    for (final on in [true, false]) {
      server.togglePinNote('note-1');
      await pull();
      check(client.noteListPages.last).equals(1);
      check(await pinned('note-1')).equals(on);
    }
  });

  run('a pin pressed here and still to be sent stays', () async {
    client.failNoteWriteIds.add('note-1');
    await db.notesDao.pinNoteWithOutbox('note-1', desiredPinned: true);
    await pull();
    check(await pinned('note-1')).isTrue();
  });

  run('pins that could not be asked for stay, and the sync goes on', () async {
    server.togglePinNote('note-1');
    await pull();
    server.togglePinNote('note-1');
    client.failPinnedNotes = true;
    final log = _Said();
    DebugLogger.sink = log;
    addTearDown(() => DebugLogger.sink = const NullLogSink());
    await pull();
    check(await pinned('note-1')).isTrue();
    check(
      log.said.where((said) => said.contains(RegExp('pinned-list|note-pull'))),
    ).single.contains('[sync/notes] pinned-list-failed');
  });

  run('a server whose list names no pins is never asked for them', () async {
    await pull();
    check(client.noteListPages).contains(2);
    check(client.pinnedNoteRequests).equals(0);
  }, namesPins: false);

  run('where one page has every note, nothing more is asked', () async {
    await pull();
    check(client.pinnedNoteRequests).equals(0);
  }, notes: 3);
}
