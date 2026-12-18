import 'dart:io';

import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart'
    show tailscaleReadyProvider;
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';

final class _Engine extends SyncEngine {
  final pulls = <AppDatabase>[];
  final asked = <String>[];

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<PullResult?> requestPull({required String reason}) async {
    asked.add('pull:$reason');
    if (canSync) pulls.add(ref.read(appDatabaseProvider)!);
    return null;
  }

  @override
  Future<void> drainNow() async => asked.add('drain-now');

  @override
  Future<void> drainAfterTailscaleReady() async =>
      asked.add('drain-after-tailscale');
}

final class _Flag extends Notifier<bool> {
  @override
  bool build() => false;

  set value(bool next) => state = next;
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

  // #1860: the chat list a refusal kept from refreshing, and the sends it
  // held, once inbuilt Tailscale is ready.
  test('Tailscale becoming ready pulls the chat list and sends what its '
      'refusal held', () async {
    final dir = Directory.systemTemp.createTempSync('tailscale-ready-test');
    addTearDown(() => dir.delete(recursive: true));
    final engine = _Engine();
    final ready = NotifierProvider<_Flag, bool>(_Flag.new);
    final runtime = await startTestCore(
      dir,
      overrides: [
        tailscaleReadyProvider.overrideWith((ref) => ref.watch(ready)),
        syncEngineProvider.overrideWith(() => engine),
      ],
    );
    addTearDown(runtime.dispose);
    await pumpEventQueue();
    engine.asked.clear();

    runtime.container.read(ready.notifier).value = true;
    await pumpEventQueue();

    expect(engine.asked, ['pull:tailscale-ready', 'drain-after-tailscale']);
  });
}
