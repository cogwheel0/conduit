import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/saved_servers_always_marker.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:fake_async/fake_async.dart';
import 'package:hive_ce/hive.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late WorkerManager workers;
  late OptimizedStorageService storage;
  late InMemorySecureKeyValueStore secure;
  var markerWritesFail = false;

  setUp(() async {
    markerWritesFail = false;
    SavedServersAlwaysMarker.debugReset();
    PreferencesStore.debugOverride(
      InMemoryKeyValueStore(),
      writeInterceptor: (_, key, _) async =>
          markerWritesFail &&
              key == SavedServersAlwaysMarker.keyOf(SavedServerList.openWebUi)
          ? false
          : null,
    );
    directory = await Directory.systemTemp.createTemp('always-marker-storage');
    Hive.init(directory.path);
    workers = WorkerManager(maxConcurrentTasks: 1);
    storage = OptimizedStorageService(
      secureStorage: secure = InMemorySecureKeyValueStore(),
      boxes: HiveBoxes(
        preferences: await Hive.openBox<dynamic>(HiveBoxNames.preferences),
        caches: await Hive.openBox<dynamic>(HiveBoxNames.caches),
        attachmentQueue: await Hive.openBox<dynamic>(
          HiveBoxNames.attachmentQueue,
        ),
        metadata: await Hive.openBox<dynamic>(HiveBoxNames.metadata),
      ),
      workerManager: workers,
    );
  });

  tearDown(() async {
    workers.dispose();
    PreferencesStore.debugReset();
    SavedServersAlwaysMarker.debugReset();
    await Hive.close();
    await directory.delete(recursive: true);
  });

  const lab = ServerConfig(
    id: 'lab',
    name: 'Lab',
    url: 'https://ai.harbor.test',
    tailscaleRouting: ServerTailscaleRouting.always,
  );

  test('saving an Always server is refused when its marker cannot be '
      'raised', () async {
    markerWritesFail = true;
    await check(storage.saveServerConfigs([lab])).throws<StateError>();
  });

  test('a sign-out that keeps server details keeps an Always server when '
      'its marker cannot be raised: that write is never refused', () async {
    await storage.saveServerConfigs([lab]);
    markerWritesFail = true;

    final cleared = await storage.clearAllIf(
      canClear: () => true,
      preserveServerDetails: true,
    );

    check(cleared).isTrue();
    check(await storage.getServerConfigs()).single
        .has((it) => it.tailscaleRouting, 'routing')
        .equals(ServerTailscaleRouting.always);
  });

  // #1864: an Open WebUI list found empty while its marker says yes is read
  // again from the secure store, not from what storage cached of the first
  // read: the hold ends when the registry is there after all, or when the
  // second read finds none either.
  group('the saved-server list sync over real storage, Open WebUI found '
      'empty under yes:', () {
    for (final appears in [true, false]) {
      test(
        appears
            ? 'the registry is read again from the store, and found'
            : 'the registry is read again from the store, and still gone',
        () {
          fakeAsync((time) {
            PreferencesStore.instance.setBool(
              SavedServersAlwaysMarker.keyOf(SavedServerList.openWebUi),
              true,
            );
            final router = TailscaleRouter()
              ..updateState(
                config: const TailscaleConfig(enabled: true),
                status: const TailscaleStatus(
                  state: TailscaleConnectionState.needsLogin,
                ),
              );
            final container = ProviderContainer(
              overrides: [
                optimizedStorageServiceProvider.overrideWithValue(storage),
                tailscaleRouterProvider.overrideWithValue(router),
                libreChatRegistryProvider.overrideWith(_Registry.new),
                directConnectionProfilesProvider.overrideWith(_Profiles.new),
                hermesConnectionsProvider.overrideWithValue(const []),
              ],
            );
            addTearDown(container.dispose);
            container.listen(tailscaleServerOverridesSyncProvider, (_, _) {});
            final elsewhere = Uri.parse('https://pictures.example.org/');
            time.elapse(Duration.zero);
            check(router.decide(elsewhere, waited: true))
                .isA<TailscaleRefusedRoute>();

            if (appears) {
              secure.write(
                key: 'openwebui_registry_v1',
                value: OpenWebUiRegistry.empty.mergeServerConfigs([
                  lab,
                ]).encode(),
              );
            }
            time.elapse(const Duration(seconds: 5));
            final route = check(router.decide(elsewhere, waited: true));
            appears
                ? route.isA<TailscaleDirectRoute>()
                : route.isA<TailscaleRefusedRoute>();
            if (appears) {
              check(
                    router.decide(
                      Uri.parse('https://ai.harbor.test/'),
                      waited: true,
                    ),
                  )
                  .isA<TailscaleRefusedRoute>()
                  .has((it) => it.always, 'always')
                  .isTrue();
            } else {
              // Read again from the store and still gone: null may be an
              // unreadable store, so the hold and the marker stay.
              check(
                PreferencesStore.getBool(
                  SavedServersAlwaysMarker.keyOf(SavedServerList.openWebUi),
                ),
              ).equals(true);
            }
          });
        },
      );
    }
  });
}

final class _Registry extends LibreChatRegistryController {
  @override
  Future<LibreChatRegistry> build() async => const LibreChatRegistry();
}

final class _Profiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}
