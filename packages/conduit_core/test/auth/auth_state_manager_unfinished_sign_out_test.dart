import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_account_owner_marker.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:test/test.dart';

import '../support/openwebui_session_tokens.dart';
import '../support/sign_out_device.dart';

const _tokenC = tokenNew;
const _live = 'auth_token_v2';

/// A's sign-out can't be finished while other accounts are signed in: only A
/// loses its sign-in, nobody is restored beside what is left of it, and what
/// is left never passes to another account. Over the real storage.
void main() {
  late SignOutDevice device;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open();
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
  });

  Set<String>? named() => PreferencesStore.getStringList(
    PreferenceKeys.incompleteLogoutAccounts,
  )?.toSet();

  /// As the app keeps it for every account its server accepted.
  Future<void> own(String id, String token) =>
      const PreferencesOpenWebUiAccountOwnerMarkerStore().write(
        id,
        openWebUiAccountOwnerMarker(token: token, userId: 'user-$id')!,
      );

  /// A in use, B and C signed in beside it.
  Future<void> threeAccounts() async {
    await device.twoAccounts();
    await device.secure.write(
      key: 'auth_token_server_v1:c',
      value: _tokenC,
    );
    await own('a', tokenA);
    await own('b', tokenB);
    await own('c', _tokenC);
  }

  Future<void> signOut(SignOutProcess process) async {
    if (!device.server.answer.isCompleted) device.server.answer.complete();
    await process.auth.logout();
  }

  Future<void> othersKept() async {
    await device.checkKept('b', tokenB);
    check(await device.secure.read(key: 'auth_token_server_v1:c'))
        .equals(_tokenC);
  }

  group('a token of A\'s the device refuses to delete never passes to another '
      'account', () {
    final ways = <String, Future<void> Function(AuthStateManager)>{
      'a switch to an account signed out': (auth) => auth.switchToAccount('d'),
      'a switch to an account signed in': (auth) => auth.switchToAccount('b'),
      'an account added': (auth) => auth.selectUnauthenticatedServerConfig(
        const ServerConfig(id: 'e', name: 'E', url: 'https://e.example'),
      ),
      'a park': (auth) => auth.parkActiveAccount(),
    };
    for (final MapEntry(key: way, value: move) in ways.entries) {
      for (final shown in [true, false]) {
        test('$way, ${shown ? '' : 'nothing showing whose it is, '}then a '
            'restart', () async {
          await threeAccounts();
          await device.storage.saveServerConfigs([
            ...await device.storage.getServerConfigs(),
            const ServerConfig(id: 'd', name: 'D', url: 'https://d.example'),
          ]);
          if (!shown) {
            await const PreferencesOpenWebUiAccountOwnerMarkerStore()
                .remove('a');
          }
          device.secure.alwaysRefusedDeleteKey = _live;
          var process = await device.start();
          await signOut(process);

          Future<void> neverAs(String when) async {
            final now = process.current;
            check(because: when, now.token).not((it) => it.equals(tokenA));
            check(because: when, process.container.read(apiAuthTokenMirrorProvider))
                .not((it) => it.equals(tokenA));
            for (final id in ['b', 'c', 'd', 'e']) {
              check(
                because: '$when, $id',
                await device.secure.read(key: 'auth_token_server_v1:$id'),
              ).not((it) => it.equals(tokenA));
            }
          }

          await neverAs('signed out');
          await move(process.auth).then<void>((_) {}, onError: (Object _) {});
          await neverAs('moved');
          for (var start = 0; start < 2; start++) {
            await device.restart();
            process = await device.start();
            await neverAs('restarted $start');
            // On from there: what is live is filed for the account left.
            for (final next in ['b', 'd', 'c']) {
              await process.auth
                  .switchToAccount(next)
                  .then<void>((_) {}, onError: (Object _) {});
              await neverAs('restarted $start, on to $next');
            }
          }

          device.secure.alwaysRefusedDeleteKey = null;
          await process.auth.refresh();
          await process.settled();
          await neverAs('deletable again');
          await device.checkSignedOut('a', tokenA);
          check(device.markerSet).isFalse();
          check(named()).isNull();
          // Only A's own server was ever sent it.
          check(
            device.server.requests
                .where((it) => it.token == tokenA)
                .map((it) => it.url)
                .toSet(),
          ).isA<Set<String>>().every((it) => it.equals(serverA.url));
        });
      }
    }

    for (final shown in [true, false]) {
      test('found live under D at a start, '
          '${shown ? 'D\'s own' : 'nothing showing whose it is'}', () async {
        await threeAccounts();
        await device.storage.saveServerConfigs([
          serverA.copyWith(isActive: false),
          serverB,
          const ServerConfig(id: 'd', name: 'D', url: 'https://d.example'),
        ]);
        await device.storage.setActiveServerId('d');
        await device.secure.write(key: _live, value: tokenA);
        await const PreferencesOpenWebUiAccountOwnerMarkerStore().remove('a');
        if (shown) await own('d', tokenA);
        await PreferencesStore.put(PreferenceKeys.incompleteLogoutAccounts, [
          'a',
        ]);
        await PreferencesStore.put(PreferenceKeys.incompleteLogoutFence, true);
        await device.restart();

        final process = await device.start();

        check(process.current.isAuthenticated).equals(shown);
        check(await device.secure.read(key: _live))
            .equals(shown ? tokenA : null);
        check(await device.secure.read(key: 'auth_token_server_v1:b'))
            .equals(shown ? tokenB : null);
        check(device.markerSet).isFalse();
      });
    }
  });

  for (final (what, fail, mend) in <(
    String,
    void Function(SignOutDevice),
    void Function(SignOutDevice),
  )>[
    (
      'the web view not purged',
      (device) => device.webView.purgeSucceeds = false,
      (device) => device.webView.purgeSucceeds = true,
    ),
    (
      // Neither deleted nor emptied.
      'a leftover the device keeps',
      (device) {
        const key = 'browser_sign_in_session_v1:a';
        unawaited(device.secure.write(key: key, value: 'invented-session'));
        device.secure
          ..alwaysRefusedDeleteKey = key
          ..unwritableKey = key;
      },
      (device) => device.secure
        ..alwaysRefusedDeleteKey = null
        ..unwritableKey = null,
    ),
  ]) {
    test('$what: the others are held, not signed out, and come back once it '
        'is done, after a cancelled Add Account and a restart too', () async {
      await threeAccounts();
      fail(device);
      var process = await device.start();
      await signOut(process);

      check(device.markerSet).isTrue();
      check(named()).isNotNull().deepEquals({'a'});
      check(process.current.status).equals(AuthStatus.unauthenticated);
      check((await device.secure.readAll()).values)
          .not((it) => it.contains(tokenA));
      await othersKept();

      Future<void> held(String when) async {
        final now = await process.settled();
        check(because: when, now.status).equals(AuthStatus.error);
        check(because: when, now.token).isNull();
        check(because: when, now.error).equals(accountHeldMessage);
        await othersKept();
      }

      await process.auth.switchToAccount('b');
      await held('switched');
      // Add Account, then Cancel.
      const added = ServerConfig(id: 'e', name: 'E', url: 'https://e.example');
      check(await process.auth.selectUnauthenticatedServerConfig(added))
          .isTrue();
      await process.auth.abandonPendingAccount('e', thenActivate: 'b');
      await held('Add Account cancelled');
      check(await process.auth.silentLogin()).isFalse();
      await held('the saved password tried');
      await device.restart();
      process = await device.start();
      await held('restarted');

      mend(device);
      await process.auth.retryConnectionIssue();
      check((await process.settled()).token).equals(tokenB);
      check(device.markerSet).isFalse();
      check(named()).isNull();
      await othersKept();
      await process.auth.switchToAccount('c');
      check((await process.settled()).token).equals(_tokenC);
      check(await process.auth.switchToAccount('a')).isFalse();
    });
  }

  test('B signed out while A is unfinished: both are named until the clean-up '
      'is done, and C keeps its sign-in', () async {
    await threeAccounts();
    device.webView.purgeSucceeds = false;
    final process = await device.start();
    await signOut(process);
    await process.auth.switchToAccount('b');
    await process.auth.logout();

    check(named()).isNotNull().deepEquals({'a', 'b'});
    await device.checkSignedOut('a', tokenA);
    await device.checkSignedOut('b', tokenB);

    device.webView.purgeSucceeds = true;
    await process.auth.switchToAccount('c');
    check((await process.settled()).token).equals(_tokenC);
    check(named()).isNull();
    check(device.markerSet).isFalse();
  });

  test('a second session of A\'s it deletes is ended at its server too, and '
      'no other account\'s', () async {
    await threeAccounts();
    final ending = sessionToken(user: 'user-a', session: 'a-1');
    final other = sessionToken(user: 'user-a', session: 'a-2');
    await device.storage.saveAuthToken(ending);
    await device.secure.write(key: 'auth_token_server_v1:a', value: other);

    final result = await device.storage.signOutSession(
      accountId: 'a',
      token: ending,
      newerSessionCommitted: () => false,
      markIncomplete: (_) async => true,
      retireMarker: () async => true,
      webViewPurge: Future.value(false),
    );

    check(result.error).isNotNull();
    check(result.othersWiped.map((it) => (it.config.id, it.token)))
        .deepEquals([('a', other)]);
    await othersKept();
  });

  for (final key in ['auth_token_server_v1:a', 'user_credentials_server_v1:a']) {
    test('what the device refuses to delete is emptied ($key): the others come '
        'back at the next refresh', () async {
      await threeAccounts();
      final process = await device.start();
      await process.auth.switchToAccount('b');
      device.webView.purgeSucceeds = false;
      await signOut(process);
      // A's, from a sign-out before this one that is unfinished too.
      await PreferencesStore.put(PreferenceKeys.incompleteLogoutAccounts, [
        'a',
        'b',
      ]);
      device
        ..webView.purgeSucceeds = true
        ..secure.alwaysRefusedDeleteKey = key;

      await process.auth.switchToAccount('c');

      check((await process.settled()).token).equals(_tokenC);
      check(device.markerSet).isFalse();
      check((await device.secure.read(key: key)) ?? '').isEmpty();
    });
  }

  test('a Reset beside it clears every account, whatever was named', () async {
    await threeAccounts();
    device.webView.purgeSucceeds = false;
    final process = await device.start();
    await signOut(process);

    final fence = process.container
        .read(incompleteLogoutFenceProvider.notifier);
    await fence.persist(true);

    check(fence.accounts).isNull();
    check(named()).isNull();
    await process.auth.refresh();
    check(await device.secure.read(key: 'auth_token_server_v1:b')).isNull();
    check(await device.secure.read(key: 'auth_token_server_v1:c')).isNull();
  });

  /// Closing the app before each write in turn, over what was stored then.
  for (final before in ['nothing owed', 'names an old marker left behind']) {
    test('the app closed before any write of a sign-out, $before: the next '
        'start signs out A alone, or every account', () async {
      final prefs = _Preferences();
      PreferencesStore.debugOverride(prefs);
      await threeAccounts();
      if (before != 'nothing owed') {
        await PreferencesStore.put(PreferenceKeys.incompleteLogoutAccounts, [
          'c',
        ]);
      }
      final process = await device.start();
      final moments = <(String, _Preferences, Map<String, String>)>[];
      void note(String write) => moments.add((
        write,
        _Preferences(prefs.stored),
        device.secure.stored,
      ));
      prefs.beforeWrite = note;
      device.secure.beforeWrite = note;
      await signOut(process);
      note('done');
      prefs.beforeWrite = null;
      device.secure.beforeWrite = null;

      final writes = [for (final (write, _, _) in moments) write];
      final marked = writes.indexOf(PreferenceKeys.incompleteLogoutFence);
      check(writes.indexOf(PreferenceKeys.incompleteLogoutAccounts))
        ..isGreaterThan(-1)
        ..isLessThan(marked);
      check(writes.indexWhere((it) => it.startsWith('delete ')))
          .isGreaterThan(marked);

      for (final (i, (write, stored, secrets)) in moments.indexed) {
        final why = 'closed before write $i, $write';
        PreferencesStore.debugOverride(stored);
        device.secure.restore(secrets);
        await device.restart();
        final next = await device.start();
        await next.settled();
        check(because: why, device.markerSet).isFalse();
        final b = await device.secure.read(key: 'auth_token_server_v1:b');
        final c = await device.secure.read(key: 'auth_token_server_v1:c');
        check(because: why, [b, c]).deepEquals([tokenB, _tokenC]);
        if (i > marked) {
          check(because: why, next.current.isAuthenticated).isFalse();
          await device.checkSignedOut('a', tokenA);
        } else {
          check(because: why, next.current.token).equals(tokenA);
        }
      }
    });
  }
}

/// Preferences that tell of each write before it lands, and copy as stored.
final class _Preferences extends InMemoryKeyValueStore {
  _Preferences([super.seed]);

  void Function(String key)? beforeWrite;

  Map<String, Object?> get stored => {for (final key in keys) key: get(key)};

  @override
  Future<bool> setBool(String key, bool value) {
    beforeWrite?.call(key);
    return super.setBool(key, value);
  }

  @override
  Future<bool> setString(String key, String value) {
    beforeWrite?.call(key);
    return super.setString(key, value);
  }

  @override
  Future<bool> setStringList(String key, List<String> value) {
    beforeWrite?.call(key);
    return super.setStringList(key, value);
  }

  @override
  Future<bool> remove(String key) {
    beforeWrite?.call(key);
    return super.remove(key);
  }
}
