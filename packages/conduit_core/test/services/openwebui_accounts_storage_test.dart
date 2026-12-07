import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/browser_sign_in_session.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:hive_ce/hive.dart';
import 'package:test/test.dart';

/// Several accounts sharing the one live session slot.
///
/// The live token and saved sign-in always belong to the active account; the
/// others keep theirs in the vault. What must hold across every operation:
/// a session is never lost, never in two places, and never filed under an
/// account it does not belong to.
void main() {
  late Directory tempDir;
  late _RefusingSecureStore secure;
  late OptimizedStorageService storage;
  late WorkerManager workerManager;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('accounts-storage-test');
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
    secure = _RefusingSecureStore();
    workerManager = WorkerManager(maxConcurrentTasks: 1);
    storage = OptimizedStorageService(
      secureStorage: secure,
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

  ServerConfig account(String id, {String url = 'https://chat.example.com'}) =>
      ServerConfig(id: id, name: 'Chat', url: url);

  Future<String?> vaultedToken(String id) =>
      secure.read(key: 'auth_token_server_v1:$id');

  Future<Map<String, dynamic>?> vaultedCredentials(String id) async {
    final raw = await secure.read(key: 'user_credentials_server_v1:$id');
    return raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
  }

  Future<void> signIn(String id, {String? password}) async {
    await storage.setActiveServerId(id);
    await storage.saveAuthToken('token-$id');
    if (password != null) {
      await storage.saveCredentials(
        serverId: id,
        username: 'user-$id',
        password: password,
      );
    }
  }

  group('switching', () {
    test('moves the token and the saved sign-in both ways', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('a', password: 'pw-a');

      check(
        await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b'),
      ).isFalse();
      check(await vaultedToken('a')).equals('token-a');
      check(await vaultedCredentials('a')).isNotNull().containsKey('password');
      check(await storage.getAuthTokenStrict()).isNull();
      check(await storage.getSavedCredentialsStrict()).isNull();

      check(
        await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a'),
      ).isTrue();
      check(await storage.getAuthTokenStrict()).equals('token-a');
      check((await storage.getSavedCredentialsStrict())?['password'])
          .equals('pw-a');
      check(await vaultedToken('a')).isNull();
      check(await vaultedCredentials('a')).isNull();
    });

    test(
      'a switch from an account that is no longer active is refused',
      () async {
        await storage.saveServerConfigs([
          account('a'),
          account('b'),
          account('c'),
        ]);
        await signIn('a');

        // The caller last saw B active; A has taken over since.
        await check(
          storage.switchActiveServer(fromServerId: 'b', toServerId: 'c'),
        ).throws<StateError>();

        check(await storage.getActiveServerId()).equals('a');
        check(await storage.getAuthTokenStrict()).equals('token-a');
        check(await vaultedToken('b')).isNull();
      },
    );

    test('a switch to an account no longer saved is refused', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('a');
      // A sign-out queued ahead of the switch removed it.
      await storage.removeAccount('b');

      await check(
        storage.switchActiveServer(fromServerId: 'a', toServerId: 'b'),
      ).throws<StateError>();

      check(PreferencesStore.getString(PreferenceKeys.activeServerId))
          .equals('a');
      check(await storage.getAuthTokenStrict()).equals('token-a');
    });

    test('a saved sign-in alone is enough to come back to', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await storage.setActiveServerId('a');
      await storage.saveCredentials(
        serverId: 'a',
        username: 'user-a',
        password: 'pw-a',
      );

      await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b');
      check(
        await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a'),
      ).isTrue();
      check(await storage.getAuthTokenStrict()).isNull();
      check((await storage.getSavedCredentialsStrict())?['username'])
          .equals('user-a');
    });

    group('with an account active only by its flag', () {
      // An install whose saved accounts mark the active one but whose active
      // id is missing: storage still treats A as active and its session as
      // live, though the stricter active id reads null.
      setUp(() async {
        final registry = OpenWebUiRegistry.empty.mergeServerConfigs([
          account('a').copyWith(isActive: true),
          account('b'),
        ]);
        await secure.write(
          key: 'openwebui_registry_v1',
          value: registry.encode(),
        );
        await storage.saveAuthToken('token-a');
      });

      test('a switch away files its session under it', () async {
        check(await storage.getActiveServerId()).isNull();
        check(await storage.getEffectiveActiveServerId()).equals('a');

        await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b');

        check(await vaultedToken('a')).equals('token-a');
        check(await storage.getActiveServerId()).equals('b');
      });

      test('a switch from no account is refused', () async {
        await check(
          storage.switchActiveServer(fromServerId: null, toServerId: 'b'),
        ).throws<StateError>();

        check(await storage.getAuthTokenStrict()).equals('token-a');
      });

      test('switching to it keeps its session', () async {
        check(
          await storage.switchActiveServer(fromServerId: 'a', toServerId: 'a'),
        ).isTrue();

        check(await storage.getAuthTokenStrict()).equals('token-a');
      });
    });

    test('switching to the active account takes up a session left in its '
        'vault', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('a');
      // A switch that moved the active id and then failed before taking up
      // B's session: B is active with nothing live, its session vaulted.
      await secure.write(key: 'auth_token_server_v1:b', value: 'token-b');
      await storage.setActiveServerId('b');
      check(await storage.getAuthTokenStrict()).isNull();

      check(
        await storage.switchActiveServer(fromServerId: 'b', toServerId: 'b'),
      ).isTrue();

      check(await storage.getAuthTokenStrict()).equals('token-b');
      check(await vaultedToken('b')).isNull();
    });

    test(
      'a switch whose target vault cannot be read changes nothing',
      () async {
        await storage.saveServerConfigs([
          account('a'),
          account('b'),
          account('c'),
        ]);
        await signIn('b');
        await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
        await storage.saveAuthToken('token-a');
        secure.unreadableKey = 'auth_token_server_v1:b';

        await check(
          storage.switchActiveServer(fromServerId: 'a', toServerId: 'b'),
        ).throws<StateError>();
        secure.unreadableKey = null;

        check(await storage.getActiveServerId()).equals('a');
        check(await storage.getAuthTokenStrict()).equals('token-a');
        check(await vaultedToken('a')).isNull();
        // Switching on to another account files A's session, not B's.
        await storage.switchActiveServer(fromServerId: 'a', toServerId: 'c');
        check(await vaultedToken('b')).equals('token-b');
      },
    );

    test('a saved sign-in naming the account switched to stays live', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('a');
      // From before accounts existed: B's sign-in, live while A is active.
      await storage.saveCredentials(
        serverId: 'b',
        username: 'user-b',
        password: 'pw-b',
      );

      check(
        await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b'),
      ).isTrue();

      check((await storage.getSavedCredentialsStrict())?['password'])
          .equals('pw-b');
      check(await vaultedCredentials('b')).isNull();
      check(await vaultedToken('a')).equals('token-a');
    });

    test(
      'a switch that fails taking up the saved sign-in keeps it filed',
      () async {
        await storage.saveServerConfigs([account('a'), account('b')]);
        await signIn('b', password: 'pw-b');
        await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
        await storage.saveAuthToken('token-a');
        secure.refusedOnceKey = 'user_credentials_v2';

        await check(
          storage.switchActiveServer(fromServerId: 'a', toServerId: 'b'),
        ).throws<StateError>();

        // Chosen again, it takes up its session; leaving it files it again.
        check(
          await storage.switchActiveServer(fromServerId: 'b', toServerId: 'b'),
        ).isTrue();
        check(await storage.getAuthTokenStrict()).equals('token-b');
        check((await storage.getSavedCredentialsStrict())?['password'])
            .equals('pw-b');
        await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
        check((await vaultedCredentials('b'))?['password']).equals('pw-b');
      },
    );

    test('lists which accounts hold a session', () async {
      await storage.saveServerConfigs([
        account('a'),
        account('b'),
        account('c'),
      ]);
      await signIn('a');
      await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b');
      await storage.saveAuthToken('token-b');

      check(await storage.accountIdsWithSession()).deepEquals({'a', 'b'});
    });

    test('lists a saved sign-in under the account it names', () async {
      await storage.saveServerConfigs([account('a'), account('c')]);
      await storage.setActiveServerId('a');
      // From before accounts existed: C's sign-in, live while A is active.
      await storage.saveCredentials(
        serverId: 'c',
        username: 'user-c',
        password: 'pw-c',
      );

      check(await storage.accountIdsWithSession()).deepEquals({'c'});
    });
  });

  test('a proxy cookie captured for an account is not kept once another '
      'account is active', () async {
    await storage.saveServerConfigs([
      account('a'),
      account('b', url: 'https://other.example.com'),
    ]);
    await storage.setActiveServerId('a');
    final b = (await storage.getServerConfigs()).singleWhere(
      (config) => config.id == 'b',
    );

    final kept = await storage.saveCapturedSessionHeaders(
      b.copyWith(customHeaders: {...b.customHeaders, 'Cookie': '_gate=open'}),
      canCommit: () => true,
    );

    check(kept).isFalse();
    final registry = await storage.getOpenWebUiRegistryStrict();
    check(registry.account('b')!.capturedHeaders).isEmpty();
  });

  group('adding an account', () {
    test('keeps the previous account signed in, in its vault', () async {
      await storage.saveServerConfigs([account('a')]);
      await signIn('a', password: 'pw-a');

      await storage.selectUnauthenticatedServerConfig(
        account('new'),
        publish: () {},
      );

      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['a', 'new']);
      check(await storage.getActiveServerId()).equals('new');
      check(await storage.getAuthTokenStrict()).isNull();
      check(await vaultedToken('a')).equals('token-a');
      final registry = await storage.getOpenWebUiRegistryStrict();
      check(registry.servers).length.equals(1);
    });

    test('on a saved server, joins it only while the server still has the '
        'address it was made from', () async {
      await storage.saveServerConfigs([account('a')]);
      final server =
          (await storage.getOpenWebUiRegistryStrict()).servers.single;
      final first = server.endpoints.single;
      await storage.editServerEndpoints(
        server.id,
        (endpoints) => [
          ...endpoints,
          OpenWebUiEndpoint(id: 'route-b', url: 'https://b.chat.example.com'),
        ],
      );
      final joining = account('new', url: first.url);
      // Another window removes that address before the selection is written.
      await storage.editServerEndpoints(
        server.id,
        (endpoints) => [
          for (final endpoint in endpoints)
            if (endpoint.id != first.id) endpoint,
        ],
      );

      final selected = await storage.selectUnauthenticatedServerConfig(
        joining,
        publish: () {},
        joins: (stored) =>
            stored
                .server(server.id)
                ?.endpoints
                .any((endpoint) => endpoint.carries(joining)) ??
            false,
      );

      check(selected).isFalse();
      final registry = await storage.getOpenWebUiRegistryStrict();
      check(registry.servers).length.equals(1);
      check(registry.account('new')).isNull();
      check(await storage.getActiveServerId()).equals('a');
    });

    test('drops an earlier sign-in that never got anywhere', () async {
      await storage.saveServerConfigs([account('a')]);
      await signIn('a');
      await storage.selectUnauthenticatedServerConfig(
        account('abandoned'),
        publish: () {},
      );

      await storage.selectUnauthenticatedServerConfig(
        account('retry'),
        publish: () {},
      );

      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['a', 'retry']);
      check(await vaultedToken('a')).equals('token-a');
    });

    test('a commit for another account files the old session away', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('a', password: 'pw-a');
      final ownership = await storage.captureSavedServerSessionOwnership('b');

      final committed = await storage.commitExistingServerSession(
        ownership: ownership!,
        token: 'token-b',
        canCommit: () => true,
        publish: () {},
      );

      check(committed).isTrue();
      check(await storage.getActiveServerId()).equals('b');
      check(await storage.getAuthTokenStrict()).equals('token-b');
      check(await vaultedToken('a')).equals('token-a');
      check((await vaultedCredentials('a'))?['password']).equals('pw-a');
    });

    // Before accounts existed, a saved sign-in could outlive a server change
    // and name another account while this one is active.
    test('signing in afresh to the active account files another account\'s '
        'saved sign-in under it', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('a');
      await storage.saveCredentials(
        serverId: 'b',
        username: 'user-b',
        password: 'pw-b',
      );

      final selected = await storage.selectUnauthenticatedServerConfig(
        account('a'),
        publish: () {},
      );

      check(selected).isTrue();
      check((await vaultedCredentials('b'))?['password']).equals('pw-b');
      check(await storage.getSavedCredentialsStrict()).isNull();
    });

    test('choosing the active account takes up its kept session when the '
        'saved sign-in is another account\'s', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('a');
      // A switch that failed part-way: A active, its session in its vault.
      await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b');
      await storage.setActiveServerId('a');
      await storage.saveCredentials(
        serverId: 'b',
        username: 'user-b',
        password: 'pw-b',
      );
      check(await vaultedToken('a')).equals('token-a');

      check(
        await storage.switchActiveServer(fromServerId: 'a', toServerId: 'a'),
      ).isTrue();

      check(await storage.getAuthTokenStrict()).equals('token-a');
      check(await vaultedToken('a')).isNull();
      check((await vaultedCredentials('b'))?['password']).equals('pw-b');
    });

    // Chosen from a list read before another sign-out removed it.
    test('removing the active account for one since removed leaves none '
        'active', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('a');

      check(await storage.removeAccount('a', thenActivate: 'gone')).isFalse();

      check(await storage.getActiveServerId()).isNull();
      check(PreferencesStore.getString(PreferenceKeys.activeServerId))
          .not((it) => it.equals('gone'));
      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['b']);
    });

    // Revoking a kept session sends its token to the server it was kept
    // for; an edit moving that server drops the token instead.
    test('a kept session is read with the server it was kept for, never '
        'with where an edit moves it', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('b');
      await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');

      final read = storage.vaultedSessions(accountIds: {'b'});
      final moved = storage.saveServerConfigs([
        account('a', url: 'https://elsewhere.test'),
        account('b', url: 'https://elsewhere.test'),
      ]);
      final sessions = await read;
      await moved;

      check(sessions.map((session) => (session.config.url, session.token)))
          .deepEquals([('https://chat.example.com', 'token-b')]);
      check(await storage.vaultedSessions(accountIds: {'b'})).isEmpty();
    });

    test('a failed commit leaves no copy behind in the vault', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('a');
      final ownership = await storage.captureSavedServerSessionOwnership('b');
      var checks = 0;

      final committed = await storage.commitExistingServerSession(
        ownership: ownership!,
        token: 'token-b',
        // Four checks pass before persistence starts; the fifth, right after
        // the old session was filed away, fails.
        canCommit: () => ++checks < 5,
        publish: () {},
      );

      check(committed).isFalse();
      check(checks).equals(5);
      check(await storage.getActiveServerId()).equals('a');
      check(await storage.getAuthTokenStrict()).equals('token-a');
      check(await vaultedToken('a')).isNull();
    });

    test('a failed commit puts back what the vault held before', () async {
      await storage.saveServerConfigs([
        account('a'),
        account('b'),
        account('c'),
      ]);
      // C signed in once and was left: its session sits in its vault.
      await signIn('c', password: 'pw-c-old');
      check(
        await storage.switchActiveServer(fromServerId: 'c', toServerId: 'a'),
      ).isFalse();
      await storage.saveAuthToken('token-a');
      // A saved sign-in from before accounts existed names C while A is
      // active, so a commit files it under C, over C's older copy.
      await storage.saveCredentials(
        serverId: 'c',
        username: 'user-c',
        password: 'pw-c-new',
      );
      final ownership = await storage.captureSavedServerSessionOwnership('b');
      var checks = 0;

      final committed = await storage.commitExistingServerSession(
        ownership: ownership!,
        token: 'token-b',
        canCommit: () => ++checks < 5,
        publish: () {},
      );

      check(committed).isFalse();
      // Not signed out by an attempt that never happened.
      check(await vaultedToken('c')).equals('token-c');
      check((await vaultedCredentials('c'))?['password']).equals('pw-c-old');
    });

    test('a failed commit puts back the vault through a write refused '
        'once', () async {
      await storage.saveServerConfigs([
        account('a'),
        account('b'),
        account('c'),
      ]);
      await signIn('c', password: 'pw-c-old');
      check(
        await storage.switchActiveServer(fromServerId: 'c', toServerId: 'a'),
      ).isFalse();
      await storage.saveAuthToken('token-a');
      await storage.saveCredentials(
        serverId: 'c',
        username: 'user-c',
        password: 'pw-c-new',
      );
      final ownership = await storage.captureSavedServerSessionOwnership('b');
      var checks = 0;

      final committed = await storage.commitExistingServerSession(
        ownership: ownership!,
        token: 'token-b',
        canCommit: () {
          if (++checks < 5) return true;
          // The Keychain refuses the first write putting C's sign-in back.
          secure.refusedOnceKey = 'user_credentials_server_v1:c';
          return false;
        },
        publish: () {},
      );

      check(committed).isFalse();
      check(secure.refusedOnceKey).isNull();
      check((await vaultedCredentials('c'))?['password']).equals('pw-c-old');
    });

    test(
      'a fresh sign-in that does not finish keeps the vaulted session',
      () async {
        await storage.saveServerConfigs([account('a'), account('b')]);
        await signIn('b', password: 'pw-b');
        check(
          await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a'),
        ).isFalse();
        await storage.saveAuthToken('token-a');
        var checks = 0;

        // Signing in to B afresh sets aside B's vaulted session; the attempt is
        // then superseded before it publishes.
        final selected = await storage.selectUnauthenticatedServerConfig(
          account('b'),
          // Five checks pass before persistence starts and one after the old
          // session is filed away; the seventh, right after B's vaulted
          // session is set aside, fails.
          canCommit: () => ++checks < 7,
          publish: () {},
        );

        check(selected).isFalse();
        check(checks).equals(7);
        check(await storage.getActiveServerId()).equals('a');
        check(await storage.getAuthTokenStrict()).equals('token-a');
        check(await vaultedToken('b')).equals('token-b');
        check((await vaultedCredentials('b'))?['password']).equals('pw-b');
      },
    );
  });

  test(
    'a server moved by another account\'s edit drops sessions kept aside',
    () async {
      // Three accounts on one server; c is signed in but not active.
      await storage.saveServerConfigs([
        account('a'),
        account('b'),
        account('c'),
      ]);
      await signIn('c', password: 'pw-c');
      check(
        await storage.switchActiveServer(fromServerId: 'c', toServerId: 'a'),
      ).isFalse();
      final configs = await storage.getServerConfigs();

      // An edit through b moves the shared endpoint.
      await storage.saveServerConfigs([
        for (final config in configs)
          config.id == 'b'
              ? config.copyWith(url: 'https://elsewhere.example.org')
              : config,
      ]);

      check(await vaultedToken('c')).isNull();
      check(await vaultedCredentials('c')).isNull();
    },
  );

  // A switch that failed part-way can leave the active account's own session
  // in the vault, where selecting the account again takes it up.
  test(
    'moving the active account drops the session it has kept aside',
    () async {
      await storage.saveServerConfigs([account('a')]);
      await storage.setActiveServerId('a');
      await secure.write(key: 'auth_token_server_v1:a', value: 'stale-a');

      await storage.saveServerConfigs([
        account('a', url: 'https://elsewhere.example.org'),
      ]);

      check(await vaultedToken('a')).isNull();
    },
  );

  group('a server moved by selecting an account on it', () {
    // A and B share one server; B is signed in, filed away.
    setUp(() async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('b', password: 'pw-b');
      await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
      await storage.saveAuthToken('token-a');
    });

    final moved = account('a', url: 'https://moved.example.org');

    test('for a fresh sign-in drops the sessions kept aside on it', () async {
      await storage.selectUnauthenticatedServerConfig(moved, publish: () {});

      final b = (await storage.getServerConfigs())
          .where((config) => config.id == 'b')
          .single;
      check(b.url).equals('https://moved.example.org');
      check(await vaultedToken('b')).isNull();
      check(await vaultedCredentials('b')).isNull();
    });

    test('for a proxy sign-in drops the sessions kept aside on it', () async {
      final staged = await storage.stageServerConfigCandidate(moved);

      check(
        await storage.commitServerConfigCandidateSession(
          candidate: moved,
          transactionId: staged.transactionId,
          token: 'token-a-moved',
          canCommit: () => true,
          publish: () {},
        ),
      ).isTrue();

      check(await vaultedToken('b')).isNull();
      check(await vaultedCredentials('b')).isNull();
      check(await storage.getAuthTokenStrict()).equals('token-a-moved');
    });

    test('a sign-in that does not finish keeps them', () async {
      var checks = 0;
      await storage.selectUnauthenticatedServerConfig(
        moved,
        // Fails once the sessions on the moved server have gone.
        canCommit: () => ++checks < 8,
        publish: () {},
      );

      check(await vaultedToken('b')).equals('token-b');
      check((await vaultedCredentials('b'))?['password']).equals('pw-b');
      check(await storage.getAuthTokenStrict()).equals('token-a');
    });
  });

  test(
    'an account in use that cannot be read is not reported as none',
    () async {
      await storage.saveServerConfigs([account('a')]);
      await signIn('a');
      storage.clearCache();
      secure.unreadableKey = 'openwebui_registry_v1';

      await check(storage.getEffectiveActiveServerId()).throws<StateError>();
    },
  );

  test('signing out still clears cached user data when the account list '
      'cannot be read', () async {
    await storage.saveServerConfigs([account('a')]);
    await signIn('a');
    final caches = Hive.box<dynamic>(HiveBoxNames.caches);
    await caches.put(HiveStoreKeys.localUser, 'cached user a');
    // Served from the cache until it expires; the read below must fail.
    storage.clearCache();
    secure.unreadableKey = 'openwebui_registry_v1';

    await check(storage.clearActiveAccountAuthDataIf(canClear: () => true))
        .throws<StateError>();

    check(await storage.getAuthTokenStrict()).isNull();
    check(caches.get(HiveStoreKeys.localUser)).isNull();
  });

  test(
    'signing out files a saved sign-in naming another account under it',
    () async {
      await storage.saveServerConfigs([account('a'), account('c')]);
      await signIn('a');
      // From before accounts existed: C's sign-in, live while A is active.
      await storage.saveCredentials(
        serverId: 'c',
        username: 'user-c',
        password: 'pw-c',
      );

      check(await storage.clearActiveAccountAuthDataIf(canClear: () => true))
          .isTrue();

      check((await vaultedCredentials('c'))?['password']).equals('pw-c');
      check(await storage.getSavedCredentialsStrict()).isNull();
      check(await storage.getAuthTokenStrict()).isNull();
    },
  );

  test('signing out keeps a saved sign-in for another account it could not '
      'file', () async {
    await storage.saveServerConfigs([account('a'), account('c')]);
    await signIn('a');
    await storage.saveCredentials(
      serverId: 'c',
      username: 'user-c',
      password: 'pw-c',
    );
    secure.refusedKey = 'user_credentials_server_v1:c';

    await check(storage.clearActiveAccountAuthDataIf(canClear: () => true))
        .throws<Object>();

    secure.refusedKey = null;
    // Still where it was, for the next commit to file.
    final live = await secure.read(key: 'user_credentials_v2');
    check((jsonDecode(live!) as Map)['serverId']).equals('c');
    check(await secure.read(key: 'auth_token_v2')).isNull();
  });

  group('removing an account', () {
    test('the active one files a saved sign-in naming another account under '
        'it', () async {
      await storage.saveServerConfigs([account('a'), account('c')]);
      await signIn('a');
      // From before accounts existed: C's sign-in, live while A is active.
      await storage.saveCredentials(
        serverId: 'c',
        username: 'user-c',
        password: 'pw-c',
      );

      await storage.removeAccount('a');

      check((await vaultedCredentials('c'))?['password']).equals('pw-c');
      check(await storage.getSavedCredentialsStrict()).isNull();
      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['c']);
    });

    test(
      'removing an inactive one leaves the active one marked active',
      () async {
        await storage.saveServerConfigs([account('a'), account('b')]);
        await signIn('a');

        await storage.removeAccount('b');

        check(
          (await storage.getServerConfigs()).map(
            (config) => (config.id, config.isActive),
          ),
        ).deepEquals([('a', true)]);
      },
    );

    test('an inactive one loses its vault and its record', () async {
      await storage.saveServerConfigs([
        account('a'),
        account('b', url: 'https://other.example.com'),
      ]);
      await signIn('b');
      await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');

      check(await storage.removeAccount('b')).isFalse();

      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['a']);
      check(await vaultedToken('b')).isNull();
      final registry = await storage.getOpenWebUiRegistryStrict();
      check(registry.servers).length.equals(1);
      check(await storage.getActiveServerId()).equals('a');
    });

    test('the active one hands over to the next account', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('b', password: 'pw-b');
      await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
      await storage.saveAuthToken('token-a');

      check(await storage.removeAccount('a', thenActivate: 'b')).isTrue();

      check(await storage.getActiveServerId()).equals('b');
      check(await storage.getAuthTokenStrict()).equals('token-b');
      check((await storage.getSavedCredentialsStrict())?['password'])
          .equals('pw-b');
      check(await vaultedToken('b')).isNull();
      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['b']);
    });

    test(
      'the active one hands a saved sign-in naming the next account to it',
      () async {
        await storage.saveServerConfigs([account('a'), account('c')]);
        await signIn('c', password: 'pw-c-old');
        await storage.switchActiveServer(fromServerId: 'c', toServerId: 'a');
        await storage.saveAuthToken('token-a');
        // From before accounts existed: C's sign-in, live while A is active.
        await storage.saveCredentials(
          serverId: 'c',
          username: 'user-c',
          password: 'pw-c-new',
        );

        check(await storage.removeAccount('a', thenActivate: 'c')).isTrue();

        check(await storage.getAuthTokenStrict()).equals('token-c');
        check((await storage.getSavedCredentialsStrict())?['password'])
            .equals('pw-c-new');
        check(await vaultedCredentials('c')).isNull();
      },
    );

    test(
      'the active one stays when the next one\'s session cannot be read',
      () async {
        await storage.saveServerConfigs([account('a'), account('b')]);
        await signIn('b', password: 'pw-b');
        await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
        await storage.saveAuthToken('token-a');
        secure.unreadableKey = 'auth_token_server_v1:b';

        await check(storage.removeAccount('a', thenActivate: 'b'))
            .throws<StateError>();

        secure.unreadableKey = null;
        check(await storage.getActiveServerId()).equals('a');
        check(await storage.getAuthTokenStrict()).equals('token-a');
        check(await vaultedToken('b')).equals('token-b');
        check((await storage.getServerConfigs()).map((config) => config.id))
            .deepEquals(['a', 'b']);
      },
    );

    test('the active one is left as it was when handing over fails', () async {
      await storage.saveServerConfigs([
        account('a'),
        account('b'),
        account('c'),
      ]);
      await signIn('b');
      await storage.switchActiveServer(fromServerId: 'b', toServerId: 'c');
      await storage.saveAuthToken('token-c');
      await storage.saveCredentials(
        serverId: 'c',
        username: 'user-c',
        password: 'pw-c-old',
      );
      await storage.switchActiveServer(fromServerId: 'c', toServerId: 'a');
      await storage.saveAuthToken('token-a');
      // From before accounts existed: C's newer sign-in, live while A is.
      await storage.saveCredentials(
        serverId: 'c',
        username: 'user-c',
        password: 'pw-c-new',
      );
      // B's token is refused as it is taken up, after everything else.
      secure.refusedOnceKey = 'auth_token_v2';

      await check(storage.removeAccount('a', thenActivate: 'b'))
          .throws<StateError>();

      check(await storage.getActiveServerId()).equals('a');
      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['a', 'b', 'c']);
      check(await storage.getAuthTokenStrict()).equals('token-a');
      check((await storage.getSavedCredentialsStrict())?['password'])
          .equals('pw-c-new');
      check((await vaultedCredentials('c'))?['password']).equals('pw-c-old');
      check(await vaultedToken('b')).equals('token-b');
    });

    test('an inactive one takes its sign-in from the live slots', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('a');
      // From before accounts existed: B's sign-in, live while A is active.
      await storage.saveCredentials(
        serverId: 'b',
        username: 'user-b',
        password: 'pw-b',
      );

      check(await storage.removeInactiveAccount('b')).isTrue();

      check(await storage.getSavedCredentialsStrict()).isNull();
      check(await storage.getAuthTokenStrict()).equals('token-a');
      check(await storage.getActiveServerId()).equals('a');
    });

    test('removing an inactive one declines once it is active', () async {
      await storage.saveServerConfigs([
        account('a'),
        account('b'),
        account('c'),
      ]);
      await signIn('a');

      check(await storage.removeInactiveAccount('b')).isTrue();
      check(await storage.removeInactiveAccount('a')).isFalse();

      check(await storage.getAuthTokenStrict()).equals('token-a');
      check(await storage.getActiveServerId()).equals('a');
      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['a', 'c']);
    });

    test('the last one leaves nothing active', () async {
      await storage.saveServerConfigs([account('a')]);
      await signIn('a', password: 'pw-a');

      check(await storage.removeAccount('a')).isFalse();

      check(await storage.getServerConfigs()).isEmpty();
      check(PreferencesStore.getString(PreferenceKeys.activeServerId)).isNull();
      check(await storage.getAuthTokenStrict()).isNull();
      check(await storage.getSavedCredentialsStrict()).isNull();
    });
  });

  group('leaving an added account before it signs in', () {
    // B is signed in; A is added from it, and A's sign-in has not finished.
    Future<void> addPendingFromSignedIn() async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('b', password: 'pw-b');
      await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
    }

    Future<void> checkKept() async {
      check(await storage.getActiveServerId()).equals('a');
      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['a', 'b']);
      check(await vaultedToken('b')).equals('token-b');
    }

    test('removes it and hands over to the next account', () async {
      await addPendingFromSignedIn();

      check(await storage.removePendingAccount('a', thenActivate: 'b'))
          .equals(true);

      check(await storage.getActiveServerId()).equals('b');
      check(await storage.getAuthTokenStrict()).equals('token-b');
      check((await storage.getSavedCredentialsStrict())?['password'])
          .equals('pw-b');
      check(await vaultedToken('b')).isNull();
      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['b']);
    });

    test('stays when the next account\'s session cannot be read', () async {
      await addPendingFromSignedIn();
      secure.unreadableKey = 'auth_token_server_v1:b';

      // Gone first, it could not be cancelled again to try once more.
      await check(storage.removePendingAccount('a', thenActivate: 'b'))
          .throws<StateError>();

      secure.unreadableKey = null;
      await checkKept();
      check(await storage.removePendingAccount('a', thenActivate: 'b'))
          .equals(true);
      check(await storage.getAuthTokenStrict()).equals('token-b');
    });

    test('is not held up by a saved sign-in for another account', () async {
      await storage.saveServerConfigs([
        account('a'),
        account('b'),
        account('c'),
      ]);
      await signIn('b', password: 'pw-b');
      await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
      // From before accounts existed: C's sign-in, live while A is active.
      await storage.saveCredentials(
        serverId: 'c',
        username: 'user-c',
        password: 'pw-c',
      );

      check(await storage.removePendingAccount('a', thenActivate: 'b'))
          .equals(true);

      check(await storage.getActiveServerId()).equals('b');
      check((await vaultedCredentials('c'))?['password']).equals('pw-c');
    });

    test('is refused when it would hand over to itself', () async {
      await addPendingFromSignedIn();

      check(await storage.removePendingAccount('a', thenActivate: 'a'))
          .isNull();

      await checkKept();
    });

    test('is refused once the account to hand over to is gone', () async {
      await addPendingFromSignedIn();
      await storage.removeInactiveAccount('b');

      check(await storage.removePendingAccount('a', thenActivate: 'b'))
          .isNull();

      check(await storage.getActiveServerId()).equals('a');
      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['a']);
    });

    test('is refused once a sign-in has reached it', () async {
      await addPendingFromSignedIn();
      await storage.saveAuthToken('token-a');

      check(await storage.removePendingAccount('a', thenActivate: 'b'))
          .isNull();

      await checkKept();
      check(await storage.getAuthTokenStrict()).equals('token-a');
    });

    test('is refused once a saved sign-in has reached it', () async {
      await addPendingFromSignedIn();
      await storage.saveCredentials(
        serverId: 'a',
        username: 'user-a',
        password: 'pw-a',
      );

      check(await storage.removePendingAccount('a', thenActivate: 'b'))
          .isNull();

      await checkKept();
      check((await storage.getSavedCredentialsStrict())?['password'])
          .equals('pw-a');
    });

    // As a switch that failed part-way leaves it: active, its session still
    // in its vault.
    test('is refused while a session of its own is in its vault', () async {
      await addPendingFromSignedIn();
      await secure.write(key: 'auth_token_server_v1:a', value: 'token-a');

      check(await storage.removePendingAccount('a', thenActivate: 'b'))
          .isNull();

      await checkKept();
      check(await vaultedToken('a')).equals('token-a');
    });

    test('is refused once its user is known', () async {
      await addPendingFromSignedIn();
      await storage.bindAccountUser('a', 'user-a');

      check(await storage.removePendingAccount('a', thenActivate: 'b'))
          .isNull();

      await checkKept();
    });

    test('is refused once it is no longer the active account', () async {
      await storage.saveServerConfigs([
        account('a'),
        account('b'),
        account('c'),
      ]);
      await signIn('b', password: 'pw-b');
      await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
      // Switched away meanwhile, to an account with no session either.
      await storage.switchActiveServer(fromServerId: 'a', toServerId: 'c');

      check(await storage.removePendingAccount('a', thenActivate: 'b'))
          .isNull();

      check(await storage.getActiveServerId()).equals('c');
      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['a', 'b', 'c']);
      check(await vaultedToken('b')).equals('token-b');
    });
  });

  group('an account active as storage counts it', () {
    test('has its id kept once certified', () async {
      await storage.saveServerConfigs([account('a')]);
      await PreferencesStore.remove(PreferenceKeys.activeServerId);

      await storage.recordEffectiveActiveAccount('a');

      check(PreferencesStore.getString(PreferenceKeys.activeServerId))
          .equals('a');
    });

    test('leaves another account kept as active alone', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await storage.setActiveServerId('b');

      await storage.recordEffectiveActiveAccount('a');

      check(PreferencesStore.getString(PreferenceKeys.activeServerId))
          .equals('b');
    });
  });

  group('signing in as an existing account', () {
    test('folds the new account into the existing one', () async {
      await storage.saveServerConfigs([account('existing'), account('new')]);
      await signIn('existing');
      await storage.switchActiveServer(
        fromServerId: 'existing',
        toServerId: 'new',
      );
      await storage.saveAuthToken('fresh-token');
      await storage.saveCredentials(
        serverId: 'new',
        username: 'user',
        password: 'pw',
      );

      final merged = await storage.mergeActiveAccountInto(
        'existing',
        expectedSourceAccountId: 'new',
      );

      check(merged).isTrue();
      check(await storage.getActiveServerId()).equals('existing');
      check(await storage.getAuthTokenStrict()).equals('fresh-token');
      check((await storage.getSavedCredentialsStrict())?['serverId'])
          .equals('existing');
      check(await vaultedToken('existing')).isNull();
      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['existing']);
    });

    test('does nothing when a newer session has committed since', () async {
      await storage.saveServerConfigs([account('existing'), account('new')]);
      await signIn('existing');
      await storage.switchActiveServer(
        fromServerId: 'existing',
        toServerId: 'new',
      );
      await storage.saveAuthToken('newer-token');

      final merged = await storage.mergeActiveAccountInto(
        'existing',
        expectedSourceAccountId: 'new',
        expectedToken: 'checked-token',
      );

      check(merged).isFalse();
      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['existing', 'new']);
      check(await storage.getAuthTokenStrict()).equals('newer-token');
    });

    test('fails rather than declines when the token cannot be read', () async {
      await storage.saveServerConfigs([account('existing'), account('new')]);
      await signIn('existing');
      await storage.switchActiveServer(
        fromServerId: 'existing',
        toServerId: 'new',
      );
      await storage.saveAuthToken('checked-token');
      storage.clearCache();
      secure.unreadableKey = 'auth_token_v2';

      await check(
        storage.mergeActiveAccountInto(
          'existing',
          expectedSourceAccountId: 'new',
          expectedToken: 'checked-token',
        ),
      ).throws<StateError>();

      secure.unreadableKey = null;
      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['existing', 'new']);
      check(await storage.getActiveServerId()).equals('new');
    });

    test('does nothing when another account has since become active', () async {
      await storage.saveServerConfigs([account('existing'), account('new')]);
      await signIn('existing');

      final merged = await storage.mergeActiveAccountInto(
        'existing',
        expectedSourceAccountId: 'new',
      );

      check(merged).isFalse();
      check((await storage.getServerConfigs()).map((config) => config.id))
          .deepEquals(['existing', 'new']);
      check(await storage.getAuthTokenStrict()).equals('token-existing');
    });

    test(
      'a merge that fails part-way leaves both accounts as they were',
      () async {
        await storage.saveServerConfigs([account('existing'), account('new')]);
        await signIn('existing', password: 'pw-existing');
        await storage.switchActiveServer(
          fromServerId: 'existing',
          toServerId: 'new',
        );
        await storage.saveAuthToken('fresh-token');
        await storage.saveCredentials(
          serverId: 'new',
          username: 'user',
          password: 'pw',
        );
        secure.refusedKey = 'openwebui_registry_v1';

        await check(
          storage.mergeActiveAccountInto(
            'existing',
            expectedSourceAccountId: 'new',
          ),
        ).throws<StateError>();

        check(await storage.getActiveServerId()).equals('new');
        check((await storage.getSavedCredentialsStrict())?['serverId'])
            .equals('new');
        check(await vaultedToken('existing')).equals('token-existing');
        check((await vaultedCredentials('existing'))?['password'])
            .equals('pw-existing');
      },
    );

    Future<void> signedInAsNewOverExisting() async {
      await storage.saveServerConfigs([account('existing'), account('new')]);
      await signIn('existing', password: 'pw-existing');
      await storage.switchActiveServer(
        fromServerId: 'existing',
        toServerId: 'new',
      );
      await storage.saveAuthToken('fresh-token');
      await storage.saveCredentials(
        serverId: 'new',
        username: 'user',
        password: 'pw',
      );
    }

    // A switch that failed part-way can leave the source's own session in
    // its vault too.
    test('a merge leaves nothing kept under the account it removes', () async {
      await signedInAsNewOverExisting();
      await secure.write(key: 'auth_token_server_v1:new', value: 'stale-new');

      check(
        await storage.mergeActiveAccountInto(
          'existing',
          expectedSourceAccountId: 'new',
        ),
      ).isTrue();

      check(await vaultedToken('new')).isNull();
      check(await storage.getAuthTokenStrict()).equals('fresh-token');
    });

    test(
      'a merge that fails part-way keeps what was kept under the source',
      () async {
        await signedInAsNewOverExisting();
        await secure.write(key: 'auth_token_server_v1:new', value: 'stale-new');
        secure.refusedKey = 'openwebui_registry_v1';

        await check(
          storage.mergeActiveAccountInto(
            'existing',
            expectedSourceAccountId: 'new',
          ),
        ).throws<StateError>();

        check(await vaultedToken('new')).equals('stale-new');
      },
    );

    test(
      'a merge whose active-id write fails leaves both accounts as they were',
      () async {
        await signedInAsNewOverExisting();
        final prefs = InMemoryKeyValueStore();
        await prefs.setString(PreferenceKeys.activeServerId, 'new');
        var failed = false;
        // The first write of the active id fails after changing the value
        // read back, as SharedPreferences' cache does; later ones succeed.
        PreferencesStore.debugOverride(
          prefs,
          writeInterceptor: (preferences, key, value) async {
            if (key != PreferenceKeys.activeServerId || failed) return null;
            failed = true;
            await preferences.setString(key, value! as String);
            return false;
          },
        );

        await check(
          storage.mergeActiveAccountInto(
            'existing',
            expectedSourceAccountId: 'new',
          ),
        ).throws<StateError>();

        final registry = await storage.getOpenWebUiRegistryStrict();
        check(registry.accounts.map((account) => account.id))
            .deepEquals(['existing', 'new']);
        check(registry.account('new')?.isActive).equals(true);
        check(await storage.getActiveServerId()).equals('new');
        check(await storage.getAuthTokenStrict()).equals('fresh-token');
        check((await storage.getSavedCredentialsStrict())?['serverId'])
            .equals('new');
        check(await vaultedToken('existing')).equals('token-existing');
      },
    );

    test('a merge that cannot be undone ends the live session', () async {
      await signedInAsNewOverExisting();
      final prefs = InMemoryKeyValueStore();
      await prefs.setString(PreferenceKeys.activeServerId, 'new');
      PreferencesStore.debugOverride(
        prefs,
        writeInterceptor: (preferences, key, value) async {
          if (key != PreferenceKeys.activeServerId) return null;
          // Neither the active id nor, after it, the accounts can be written.
          secure.refusedKey = 'openwebui_registry_v1';
          return false;
        },
      );

      await check(
        storage.mergeActiveAccountInto(
          'existing',
          expectedSourceAccountId: 'new',
        ),
      ).throws<ServerConfigSessionRollbackException>();
      secure.refusedKey = null;

      check(await storage.getAuthTokenStrict()).isNull();
      check(await storage.getSavedCredentialsStrict()).isNull();
      check(await vaultedToken('existing')).equals('token-existing');
    });

    // Left naming the target while the source is active, the saved sign-in
    // would be filed under the target the next time the session moves.
    test('a merge whose saved sign-in cannot be put back ends the live '
        'session', () async {
      await signedInAsNewOverExisting();
      var accountsRefused = false;
      secure.beforeWrite = (key) {
        if (key == 'openwebui_registry_v1') {
          accountsRefused = true;
          throw StateError('keychain refused $key');
        }
        // Nor, after that, can the sign-in be put back.
        if (accountsRefused && key == 'user_credentials_v2') {
          throw StateError('keychain refused $key');
        }
      };

      await check(
        storage.mergeActiveAccountInto(
          'existing',
          expectedSourceAccountId: 'new',
        ),
      ).throws<ServerConfigSessionRollbackException>();
      secure.beforeWrite = null;

      check(await storage.getAuthTokenStrict()).isNull();
      check(await storage.getSavedCredentialsStrict()).isNull();
      check(await vaultedToken('existing')).equals('token-existing');
    });
  });

  test('signing out of the active account leaves the others', () async {
    await storage.saveServerConfigs([account('a'), account('b')]);
    await signIn('b');
    await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
    await storage.saveAuthToken('token-a');

    check(await storage.clearActiveAccountAuthDataIf(canClear: () => true))
        .isTrue();

    check(await storage.getAuthTokenStrict()).isNull();
    check(await vaultedToken('b')).equals('token-b');
  });

  test('recording the proven user does not invalidate a sign-in', () async {
    await storage.saveServerConfigs([account('a')]);
    await storage.setActiveServerId('a');
    final ownership = await storage.captureServerSessionOwnership(
      validatedConfig: account('a'),
      requireActive: true,
    );

    await storage.bindAccountUser('a', 'user-1');

    check(
      await storage.commitExistingServerSession(
        ownership: ownership!,
        token: 'token-a',
        canCommit: () => true,
        publish: () {},
      ),
    ).isTrue();
    final registry = await storage.getOpenWebUiRegistryStrict();
    check(registry.account('a')?.userId).equals('user-1');
    check(registry).isA<OpenWebUiRegistry>();
  });

  for (final individualDeleteFails in [false, true]) {
    test('a failed broad wipe keeps the Harness grant removed or fenced '
        '(individual delete refused: $individualDeleteFails)', () async {
      const key = 'deepseek_harness_connection_v1';
      await secure.write(key: key, value: 'synthetic grant');
      await PreferencesStore.putChecked(
        PreferenceKeys.incompleteAppDataClear,
        true,
      );
      secure.refusedDeleteKey = individualDeleteFails ? key : null;
      secure.refusesDeleteAll = true;

      await check(
        storage.clearAllIf(canClear: () => true, preserveServerDetails: false),
      ).throws<StateError>();

      if (individualDeleteFails) {
        check(await secure.read(key: key)).isNotNull();
        check(PreferencesStore.getBool(PreferenceKeys.incompleteAppDataClear))
            .equals(true);
      } else {
        check(await secure.read(key: key)).isNull();
      }
    });
  }

  // A failed wipe leaves writes building on what it meant to leave, until
  // one lands; from then on, on what was written.
  test('after a failed wipe, a write builds on the last one written', () async {
    await storage.saveServerConfigs([account('a')]);
    secure.refusesDeleteAll = true;
    await check(storage.clearAll()).throws<StateError>();
    secure.refusesDeleteAll = false;

    await storage.saveServerConfigs([account('a')]);
    await storage.bindAccountUser('a', 'user-1');
    await storage.saveServerConfigs([account('a')]);

    final stored = OpenWebUiRegistry.decode(
      (await secure.read(key: 'openwebui_registry_v1'))!,
    );
    check(stored.account('a')?.userId).equals('user-1');
  });

  group('signing out a session', () {
    BrowserSignInSession browserSession(String id) => BrowserSignInSession(
      serverId: 'server-$id',
      provider: 'oidc',
      clientId: 'conduit',
      issuer: 'https://id.example.com',
      tokenEndpoint: 'https://id.example.com/token',
      refreshToken: 'refresh-$id',
      owuiUserId: 'user-$id',
    );
    Future<void> saveBrowserSession(String id) => secure.write(
      key: 'browser_sign_in_session_v1:$id',
      value: browserSession(id).encode(),
    );
    Future<String?> storedBrowserSession(String id) =>
        secure.read(key: 'browser_sign_in_session_v1:$id');

    // The marker's two steps, as the sign-out hands them in.
    late List<String> marker;
    setUp(() => marker = []);
    Future<SignOutSessionResult> signOut({
      String? accountId,
      String? token,
      String? serverId,
      bool newer = false,
      Future<bool>? webViewPurge,
    }) => storage.signOutSession(
      accountId: accountId,
      serverId: serverId,
      token: token,
      webViewPurge: webViewPurge,
      newerSessionCommitted: () => newer,
      markIncomplete: () async {
        marker.add('set');
        return true;
      },
      retireMarker: () async {
        marker.add('retired');
        return true;
      },
    );

    /// A and B, each with a password and a browser session; A in use.
    Future<void> twoAccounts() async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('b', password: 'pw-b');
      await saveBrowserSession('b');
      await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
      await storage.saveAuthToken('token-a');
      await storage.saveCredentials(
        serverId: 'a',
        username: 'user-a',
        password: 'pw-a',
      );
      await saveBrowserSession('a');
    }

    Future<void> checkBKept() async {
      check(await vaultedToken('b')).equals('token-b');
      check(await vaultedCredentials('b')).isNotNull().containsKey('password');
      check(await storedBrowserSession('b')).isNotNull();
    }

    test('found live: the account in use goes, and nothing else', () async {
      await twoAccounts();

      final result = await signOut(accountId: 'a', token: 'token-a');

      check(result.error).isNull();
      check(result.inUse).isTrue();
      check(await storage.getAuthTokenStrict()).isNull();
      check(await storage.getSavedCredentialsStrict()).isNull();
      check(await storedBrowserSession('a')).isNull();
      await checkBKept();
      check(marker).deepEquals(['set', 'retired']);
    });

    test('its browser session unreadable: it is deleted all the same',
        () async {
      await twoAccounts();
      secure.unreadableKey = 'browser_sign_in_session_v1:a';

      final result = await signOut(accountId: 'a', token: 'token-a');

      secure.unreadableKey = null;
      check(result.error).isNull();
      check(await storedBrowserSession('a')).isNull();
      await checkBKept();
    });

    test('found in its vault after a switch: it goes from there, and the '
        'account switched to stays signed in', () async {
      await twoAccounts();
      // Each account's proxy cookie, captured on a route of their server.
      final server =
          (await storage.getOpenWebUiRegistryStrict()).servers.single;
      final withProxy = OpenWebUiServer(
        id: server.id,
        name: server.name,
        endpoints: [
          ...server.endpoints,
          OpenWebUiEndpoint(id: 'proxy', url: 'https://proxy.example.com'),
        ],
      );
      await storage.saveServer(withProxy);
      for (final id in ['a', 'b']) {
        await storage.saveEndpointSessionHeaders(
          accountId: id,
          route: withProxy.endpoint('proxy')!,
          headers: {'Cookie': 'session=$id'},
          sessionRevision: storage.sessionRevocationRevision,
        );
      }
      check(
        await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b'),
      ).isTrue();

      final result = await signOut(accountId: 'a', token: 'token-a');

      final registry = await storage.getOpenWebUiRegistryStrict();
      check(registry.account('a')!.capturedHeaders).isEmpty();
      check(registry.account('b')!.capturedHeaders).deepEquals({
        'proxy': {'Cookie': 'session=b'},
      });

      check(result.error).isNull();
      check(result.inUse).isFalse();
      check(await vaultedToken('a')).isNull();
      check(await vaultedCredentials('a')).isNull();
      check(await storedBrowserSession('a')).isNull();
      check(await storage.getAuthTokenStrict()).equals('token-b');
      check((await storage.getSavedCredentialsStrict())?['password'])
          .equals('pw-b');
      check(await storedBrowserSession('b')).isNotNull();
    });

    test('found in two places (a move cut short): both go', () async {
      await twoAccounts();
      // A copy under another account on A's server, beside A's own.
      await storage.saveServerConfigs([account('a'), account('b'), account('c')]);
      await secure.write(key: 'auth_token_server_v1:a', value: 'token-a');
      await secure.write(key: 'auth_token_server_v1:c', value: 'token-a');

      await signOut(accountId: 'a', token: 'token-a');

      check(await storage.getAuthTokenStrict()).isNull();
      check(await vaultedToken('a')).isNull();
      check(await vaultedToken('c')).isNull();
      await checkBKept();
    });

    test('found live under another account on its server, the account\'s own '
        'vault holding another token: that newer sign-in stays', () async {
      await storage.saveServerConfigs([account('a'), account('a2')]);
      await signIn('a2', password: 'pw-a2');
      // The session moved to a2 by a merge; A has signed in again since.
      await storage.saveAuthToken('token-a');
      await secure.write(key: 'auth_token_server_v1:a', value: 'token-new');

      final result = await signOut(accountId: 'a', token: 'token-a');

      check(result.error).isNull();
      check(await storage.getAuthTokenStrict()).isNull();
      check(await vaultedToken('a')).equals('token-new');
    });

    for (final live in [true, false]) {
      test('nothing named, the only account in use with no active id stored'
          '${live ? '' : ', no live token'}: it is signed out, as the account '
          'in use, saved password included', () async {
        await storage.saveServerConfigs([account('a')]);
        await signIn('a', password: 'pw-a');
        if (!live) await storage.deleteAuthToken();
        await PreferencesStore.remove(PreferenceKeys.activeServerId);

        final result = await signOut();

        check(result.error).isNull();
        check(result.token).equals(live ? 'token-a' : null);
        check(await storage.getAuthTokenStrict()).isNull();
        check(await secure.read(key: 'user_credentials_v2')).isNull();
      });
    }

    test('moved by a merge: it goes from the account merged into', () async {
      await storage.saveServerConfigs([account('existing'), account('new')]);
      await signIn('existing', password: 'pw-existing');
      await storage.switchActiveServer(
        fromServerId: 'existing',
        toServerId: 'new',
      );
      await storage.saveAuthToken('token-new');
      await storage.saveCredentials(
        serverId: 'new',
        username: 'user',
        password: 'pw-new',
      );
      // Captured as the sign-out began, before the merge removed 'new'.
      final server = (await storage.getOpenWebUiRegistryStrict())
          .account('new')!
          .serverId;
      check(
        await storage.mergeActiveAccountInto(
          'existing',
          expectedSourceAccountId: 'new',
          expectedToken: 'token-new',
        ),
      ).isTrue();

      final result = await signOut(
        accountId: 'new',
        token: 'token-new',
        serverId: server,
      );

      check(result.error).isNull();
      check(result.inUse).isTrue();
      check(await storage.getAuthTokenStrict()).isNull();
      check(await storage.getSavedCredentialsStrict()).isNull();
    });

    test('a merge after it finds no session to move, and moves none', () async {
      await storage.saveServerConfigs([account('existing'), account('new')]);
      await signIn('existing', password: 'pw-existing');
      await storage.switchActiveServer(
        fromServerId: 'existing',
        toServerId: 'new',
      );
      await storage.saveAuthToken('token-new');

      await signOut(accountId: 'new', token: 'token-new');
      check(
        await storage.mergeActiveAccountInto(
          'existing',
          expectedSourceAccountId: 'new',
          expectedToken: 'token-new',
        ),
      ).isFalse();

      check(await vaultedToken('existing')).equals('token-existing');
      check(await vaultedCredentials('existing'))
          .isNotNull()
          .containsKey('password');
    });

    test('a live saved sign-in naming it, under another account in use, '
        'goes; that account keeps its token', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('a', password: 'pw-a');
      await storage.setActiveServerId('b');
      await storage.saveAuthToken('token-b');

      await signOut(accountId: 'a', token: 'token-a');

      check(await storage.getSavedCredentialsStrict()).isNull();
      check(await storage.getAuthTokenStrict()).equals('token-b');
    });

    test('found nowhere, with no account known: nothing goes', () async {
      await twoAccounts();

      final result = await signOut(token: 'token-elsewhere');

      check(result.error).isNull();
      check(result.inUse).isFalse();
      check(await storage.getAuthTokenStrict()).equals('token-a');
      await checkBKept();
      check(marker).deepEquals(['set', 'retired']);
    });

    test('found nowhere: looked for by the account, in its vault', () async {
      await twoAccounts();
      await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b');

      await signOut(accountId: 'a', token: null);

      check(await vaultedToken('a')).isNull();
      check(await storage.getAuthTokenStrict()).equals('token-b');
    });

    test('a token found nowhere, the account\'s vault holding another: that is '
        'a sign-in since, and it stays', () async {
      await twoAccounts();
      await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b');
      await secure.write(key: 'auth_token_server_v1:a', value: 'token-new');

      final result = await signOut(accountId: 'a', token: 'token-old');

      check(result.error).isNull();
      check(await vaultedToken('a')).equals('token-new');
      check(await vaultedCredentials('a')).isNotNull();
      check(await storage.getAuthTokenStrict()).equals('token-b');
    });

    test('found by the account, then the purge failing: the token it found is '
        'still given back to end', () async {
      await twoAccounts();
      await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b');

      final result = await signOut(
        accountId: 'a',
        token: null,
        webViewPurge: Future.value(false),
      );

      check(result.error).isNotNull();
      check(result.token).equals('token-a');
    });

    test('found by the account, then a delete failing: the token it found is '
        'still given back to end', () async {
      await twoAccounts();
      await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b');
      secure.refusedDeleteKey = 'auth_token_server_v1:a';

      final result = await signOut(accountId: 'a', token: null);

      check(result.error).isNotNull();
      check(result.token).equals('token-a');
    });

    test('the marker not written, no token known: the account\'s token is '
        'still given back to end', () async {
      await twoAccounts();
      await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b');

      final result = await storage.signOutSession(
        accountId: 'a',
        token: null,
        newerSessionCommitted: () => false,
        markIncomplete: () async => false,
        retireMarker: () async => true,
      );

      check(result.error).isNotNull();
      check(result.token).equals('token-a');
    });

    test('the marker not cleared, then a delete failing in the wipe: the marker '
        'is set again, so the next start still recovers', () async {
      await twoAccounts();
      secure.refusedDeleteKey = 'auth_token_server_v1:b';
      // The marker as the preferences hold it in memory: a clear that fails
      // to save has still dropped it there.
      var marker = false;

      final result = await storage.signOutSession(
        accountId: 'a',
        token: 'token-a',
        newerSessionCommitted: () => false,
        markIncomplete: () async => marker = true,
        retireMarker: () async {
          marker = false;
          return false;
        },
      );

      check(result.error).isNotNull();
      check(await vaultedToken('b')).equals('token-b');
      check(marker).isTrue();
    });

    test('nothing in use, its purge failing: the sign-out does not finish, and '
        'the marker stays', () async {
      await twoAccounts();
      // No live session either.
      await secure.delete(key: 'auth_token_v2');

      final result = await signOut(webViewPurge: Future.value(false));

      check(result.error).isNotNull();
      check(marker).deepEquals(['set']);
    });

    test('the saved servers unreadable, looked for by id: whose the live '
        'slots are cannot be told, so they go as a sign-out of the account '
        'in use deletes them, and it stops there with the marker kept', () async {
      await twoAccounts();
      secure.unreadableKey = 'openwebui_registry_v1';

      final result = await signOut(accountId: 'a', token: null);

      secure.unreadableKey = null;
      check(result.error).isNotNull();
      check(marker).deepEquals(['set']);
      check(await secure.read(key: 'auth_token_v2')).isNull();
      await checkBKept();
    });

    test('the saved servers unreadable, A switched away from: its own vault '
        'goes by its id, nothing of another account\'s, and the marker stays',
        () async {
      await twoAccounts();
      await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b');
      await secure.write(key: 'auth_token_server_v1:c', value: 'token-c');
      secure.unreadableKey = 'openwebui_registry_v1';

      final result = await signOut(accountId: 'a', token: null);

      secure.unreadableKey = null;
      check(result.error).isNotNull();
      check(result.token).equals('token-a');
      check(marker).deepEquals(['set']);
      check(await vaultedToken('a')).isNull();
      check(await vaultedCredentials('a')).isNull();
      check(await storedBrowserSession('a')).isNull();
      check(await storedBrowserSession('b')).isNotNull();
      check(await vaultedToken('c')).equals('token-c');
    });

    test('the saved servers unreadable, a token known, A\'s vault holding '
        'another: that newer sign-in stays', () async {
      await twoAccounts();
      await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b');
      await secure.write(key: 'auth_token_server_v1:a', value: 'token-new');
      secure.unreadableKey = 'openwebui_registry_v1';

      final result = await signOut(accountId: 'a', token: 'token-a');

      secure.unreadableKey = null;
      check(result.error).isNotNull();
      check(marker).deepEquals(['set']);
      check(await vaultedToken('a')).equals('token-new');
    });

    test('the saved servers unreadable, the token live: the live slots go as '
        'a sign-out of the account in use deletes them, nothing more, and the '
        'marker stays for the next refresh to clear everything', () async {
      await twoAccounts();
      await secure.write(key: 'auth_token_server_v1:a', value: 'token-a');
      secure.unreadableKey = 'openwebui_registry_v1';

      final result = await signOut(accountId: 'a', token: 'token-a');

      secure.unreadableKey = null;
      check(result.error).isNotNull();
      check(marker).deepEquals(['set']);
      check(await secure.read(key: 'auth_token_v2')).isNull();
      await checkBKept();
    });

    test('the live token unreadable: the live slots go as a sign-out of the '
        'account in use deletes them, nothing more, and the marker stays', () async {
      await twoAccounts();
      secure.unreadableKey = 'auth_token_v2';

      final result = await signOut(accountId: 'a', token: 'token-a');

      secure.unreadableKey = null;
      check(result.error).isNotNull();
      check(marker).deepEquals(['set']);
      check(await secure.read(key: 'auth_token_v2')).isNull();
      await checkBKept();
    });

    test('the same token held by an account on another server is left '
        'alone', () async {
      await storage.saveServerConfigs([
        account('a'),
        account('b', url: 'https://other.example.com'),
      ]);
      await signIn('b', password: 'pw-b');
      await saveBrowserSession('b');
      await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
      // Both servers accepted the same bearer.
      await secure.write(key: 'auth_token_server_v1:b', value: 'token-a');
      await storage.saveAuthToken('token-a');

      // Its vault is not even read: a read of it that fails cannot fail A's
      // sign-out, and with it every other account's sign-in.
      secure.unreadableKey = 'auth_token_server_v1:b';
      final result = await signOut(accountId: 'a', token: 'token-a');
      secure.unreadableKey = null;

      check(result.error).isNull();
      check(await storage.getAuthTokenStrict()).isNull();
      check(await vaultedToken('b')).equals('token-a');
      check(await vaultedCredentials('b')).isNotNull().containsKey('password');
      check(await storedBrowserSession('b')).isNotNull();
    });

    test('a stale copy beside a newer sign-in of the same account: only the '
        'copy goes', () async {
      await twoAccounts();
      // An interrupted move left the old session's copy in A's vault; A has
      // signed in since, with another token.
      await secure.write(key: 'auth_token_server_v1:a', value: 'token-old');

      final result = await signOut(accountId: 'a', token: 'token-old');

      check(result.error).isNull();
      check(result.inUse).isFalse();
      check(await vaultedToken('a')).isNull();
      check(await storage.getAuthTokenStrict()).equals('token-a');
      check((await storage.getSavedCredentialsStrict())?['password'])
          .equals('pw-a');
      check(await storedBrowserSession('a')).isNotNull();
      await checkBKept();
    });

    test('a newer sign-in: the sign-out yields, and nothing on this device is '
        'touched', () async {
      await twoAccounts();
      await secure.write(key: 'auth_token_server_v1:a', value: 'token-a');

      final result = await signOut(
        accountId: 'a',
        token: 'token-a',
        newer: true,
      );

      check(result.error).isNull();
      check(result.inUse).isFalse();
      check(result.token).equals('token-a');
      check(await storage.getAuthTokenStrict()).equals('token-a');
      check((await storage.getSavedCredentialsStrict())?['password'])
          .equals('pw-a');
      check(await storedBrowserSession('a')).isNotNull();
      check(await vaultedToken('a')).equals('token-a');
      await checkBKept();
      check(marker).isEmpty();
    });
    test('one delete failing: every saved sign-in is cleared in the same '
        'hold, and the marker kept', () async {
      await twoAccounts();
      await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b');
      // Another account's sign-in, vaulted after A's: the sweep reaches it.
      await secure.write(key: 'auth_token_server_v1:c', value: 'token-c');
      await secure.write(
        key: 'user_credentials_server_v1:c',
        value: '{"serverId":"c","username":"user-c","password":"pw-c"}',
      );
      check((await storage.getSavedCredentialsStrict())?['password'])
          .equals('pw-b');
      secure.refusedDeleteKey = 'auth_token_server_v1:a';

      final result = await signOut(accountId: 'a', token: 'token-a');

      check(result.error).isNotNull();
      check(marker).deepEquals(['set']);
      check(await storage.getAuthTokenStrict()).isNull();
      check(await secure.read(key: 'user_credentials_v2')).isNull();
      check(await vaultedToken('b')).isNull();
      check(await vaultedCredentials('b')).isNull();
      check(await storedBrowserSession('b')).isNull();
      check(await vaultedToken('c')).isNull();
      check(await vaultedCredentials('c')).isNull();
    });

    test('merged away, then parked: found by the server captured when the '
        'sign-out began, in the vault of the account it was merged into', () async {
      await storage.saveServerConfigs([account('existing'), account('new')]);
      await signIn('existing', password: 'pw-existing');
      await storage.switchActiveServer(
        fromServerId: 'existing',
        toServerId: 'new',
      );
      await storage.saveAuthToken('token-new');
      final server = (await storage.getOpenWebUiRegistryStrict())
          .account('new')!
          .serverId;
      check(
        await storage.mergeActiveAccountInto(
          'existing',
          expectedSourceAccountId: 'new',
          expectedToken: 'token-new',
        ),
      ).isTrue();
      await storage.parkActiveServer(fromServerId: 'existing');
      check(await vaultedToken('existing')).equals('token-new');

      final result = await signOut(
        accountId: 'new',
        token: 'token-new',
        serverId: server,
      );

      check(result.error).isNull();
      check(marker).deepEquals(['set', 'retired']);
      check(await vaultedToken('existing')).isNull();
    });
  });

  group('routes to a server', () {
    /// Keeps [cookie] for [accountId] on [server]'s `proxy` route.
    Future<bool> keepCookie(
      OpenWebUiServer server,
      String accountId,
      String cookie,
    ) => storage.saveEndpointSessionHeaders(
      accountId: accountId,
      route: server.endpoint('proxy')!,
      headers: {'Cookie': cookie},
      sessionRevision: storage.sessionRevocationRevision,
    );

    Future<OpenWebUiServer> addRoute(String id, String url) async {
      final server =
          (await storage.getOpenWebUiRegistryStrict()).servers.single;
      final next = OpenWebUiServer(
        id: server.id,
        name: server.name,
        endpoints: [
          ...server.endpoints,
          OpenWebUiEndpoint(id: id, url: url),
        ],
      );
      await storage.saveServer(next);
      return next;
    }

    test('adding and reordering routes keeps every session', () async {
      await storage.saveServerConfigs([account('a'), account('b')]);
      await signIn('b');
      await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
      await storage.saveAuthToken('token-a');

      final server = await addRoute('lan', 'http://10.0.0.2:3000');
      await storage.saveServer(
        OpenWebUiServer(
          id: server.id,
          name: server.name,
          endpoints: server.endpoints.reversed.toList(),
        ),
      );

      check(await storage.getAuthTokenStrict()).equals('token-a');
      check(await vaultedToken('b')).equals('token-b');
      // Still on the route it was using; the route resolver moves it.
      check((await storage.getServerConfigs()).first.url)
          .equals('https://chat.example.com');
    });

    group('signing in on a route in use that is not the first', () {
      late ServerConfig onLan;

      setUp(() async {
        await storage.saveServerConfigs([account('a'), account('b')]);
        await signIn('b');
        await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
        await storage.saveAuthToken('token-a');
        final server = await addRoute('lan', 'http://10.0.0.2:3000');
        await storage.selectEndpoint(server.id, 'lan');
        onLan = (await storage.getServerConfigs()).firstWhere(
          (config) => config.id == 'a',
        );
      });

      ServerConfig withNewCertificate(ServerConfig config) => config.copyWith(
        mtlsCertificateChainPem: 'new-chain',
        mtlsPrivateKeyPem: 'new-key',
      );

      test(
        'with nothing changed keeps the other accounts\' sessions',
        () async {
          await storage.selectUnauthenticatedServerConfig(
            onLan,
            publish: () {},
          );

          check(await vaultedToken('b')).equals('token-b');
        },
      );

      test('with a new client certificate ends the sessions kept aside '
          'there', () async {
        await storage.selectUnauthenticatedServerConfig(
          withNewCertificate(onLan),
          publish: () {},
        );

        check(await vaultedToken('b')).isNull();
      });

      test(
        'through a proxy with a new client certificate ends them too',
        () async {
          final candidate = withNewCertificate(onLan);
          final staged = await storage.stageServerConfigCandidate(candidate);

          check(
            await storage.commitServerConfigCandidateSession(
              candidate: candidate,
              transactionId: staged.transactionId,
              token: 'token-a-again',
              canCommit: () => true,
              publish: () {},
            ),
          ).isTrue();
          check(await vaultedToken('b')).isNull();
        },
      );
    });

    group('signing in through a route not in use', () {
      const proxyUrl = 'https://proxy.example.com';

      Future<OpenWebUiServer> withProxyRoute() async {
        await storage.saveServerConfigs([account('a')]);
        await signIn('a');
        return addRoute('proxy', proxyUrl);
      }

      ServerConfig viaProxy(String id) => ServerConfig(
        id: id,
        name: 'Chat',
        url: proxyUrl,
        customHeaders: const {'Cookie': 'p=1'},
      );

      // Through the route in use the account matched neither the address
      // it was checked on nor its cookie, and sign-in refused it.
      test('reaches the server through that route', () async {
        final server = await withProxyRoute();

        check(
          await storage.selectUnauthenticatedServerConfig(
            viaProxy('new'),
            publish: () {},
          ),
        ).isTrue();

        final config = (await storage.getServerConfigs()).firstWhere(
          (config) => config.id == 'new',
        );
        check(config.url).equals(proxyUrl);
        check(config.customHeaders).deepEquals({'Cookie': 'p=1'});
        check(storage.endpointSelection).deepEquals({server.id: 'proxy'});
        check(PreferencesStore.getString(PreferenceKeys.openWebUiEndpointHint))
            .isNotNull()
            .contains('"proxy"');
      });

      test('that fails keeps the route in use', () async {
        final server = await withProxyRoute();
        final hint = PreferencesStore.getString(
          PreferenceKeys.openWebUiEndpointHint,
        );

        await check(
          storage.selectUnauthenticatedServerConfig(
            viaProxy('new'),
            publish: () => throw StateError('publish failed'),
          ),
        ).throws<StateError>();

        check(storage.endpointSelection)
            .deepEquals({server.id: server.endpoints.first.id});
        check(PreferencesStore.getString(PreferenceKeys.openWebUiEndpointHint))
            .equals(hint);
        check((await storage.getServerConfigs()).single.url)
            .equals('https://chat.example.com');
      });

      test('through a proxy reaches the server through that route', () async {
        final server = await withProxyRoute();
        final candidate = viaProxy('new');
        final staged = await storage.stageServerConfigCandidate(candidate);

        check(
          await storage.commitServerConfigCandidateSession(
            candidate: candidate,
            transactionId: staged.transactionId,
            token: 'token-new',
            canCommit: () => true,
            publish: () {},
          ),
        ).isTrue();

        check(storage.endpointSelection).deepEquals({server.id: 'proxy'});
        check(
          (await storage.getServerConfigs())
              .firstWhere((config) => config.id == 'new')
              .customHeaders,
        ).deepEquals({'Cookie': 'p=1'});
      });

      // Kept on the route in use for sharing its URL, the account reached
      // the server with that route's headers and without its cookie, and
      // sign-in refused it.
      test('with the URL of the one in use reaches that route', () async {
        await storage.saveServerConfigs([account('a')]);
        await signIn('a');
        final server =
            (await storage.getOpenWebUiRegistryStrict()).servers.single;
        await storage.saveServer(
          OpenWebUiServer(
            id: server.id,
            name: server.name,
            endpoints: [
              ...server.endpoints,
              OpenWebUiEndpoint(
                id: 'tenant',
                url: server.endpoints.single.url,
                customHeaders: const {'X-Tenant': 'b'},
              ),
            ],
          ),
        );
        final candidate = ServerConfig(
          id: 'new',
          name: 'Chat',
          url: server.endpoints.single.url,
          customHeaders: const {'X-Tenant': 'b', 'Cookie': 'p=1'},
        );

        check(
          await storage.selectUnauthenticatedServerConfig(
            candidate,
            publish: () {},
          ),
        ).isTrue();

        check(storage.endpointSelection).deepEquals({server.id: 'tenant'});
        check(
          (await storage.getServerConfigs())
              .firstWhere((config) => config.id == 'new')
              .customHeaders,
        ).deepEquals({'X-Tenant': 'b', 'Cookie': 'p=1'});
      });
    });

    test('a sign-in validated on one route cannot commit on another', () async {
      await storage.saveServerConfigs([account('a')]);
      await storage.setActiveServerId('a');
      final server = await addRoute('lan', 'http://10.0.0.2:3000');
      final ownership = await storage.captureServerSessionOwnership(
        validatedConfig: (await storage.getServerConfigs()).single,
        requireActive: true,
      );

      check(await storage.selectEndpoint(server.id, 'lan')).isTrue();

      check(
        await storage.commitExistingServerSession(
          ownership: ownership!,
          token: 'token-a',
          canCommit: () => true,
          publish: () {},
        ),
      ).isFalse();
      check((await storage.getServerConfigs()).single.url)
          .equals('http://10.0.0.2:3000');
    });

    test('a sign-in staged on one route cannot commit on another', () async {
      await storage.saveServerConfigs([account('a')]);
      await storage.setActiveServerId('a');
      final server = await addRoute('lan', 'http://10.0.0.2:3000');
      final candidate = (await storage.getServerConfigs()).single.copyWith(
        customHeaders: const {'Cookie': 'proxy=1'},
      );
      final staged = await storage.stageServerConfigCandidate(candidate);

      check(await storage.selectEndpoint(server.id, 'lan')).isTrue();

      check(
        await storage.commitServerConfigCandidateSession(
          candidate: candidate,
          transactionId: staged.transactionId,
          token: 'token-a',
          canCommit: () => true,
          publish: () {},
        ),
      ).isFalse();
      check(await storage.getAuthTokenStrict()).isNull();
      check((await storage.getServerConfigs()).single.url)
          .equals('http://10.0.0.2:3000');
    });

    test('a config read before the route changed is saved to its own route, '
        'keeping the session', () async {
      await storage.saveServerConfigs([account('a')]);
      await signIn('a', password: 'pw-a');
      final server = await addRoute('lan', 'http://10.0.0.2:3000');
      final stale = (await storage.getServerConfigs()).single;

      check(await storage.selectEndpoint(server.id, 'lan')).isTrue();
      await storage.saveServerConfigs([
        stale.copyWith(
          customHeaders: {...stale.customHeaders, 'Cookie': 'x=1'},
        ),
      ]);

      check(await storage.getAuthTokenStrict()).equals('token-a');
      check(await storage.getSavedCredentialsStrict()).isNotNull();
      final registry = await storage.getOpenWebUiRegistryStrict();
      check(registry.servers.single.endpoint('lan')!.url)
          .equals('http://10.0.0.2:3000');
      check(registry.account('a')!.capturedHeaders).deepEquals({
        server.endpoints.first.id: {'Cookie': 'x=1'},
      });
      final inUse = (await storage.getServerConfigs()).single;
      check(inUse.url).equals('http://10.0.0.2:3000');
      check(inUse.customHeaders).isEmpty();
    });

    test('a captured proxy cookie travels only on its own route', () async {
      await storage.saveServerConfigs([account('a')]);
      final server = await addRoute('proxy', 'https://proxy.example.com');

      check(
        await storage.saveEndpointSessionHeaders(
          accountId: 'a',
          route: server.endpoint('proxy')!,
          headers: const {'Cookie': 'authelia=1', 'X-Other': 'dropped'},
          sessionRevision: storage.sessionRevocationRevision,
        ),
      ).isTrue();

      check((await storage.getServerConfigs()).single.customHeaders).isEmpty();
      await storage.selectEndpoint(server.id, 'proxy');
      check((await storage.getServerConfigs()).single.customHeaders)
          .deepEquals({'Cookie': 'authelia=1'});
    });

    group('an address edited', () {
      Future<OpenWebUiServer> cookiesOnProxy() async {
        await storage.saveServerConfigs([account('a'), account('b')]);
        final server = await addRoute('proxy', 'https://proxy.example.com');
        for (final id in ['a', 'b']) {
          await keepCookie(server, id, 'session=$id');
        }
        return server;
      }

      Future<void> editProxy(
        OpenWebUiServer server,
        OpenWebUiEndpoint Function(OpenWebUiEndpoint) edit,
      ) async {
        await storage.saveServer(
          OpenWebUiServer(
            id: server.id,
            name: server.name,
            endpoints: [
              for (final endpoint in server.endpoints)
                endpoint.id == 'proxy' ? edit(endpoint) : endpoint,
            ],
          ),
        );
        await storage.selectEndpoint(server.id, 'proxy');
      }

      test('to another host drops every account\'s cookie on it', () async {
        final server = await cookiesOnProxy();

        await editProxy(
          server,
          (proxy) =>
              OpenWebUiEndpoint(id: proxy.id, url: 'https://elsewhere.example'),
        );

        final configs = await storage.getServerConfigs();
        check(configs).length.equals(2);
        for (final config in configs) {
          check(config.url).equals('https://elsewhere.example');
          check(config.customHeaders).isEmpty();
        }
      });

      test('only by name keeps its cookies', () async {
        final server = await cookiesOnProxy();

        await editProxy(
          server,
          (proxy) =>
              OpenWebUiEndpoint(id: proxy.id, url: proxy.url, label: 'Proxy'),
        );

        final configs = await storage.getServerConfigs();
        check(configs.map((config) => config.customHeaders['Cookie']))
            .deepEquals(['session=a', 'session=b']);
      });

      // Another save of the same address moved it while this one was
      // being checked.
      test('to another host keeps a cookie proved before off it', () async {
        final server = await cookiesOnProxy();
        final revision = storage.sessionRevocationRevision;

        await editProxy(
          server,
          (proxy) =>
              OpenWebUiEndpoint(id: proxy.id, url: 'https://elsewhere.example'),
        );
        check(
          await storage.saveEndpointSessionHeaders(
            accountId: 'a',
            route: server.endpoint('proxy')!,
            headers: const {'Cookie': 'late'},
            sessionRevision: revision,
          ),
        ).isFalse();

        final config = (await storage.getServerConfigs()).firstWhere(
          (config) => config.id == 'a',
        );
        check(config.url).equals('https://elsewhere.example');
        check(config.customHeaders).isEmpty();
      });
    });

    // Two saved servers never reach Open WebUI the same way: an account
    // added on one would be filed under the first that matches.
    test('a route is never saved with another server\'s connection', () async {
      await storage.saveServerConfigs([
        account('a'),
        account('b', url: 'https://lab.example.com'),
      ]);
      final before = await storage.getOpenWebUiRegistryStrict();
      final home = before.server(before.account('a')!.serverId)!;
      final lab = before.server(before.account('b')!.serverId)!;
      final homeRoute = home.endpoints.single;
      final labRoute = lab.endpoints.single;
      final edits = <List<OpenWebUiEndpoint> Function(List<OpenWebUiEndpoint>)>[
        // An edit of the lab's address to the home server's.
        (_) => [labRoute.withConnectionOf(homeRoute)],
        // An address added with the home server's connection.
        (endpoints) => [
          ...endpoints,
          OpenWebUiEndpoint(id: 'twin', url: homeRoute.url, label: 'Twin'),
        ],
      ];
      for (final edit in edits) {
        await check(storage.editServerEndpoints(lab.id, edit))
            .throws<ServerConnectionTaken>(
              (it) => it.has((e) => e.serverId, 'serverId').equals(home.id),
            );
      }
      check(
        (await storage.getOpenWebUiRegistryStrict()).server(lab.id),
      ).equals(lab);

      // An edit of the lab's account that moves it to the home server's
      // connection, as `servers.update` makes one, would make it so too.
      await check(
        storage.editServerConfig(
          'b',
          (stored) => stored.copyWith(url: homeRoute.url),
        ),
      ).throws<ServerConnectionTaken>(
        (it) => it.has((e) => e.serverId, 'serverId').equals(home.id),
      );
      check(
        (await storage.getOpenWebUiRegistryStrict()).server(lab.id),
      ).equals(lab);

      // So would a sign-in of the lab's account through the home server's
      // connection: refused before anything of its session moves (the home
      // account has proved its user, so it stays).
      await storage.bindAccountUser('a', 'user-a');
      await signIn('b');
      final token = await storage.getAuthTokenStrict();
      await check(
        storage.selectUnauthenticatedServerConfig(
          account('b'),
          publish: () => fail('a refused sign-in was published'),
        ),
      ).throws<ServerConnectionTaken>(
        (it) => it.has((e) => e.serverId, 'serverId').equals(home.id),
      );
      final after = await storage.getOpenWebUiRegistryStrict();
      check(after.server(lab.id)).equals(lab);
      check(after.server(home.id)).equals(home);
      check(after.account('a')?.userId).equals('user-a');
      check(await storage.getAuthTokenStrict()).equals(token);
      check(await storage.getActiveServerId()).equals('b');

      // A header of its own makes it another connection: saved.
      await storage.editServerEndpoints(
        lab.id,
        (endpoints) => [
          ...endpoints,
          OpenWebUiEndpoint(
            id: 'twin',
            url: homeRoute.url,
            customHeaders: const {'X-Lab': 'annex'},
          ),
        ],
      );
      check(
        (await storage.getOpenWebUiRegistryStrict())
            .server(lab.id)!
            .endpoints
            .map((endpoint) => endpoint.id),
      ).deepEquals([labRoute.id, 'twin']);
    });

    test('edits made from the same list both land', () async {
      await storage.saveServerConfigs([account('a')]);
      final server = await addRoute('lan', 'http://10.0.0.2:3000');
      await addRoute('tailscale', 'http://home.ts.net:3000');

      Future<void> remove(String id) => storage.editServerEndpoints(
        server.id,
        (endpoints) => [
          for (final endpoint in endpoints)
            if (endpoint.id != id) endpoint,
        ],
      );
      await Future.wait([remove('lan'), remove('tailscale')]);

      final registry = await storage.getOpenWebUiRegistryStrict();
      check(registry.servers.single.endpoints.map((endpoint) => endpoint.id))
          .deepEquals([server.endpoints.first.id]);
    });

    test('an address removed while being edited stays removed', () async {
      await storage.saveServerConfigs([account('a')]);
      final server = await addRoute('proxy', 'https://proxy.example.com');
      final edited = OpenWebUiEndpoint(
        id: 'proxy',
        url: 'https://edited.example.com',
      );

      await storage.editServerEndpoints(
        server.id,
        (endpoints) => [
          for (final endpoint in endpoints)
            if (endpoint.id != 'proxy') endpoint,
        ],
      );
      await check(
        storage.editServerEndpoints(
          server.id,
          (endpoints) => withEditedRoute(endpoints, edited, adding: false),
        ),
      ).throws<StateError>();

      final registry = await storage.getOpenWebUiRegistryStrict();
      check(registry.servers.single.endpoints.map((endpoint) => endpoint.id))
          .deepEquals([server.endpoints.first.id]);
    });

    test('a failed save leaves the route in use as it was', () async {
      await storage.saveServerConfigs([account('a')]);
      final server = await addRoute('lan', 'http://10.0.0.2:3000');
      await storage.selectEndpoint(server.id, 'lan');

      secure.failNextRegistryWrite = true;
      await check(
        storage.saveServer(
          OpenWebUiServer(
            id: server.id,
            name: server.name,
            endpoints: [server.endpoints.first],
          ),
        ),
      ).throws<StateError>();

      check(storage.endpointSelection).deepEquals({server.id: 'lan'});
      check((await storage.getServerConfigs()).single.url)
          .equals('http://10.0.0.2:3000');
    });

    group('signing out', () {
      // a and b each keep a cookie on the proxy route, which is not in use.
      Future<OpenWebUiServer> cookiesOnProxy() async {
        await storage.saveServerConfigs([account('a'), account('b')]);
        final server = await addRoute('proxy', 'https://proxy.example.com');
        for (final id in ['a', 'b']) {
          await keepCookie(server, id, 'session=$id');
        }
        await signIn('a');
        return server;
      }

      // An address check that outlasts the sign-out would otherwise put the
      // cookie it captured back.
      for (final (whom, signOut) in <(String, Future<void> Function())>[
        (
          'the active account',
          () => storage.clearActiveAccountAuthDataIf(canClear: () => true),
        ),
        ('every account', () => storage.clearAuthData()),
        (
          'every account, keeping server details',
          () => storage.clearAllIf(
            canClear: () => true,
            preserveServerDetails: true,
          ),
        ),
      ]) {
        test('of $whom keeps a proxy cookie proved before it out', () async {
          final server = await cookiesOnProxy();
          final revision = storage.sessionRevocationRevision;

          await signOut();
          check(
            await storage.saveEndpointSessionHeaders(
              accountId: 'a',
              route: server.endpoint('proxy')!,
              headers: const {'Cookie': 'late'},
              sessionRevision: revision,
            ),
          ).isFalse();

          final registry = await storage.getOpenWebUiRegistryStrict();
          check(registry.account('a')!.capturedHeaders).isEmpty();
        });
      }

      test('of every account clears cookies on routes not in use', () async {
        final server = await cookiesOnProxy();

        await storage.clearAuthData();
        await storage.selectEndpoint(server.id, 'proxy');

        for (final config in await storage.getServerConfigs()) {
          check(config.customHeaders).isEmpty();
        }
        final registry = await storage.getOpenWebUiRegistryStrict();
        for (final account in registry.accounts) {
          check(account.capturedHeaders).isEmpty();
        }
      });

      test('of the active account clears its cookies alone', () async {
        final server = await cookiesOnProxy();

        check(await storage.clearActiveAccountAuthDataIf(canClear: () => true))
            .isTrue();
        await storage.selectEndpoint(server.id, 'proxy');

        final registry = await storage.getOpenWebUiRegistryStrict();
        check(registry.account('a')!.capturedHeaders).isEmpty();
        check(registry.account('b')!.capturedHeaders).deepEquals({
          'proxy': {'Cookie': 'session=b'},
        });
      });

      test('a rollback failing closed clears cookies on every route', () async {
        await cookiesOnProxy();

        await check(
          storage.selectUnauthenticatedServerConfig(
            account('c', url: 'https://other.example.com'),
            publish: () {
              // The rollback's own restore of the configs then fails too.
              secure.failNextRegistryWrite = true;
              throw StateError('publish failed');
            },
          ),
        ).throws<ServerConfigSessionRollbackException>();

        final registry = await storage.getOpenWebUiRegistryStrict();
        for (final account in registry.accounts) {
          check(account.capturedHeaders).isEmpty();
        }
      });

      test('a rollback failing closed keeps a proxy cookie proved before it '
          'out', () async {
        final server = await cookiesOnProxy();
        final revision = storage.sessionRevocationRevision;

        await check(
          storage.selectUnauthenticatedServerConfig(
            account('c', url: 'https://other.example.com'),
            publish: () {
              secure.failNextRegistryWrite = true;
              throw StateError('publish failed');
            },
          ),
        ).throws<ServerConfigSessionRollbackException>();
        check(
          await storage.saveEndpointSessionHeaders(
            accountId: 'a',
            route: server.endpoint('proxy')!,
            headers: const {'Cookie': 'late'},
            sessionRevision: revision,
          ),
        ).isFalse();

        final registry = await storage.getOpenWebUiRegistryStrict();
        check(registry.account('a')!.capturedHeaders).isEmpty();
      });
    });

    test('a sign-out keeping server details keeps every route, and the one '
        'in use', () async {
      await storage.saveServerConfigs([account('a')]);
      await storage.setActiveServerId('a');
      final server = await addRoute('lan', 'http://10.0.0.2:3000');
      await storage.selectEndpoint(server.id, 'lan');

      check(
        await storage.clearAllIf(
          canClear: () => true,
          preserveServerDetails: true,
        ),
      ).isTrue();

      final kept = (await storage.getOpenWebUiRegistryStrict()).servers.single;
      check(kept.endpoints.map((endpoint) => endpoint.id))
          .deepEquals(server.endpoints.map((endpoint) => endpoint.id));
      check((await storage.getServerConfigs()).single.url)
          .equals('http://10.0.0.2:3000');
    });

    // The sign-out could not write the server details back, so reads stay
    // fenced until a write lands. An edit that leaves them as they are is
    // that write: it is not skipped as having nothing to change.
    test('an unchanged edit after a sign-out that could not keep the server '
        'details writes them, and they read again', () async {
      await storage.saveServerConfigs([account('a')]);
      await storage.setActiveServerId('a');
      final server = await addRoute('lan', 'http://10.0.0.2:3000');

      secure.refusedKey = 'openwebui_registry_v1';
      await check(
        storage.clearAllIf(canClear: () => true, preserveServerDetails: true),
      ).throws<StateError>();
      secure.refusedKey = null;
      check(await storage.getServerConfigsStrict()).isEmpty();

      await storage.editServerEndpoints(server.id, (endpoints) => endpoints);

      check((await storage.getServerConfigsStrict()).single.id).equals('a');
    });

    test('removing the route in use falls back to the first', () async {
      await storage.saveServerConfigs([account('a')]);
      final server = await addRoute('lan', 'http://10.0.0.2:3000');
      await storage.selectEndpoint(server.id, 'lan');

      await storage.saveServer(
        OpenWebUiServer(
          id: server.id,
          name: server.name,
          endpoints: [server.endpoints.first],
        ),
      );

      check((await storage.getServerConfigs()).single.url)
          .equals('https://chat.example.com');
      check(storage.endpointSelection).isEmpty();
    });
  });
}

