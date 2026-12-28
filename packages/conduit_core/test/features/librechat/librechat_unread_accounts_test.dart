/// Saved LibreChat accounts that cannot be read: every change of the list
/// keeps them as stored, routing goes on counting them, and removing one is
/// the way out.
library;

import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_registry_store.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/tailscale/services/saved_servers_always_marker.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/database_opener.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:drift/drift.dart' show QueryExecutor;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Files implements DatabaseOpenerPort {
  _Files(this.directory);

  final Directory directory;

  @override
  QueryExecutor open(String fileName) =>
      NativeDatabase(File('${directory.path}/$fileName.sqlite'));

  /// The next deletion can't get at the files.
  bool failsOnce = false;

  @override
  Future<Directory> databaseDirectory() async {
    if (failsOnce) {
      failsOnce = false;
      throw const FileSystemException('locked');
    }
    return directory;
  }
}

LibreChatAccount _account(String id) => LibreChatAccount(
  id: 'librechat:$id',
  userId: id,
  server: const LibreChatServer(baseUrl: 'https://chat.example.com'),
);

/// No user, so it cannot be read; its server is set to Always.
const _tern = {
  'id': 'librechat:tern',
  'server': {
    'baseUrl': 'https://tide.example.com',
    'tailscaleRouting': 'always',
  },
  'fromAnotherVersion': true,
};

