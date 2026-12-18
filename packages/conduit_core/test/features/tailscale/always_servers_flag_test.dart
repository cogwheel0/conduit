/// Each saved-server list says, in a flag beside it, whether it holds a
/// server set to Always use Tailscale (#1860): turned to yes before such a
/// list is written, and kept in step by every read.
library;

import 'dart:async';
import 'dart:convert';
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

  // CodeRabbit on #1862: a stored list this build could not read whole is
  // not a read. What it could not read may be the Always server.
  group('a stored list read only in part', () {
    // The flag as at a first launch: yes.
    setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));

    Map<String, Object?> account(
      String baseUrl,
      String userId,
      ServerTailscaleRouting routing,
    ) => LibreChatAccount(
      id: LibreChatAccount.idFor(baseUrl, userId),
      server: LibreChatServer(baseUrl: baseUrl, tailscaleRouting: routing),
      userId: userId,
    ).toJson();
    final lab = account(
      'https://chat.internal.lan',
      'u-1',
      ServerTailscaleRouting.always,
    );
    final notes = account(
      'https://notes.internal.lan',
      'u-2',
      ServerTailscaleRouting.auto,
    );
    const version = LibreChatRegistry.version;

    // What is stored, and how many accounts are still read from it.
    final libreChat = <String, (String, int)>{
      'not JSON': ('{"version": $version, "accounts": [', 0),
      'blank': ('', 0),
      'not an object': ('[]', 0),
      // Its accounts where this version does not look for them.
      'from another version': (
        jsonEncode({
          'version': version + 1,
          'accounts': <Object?>[],
          'servers': [lab],
        }),
        0,
      ),
      'with accounts that are not a list': (
        jsonEncode({
          'version': version,
          'accounts': {'0': lab},
        }),
        0,
      ),
      'with an account it cannot read': (
        jsonEncode({
          'version': version,
          'accounts': [
            notes,
            {...lab, 'userId': ''},
          ],
        }),
        1,
      ),
    };
    for (final MapEntry(key: kind, value: (stored, kept))
        in libreChat.entries) {
      test('LibreChat, $kind: the flag stays yes and the list is unread, '
          'what was read kept', () async {
        final secure = InMemorySecureKeyValueStore();
        await secure.write(key: LibreChatRegistryStore.key, value: stored);

        final registry = await LibreChatRegistryStore(secure).read();
        await pumpEventQueue();

        check(registry.accounts).length.equals(kept);
        check(AlwaysServersFlag.wasReadInPart(registry)).isTrue();
        check(const AlwaysServersFlag(SavedServerList.libreChat).mayHoldAlways)
            .isTrue();
      });
    }

    test('Direct connections, blank: the flag stays yes and the list is '
        'unread', () async {
      final storage = SecureCredentialStorage(
        instance: InMemorySecureKeyValueStore(),
      );
      await storage.saveDirectConnectionProfiles('  ');

      final profiles = await DirectConnectionProfileStore(storage).load();
      await pumpEventQueue();

      check(profiles).isEmpty();
      check(AlwaysServersFlag.wasReadInPart(profiles)).isTrue();
      check(const AlwaysServersFlag(SavedServerList.direct).mayHoldAlways)
          .isTrue();
    });

    test('LibreChat: an account saved over it makes it whole again', () async {
      final secure = InMemorySecureKeyValueStore();
      await secure.write(key: LibreChatRegistryStore.key, value: '[]');
      final store = LibreChatRegistryStore(secure);

      await store.update(
        (current) => current.upsert(LibreChatAccount.fromJson(notes)!),
      );
      final registry = await store.read();
      await pumpEventQueue();

      check(registry.accounts).length.equals(1);
      check(AlwaysServersFlag.wasReadInPart(registry)).isFalse();
      check(const AlwaysServersFlag(SavedServerList.libreChat).mayHoldAlways)
          .isFalse();
    });

    test('an absent list is read whole, as empty', () async {
      final registry = await LibreChatRegistryStore(
        InMemorySecureKeyValueStore(),
      ).read();
      final profiles = await DirectConnectionProfileStore(
        SecureCredentialStorage(instance: InMemorySecureKeyValueStore()),
      ).load();
      await pumpEventQueue();

      check(AlwaysServersFlag.wasReadInPart(registry)).isFalse();
      check(AlwaysServersFlag.wasReadInPart(profiles)).isFalse();
      check(const AlwaysServersFlag(SavedServerList.libreChat).mayHoldAlways)
          .isFalse();
      check(const AlwaysServersFlag(SavedServerList.direct).mayHoldAlways)
          .isFalse();
    });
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