/// Refuses writes to [refusedKey], and reads of [unreadableKey], once set,
/// as a locked Keychain does; [refusedOnceKey] refuses its next write only.
/// With [failNextRegistryWrite], fails the next write of the saved-server
/// registry once, as a briefly unavailable one does.
final class _RefusingSecureStore extends InMemorySecureKeyValueStore {
  String? refusedKey;
  String? refusedOnceKey;
  String? unreadableKey;
  String? refusedDeleteKey;
  var failNextRegistryWrite = false;
  bool refusesDeleteAll = false;
  String? refusedDeleteKey;

  @override
  Future<void> delete({required String key}) {
    if (key == refusedDeleteKey) throw StateError('keychain refused to delete');
    return super.delete(key: key);
  }

  /// Runs before each write, and refuses it by throwing.
  void Function(String key)? beforeWrite;

  @override
  Future<void> deleteAll() {
    if (refusesDeleteAll) throw StateError('keychain refused to clear');
    return super.deleteAll();
  }

  @override
  Future<void> write({required String key, required String? value}) {
    beforeWrite?.call(key);
    if (key == refusedKey) throw StateError('keychain refused $key');
    if (key == refusedOnceKey) {
      refusedOnceKey = null;
      throw StateError('keychain refused $key');
    }
    if (failNextRegistryWrite && key == 'openwebui_registry_v1') {
      failNextRegistryWrite = false;
      throw StateError('Keychain unavailable');
    }
    return super.write(key: key, value: value);
  }

  @override
  Future<void> delete({required String key}) {
    if (key == refusedDeleteKey) throw StateError('keychain refused $key');
    return super.delete(key: key);
  }

  @override
  Future<String?> read({required String key}) {
    if (key == unreadableKey) throw StateError('keychain locked');
    return super.read(key: key);
  }
}
