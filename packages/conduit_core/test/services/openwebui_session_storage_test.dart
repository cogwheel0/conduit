import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_account_owner_marker.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/persistence/unfinished_sign_outs.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:hive_ce/hive.dart';
import 'package:test/test.dart';

import '../support/openwebui_session_tokens.dart';

/// Storage's checks that a session is still the one an operation began
/// with: Open WebUI 0.14.2 may have renewed its token in the live slots
/// since, and a renewal is the same session.
void main() {
  late Directory tempDir;
  late WorkerManager workerManager;
  late OptimizedStorageService storage;
  late _Keychain keychain;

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
      secureStorage: keychain = _Keychain(),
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

  test('a token renewed since the sign-out began is that session: it goes, '
      'and is the token reported; another session there stays', () async {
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
      // What it cleared is what ends the session at the server: the
      // renewal, not the token the sign-out began with.
      if (goes) check(result.token).equals(held);
    }
  });

  test('a sign-out that cannot read whose the saved sessions are still '
      'reports the newest token of the session it deletes', () async {
    final began = sessionToken(user: 'user-a', session: 'session-a', exp: 1);
    final renewed = sessionToken(user: 'user-a', session: 'session-a', exp: 2);
    // Renewed in the live slot (the account in use) or in its vault (after
    // a switch away from it); or nothing captured, the live slot's token
    // the only one there.
    for (final (key, captured) in [
      ('auth_token_v2', began),
      ('auth_token_server_v1:a', began),
      ('auth_token_v2', null),
    ]) {
      await storage.saveServerConfigs([
        const ServerConfig(id: 'a', name: 'Chat', url: 'https://chat.example'),
      ]);
      await storage.setActiveServerId('a');
      await keychain.write(key: key, value: renewed);
      keychain.unreadable = 'openwebui_registry_v1';

      final result = await storage.signOutSession(
        accountId: 'a',
        token: captured,
        newerSessionCommitted: () => false,
        markIncomplete: () async => true,
        retireMarker: () async => true,
      );

      keychain.unreadable = null;
      check(result.error).isNotNull();
      check(await keychain.read(key: key)).isNull();
      check(result.token).equals(renewed);
    }
  });

  test('a sign-out that cannot write its marker, or finds one left before '
      'it, ends the newest token of the session: the live slot\'s, renewed '
      'since; with no token captured, the live slot\'s', () async {
    final began = sessionToken(user: 'user-a', session: 'session-a', exp: 1);
    final renewed = sessionToken(user: 'user-a', session: 'session-a', exp: 2);
    for (final (captured, markerWritten, markerLeft) in [
      (began, false, false),
      (began, true, true),
      (null, false, false),
      (null, true, true),
    ]) {
      await storage.saveServerConfigs([
        const ServerConfig(id: 'a', name: 'Chat', url: 'https://chat.example'),
      ]);
      await storage.setActiveServerId('a');
      await storage.saveAuthToken(renewed);

      final result = await storage.signOutSession(
        accountId: 'a',
        token: captured,
        newerSessionCommitted: () => false,
        markIncomplete: () async => markerWritten,
        retireMarker: () async => true,
        markerFound: () => markerLeft,
      );

      check(await storage.getAuthTokenStrict()).isNull();
      check(result.token).equals(renewed);
    }
  });

  group('a sign-out beside one of C left unfinished', () {
    final ending = sessionToken(user: 'user-a', session: 'a-1');
    final tokenC = sessionToken(user: 'user-c', session: 'c-1');
    late UnfinishedSignOuts left;

    Future<SignOutSessionResult> signOutOfA() async {
      left = const UnfinishedSignOuts(accounts: {'c'});
      await keychain.write(key: 'auth_token_server_v1:c', value: tokenC);
      Future<bool> add(Set<String> accounts) async {
        left = left.and(UnfinishedSignOuts(accounts: accounts));
        return true;
      }

      final result = await storage.signOutSession(
        accountId: 'a',
        token: ending,
        newerSessionCommitted: () => false,
        markIncomplete: () => add({'a'}),
        retireMarker: () async => throw StateError('Not everybody\'s.'),
        markerFound: () => left.any,
        named: (
          left: () => left,
          add: add,
          retire: (cleared) async {
            left = left.without(UnfinishedSignOuts(accounts: cleared));
            return true;
          },
        ),
        webViewPurge: Future.value(true),
      );
      check(result.error).isNull();
      check(left.any).isFalse();
      check(await keychain.read(key: 'auth_token_server_v1:c')).isNull();
      return result;
    }

    const a = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
    const c = ServerConfig(
      id: 'c',
      name: 'C',
      url: 'https://c.example',
      customHeaders: {'Cookie': 'proxy=c'},
    );

    test('gives C\'s session to be ended, as C reached its server', () async {
      await storage.saveServerConfigs([a, c]);
      await storage.setActiveServerId('a');
      await storage.saveAuthToken(ending);

      final given = (await signOutOfA()).othersWiped.single;

      check(given.token).equals(tokenC);
      check(given.config.id).equals('c');
      check(given.config.customHeaders['Cookie']).equals('proxy=c');
      check(storage.isOpenWebUiSessionBeingEnded(c, tokenC)).isTrue();
    });

    test('leaves the account in use its newer sign-in, which only held a '
        'copy of A\'s', () async {
      final newer = sessionToken(user: 'user-b', session: 'b-1');
      await storage.saveServerConfigs([
        a,
        const ServerConfig(id: 'b', name: 'B', url: 'https://a.example'),
        c,
      ]);
      await storage.setActiveServerId('b');
      await storage.saveAuthToken(newer);
      await keychain.write(key: 'auth_token_server_v1:b', value: ending);

      final result = await signOutOfA();

      check(await storage.getAuthTokenStrict()).equals(newer);
      check(await keychain.read(key: 'auth_token_server_v1:b')).isNull();
      check(result.othersWiped.map((it) => it.token)).deepEquals([tokenC]);
    });
  });

  group('a sign-out that cannot finish clears every saved sign-in, and '
      'gives back the other sessions it deleted', () {
    const chatA = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');

    Future<SignOutSessionResult> signOutOfA(
      String? token, {
      bool markerWritten = true,
      bool purged = false,
      bool named = true,
    }) => storage.signOutSession(
      accountId: named ? 'a' : null,
      token: token,
      newerSessionCommitted: () => false,
      markIncomplete: () async => markerWritten,
      retireMarker: () async => true,
      webViewPurge: Future.value(purged),
    );

    Iterable<(String, String, String)> given(SignOutSessionResult result) =>
        result.othersWiped.map((it) => (it.config.id, it.config.url, it.token));

    test('an account holding two sessions, live and vaulted, gives both, '
        'each with its own server', () async {
      final ending = sessionToken(user: 'user-a', session: 'a-1');
      final live = sessionToken(user: 'user-b', session: 'b-2');
      final stale = sessionToken(user: 'user-b', session: 'b-1');
      await storage.saveServerConfigs([
        chatA,
        const ServerConfig(id: 'b', name: 'B', url: 'https://b.example'),
      ]);
      await storage.setActiveServerId('b');
      await storage.saveAuthToken(live);
      await keychain.write(key: 'auth_token_server_v1:a', value: ending);
      await keychain.write(key: 'auth_token_server_v1:b', value: stale);

      final result = await signOutOfA(ending);

      check(result.error).isNotNull();
      check(given(result)).unorderedEquals([
        ('b', 'https://b.example', live),
        ('b', 'https://b.example', stale),
      ]);
    });

    test('the signed-out account\'s other session is given, and the session '
        'it ends is not, wherever it is held', () async {
      final ending = sessionToken(user: 'user-a', session: 'a-1');
      final other = sessionToken(user: 'user-a', session: 'a-2');
      for (final markerWritten in [true, false]) {
        await storage.saveServerConfigs([
          chatA,
          const ServerConfig(id: 'a2', name: 'A', url: 'https://a.example'),
        ]);
        await storage.setActiveServerId('a2');
        await storage.saveAuthToken(ending);
        await keychain.write(key: 'auth_token_server_v1:a', value: other);

        final result = await signOutOfA(ending, markerWritten: markerWritten);

        check(result.error).isNotNull();
        check(given(result)).deepEquals([('a', 'https://a.example', other)]);
      }
    });

    test('one session in an account\'s live slot and its vault is given '
        'once, its newest token', () async {
      final ending = sessionToken(user: 'user-a', session: 'a-1');
      final older = sessionToken(user: 'user-b', session: 'b-1', exp: 1);
      final renewed = sessionToken(user: 'user-b', session: 'b-1', exp: 2);
      await storage.saveServerConfigs([
        chatA,
        const ServerConfig(id: 'b', name: 'B', url: 'https://b.example'),
      ]);
      await storage.setActiveServerId('b');
      await storage.saveAuthToken(renewed);
      await keychain.write(key: 'auth_token_server_v1:a', value: ending);
      await keychain.write(key: 'auth_token_server_v1:b', value: older);

      final result = await signOutOfA(ending);

      check(given(result)).deepEquals([('b', 'https://b.example', renewed)]);
    });

    test('a session naming the same user and session as the one ended, on '
        'another server, is given with its own server; a token from before '
        '0.14.2 is not', () async {
      final ending = sessionToken(user: 'user-a', session: 'a-1');
      final twin = sessionToken(user: 'user-a', session: 'a-1', exp: 2);
      await storage.saveServerConfigs([
        chatA,
        const ServerConfig(id: 'b', name: 'B', url: 'https://b.example'),
        const ServerConfig(id: 'c', name: 'C', url: 'https://c.example'),
      ]);
      await storage.setActiveServerId('a');
      await storage.saveAuthToken(ending);
      await keychain.write(key: 'auth_token_server_v1:b', value: twin);
      await keychain.write(
        key: 'auth_token_server_v1:c',
        value: legacyToken(user: 'user-c'),
      );

      final result = await signOutOfA(ending);

      check(given(result)).deepEquals([('b', 'https://b.example', twin)]);
    });

    test('a live token storage does not count as the account in use\'s is '
        'not given', () async {
      final ending = sessionToken(user: 'user-a', session: 'a-1');
      final live = sessionToken(user: 'user-c', session: 'c-1');
      await storage.saveServerConfigs([
        chatA,
        const ServerConfig(id: 'b', name: 'B', url: 'https://b.example'),
        const ServerConfig(id: 'c', name: 'C', url: 'https://c.example'),
      ]);
      await storage.setActiveServerId('b');
      await storage.saveAuthToken(live);
      await keychain.write(key: 'auth_token_server_v1:a', value: ending);
      // The live token is account C's, by its owner marker.
      await const PreferencesOpenWebUiAccountOwnerMarkerStore().write(
        'c',
        openWebUiAccountOwnerMarker(token: live, userId: 'user-c')!,
      );

      final result = await signOutOfA(ending);

      check(given(result)).isEmpty();
    });

    test('with no account kept as in use, or one that is gone, the account '
        'storage counts as in use gives its live session', () async {
      final ending = sessionToken(user: 'user-a', session: 'a-1');
      final live = sessionToken(user: 'user-b', session: 'b-1');
      for (final kept in [null, 'gone']) {
        await storage.saveServerConfigs([
          chatA,
          const ServerConfig(id: 'b', name: 'B', url: 'https://b.example'),
        ]);
        await storage.setActiveServerId('b');
        await storage.saveAuthToken(live);
        await keychain.write(key: 'auth_token_server_v1:a', value: ending);
        if (kept == null) {
          await PreferencesStore.remove(PreferenceKeys.activeServerId);
        } else {
          await PreferencesStore.put(PreferenceKeys.activeServerId, kept);
        }

        final result = await signOutOfA(ending);

        check(given(result)).deepEquals([('b', 'https://b.example', live)]);
      }
    });

    for (final (url, given_) in [
      ('https://b.example', true),
      ('https://a.example', false),
    ]) {
      test('with the live slot unread, the account in use\'s vaulted session '
          'naming the same ids as the one ended is given only on another '
          'server ($url)', () async {
        final ending = sessionToken(user: 'user-a', session: 'a-1');
        final twin = sessionToken(user: 'user-a', session: 'a-1', exp: 2);
        await storage.saveServerConfigs([
          chatA,
          ServerConfig(id: 'b', name: 'B', url: url),
        ]);
        await storage.setActiveServerId('b');
        await keychain.write(key: 'auth_token_server_v1:a', value: ending);
        await keychain.write(key: 'auth_token_server_v1:b', value: twin);
        keychain.unreadable = 'auth_token_v2';

        final result = await signOutOfA(ending);
        keychain.unreadable = null;

        check(result.error).isNotNull();
        check(given(result)).deepEquals([if (given_) ('b', url, twin)]);
      });
    }

    test('the account in use\'s other session is given when its vault read '
        'fails once', () async {
      final ending = sessionToken(user: 'user-a', session: 'a-2');
      final stale = sessionToken(user: 'user-a', session: 'a-1');
      await storage.saveServerConfigs([chatA]);
      await storage.setActiveServerId('a');
      await storage.saveAuthToken(ending);
      await keychain.write(key: 'auth_token_server_v1:a', value: stale);
      // The sign-out's own search reads it first; the read that keeps it
      // for ending is the second.
      keychain.failRead('auth_token_server_v1:a', at: 2);

      final result = await signOutOfA(ending, purged: true);

      check(result.error).isNull();
      check(given(result)).deepEquals([('a', 'https://a.example', stale)]);
    });

    test('a session being ended is matched on its server\'s routes, by the '
        'address as a session owner is told and only with the same client '
        'certificate', () async {
      final ending = sessionToken(user: 'user-a', session: 'a-1');
      final tokenB = sessionToken(user: 'user-b', session: 'b-1');
      const withCertificate = ServerConfig(
        id: 'b',
        name: 'B',
        url: 'https://b.example',
        mtlsCertificateChainPem: 'chain-one',
        mtlsPrivateKeyPem: 'key-one',
      );
      await storage.saveServerConfigs([chatA, withCertificate]);
      await storage.setActiveServerId('a');
      await storage.saveAuthToken(ending);
      await keychain.write(key: 'auth_token_server_v1:b', value: tokenB);

      final result = await signOutOfA(ending);
      check(given(result)).deepEquals([('b', 'https://b.example', tokenB)]);

      ServerConfig elsewhere({
        String? chain,
        String? key,
        String url = 'https://b.example',
      }) => ServerConfig(
        id: 'unsaved',
        name: 'B',
        url: url,
        mtlsCertificateChainPem: chain,
        mtlsPrivateKeyPem: key,
      );
      for (final url in ['https://b.example', 'https://B.example//']) {
        check(
          storage.isOpenWebUiSessionBeingEnded(
            elsewhere(chain: 'chain-one', key: 'key-one', url: url),
            tokenB,
          ),
        ).isTrue();
      }
      check(
        storage.isOpenWebUiSessionBeingEnded(
          elsewhere(chain: 'chain-two', key: 'key-two'),
          tokenB,
        ),
      ).isFalse();
      check(storage.isOpenWebUiSessionBeingEnded(elsewhere(), tokenB))
          .isFalse();
    });

    test('more sessions handed on than the record keeps answered are all '
        'still being ended while their requests run', () async {
      final ending = sessionToken(user: 'user-a', session: 'a-1');
      final others = [
        for (var i = 0; i < 40; i++)
          (
            config: ServerConfig(
              id: 'o$i',
              name: 'O$i',
              url: 'https://o$i.example',
            ),
            token: sessionToken(user: 'user-o$i', session: 'o-$i'),
          ),
      ];
      await storage.saveServerConfigs([
        chatA,
        for (final other in others) other.config,
      ]);
      await storage.setActiveServerId('a');
      await storage.saveAuthToken(ending);
      for (final other in others) {
        await keychain.write(
          key: 'auth_token_server_v1:${other.config.id}',
          value: other.token,
        );
      }

      final result = await signOutOfA(ending);

      check(result.othersWiped).length.equals(40);
      for (final other in others) {
        check(
          because: other.config.id,
          storage.isOpenWebUiSessionBeingEnded(other.config, other.token),
        ).isTrue();
      }
    });

    test('a session handed on twice stays being ended until both of its '
        'requests failed', () async {
      final ending = sessionToken(user: 'user-a', session: 'a-1');
      final tokenB = sessionToken(user: 'user-b', session: 'b-1');
      const b = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
      // B's vault is never deleted: the next failed sign-out hands it on
      // again.
      keychain.undeletable = 'auth_token_server_v1:b';
      for (var i = 0; i < 2; i++) {
        await storage.saveServerConfigs([chatA, b]);
        await storage.setActiveServerId('a');
        await storage.saveAuthToken(ending);
        await keychain.write(key: 'auth_token_server_v1:b', value: tokenB);
        final result = await signOutOfA(ending);
        check(given(result)).deepEquals([('b', 'https://b.example', tokenB)]);
      }
      keychain.undeletable = null;

      storage.openWebUiSessionNotEnded(b, tokenB);
      check(storage.isOpenWebUiSessionBeingEnded(b, tokenB)).isTrue();
      storage.openWebUiSessionNotEnded(b, tokenB);
      check(storage.isOpenWebUiSessionBeingEnded(b, tokenB)).isFalse();
    });

    for (final (failing, deleteFails, purged) in [
      ('a delete of its slots', 'auth_token_v2', false),
      ('a delete of its vault', 'auth_token_server_v1:a', false),
      ('the purge', null, false),
      ('nothing', null, true),
    ]) {
      test('the account in use\'s other session, in its vault, is given with '
          'its config as it was, its proxy cookie included, $failing '
          'failing', () async {
        final ending = sessionToken(user: 'user-a', session: 'a-2');
        final stale = sessionToken(user: 'user-a', session: 'a-1');
        await storage.saveServerConfigs([
          const ServerConfig(
            id: 'a',
            name: 'A',
            url: 'https://a.example',
            customHeaders: {'Cookie': 'proxy=a-own'},
          ),
        ]);
        await storage.setActiveServerId('a');
        await storage.saveAuthToken(ending);
        await keychain.write(key: 'auth_token_server_v1:a', value: stale);
        keychain.undeletable = deleteFails;

        final result = await signOutOfA(ending, purged: purged);
        keychain.undeletable = null;

        check(result.error == null).equals(purged);
        check(given(result)).deepEquals([('a', 'https://a.example', stale)]);
        check(result.othersWiped.single.config.customHeaders['Cookie'])
            .equals('proxy=a-own');
      });
    }

    test('a sign-out naming no account, with none kept as in use, keeps the '
        'only account\'s other vaulted session for ending', () async {
      final live = sessionToken(user: 'user-a', session: 'a-2');
      final stale = sessionToken(user: 'user-a', session: 'a-1');
      for (final purged in [false, true]) {
        await storage.saveServerConfigs([chatA]);
        await storage.setActiveServerId('a');
        await storage.saveAuthToken(live);
        await keychain.write(key: 'auth_token_server_v1:a', value: stale);
        await PreferencesStore.remove(PreferenceKeys.activeServerId);

        final result = await signOutOfA(null, purged: purged, named: false);

        check(given(result)).deepEquals([('a', 'https://a.example', stale)]);
      }
    });

    test('an account whose token cannot be read is left out, and the others '
        'are given', () async {
      final ending = sessionToken(user: 'user-a', session: 'a-1');
      final tokenB = sessionToken(user: 'user-b', session: 'b-1');
      await storage.saveServerConfigs([
        chatA,
        const ServerConfig(id: 'b', name: 'B', url: 'https://b.example'),
        const ServerConfig(id: 'c', name: 'C', url: 'https://c.example'),
      ]);
      await storage.setActiveServerId('a');
      await storage.saveAuthToken(ending);
      await keychain.write(key: 'auth_token_server_v1:b', value: tokenB);
      await keychain.write(
        key: 'auth_token_server_v1:c',
        value: sessionToken(user: 'user-c', session: 'c-1'),
      );
      keychain.unreadable = 'auth_token_server_v1:c';

      final result = await signOutOfA(ending);
      keychain.unreadable = null;

      check(result.error).isNotNull();
      check(given(result)).deepEquals([('b', 'https://b.example', tokenB)]);
    });
  });

  // What each address keeps for a, whether b keeps its cookie, and [typed]:
  // the headers the edit replaces a's with, if it does.
  const lan = 'http://10.0.0.2:3000';
  const typed = {'Cookie': 'proxy=typed'};
  for (final (edit, url, headers, home, other, bStays) in [
    ('respells an address', 'https://chat.example.com/', null, 'a', 'a-lan', true),
    ('names the server\'s other address', lan, null, 'a', 'a-lan', true),
    ('clears the headers there', lan, <String, String>{}, 'a', null, true),
    ('gives another cookie there', lan, typed, 'a', 'typed', true),
    ('moves an address', 'https://chat.example.org', null, null, 'a-lan', false),
    ('moves it with a cookie', 'https://chat.example.org', typed, 'typed', 'a-lan', false),
  ]) {
    test('an edit that $edit leaves each address the cookies captured or '
        'given there, and answers what was saved', () async {
      await storage.saveServerConfigs([
        for (final id in ['a', 'b'])
          ServerConfig(
            id: id,
            name: 'Chat',
            url: 'https://chat.example.com',
            customHeaders: {'Cookie': 'proxy=$id'},
          ),
      ]);
      final saved =
          (await storage.getOpenWebUiRegistryStrict()).servers.single;
      await storage.saveServer(
        OpenWebUiServer(
          id: saved.id,
          name: saved.name,
          endpoints: [
            ...saved.endpoints,
            OpenWebUiEndpoint(id: 'lan', url: 'http://10.0.0.2:3000'),
          ],
        ),
      );
      // a has signed in at the other address as well.
      final [a, b] = await storage.getServerConfigs();
      await storage.saveServerConfigs([
        a.copyWith(
          url: 'http://10.0.0.2:3000',
          customHeaders: {'Cookie': 'proxy=a-lan'},
        ),
        b,
      ]);

      final answered = await storage.editServerConfig(
        'a',
        (stored) => stored.copyWith(
          url: url,
          customHeaders: headers ?? stored.customHeaders,
        ),
        replacesHeaders: headers != null,
      );

      final registry = await storage.getOpenWebUiRegistryStrict();
      final homeId = saved.endpoints.single.id;
      check(registry.account('a')!.capturedHeaders).deepEquals({
        if (home != null) homeId: {'Cookie': 'proxy=$home'},
        if (other != null) 'lan': {'Cookie': 'proxy=$other'},
      });
      check(registry.account('b')!.capturedHeaders).deepEquals({
        if (bStays) homeId: {'Cookie': 'proxy=b'},
      });
      final cookie = url == lan ? other : home;
      check(answered!.url).equals(url);
      check(answered.customHeaders).deepEquals({
        if (cookie != null) 'Cookie': 'proxy=$cookie',
      });
    });
  }

  test('a duplicate account merges when its token was renewed since the '
      'merge was decided; another session there declines it', () async {
    final decided = sessionToken(user: 'user-a', session: 'session-a', exp: 1);
    for (final (held, merges) in [
      (sessionToken(user: 'user-a', session: 'session-a', exp: 2), true),
      (sessionToken(user: 'user-a', session: 'session-b', exp: 2), false),
    ]) {
      await storage.saveServerConfigs([
        const ServerConfig(id: 'existing', name: 'Chat', url: 'https://c.ex'),
        const ServerConfig(id: 'added', name: 'Chat', url: 'https://c.ex'),
      ]);
      await storage.setActiveServerId('added');
      await storage.saveAuthToken(held);

      final merged = await storage.mergeActiveAccountInto(
        'existing',
        expectedSourceAccountId: 'added',
        expectedToken: decided,
      );

      check(merged).equals(merges);
      check(await storage.getActiveServerId()).equals(
        merges ? 'existing' : 'added',
      );
    }
  });

  const chat = ServerConfig(id: 'a', name: 'Chat', url: 'https://c.ex');
  for (final (name, signIn) in <(String, Future<bool> Function())>[
    (
      'a sign-in',
      () async => storage.commitExistingServerSession(
        ownership: (await storage.captureServerSessionOwnership(
          validatedConfig: chat,
          requireActive: true,
        ))!,
        token: 'new-token',
        canCommit: () => true,
        publish: () {},
      ),
    ),
    (
      'a proxy sign-in',
      () async => storage.commitServerConfigCandidateSession(
        candidate: chat,
        transactionId: (await storage.stageServerConfigCandidate(
          chat,
        )).transactionId,
        token: 'new-token',
        canCommit: () => true,
        publish: () {},
      ),
    ),
    (
      'a sign-in on an added account of the same user',
      () async {
        await storage.saveServerConfigs([
          chat,
          const ServerConfig(id: 'added', name: 'Chat', url: 'https://c.ex'),
        ]);
        await storage.setActiveServerId('added');
        await storage.saveAuthToken('new-token');
        return storage.mergeActiveAccountInto(
          'a',
          expectedSourceAccountId: 'added',
        );
      },
    ),
  ]) {
    test('$name ends the note of a refused pasted token; proving the user '
        'does not', () async {
      await storage.saveServerConfigs([chat]);
      await storage.setActiveServerId('a');
      await storage.notePastedTokenSignInCleared('a');

      await storage.bindAccountUser('a', 'user-a');
      check(await storage.lastSignedInWithPastedToken('a')).isTrue();

      check(await signIn()).isTrue();
      check(await storage.lastSignedInWithPastedToken('a')).isFalse();
    });
  }
}

/// The keychain, with one key read as failing while [unreadable] names it,
/// one read of a key failing once ([failRead]), and one whose delete fails
/// while [undeletable] names it.
final class _Keychain extends InMemorySecureKeyValueStore {
  String? unreadable;
  String? undeletable;
  ({String key, int at})? _failing;
  var _reads = 0;

  /// The [at]th read of [key] from now fails; the others do not.
  void failRead(String key, {required int at}) {
    _failing = (key: key, at: at);
    _reads = 0;
  }

  @override
  Future<String?> read({required String key}) {
    if (key == unreadable) throw StateError('keychain locked');
    if (key == _failing?.key && ++_reads == _failing?.at) {
      throw StateError('keychain busy');
    }
    return super.read(key: key);
  }

  @override
  Future<void> delete({required String key}) {
    if (key == undeletable) throw StateError('keychain refused');
    return super.delete(key: key);
  }
}
