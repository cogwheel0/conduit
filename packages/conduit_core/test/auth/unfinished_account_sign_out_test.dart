/// A sign-out of account A that is cut short: what is left of A goes at the next
/// start, and B stays signed in.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/address_check_client.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/persistence/unfinished_sign_outs.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import '../support/sign_out_device.dart';

void main() {
  late SignOutDevice device;

  Future<void> open() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open();
    await device.twoAccounts();
  }

  Future<void> close() async {
    await device.close();
    PreferencesStore.debugReset();
  }

  Future<void> signOut(SignOutProcess process) {
    if (!device.server.answer.isCompleted) device.server.answer.complete();
    return process.auth.logout();
  }

  Future<void> bGoesOn(SignOutProcess process) async {
    await process.auth.switchToAccount('b');
    final onB = await process.settled();
    check(onB.token).equals(tokenB);
    check(onB.error).isNull();
    await device.checkKept('b', tokenB);
  }

  test('the app ending before any write of it', () async {
    var cutShort = 0;
    for (var writes = 0; ; writes++) {
      await open();
      try {
        final process = await device.start();
        final ended = device.endsAfter(writes).then((_) => true);
        final goesOut = signOut(process).then((_) => false);
        if (!await Future.any([ended, goesOut])) {
          await device.checkSignedOut('a', tokenA);
          break;
        }
        final named = UnfinishedSignOuts.stored();
        check(because: '$writes', named.all).isFalse();
        final next = await device.startsAgain();
        if (named.any) {
          cutShort++;
          check(because: '$writes', next.current.isAuthenticated).isFalse();
          check(because: '$writes', next.current.error).isNull();
          await device.checkSignedOut('a', tokenA);
        } else if (cutShort == 0) {
          // Not begun: nothing of it was deleted.
          await device.checkKept('a', tokenA);
        }
        check(because: '$writes', device.markerSet).isFalse();
        await device.checkKept('b', tokenB);
        await bGoesOn(next);
      } finally {
        await close();
      }
    }
    await close();
    // The mark, each of A's entries, and the mark again.
    check(cutShort).isGreaterThan(3);
  });

  group('with a keychain that refuses to delete', () {
    setUp(open);
    tearDown(close);

    for (final key in ['auth_token_v2', 'user_credentials_v2']) {
      test('$key: A stays held until it can be, and B stays signed in',
          () async {
        final process = await device.start();
        device.secure.alwaysRefusedDeleteKey = key;
        await signOut(process);
        check(process.current.error).isNotNull();
        await device.checkKept('b', tokenB);

        final next = await device.startsAgain();
        check(next.current.isAuthenticated).isFalse();
        check(next.current.error).isNotNull();
        check(UnfinishedSignOuts.stored().accounts).deepEquals({'a'});
        await device.checkKept('b', tokenB);

        device.secure.alwaysRefusedDeleteKey = null;
        await next.auth.refresh();
        check((await next.settled()).error).isNull();
        check(device.markerSet).isFalse();
        await device.checkSignedOut('a', tokenA);
        await bGoesOn(next);
      });
    }

    test('B goes on beside what is left of A, which nobody can go back to, and '
        'a new sign-in to B leaves it marked', () async {
      final process = await device.start();
      await process.auth.switchToAccount('b');
      await process.settled();
      // Left by a sign-out of A.
      await PreferencesStore.put(PreferenceKeys.incompleteLogoutAccounts, ['a']);
      device.secure.alwaysRefusedDeleteKey = 'auth_token_server_v1:a';

      final next = await device.startsAgain();
      check(next.current.token).equals(tokenB);
      check(next.current.error).isNull();
      check(await next.auth.loginWithApiKey(tokenB)).isTrue();
      check(UnfinishedSignOuts.stored().accounts).deepEquals({'a'});

      device.secure.alwaysRefusedDeleteKey = null;
      final last = await device.startsAgain();
      check(last.current.token).equals(tokenB);
      check(device.markerSet).isFalse();
      await device.checkSignedOut('a', tokenA);
    });
  });

  group('whose it is', () {
    setUp(open);
    tearDown(close);

    /// B in use and signed in, and A's sign-out left unfinished.
    Future<SignOutProcess> besideA() async {
      final process = await device.start();
      await process.auth.switchToAccount('b');
      await process.settled();
      await PreferencesStore.put(PreferenceKeys.incompleteLogoutAccounts, ['a']);
      return device.startsAgain();
    }

    test('is A\'s still while its mark is being taken away: another refresh '
        'meanwhile leaves B signed in', () async {
      device.secure.alwaysRefusedDeleteKey = 'auth_token_server_v1:a';
      final process = await besideA();
      device.secure.alwaysRefusedDeleteKey = null;
      final preferences = _SlowToForget({
        for (final key in PreferencesStore.keys())
          key: PreferencesStore.getRaw(key),
      });
      PreferencesStore.debugOverride(preferences);

      final first = process.auth.refresh();
      await preferences.forgetting.future;
      final second = process.auth.refresh();
      await pumpEventQueue();
      preferences.answer.complete();
      await Future.wait([first, second]);

      check((await process.settled()).token).equals(tokenB);
      await device.checkKept('b', tokenB);
      await device.checkSignedOut('a', tokenA);
      check(device.markerSet).isFalse();
    });

    test('is everybody\'s until everybody\'s sign-in is gone, also when that '
        'could not be written, and A signs out after it', () async {
      final process = await device.start();
      PreferencesStore.debugOverride(
        _RefusesMarkForAll({
          for (final key in PreferencesStore.keys())
            key: PreferencesStore.getRaw(key),
        }),
      );
      final fence = process.container.read(
        incompleteLogoutFenceProvider.notifier,
      );
      await check(fence.mark()).throws<StateError>();
      check(fence.left.all).isTrue();

      await signOut(process);
      await device.checkSignedOut('a', tokenA);
      await device.checkSignedOut('b', tokenB);
      check(fence.left.any).isFalse();
      check(process.container.read(incompleteLogoutFenceProvider)).isFalse();
    });

    test('is not the account\'s in use, nor one\'s to be added, while A\'s can\'t '
        'be finished', () async {
      device.secure.alwaysRefusedDeleteKey = 'auth_token_server_v1:a';
      final process = await besideA();
      final auth = process.auth;
      check(process.current.token).equals(tokenB);
      check(auth.signOutUnfinished).isFalse();
      check(auth.signOutUnfinishedFor('a')).isTrue();
      const added = ServerConfig(
        id: 'd',
        name: 'D',
        url: 'https://d.example',
        customHeaders: {'Cookie': 'proxy_session=d'},
      );
      check(await auth.selectUnauthenticatedServerConfig(added)).isTrue();
      check(auth.signOutUnfinished).isFalse();
      check(UnfinishedSignOuts.stored().accounts).deepEquals({'a'});
    });
  });

  for (final watched in [true, false]) {
    test('holds the device\'s own connections while its account is the one in use, '
        'however that changes, ${watched ? 'watched' : 'asked now and then'}', () async {
      await open();
      addTearDown(close);
      // Neither C nor D has a session.
      const d = ServerConfig(id: 'd', name: 'D', url: 'https://d.example');
      await device.storage.saveServerConfigs([serverA, serverB, serverC, d]);
      final process = await device.start();
      final container = process.container;
      if (watched) container.listen(deviceConnectionsHeldProvider, (_, _) {});
      final fence = container.read(incompleteLogoutFenceProvider.notifier);
      Future<void> nowOn(String id) async {
        await container.read(activeServerProvider.future);
        await pumpEventQueue();
        check(PreferencesStore.getString(PreferenceKeys.activeServerId))
            .equals(id);
        check(fence.left.accounts).deepEquals({'c'});
        check(
          because: 'on $id',
          container.read(deviceConnectionsHeldProvider),
        ).equals(id == 'c');
      }

      await fence.mark(accounts: {'c'});
      await nowOn('a');
      for (final id in ['c', 'd', 'c']) {
        await process.auth.switchToAccount(id);
        await nowOn(id);
      }
    });
  }

  test('the client in use asks for its own account, also when none is kept as '
      'in use', () async {
    await open();
    addTearDown(close);
    device.secure.alwaysRefusedDeleteKey = 'auth_token_server_v1:a';
    final process = await device.start(openWebUi: _NoAnswer());
    await process.auth.switchToAccount('b');
    await process.settled();
    bool held() {
      final api = process.container.read(apiServiceProvider)!;
      check(api.serverConfig.id).equals('b');
      return api.cookieCustomHeaderSuppressed;
    }

    final fence = process.container.read(
      incompleteLogoutFenceProvider.notifier,
    );
    await PreferencesStore.remove(PreferenceKeys.activeServerId);
    await fence.mark(accounts: {'a'});
    check(because: 'a client built then', held()).isFalse();
    // Each one the refresh goes through is told, and soon replaced.
    final clients = <ApiService>[];
    process.container.listen(
      apiServiceProvider,
      (_, api) => clients.add(api!),
      fireImmediately: true,
    );
    await process.auth.refresh();
    check(fence.left.accounts).deepEquals({'a'});
    check(
      because: 'those told',
      clients.where((api) => api.cookieCustomHeaderSuppressed),
    ).isEmpty();
    check(because: 'the one after it', held()).isFalse();
    await fence.mark(accounts: {'b'}, publishState: false);
    process.container.invalidate(apiServiceProvider);
    check(because: 'its own', held()).isTrue();
  });

  for (final inUse in ['a', 'b']) {
    test('with $inUse in use, A\'s keeps A\'s cookie off every client made for '
        'A, and off no other account\'s', () async {
      await open();
      addTearDown(close);
      final process = await device.start();
      if (inUse == 'b') {
        await process.auth.switchToAccount('b');
        await process.settled();
      }
      await process.container
          .read(incompleteLogoutFenceProvider.notifier)
          .mark(accounts: {'a'}, publishState: false);

      bool sendsCookie(ApiService api) {
        addTearDown(api.dispose);
        return !api.cookieCustomHeaderSuppressed;
      }

      ServerConfig server(String id) => ServerConfig(
        id: id,
        name: id,
        url: 'https://$id.example',
        customHeaders: {'Cookie': 'proxy_session=$id'},
      );
      for (final id in ['a', 'b', 'being-added']) {
        check(
          because: 'saved sign-in of $id',
          sendsCookie(
            process.container.read(savedCredentialAuthApiFactoryProvider)(
              serverConfig: server(id),
              workerManager: process.container.read(workerManagerProvider),
            ),
          ),
        ).equals(id != 'a');
        check(
          because: 'address check with the cookie of $id',
          sendsCookie(
            buildAddressCheckApi(
              process.container,
              server('draft'),
              cookieOf: id,
              route: (routing: ServerTailscaleRouting.auto, routerFor: null),
            ),
          ),
        ).equals(id != 'a');
      }
    });
  }

  test('a full sign-out cut short clears everybody, also beside one of '
      'A\'s', () async {
    await open();
    addTearDown(close);
    await device.start();
    await PreferencesStore.put(PreferenceKeys.incompleteLogoutAccounts, ['a']);
    await device.markUnfinishedForAll();
    final next = await device.startsAgain();
    check(next.current.isAuthenticated).isFalse();
    await device.checkSignedOut('a', tokenA);
    await device.checkSignedOut('b', tokenB);
    check(device.markerSet).isFalse();
  });
}

/// A server that can't be reached.
final class _NoAnswer implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) => throw DioException.connectionError(
    requestOptions: options,
    reason: 'unreachable',
  );

  @override
  void close({bool force = false}) {}
}

/// Forgets the accounts named at once, and says so only when let.
final class _SlowToForget extends InMemoryKeyValueStore {
  _SlowToForget(super.seed);

  final forgetting = Completer<void>();
  final answer = Completer<void>();

  @override
  Future<bool> remove(String key) async {
    final removed = await super.remove(key);
    if (key == PreferenceKeys.incompleteLogoutAccounts &&
        !forgetting.isCompleted) {
      forgetting.complete();
      await answer.future;
    }
    return removed;
  }
}

/// Doesn't take the first mark for everybody.
final class _RefusesMarkForAll extends InMemoryKeyValueStore {
  _RefusesMarkForAll(super.seed);

  var _refused = false;

  @override
  Future<bool> setBool(String key, bool value) async {
    if (key == PreferenceKeys.incompleteLogoutFence && !_refused) {
      _refused = true;
      return false;
    }
    return super.setBool(key, value);
  }
}
