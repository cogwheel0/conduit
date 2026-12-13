import 'dart:io';

import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import 'support/core.dart';

final class _Engine extends SyncEngine {
  final pulls = <AppDatabase>[];

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<PullResult?> requestPull({required String reason}) async {
    if (canSync) pulls.add(ref.read(appDatabaseProvider)!);
    return null;
  }
}

void main() {
  test('restore and switch catch up once the certified database and client are ready', () async {
    final dir = Directory.systemTemp.createTempSync('certification-test');
    addTearDown(() => dir.delete(recursive: true));
    final engine = _Engine();
    AppDatabase? database;
    SyncApiClient? client = FakeSyncApiClient(FakeOpenWebUiServer());
    final runtime = await startTestCore(
      dir,
      overrides: [
        appDatabaseProvider.overrideWith((ref) => database),
        syncApiClientProvider.overrideWith((ref) => client),
        isAuthenticatedProvider2.overrideWith((ref) => true),
        syncEngineProvider.overrideWith(() => engine),
      ],
    );
    final first = AppDatabase(NativeDatabase.memory());
    addTearDown(first.close);
    final second = AppDatabase(NativeDatabase.memory());
    addTearDown(second.close);
    addTearDown(runtime.dispose);
    final container = runtime.container;
    final certified = container.read(hostPostCertificationSyncProvider);
    certified();
    certified();
    await pumpEventQueue();
    expect(engine.pulls, isEmpty);
    database = first;
    container.invalidate(appDatabaseProvider);
    await pumpEventQueue();
    expect(engine.pulls, [first]);

    client = null;
    database = second;
    container.invalidate(syncApiClientProvider);
    container.invalidate(appDatabaseProvider);
    certified();
    await pumpEventQueue();
    expect(engine.pulls, [first]);
    client = FakeSyncApiClient(FakeOpenWebUiServer());
    container.invalidate(syncApiClientProvider);
    await pumpEventQueue();
    expect(engine.pulls, [first, second]);
  });
}
