import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/socket_transport_availability.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:hive_ce/hive.dart';
import 'package:test/test.dart';

void main() {
  test('what is kept of the person signed in goes also where the database '
      'refuses, which is told', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final directory = Directory.systemTemp.createTempSync('user-cache');
    addTearDown(() => directory.deleteSync(recursive: true));
    Hive.init(directory.path);
    addTearDown(Hive.close);
    final workers = WorkerManager(maxConcurrentTasks: 1);
    addTearDown(workers.dispose);
    Future<Box<dynamic>> box(String name) => Hive.openBox<dynamic>(name);
    final boxes = HiveBoxes(
      preferences: await box(HiveBoxNames.preferences),
      caches: await box(HiveBoxNames.caches),
      attachmentQueue: await box(HiveBoxNames.attachmentQueue),
      metadata: await box(HiveBoxNames.metadata),
    );
    final storage = OptimizedStorageService(
      secureStorage: InMemorySecureKeyValueStore(),
      boxes: boxes,
      workerManager: workers,
      databaseAccess: () => throw StateError('The database is locked.'),
    );
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'owui');
    await storage.saveLocalTransportOptions(
      const SocketTransportAvailability(
        allowPolling: true,
        allowWebsocketOnly: false,
      ),
    );
    await boxes.caches.put(HiveStoreKeys.localUser, 'kept by an old version');
    check(storage.getLocalTransportOptionsSync()).isNotNull();

    await check(storage.clearUserScopedAuthData()).throws<StateError>();
    check(storage.getLocalTransportOptionsSync()).isNull();
    check(boxes.caches.get(HiveStoreKeys.localUser)).isNull();
  });
}
