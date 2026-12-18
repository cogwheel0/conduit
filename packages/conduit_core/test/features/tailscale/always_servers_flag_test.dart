/// Each saved-server list says, in a flag beside it, whether it holds a
/// server set to Always use Tailscale (#1860): turned to yes before such a
/// list is written, and kept in step by every read.
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/services/direct_connection_profile_store.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_registry_store.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/always_servers_flag.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/secure_credential_storage.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:drift/native.dart';
import 'package:hive_ce/hive.dart';
import 'package:test/test.dart';

/// Notes, at each write that stores the list, what its flag said.
final class _Recording extends InMemorySecureKeyValueStore {
  _Recording(this.flag, this.marker);

  final AlwaysServersFlag flag;

  /// Found in a written value that is the list.
  final String marker;
  final List<bool> flagAtWrite = [];

  @override
  Future<void> write({required String key, required String? value}) {
    if (value != null && value.contains(marker)) {
      flagAtWrite.add(flag.mayHoldAlways);
    }
    return super.write(key: key, value: value);
  }
}

void main() {
  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    // Every list starts known to hold no Always server.
    for (final list in SavedServerList.values) {
      await AlwaysServersFlag(list).reading(() async => 0, (_) => false);
    }
    await pumpEventQueue();
    for (final list in SavedServerList.values) {
      check(AlwaysServersFlag(list).mayHoldAlways).isFalse();
    }
  });
  tearDown(PreferencesStore.debugReset);

  Future<OptimizedStorageService> storageOver(
    SecureKeyValueStore secure,
  ) async {
    final dir = await Directory.systemTemp.createTemp('always-flag');
    addTearDown(() => dir.delete(recursive: true));
    Hive.init(dir.path);
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final storage = OptimizedStorageService(
      database: () => database,
      secureStorage: secure,
      boxes: HiveBoxes(
        preferences: await Hive.openBox<dynamic>(HiveBoxNames.preferences),
        caches: await Hive.openBox<dynamic>(HiveBoxNames.caches),
        attachmentQueue: await Hive.openBox<dynamic>(
          HiveBoxNames.attachmentQueue,
        ),
        metadata: await Hive.openBox<dynamic>(HiveBoxNames.metadata),
      ),
      workerManager: WorkerManager(maxConcurrentTasks: 1),
    );
    addTearDown(Hive.close);
    return storage;
  }

  // CodeRabbit on #1862: a sign-out that keeps server details puts them back
  // while preference writes are held; an Always server's flag goes too.
  test('a sign-out keeping an Always server keeps it, flag first', () async {
    const flag = AlwaysServersFlag(SavedServerList.openWebUi);
    final secure = _Recording(flag, 'ai.internal.lan');
    final storage = await storageOver(secure);
    await storage.saveServerConfigs(const [
      ServerConfig(
        id: 'lab',
        name: 'Lab',
        url: 'https://ai.internal.lan',
        tailscaleRouting: ServerTailscaleRouting.always,
      ),
    ]);

    await PreferencesStore.blockWritesForAppDataClear();
    final cleared = await storage.clearAllIf(
      canClear: () => true,
      preserveServerDetails: true,
    );
    PreferencesStore.resumeWritesAfterAppDataClear();

    check(cleared).isTrue();
    final kept = (await storage.getOpenWebUiRegistryStrict()).servers.single;
    check(kept.endpoints.single.tailscaleRouting)
        .equals(ServerTailscaleRouting.always);
    check(flag.mayHoldAlways).isTrue();
    check(secure.flagAtWrite).every((it) => it.isTrue());
  });

  // CodeRabbit on #1862: a read that overlaps a save never lowers the flag.
  test(
    'a read of the old list during a save does not lower the flag',
    () async {
      const flag = AlwaysServersFlag(SavedServerList.direct);
      final secure = _Gated('models.internal.lan');
      final store = DirectConnectionProfileStore(
        SecureCredentialStorage(instance: secure),
      );

      final saving = store.save([
        DirectConnectionProfile(
          id: 'lab-ollama',
          name: 'Lab Ollama',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'http://models.internal.lan:11434',
          tailscaleRouting: ServerTailscaleRouting.always,
        ),
      ]);
      await secure.writing.future;
      check(await store.load()).isEmpty();
      secure.gate.complete();
      await saving;
      await pumpEventQueue();

      check(flag.mayHoldAlways).isTrue();
    },
  );

  // CodeRabbit on #1862: a flag write that reached memory but not disk is
  // written again, so the list never lands without a durable yes.
  test('a flag write that failed is made again before the list', () async {
    final prefs = _FlakyPrefs();
    PreferencesStore.debugOverride(prefs);
    const flag = AlwaysServersFlag(SavedServerList.libreChat);
    await flag.reading(() async => 0, (_) => false);
    await pumpEventQueue();
    prefs.failNext = true;
    var written = 0;

    await check(flag.writing(() async => written++, hasAlways: true))
        .throws<StateError>();
    check(written).equals(0);
    await flag.writing(() async => written++, hasAlways: true);

    check(written).equals(1);
    check(prefs.durable.values).contains(true);
  });

  test('the flag reads as yes until anything says otherwise', () {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    for (final list in SavedServerList.values) {
      check(AlwaysServersFlag(list).mayHoldAlways).isTrue();
    }
  });

  test('Open WebUI: a save that adds an Always server turns the flag to yes '
      'before the list is written', () async {
    final secure = _Recording(
      const AlwaysServersFlag(SavedServerList.openWebUi),
      'ai.internal.lan',
    );
    final storage = await storageOver(secure);

    await storage.saveServerConfigs(const [
      ServerConfig(
        id: 'lab',
        name: 'Lab',
        url: 'https://ai.internal.lan',
        tailscaleRouting: ServerTailscaleRouting.always,
      ),
    ]);

    check(secure.flagAtWrite).isNotEmpty();
    check(secure.flagAtWrite).every((it) => it.isTrue());
    check(const AlwaysServersFlag(SavedServerList.openWebUi).mayHoldAlways)
        .isTrue();
  });

  test(
    'LibreChat: a save that adds an Always server turns the flag to yes '
    'before the list is written, and a read without one turns it to no',
    () async {
      const flag = AlwaysServersFlag(SavedServerList.libreChat);
      final secure = _Recording(flag, 'chat.internal.lan');
      final store = LibreChatRegistryStore(secure);

      await store.update(
        (_) => const LibreChatRegistry(
          accounts: [
            LibreChatAccount(
              id: 'lc-1',
              server: LibreChatServer(
                baseUrl: 'https://chat.internal.lan',
                tailscaleRouting: ServerTailscaleRouting.always,
              ),
              userId: 'u-1',
            ),
          ],
        ),
      );
      check(secure.flagAtWrite).deepEquals([true]);

      await store.update((_) => const LibreChatRegistry());
      await store.read();
      await pumpEventQueue();
      check(flag.mayHoldAlways).isFalse();
    },
  );

  test('Direct connections: a save that adds an Always server turns the '
      'flag to yes before the list is written, and a read without one turns '
      'it to no', () async {
    const flag = AlwaysServersFlag(SavedServerList.direct);
    final secure = _Recording(flag, 'models.internal.lan');
    final store = DirectConnectionProfileStore(
      SecureCredentialStorage(instance: secure),
    );

    await store.save([
      DirectConnectionProfile(
        id: 'lab-ollama',
        name: 'Lab Ollama',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://models.internal.lan:11434',
        tailscaleRouting: ServerTailscaleRouting.always,
      ),
    ]);
    check(secure.flagAtWrite).deepEquals([true]);

    await store.save(const []);
    await store.load();
    await pumpEventQueue();
    check(flag.mayHoldAlways).isFalse();
  });
}

/// Holds a write of the list until [gate] completes.
final class _Gated extends InMemorySecureKeyValueStore {
  _Gated(this.marker);

  final String marker;
  final Completer<void> writing = Completer<void>();
  final Completer<void> gate = Completer<void>();

  @override
  Future<void> write({required String key, required String? value}) async {
    if (value != null && value.contains(marker)) {
      writing.complete();
      await gate.future;
    }
    return super.write(key: key, value: value);
  }
}

/// Keeps a value in memory when its flush fails, as the daemon's store
/// does; [durable] holds only what reached disk.
final class _FlakyPrefs extends InMemoryKeyValueStore {
  bool failNext = false;
  final Map<String, bool> durable = {};

  @override
  Future<bool> setBool(String key, bool value) async {
    await super.setBool(key, value);
    if (failNext) {
      failNext = false;
      return false;
    }
    durable[key] = value;
    return true;
  }
}
