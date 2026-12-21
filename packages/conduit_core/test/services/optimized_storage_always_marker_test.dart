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
import 'package:hive_ce/hive.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late WorkerManager workers;
  late OptimizedStorageService storage;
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
      secureStorage: InMemorySecureKeyValueStore(),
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
}
