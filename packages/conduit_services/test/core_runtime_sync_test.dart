import 'dart:io';

import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesConfigProvider;
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart'
    show tailscaleReadyProvider;
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/ports/key_value_store.dart';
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

  test('the start clears what is unsent for Hermes connections that are gone, '
      'in an account opened later too', () async {
    final dir = Directory.systemTemp.createTempSync('gone-drafts-test');
    addTearDown(() => dir.delete(recursive: true));
    final open = NotifierProvider<_Flag, bool>(_Flag.new);
    final account = AppDatabase(NativeDatabase.memory());
    addTearDown(account.close);
    const gone = 'new:hermes:0f0f:';
    await account.composerDraftsDao.saveDraft(
      scope: gone,
      chatId: '',
      content: 'Half a thought',
      updatedAt: 1,
    );
    final runtime = await startTestCore(
      dir,
      preferences: InMemoryKeyValueStore(<String, Object?>{
        PreferenceKeys.hermesConnections: HermesConnectionsDocument(
          connections: const [],
        ).encode(),
      }),
      overrides: [
        appDatabaseProvider.overrideWith(
          (ref) => ref.watch(open) ? account : null,
        ),
      ],
    );
    addTearDown(runtime.dispose);
    await pumpEventQueue();
    final drafts = account.composerDraftsDao;
    expect(await drafts.readDraft(gone, ''), isNotNull);

    runtime.container.read(open.notifier).value = true;
    await pumpEventQueue();
    // It looks there first, and then takes its turn.
    await drafts.hermesIdentities();
    await pumpEventQueue();
    // In turn with the changes of connections, so this one is after it.
    await runtime.container
        .read(hermesConfigProvider.notifier)
        .setEnabled(false);
    expect(await drafts.readDraft(gone, ''), isNull);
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
