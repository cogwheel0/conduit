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

/// A secure store whose next read or write can be held open, and which
/// says when one has begun.
final class _HeldStore extends InMemorySecureKeyValueStore {
  Completer<void>? holdRead;
  Completer<void>? holdWrite;
  Completer<void> readBegun = Completer<void>();
  Completer<void> writeBegun = Completer<void>();

  static void _begin(Completer<void> begun) {
    if (!begun.isCompleted) begun.complete();
  }

  @override
  Future<String?> read({required String key}) async {
    _begin(readBegun);
    final value = await super.read(key: key);
    await holdRead?.future;
    return value;
  }

  @override
  Future<void> write({required String key, required String? value}) async {
    _begin(writeBegun);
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
  bool writesLower,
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
    // Its writes may be rolled back, and only a migration rolling back its
    // unverified write removes it, the list it came from staying.
    writesLower: false,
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
    writesLower: true,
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
    writesLower: true,
  ),
];

void main() {
  late InMemoryKeyValueStore preferences;
  bool? marker(SavedServerList list) =>
      preferences.getBool(SavedServersAlwaysMarker.keyOf(list));

  setUp(() {
    preferences = InMemoryKeyValueStore();
    PreferencesStore.debugOverride(preferences);
    SavedServersAlwaysMarker.debugReset();
  });
  tearDown(() {
    PreferencesStore.debugReset();
    SavedServersAlwaysMarker.debugReset();
  });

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

  test('the Always servers a document names, under either routing key a '
      'list has stored, or null when one has no address', () {
    final rows = <String, List<String>?>{
      '{"version":2,"servers":[{"url":"https://ai.internal.lan",'
              '"tailscaleRouting":"auto","tailscale_routing":"always"}]}':
          ['https://ai.internal.lan'],
      '{"accounts":[{"server":{"baseUrl":"https://chat.internal.lan",'
              '"tailscaleRouting":"always"}}]}':
          ['https://chat.internal.lan'],
      '{"routes":[{"tailscale_routing":"always"}]}': null,
      '{"servers":': null,
      '{"servers":[{"url":"https://plain.internal.lan"}]}': [],
      // An address the router takes no host from names no server.
      for (final hostless in ['https://', 'https://.', 'ai.lan:8080', '/api'])
        '{"servers":[{"url":"https://ai.internal.lan",'
                '"tailscaleRouting":"always"},'
                '{"url":"$hostless","tailscaleRouting":"always"}]}':
            null,
      '{"servers":[{"url":"ai.internal.lan","tailscaleRouting":"always"}]}':
          ['ai.internal.lan'],
    };
    for (final MapEntry(key: raw, value: urls) in rows.entries) {
      final named = check(
        because: raw,
        SavedServersAlwaysMarker.alwaysUrlsIn(raw),
      );
      urls == null ? named.isNull() : named.isNotNull().deepEquals(urls);
    }
  });

  // What a list's read leaves for routing: unread (held while its marker
  // may hold an Always server) when it failed, or found nothing while its
  // marker says yes. The secure store says null for absent and unreadable
  // alike; an absent marker with nothing stored is an install that never
  // saved one.
  // What a list's reads leave for routing (held: counted unread while the
  // marker may hold an Always server) and the marker after them. A read
  // that threw keeps the hold; so does one that found nothing (null, or a
  // blank document) while the marker says yes, however often: the store
  // says null for absent and unreadable alike. Only a read that returns the
  // document, or a write, changes the marker.
  group('a list read, by what its store gives and its marker:', () {
    // gives, how many reads, marker before -> held, marker after.
    const rows = <(String, int, bool?), (bool, bool?)>{
      ('document', 1, true): (false, true),
      ('document', 1, false): (false, true),
      ('document', 1, null): (false, true),
      ('nothing', 1, true): (true, true),
      ('nothing', 1, false): (false, false),
      ('nothing', 1, null): (false, null),
      ('nothing', 2, true): (true, true),
      ('nothing', 2, false): (false, false),
      ('nothing', 2, null): (false, null),
      ('blank', 1, true): (true, true),
      ('blank', 2, true): (true, true),
      ('throws', 1, true): (true, true),
      ('throws', 1, false): (false, false),
      ('throws', 1, null): (true, null),
    };
    for (final saved in _lists) {
      for (final MapEntry(
            key: (gives, reads, before),
            value: (held, after),
          )
          in rows.entries) {
        final marker = switch (before) {
          true => 'yes',
          false => 'no',
          null => 'absent',
        };
        test(
          '${saved.list.name}, $gives read $reads time(s), marker $marker: '
          '${held ? 'held' : 'not held'}',
          () async {
            final key = SavedServersAlwaysMarker.keyOf(saved.list);
            if (before != null) await preferences.setBool(key, before);
            final store = switch (gives) {
              'document' => InMemorySecureKeyValueStore({
                saved.storedKey: saved.document(always: true),
              }),
              'throws' => _UnreadableStore(),
              'blank' => InMemorySecureKeyValueStore({saved.storedKey: ''}),
              _ => InMemorySecureKeyValueStore(),
            };
            var failed = false;
            for (var read = 0; read < reads; read++) {
              try {
                await saved.read(store);
              } on StateError {
                failed = true;
              }
            }
            check(
              (failed && SavedServersAlwaysMarker.mayHoldAlways(saved.list)) ||
                  SavedServersAlwaysMarker.foundNothingWhileMarked(saved.list),
            ).equals(held);
            check(preferences.getBool(key)).equals(after);
          },
        );
      }
    }
  });

  // A save of an Always server that the store fails: the marker it raised
  // goes back to what it was only over a document that holds none.
  group('a save of an Always server the store fails:', () {
    _FailingStore automatic(_List saved) => _FailingStore(_Stands.automatic, {
      saved.storedKey: saved.document(always: false),
    });

    // what stands, marker before -> marker after, held at the next read.
    const rows = <(_Stands, bool?), (bool?, bool)>{
      // None found may be an unreadable store.
      (_Stands.nothing, false): (true, true),
      (_Stands.nothing, null): (true, true),
      (_Stands.nothing, true): (true, true),
      (_Stands.automatic, false): (false, false),
      (_Stands.theNewOne, false): (true, false),
      (_Stands.unreadable, false): (true, true),
    };
    for (final saved in _lists) {
      for (final MapEntry(key: (stands, before), value: (after, held))
          in rows.entries) {
        test('${saved.list.name}, ${stands.name} stands, marker $before: '
            '$after', () async {
          final key = SavedServersAlwaysMarker.keyOf(saved.list);
          if (before != null) await preferences.setBool(key, before);
          final store = _FailingStore(stands, {
            if (stands == _Stands.automatic)
              saved.storedKey: saved.document(always: false),
          });
          await check(saved.save(store, always: true)).throws<_StoreFailed>();
          check(preferences.getBool(key)).equals(after);

          var failed = false;
          try {
            await saved.read(store);
          } on StateError {
            failed = true;
          }
          check(
            (failed && SavedServersAlwaysMarker.mayHoldAlways(saved.list)) ||
                SavedServersAlwaysMarker.foundNothingWhileMarked(saved.list),
          ).equals(held);
        });
      }

      test('${saved.list.name}, the marker cannot be put back: it stays yes',
          () async {
        final key = SavedServersAlwaysMarker.keyOf(saved.list);
        await preferences.setBool(key, false);
        PreferencesStore.debugOverride(
          preferences,
          writeInterceptor: (_, _, value) async => value == true ? null : false,
        );
        await check(
          saved.save(automatic(saved), always: true),
        ).throws<_StoreFailed>();
        check(marker(saved.list)).equals(true);
      });

      test('${saved.list.name}, during the sign-out wipe\'s hold on '
          'preference writes: put back through it, as it was raised', () async {
        await PreferencesStore.blockWritesForAppDataClear();
        addTearDown(PreferencesStore.resumeWritesAfterAppDataClear);
        await check(
          saved.save(automatic(saved), always: true),
        ).throws<_StoreFailed>();
        check(marker(saved.list)).isNull();
      });

      test(
        '${saved.list.name}, a later save begun meanwhile: it stays yes',
        skip: saved.serialised ? 'its store writes one at a time' : null,
        () async {
          await preferences.setBool(
            SavedServersAlwaysMarker.keyOf(saved.list),
            false,
          );
          final gate = Completer<void>();
          final store = automatic(saved)..hold = gate.future;
          final first = check(
            saved.save(store, always: true),
          ).throws<_StoreFailed>();
          await store.failing.future;
          await saved.save(InMemorySecureKeyValueStore(), always: false);
          gate.complete();
          await first;
          check(marker(saved.list)).equals(true);
        },
      );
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
          '${saved.writesLower ? 'lower' : 'keep'} it, and no other list is '
          'touched', () async {
        final store = InMemorySecureKeyValueStore();
        await saved.save(store, always: true);
        check(marker(saved.list)).equals(true);
        await saved.save(store, always: false);
        check(marker(saved.list)).equals(!saved.writesLower);
        check(SavedServersAlwaysMarker.mayHoldAlways(saved.list))
            .equals(!saved.writesLower);
        await saved.save(store, always: true);
        await saved.remove(store);
        check(marker(saved.list)).equals(!saved.writesLower);
        for (final other in others) {
          check(because: other.name, marker(other)).isNull();
        }
      });

      test('removing a list the store has lost, its marker yes, '
          '${saved.writesLower ? 'ends the hold' : 'keeps it'}', () async {
        final store = InMemorySecureKeyValueStore();
        await preferences.setBool(
          SavedServersAlwaysMarker.keyOf(saved.list),
          true,
        );
        await saved.read(store);
        check(SavedServersAlwaysMarker.foundNothingWhileMarked(saved.list))
            .isTrue();
        await saved.remove(store);
        await saved.read(store);
        check(marker(saved.list)).equals(!saved.writesLower);
        check(SavedServersAlwaysMarker.foundNothingWhileMarked(saved.list))
            .equals(!saved.writesLower);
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
        await preferences.setBool(
          SavedServersAlwaysMarker.keyOf(saved.list),
          false,
        );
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
          check(marker(saved.list)).equals(!saved.writesLower);
          store.holdRead!.complete();
          store.holdRead = null;
          await staleRead;
          check(marker(saved.list)).equals(!saved.writesLower);

          store
            ..holdRead = Completer<void>()
            ..readBegun = Completer<void>();
          final read = saved.read(store);
          await store.readBegun.future;
          store
            ..holdWrite = Completer<void>()
            ..writeBegun = Completer<void>();
          final save = saved.save(store, always: true);
          await store.writeBegun.future;
          store.holdRead!.complete();
          await read;
          store.holdWrite!.complete();
          await save;
          check(marker(saved.list)).equals(true);
        },
      );

      test(
        'a read that found nothing from before a save does not count the '
        'list as unread after it',
        skip: saved.serialised
            ? 'its store reads and writes one at a time'
            : null,
        () async {
          final store = _HeldStore()..holdRead = Completer<void>();
          final staleRead = saved.read(store);
          await store.readBegun.future;
          await saved.save(store, always: true);
          store.holdRead!.complete();
          await staleRead;
          check(
            SavedServersAlwaysMarker.foundNothingWhileMarked(saved.list),
          ).isFalse();
        },
      );

      test('a save without one that finishes after a later save with one '
          'does not lower it', () async {
        final store = _HeldStore()..holdWrite = Completer<void>();
        final first = saved.save(store, always: false);
        if (saved.serialised) {
          // Its store writes one at a time: the later save waits.
          store.holdWrite!.complete();
          await first;
          await saved.save(store, always: true);
        } else {
          await store.writeBegun.future;
          final hold = store.holdWrite!;
          store.holdWrite = null;
          await saved.save(store, always: true);
          hold.complete();
          await first;
        }
        check(marker(saved.list)).equals(true);
      });

      test('a read returning a document other than the one last stored '
          'here (a write that does not read back) never lowers it', () async {
        final store = InMemorySecureKeyValueStore();
        await saved.save(store, always: true);
        await store.write(
          key: saved.storedKey,
          value: saved.document(always: false),
        );
        await saved.read(store);
        check(marker(saved.list)).equals(true);
      });

      test(
        'a read of the document last stored here '
        '${saved.writesLower ? 'lowers it' : 'never lowers it: a rollback may follow'}',
        () async {
          final store = InMemorySecureKeyValueStore();
          await saved.save(store, always: false);
          await preferences.setBool(
            SavedServersAlwaysMarker.keyOf(saved.list),
            true,
          );
          await saved.read(store);
          check(marker(saved.list)).equals(!saved.writesLower);
        },
      );

      for (final later in ['a save without one', 'a removal']) {
        test(
          '$later finishing while an earlier save of an Always server is '
          'still storing does not lower it',
          skip: saved.serialised ? 'its store writes one at a time' : null,
          () async {
            final store = _HeldStore()..holdWrite = Completer<void>();
            final earlier = saved.save(store, always: true);
            await store.writeBegun.future;
            final hold = store.holdWrite!;
            store.holdWrite = null;
            await (later == 'a removal'
                ? saved.remove(store)
                : saved.save(store, always: false));
            hold.complete();
            await earlier;
            check(await store.read(key: saved.storedKey))
                .isNotNull()
                .contains('always');
            check(marker(saved.list)).equals(true);
          },
        );
      }
    });
  }

  group('openWebUi, a migration from the one-server list:', () {
    String legacy({required bool always}) => jsonEncode([
      {
        'id': 'lab',
        'url': 'https://ai.harbor.test',
        if (always) 'tailscaleRouting': 'always',
      },
    ]);
    const legacyKey = 'server_configs_v2';
    bool? openWebUi() => marker(SavedServerList.openWebUi);

    test('a registry write it rolls back leaves the list it came from, and '
        'the marker, holding the Always server', () async {
      final store = InMemorySecureKeyValueStore({
        legacyKey: legacy(always: true),
      });
      final storage = SecureCredentialStorage(instance: store);
      await storage.getServerConfigs();
      await storage.saveOpenWebUiRegistry(_openWebUiDocument(always: true));
      await storage.deleteOpenWebUiRegistry();
      check(openWebUi()).equals(true);
    });

    test('reading the list raises the marker, never lowers it: an '
        'unreadable registry reads as none too', () async {
      final storage = SecureCredentialStorage(
        instance: InMemorySecureKeyValueStore({
          legacyKey: legacy(always: true),
        }),
      );
      await preferences.setBool(
        SavedServersAlwaysMarker.keyOf(SavedServerList.openWebUi),
        false,
      );
      await storage.getServerConfigs();
      check(openWebUi()).equals(true);

      await SecureCredentialStorage(
        instance: InMemorySecureKeyValueStore({
          legacyKey: legacy(always: false),
        }),
      ).getServerConfigs();
      check(openWebUi()).equals(true);
    });
  });
}

/// A secure store that cannot be read, as a locked Keychain is.
final class _UnreadableStore extends InMemorySecureKeyValueStore {
  @override
  Future<String?> read({required String key}) async =>
      throw StateError('the store is locked');
}

/// What a store holds once it failed a write.
enum _Stands { nothing, automatic, theNewOne, unreadable }

final class _StoreFailed implements Exception {}

/// A secure store whose writes fail, leaving [stands]: `theNewOne` keeps the
/// document it reported failed, as `conduitd`'s does in memory.
final class _FailingStore extends InMemorySecureKeyValueStore {
  _FailingStore(this.stands, [super.seed]);

  final _Stands stands;
  Future<void>? hold;
  final Completer<void> failing = Completer<void>();

  @override
  Future<String?> read({required String key}) =>
      failing.isCompleted && stands == _Stands.unreadable
      ? Future.error(StateError('the store is locked'))
      : super.read(key: key);

  @override
  Future<void> write({required String key, required String? value}) async {
    failing.complete();
    await hold;
    if (stands == _Stands.theNewOne) await super.write(key: key, value: value);
    throw _StoreFailed();
  }
}
