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
  for (final refuses in ['the database', 'the preferences']) {
    test('what is kept of the person signed in goes also where $refuses '
        'can not be cleared, which is told', () async {
      final preferences = refuses == 'the preferences';
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore(),
        writeInterceptor: (_, _, value) async =>
            preferences && value == null ? false : null,
      );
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
        databaseAccess: () =>
            preferences ? null : throw StateError('The database is locked.'),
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
      check(storage.getLocalTransportOptionsSync() == null)
          .equals(!preferences);
      check(boxes.caches.get(HiveStoreKeys.localUser)).isNull();
    });
  }
}
