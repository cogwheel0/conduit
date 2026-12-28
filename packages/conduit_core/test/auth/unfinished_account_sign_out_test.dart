/// A sign-out of account A that is cut short: what is left of A goes at the next
/// start, and B stays signed in.
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/persistence/unfinished_sign_outs.dart';
import 'package:conduit_core/ports/key_value_store.dart';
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
