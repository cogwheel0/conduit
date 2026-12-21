import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_account_owner_marker.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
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

    for (final (failing, deleteFails, purged) in [
      ('a delete of its slots', true, false),
      ('the purge', false, false),
      ('nothing', false, true),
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
        if (deleteFails) keychain.undeletable = 'auth_token_v2';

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
}

/// The keychain, with one key read as failing while [unreadable] names it,
/// and one whose delete fails while [undeletable] names it.
final class _Keychain extends InMemorySecureKeyValueStore {
  String? unreadable;
  String? undeletable;

  @override
  Future<String?> read({required String key}) {
    if (key == unreadable) throw StateError('keychain locked');
    return super.read(key: key);
  }

  @override
  Future<void> delete({required String key}) {
    if (key == undeletable) throw StateError('keychain refused');
    return super.delete(key: key);
  }
}
