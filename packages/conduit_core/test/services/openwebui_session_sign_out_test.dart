import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:hive_ce/hive.dart';
import 'package:test/test.dart';

import '../support/openwebui_session_tokens.dart';

/// A sign-out goes with the token it began with; Open WebUI 0.14.2 may have
/// renewed that session's token in the live slots since.
void main() {
  late Directory tempDir;
  late WorkerManager workerManager;
  late OptimizedStorageService storage;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('session-sign-out-test');
    Hive.init(tempDir.path);
    final boxes = HiveBoxes(
      preferences: await Hive.openBox<dynamic>(HiveBoxNames.preferences),
      caches: await Hive.openBox<dynamic>(HiveBoxNames.caches),
      attachmentQueue: await Hive.openBox<dynamic>(
        HiveBoxNames.attachmentQueue,
      ),
      metadata: await Hive.openBox<dynamic>(HiveBoxNames.metadata),
    );
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
    workerManager = WorkerManager(maxConcurrentTasks: 1);
    storage = OptimizedStorageService(
      secureStorage: InMemorySecureKeyValueStore(),
      boxes: boxes,
      workerManager: workerManager,
    );
  });

  tearDown(() async {
    workerManager.dispose();
    PreferencesStore.debugReset();
    await Hive.close();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('a token renewed since the sign-out began is that session, and goes; '
      'another session there stays', () async {
    final began = sessionToken(user: 'user-a', session: 'session-a', exp: 1);
    for (final (held, goes) in [
      (sessionToken(user: 'user-a', session: 'session-a', exp: 2), true),
      (sessionToken(user: 'user-a', session: 'session-b', exp: 2), false),
    ]) {
      await storage.saveServerConfigs([
        const ServerConfig(id: 'a', name: 'Chat', url: 'https://chat.example'),
      ]);
      await storage.setActiveServerId('a');
      await storage.saveAuthToken(held);

      final result = await storage.signOutSession(
        accountId: 'a',
        token: began,
        // Found by its token or not at all, as the sign-out path asks.
        byIdIfNotFound: false,
        newerSessionCommitted: () => false,
        markIncomplete: () async => true,
        retireMarker: () async => true,
      );

      check(result.error).isNull();
      check(await storage.getAuthTokenStrict()).equals(goes ? null : held);
    }
  });
}