void main() {
  late InMemorySecureKeyValueStore secure;
  late ProviderContainer container;
  late Directory directory;
  late _Files files;

  Future<List<Object?>> stored() async => (jsonDecode(
        (await secure.read(key: LibreChatRegistryStore.key))!,
      ) as Map)['accounts'] as List;

  Future<void> save(List<Object?> accounts) => secure.write(
    key: LibreChatRegistryStore.key,
    value: jsonEncode({'version': 1, 'accounts': accounts}),
  );

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    SavedServersAlwaysMarker.debugReset();
    directory = await Directory.systemTemp.createTemp('lc-unread');
    addTearDown(() => directory.delete(recursive: true));
    secure = InMemorySecureKeyValueStore();
    files = _Files(directory);
    container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(secure),
        libreChatHttpAdapterProvider.overrideWithValue(FakeLibreChatServer()),
        databaseOpenerProvider.overrideWithValue(files),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
  });

  LibreChatRegistryController list() =>
      container.read(libreChatRegistryProvider.notifier);
  Future<LibreChatRegistry> registry() =>
      container.read(libreChatRegistryProvider.future);

  for (final (name, change) in [
    ('adding an account', () => list().save(_account('finch'))),
    ('switching to one', () => list().setActive('librechat:wren')),
    ('removing one', () => list().remove('librechat:wren')),
  ]) {
    test('$name keeps the accounts that cannot be read, their servers still '
        'counted', () async {
      await save([_account('wren').toJson(), _tern, 'not an account']);
      await registry();

      await change();

      check(await stored()).which(
        (it) => it
          ..any((e) => e.isA<Map>().deepEquals(_tern))
          ..contains('not an account'),
      );
      final now = await registry();
      check(now.unread.map((it) => it.host))
          .deepEquals(['tide.example.com', null]);
      check(SavedServersAlwaysMarker.alwaysUrlsReadInPart(now))
          .isNotNull()
          .deepEquals(['https://tide.example.com']);
    });
  }

  test('signing in again to an account that could not be read replaces it',
      () async {
    await save([_tern]);
    await registry();

    await list().save(_account('tern'));

    check(await stored()).length.equals(1);
    check((await registry()).unread).isEmpty();
  });

  test('removing one forgets it with its session, and its server is no '
      'longer held', () async {
    await save([_account('wren').toJson(), _tern]);
    final session = '${SecureLibreChatSessionStore.keyPrefix}librechat:tern';
    await secure.write(key: session, value: '{}');
    final unread = (await registry()).unread.single;

    await container.read(libreChatAccountsProvider).removeUnread(unread.id);

    check(await stored()).length.equals(1);
    check(await secure.read(key: session)).isNull();
    final now = await registry();
    check(now.unread).isEmpty();
    check(now.accounts.single.id).equals('librechat:wren');
    check(SavedServersAlwaysMarker.wasReadInPart(now)).isFalse();
    check(SavedServersAlwaysMarker.mayHoldAlways(SavedServerList.libreChat))
        .isFalse();
  });

  test(
    'a sign-in at the server of one goes by the settings it holds',
    () async {
      await save([
        {
          ..._tern,
          'server': {
            ..._tern['server']! as Map,
            'customHeaders': {'X-Gate': 'tide'},
          },
        },
      ]);

      final asked = (await registry()).asSaved(
        const LibreChatServer(baseUrl: 'https://tide.example.com'),
      );

      check(asked.tailscaleRouting).equals(ServerTailscaleRouting.always);
      check(asked.customHeaders).deepEquals({'X-Gate': 'tide'});
    },
  );

  for (final (name, other) in [
    ('a readable account', _account('tern').toJson()),
    ('another that cannot be read', {'id': 'librechat:tern'}),
  ]) {
    test('removing one leaves what $name of the same id has', () async {
      await save([other, _tern]);
      final session = '${SecureLibreChatSessionStore.keyPrefix}librechat:tern';
      await secure.write(key: session, value: '{}');
      final unread = (await registry()).unread.last;

      await container.read(libreChatAccountsProvider).removeUnread(unread.id);

      check(await stored()).length.equals(1);
      check(await secure.read(key: session)).isNotNull();
    });
  }

  for (final signInFirst in [true, false]) {
    test('removing one as its account is signed in to again leaves the new '
        'sign-in, which is saved ${signInFirst ? 'first' : 'after'}', () async {
      const server = LibreChatServer(baseUrl: 'https://tide.example.com');
      final id = LibreChatAccount.idFor(server.baseUrl, 'tern');
      await save([
        {..._tern, 'id': id},
      ]);
      final unread = (await registry()).unread.single;
      final accounts = container.read(libreChatAccountsProvider);
      final chats = File(
        '${directory.path}/${libreChatDatabaseFileName(id)}.sqlite',
      );
      await chats.create();
      late Future<void> removed;
      var asked = 0;
      if (!signInFirst) removed = accounts.removeUnread(unread.id);
      await accounts.saveSignedIn(
        server: server,
        activate: false,
        stillCurrent: () {
          // The fourth time it is asked, it has the accounts to itself.
          if (++asked == 4 && signInFirst) {
            removed = accounts.removeUnread(unread.id);
          }
          return true;
        },
        session: const LibreChatSession(
          accessToken: 'new',
          user: LibreChatUser(id: 'tern'),
        ),
      );

      await removed;

      final now = await registry();
      check(now.unread).isEmpty();
      check(now.accounts.map((it) => it.id)).deepEquals([id]);
      final session = await container
          .read(libreChatRegistryStoreProvider)
          .sessionStore(id)
          .read();
      check(session?.accessToken).equals('new');
      // What the old entry left goes with it, only when it goes first.
      check(chats.existsSync()).equals(signInFirst);
      check(now.accounts.single.server.tailscaleRouting).equals(
        signInFirst
            ? ServerTailscaleRouting.always
            : ServerTailscaleRouting.auto,
      );
    });
  }

  for (final id in ['librechat:tern', null]) {
    test('a sign-out that cannot delete its chats leaves those of an account '
        'that cannot be read${id == null ? ' and names no id' : ''}', () async {
      final entry = {
        'id': ?id,
        'server': {'baseUrl': 'https://tide.example.com'},
      };
      await save([_account('wren').toJson(), entry]);
      final wren = '${libreChatDatabaseFileName('librechat:wren')}.sqlite';
      final tern = '${libreChatDatabaseFileName('librechat:tern')}.sqlite';
      await File('${directory.path}/$wren').create();
      await File('${directory.path}/$tern').create();
      files.failsOnce = true;

      await container.read(libreChatAccountsProvider).signOut('librechat:wren');
      final manager = container.read(libreChatDatabaseManagerProvider);
      await manager.finishPendingWipe();

      check(File('${directory.path}/$wren').existsSync()).isFalse();
      check(File('${directory.path}/$tern').existsSync()).isTrue();
      check((await registry()).unread).length.equals(1);
    });
  }

  test('nothing an entry holds is logged, or in what names it', () async {
    final lines = <String>[];
    DebugLogger.sink = _Lines(lines);
    addTearDown(() => DebugLogger.sink = const NullLogSink());
    const secret = 'tide-gate-4711';
    await save([
      _account('wren').toJson(),
      {
        ..._tern,
        'server': {
          ..._tern['server']! as Map,
          'customHeaders': {'X-Gate': secret},
          'mtlsPrivateKeyPem': secret,
        },
      },
    ]);
    final entry = (await registry()).unread.single;
    check('${entry.id} ${entry.host} $entry').not((it) => it.contains(secret));

    await list().save(_account('finch'));
    check(jsonEncode(await stored())).contains(secret);
    await list().setRouting(
      'https://tide.example.com',
      ServerTailscaleRouting.auto,
    );
    final kept = (await registry()).unread.single;
    await container.read(libreChatAccountsProvider).removeUnread(kept.id);

    check(jsonEncode(await stored())).not((it) => it.contains(secret));
    check(lines.join('\n')).not((it) => it.contains(secret));
  });
}

final class _Lines implements LogSink {
  _Lines(this.lines);

  final List<String> lines;

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) => lines.add('$message $error');
}
