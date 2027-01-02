import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

const _written = 1780000000 * 1000 * 1000 * 1000;

final class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 1780000000;
}

/// Refuses new notes, as Open WebUI does (403) with the notes switched off for
/// everyone, or while [refuses] alone for the note's own sake.
class _Refuses extends FakeSyncApiClient {
  _Refuses(super.server);

  var refuses = false;

  @override
  Future<Map<String, dynamic>> createNote({
    required String title,
    required Map<String, dynamic> data,
    Map<String, dynamic>? meta,
  }) {
    if (refuses || !notesFeatureEnabled) {
      createNoteCalls++;
      throw const SyncTerminalException(
        statusCode: 403,
        message: 'createNote forbidden',
      );
    }
    return super.createNote(title: title, data: data, meta: meta);
  }
}

/// The database of the account in charge.
final _inUse = NotifierProvider<_InUse, AppDatabase>(_InUse.new);

class _InUse extends Notifier<AppDatabase> {
  _InUse();

  @override
  AppDatabase build() => throw UnimplementedError();

  void switchTo(AppDatabase db) => state = db;
}

class _Starts extends _InUse {
  _Starts(this._db);

  final AppDatabase _db;

  @override
  AppDatabase build() => _db;
}

/// A note written offline that the server refuses as it is sent.
void main() {
  late AppDatabase db;
  late FakeOpenWebUiServer server;
  late _Refuses client;
  late Future<void> Function() sync;
  late void Function(AppDatabase db) switchTo;

  Future<void> write(AppDatabase db) => db.notesDao.insertLocalNoteWithCreateOp(
    note: NotesCompanion.insert(
      id: 'local:buoys',
      title: 'Buoy list',
      data: Value(
        jsonEncode({
          'content': {'md': 'Three buoys'},
        }),
      ),
      createdAt: _written,
      updatedAt: _written,
    ),
  );

  Future<void> start() async {
    db = AppDatabase(NativeDatabase.memory());
    server = FakeOpenWebUiServer();
    client = _Refuses(server);
    final container = ProviderContainer(
      overrides: [
        openWebUiStorageOpenOverrides().first,
        _inUse.overrideWith(() => _Starts(db)),
        appDatabaseProvider.overrideWith((ref) => ref.watch(_inUse)),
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
        syncClockProvider.overrideWithValue(_Clock()),
        isOnlineProvider.overrideWith((ref) => true),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
      ],
    );
    addTearDown(db.close);
    addTearDown(container.dispose);
    container.listen(syncEngineProvider, (_, _) {});
    sync = () async {
      await container
          .read(syncEngineProvider.notifier)
          .requestPull(reason: 'test');
    };
    switchTo = container.read(_inUse.notifier).switchTo;
    await write(db);
  }

  Future<List<String>> waiting() async => [
    for (final op in await db.select(db.outboxOps).get()) op.status,
  ];

  test('goes once the notes are switched on again', () {
    onFakeTime(() async {
      await start();
      client.notesFeatureEnabled = false;
      await sync();
      await sync();
      check(await waiting()).deepEquals([OutboxStatus.failed]);
      check(client.createNoteCalls).equals(1);

      client.notesFeatureEnabled = true;
      await sync();
      check(await waiting()).isEmpty();
      check(server.getNotes()).single['title'].equals('Buoy list');
      check(await db.notesDao.getNote('local:buoys')).isNull();
    });
  });

  test('goes later, too, where the device could not store that it is to go', () {
    onFakeTime(() async {
      await start();
      client.refuses = true;
      await sync();
      await db.customStatement(
        'CREATE TRIGGER full BEFORE UPDATE ON outbox_ops '
        "BEGIN SELECT RAISE(ABORT, 'full'); END",
      );
      await sync();
      check(client.createNoteCalls).equals(1);

      await db.customStatement('DROP TRIGGER full');
      client.refuses = false;
      await sync();
      check(await waiting()).isEmpty();
    });
  });

  test('of another account goes, too, though its place in the queue is that of '
      'one asked for before', () {
    onFakeTime(() async {
      await start();
      client.refuses = true;
      await sync();
      await sync();
      check(client.createNoteCalls).equals(2);

      db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      await write(db);
      switchTo(db);
      await sync();
      client.refuses = false;
      await sync();
      check(await waiting()).isEmpty();
    });
  });

  test('is not sent with every sync where the server refuses it alone', () {
    onFakeTime(() async {
      await start();
      client.refuses = true;
      for (var time = 0; time < 4; time++) {
        await sync();
      }
      check(client.createNoteCalls).equals(2);
      check(await waiting()).deepEquals([OutboxStatus.failed]);
    });
  });
}
