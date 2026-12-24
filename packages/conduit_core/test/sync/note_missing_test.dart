import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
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

/// A note the server lists and then answers 404 for: a proxy can, for a
/// moment. As `pull_sync_missing_chat_test.dart` has it for chats.
void main() {
  late AppDatabase db;
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late _Clock clock;
  late Future<void> Function() pull;

  void start() {
    db = AppDatabase(NativeDatabase.memory());
    server = FakeOpenWebUiServer();
    clock = _Clock();
    client = FakeSyncApiClient(server);
    for (final (id, at) in [('herons', 1), ('egrets', 2)]) {
      server.seedNote(
        id: id,
        title: id,
        data: {
          'content': {'md': id},
        },
        createdAt: at * _minute,
        updatedAt: at * _minute,
      );
    }
    client.nullNoteIds.add('herons');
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

  Future<Set<String>> stored() async => {
    for (final row in await db.select(db.notes).get()) row.id,
  };
  Future<int> date() => db.syncMetaDao.getNotesPullWatermark();

  void run(String name, Future<void> Function() body) => test(name, () {
    onFakeTime(() async {
      start();
      await body();
    });
  });

  run('is read again by the next sync, though a newer one was stored', () async {
    await pull();
    check(await stored()).deepEquals({'egrets'});
    client.nullNoteIds.clear();
    await pull();
    check(await stored()).deepEquals({'herons', 'egrets'});
    check(await date()).equals(2 * _minute);
  });

  run('holds the date of the sync once when it stays missing', () async {
    await pull();
    check(await date()).equals(0);
    await pull();
    check(await date()).equals(2 * _minute);
    final asked = client.noteFetchStarts.length;
    await pull();
    check(client.noteFetchStarts.skip(asked)).not((it) => it.contains('herons'));
  });

  run('does not put off the look for deleted ones that is due by the second '
      'sync, for chats either', () async {
    for (final id in ['terns', 'gulls']) {
      server.seedChat(
        id: id,
        blob: {'title': id},
        createdAt: 100,
        updatedAt: 100,
      );
    }
    client.nullChatIds.add('terns');
    await pull();
    server
      ..deleteNote('egrets')
      ..deleteChat('gulls');
    clock.now += const Duration(hours: 25).inSeconds;
    await pull();
    check(await stored()).isEmpty();
    check(await db.select(db.chats).get()).isEmpty();
  });
}
