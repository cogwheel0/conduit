import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_registry_store.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/saved_servers_always_marker.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/services/secure_credential_storage.dart';
import 'package:test/test.dart';

/// A secure store whose next read or write can be held open.
final class _HeldStore extends InMemorySecureKeyValueStore {
  Completer<void>? holdRead;
  Completer<void>? holdWrite;

  @override
  Future<String?> read({required String key}) async {
    final value = await super.read(key: key);
    await holdRead?.future;
    return value;
  }

  @override
  Future<void> write({required String key, required String? value}) async {
    await holdWrite?.future;
    await super.write(key: key, value: value);
  }
}

/// One saved-server list as its storage writes and reads it, with a
/// document holding a server set to Always or not.
typedef _List = ({
  SavedServerList list,
  Future<void> Function(SecureKeyValueStore store, {required bool always}) save,
  Future<void> Function(SecureKeyValueStore store) remove,
  Future<void> Function(SecureKeyValueStore store) read,
  String storedKey,
  String Function({required bool always}) document,
  bool serialised,
});

String _directDocument({required bool always}) => jsonEncode({
  'version': 1,
  'profiles': [
    {
      'id': 'harbor',
      'baseUrl': 'https://models.harbor.test',
      if (always) 'tailscaleRouting': 'always',
    },
  ],
});

String _openWebUiDocument({required bool always}) => jsonEncode({
  'version': 1,
  'servers': [
    {
      'id': 'lab',
      'endpoints': [
        {
          'id': 'main',
          'url': 'https://ai.harbor.test',
          if (always) 'tailscaleRouting': 'always',
        },
      ],
    },
  ],
  'accounts': <Object>[],
});

String _libreChatDocument({required bool always}) => jsonEncode({
  'accounts': [
    {
      'id': 'reef',
      'userId': 'u1',
      'server': {
        'baseUrl': 'https://chat.harbor.test',
        if (always) 'tailscaleRouting': 'always',
      },
    },
  ],
});

final List<_List> _lists = [
  (
    list: SavedServerList.openWebUi,
    save: (store, {required always}) =>
        SecureCredentialStorage(instance: store)
            .saveOpenWebUiRegistry(_openWebUiDocument(always: always)),
    remove: (store) =>
        SecureCredentialStorage(instance: store).deleteOpenWebUiRegistry(),
    read: (store) =>
        SecureCredentialStorage(instance: store).getOpenWebUiRegistry(),
    storedKey: 'openwebui_registry_v1',
    document: _openWebUiDocument,
    serialised: false,
  ),
  (
    list: SavedServerList.libreChat,
    save: (store, {required always}) => LibreChatRegistryStore(store).update(
      (_) => LibreChatRegistry(
        accounts: [
          LibreChatAccount(
            id: 'reef',
            userId: 'u1',
            server: LibreChatServer(
              baseUrl: 'https://chat.harbor.test',
              tailscaleRouting: always
                  ? ServerTailscaleRouting.always
                  : ServerTailscaleRouting.auto,
            ),
          ),
        ],
      ),
    ),
    remove: (store) => LibreChatRegistryStore(store).deleteAll(),
    read: (store) => LibreChatRegistryStore(store).read(),
    storedKey: LibreChatRegistryStore.key,
    document: _libreChatDocument,
    serialised: true,
  ),
  (
    list: SavedServerList.direct,
    save: (store, {required always}) =>
        SecureCredentialStorage(instance: store)
            .saveDirectConnectionProfiles(_directDocument(always: always)),
    remove: (store) =>
        SecureCredentialStorage(instance: store)
            .deleteDirectConnectionProfiles(),
    read: (store) =>
        SecureCredentialStorage(instance: store).getDirectConnectionProfiles(),
    storedKey: 'direct_connection_profiles_v1',
    document: _directDocument,
    serialised: false,
  ),
];

void main() {
  late InMemoryKeyValueStore preferences;
  bool? marker(SavedServerList list) =>
      preferences.getBool(SavedServersAlwaysMarker.keyOf(list));

  setUp(() {
    preferences = InMemoryKeyValueStore();
    PreferencesStore.debugOverride(preferences);
  });
  tearDown(PreferencesStore.debugReset);

  test('a document holds a server set to Always by any routing key in it, '
      'and one that does not parse may', () {
    final rows = <String, bool>{
      _openWebUiDocument(always: true): true,
      _openWebUiDocument(always: false): false,
      '{"a":[{"tailscale_routing":"ALWAYS"}]}': true,
      '{"tailscaleRouting":"never"}': false,
      '{"servers":': true,
      '': true,
      '[]': false,
    };
    for (final MapEntry(key: raw, value: holds) in rows.entries) {
      check(
        because: raw,
        SavedServersAlwaysMarker.documentMayHoldAlways(raw),
      ).equals(holds);
    }
  });

  for (final saved in _lists) {
    final name = saved.list.name;
    final others = SavedServerList.values.where((it) => it != saved.list);

    group('$name:', () {
      test('absent reads as may hold', () {
        check(SavedServersAlwaysMarker.mayHoldAlways(saved.list)).isTrue();
      });

      test('saving an Always server raises it, saving without and removing '
          'lower it, and no other list is touched', () async {
        final store = InMemorySecureKeyValueStore();
        await saved.save(store, always: true);
        check(marker(saved.list)).equals(true);
        await saved.save(store, always: false);
        check(marker(saved.list)).equals(false);
        check(SavedServersAlwaysMarker.mayHoldAlways(saved.list)).isFalse();
        await saved.save(store, always: true);
        await saved.remove(store);
        check(marker(saved.list)).equals(false);
        for (final other in others) {
          check(because: other.name, marker(other)).isNull();
        }
      });

      test('a raise that does not reach disk stores nothing', () async {
        PreferencesStore.debugOverride(
          preferences,
          writeInterceptor: (_, _, _) async => false,
        );
        final store = InMemorySecureKeyValueStore();
        await check(saved.save(store, always: true)).throws<StateError>();
        check(await store.containsKey(key: saved.storedKey)).isFalse();
      });

      test('a raise is written again though memory says yes', () async {
        final keys = <String>[];
        PreferencesStore.debugOverride(
          preferences,
          writeInterceptor: (_, key, _) async {
            keys.add(key);
            return null;
          },
        );
        final store = InMemorySecureKeyValueStore();
        await saved.save(store, always: true);
        await saved.save(store, always: true);
        check(
          keys.where((it) => it == SavedServersAlwaysMarker.keyOf(saved.list)),
        ).length.equals(2);
      });

      test('a raise goes through the sign-out wipe\'s hold on preference '
          'writes; a lower waits it out', () async {
        final store = InMemorySecureKeyValueStore();
        await PreferencesStore.blockWritesForAppDataClear();
        addTearDown(PreferencesStore.resumeWritesAfterAppDataClear);
        await saved.save(store, always: true);
        check(marker(saved.list)).equals(true);
        await saved.save(store, always: false);
        check(marker(saved.list)).equals(true);
      });

      test('a read sets it from the stored document: up after a rollback '
          'stored an Always server, down when it holds none', () async {
        final store = InMemorySecureKeyValueStore();
        await saved.save(store, always: false);
        check(marker(saved.list)).equals(false);
        // What a release that keeps no marker stores.
        await store.write(
          key: saved.storedKey,
          value: saved.document(always: true),
        );
        await saved.read(store);
        check(marker(saved.list)).equals(true);

        await store.write(
          key: saved.storedKey,
          value: saved.document(always: false),
        );
        await saved.read(store);
        check(marker(saved.list)).equals(false);
      });

      test('a read that found nothing leaves it as it was', () async {
        await saved.read(InMemorySecureKeyValueStore());
        check(marker(saved.list)).isNull();
      });

      test(
        'a read overlapping a save that removed the Always server does '
        'not raise it back; one overlapping a save that added one does '
        'not lower it',
        skip: saved.serialised
            ? 'its store reads and writes one at a time'
            : null,
        () async {
          final store = _HeldStore();
          await saved.save(store, always: true);
          store.holdRead = Completer<void>();
          final staleRead = saved.read(store);
          await saved.save(store, always: false);
          check(marker(saved.list)).equals(false);
          store.holdRead!.complete();
          store.holdRead = null;
          await staleRead;
          check(marker(saved.list)).equals(false);

          store.holdRead = Completer<void>();
          final read = saved.read(store);
          await Future<void>.delayed(Duration.zero);
          store.holdWrite = Completer<void>();
          final save = saved.save(store, always: true);
          await Future<void>.delayed(Duration.zero);
          store.holdRead!.complete();
          await read;
          store.holdWrite!.complete();
          await save;
          check(marker(saved.list)).equals(true);
        },
      );

      test('a save without one that finishes after a later save with one '
          'does not lower it', () async {
        final store = _HeldStore()..holdWrite = Completer<void>();
        final first = saved.save(store, always: false);
        await Future<void>.delayed(Duration.zero);
        final hold = store.holdWrite!;
        store.holdWrite = null;
        final second = saved.save(store, always: true);
        await Future<void>.delayed(Duration.zero);
        hold.complete();
        await Future.wait([first, second]);
        check(marker(saved.list)).equals(true);
      });
    });
  }
}
