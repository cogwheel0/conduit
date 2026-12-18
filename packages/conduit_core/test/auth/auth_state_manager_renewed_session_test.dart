import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:test/test.dart';

import '../support/openwebui_session_tokens.dart';
import '../support/sign_out_device.dart';

/// Account A's Open WebUI 0.14.2 session, renewed: a commit of a token read
/// before the renewal, and a sign-out the renewal lands in. Over the real
/// storage, with the server's sign-out answer held.
void main() {
  late SignOutDevice device;

  final began = sessionToken(user: 'user-a', session: 'session-a');
  final renewed = sessionToken(
    user: 'user-a',
    session: 'session-a',
    exp: 4102444801,
  );

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open();
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
  });

  test('a renewal of A\'s session committed while the sign-out waits for '
      'renewals is still A signing out: every token of it goes, the server '
      'is told with the newest, and A ends signed out', () async {
    await device.twoAccounts(a: began);
    final process = await device.start();
    final renewal = device.holdNextRenewalHold();

    final signingOut = process.auth.logout();
    await renewal.reached.future;
    check(
      await process.auth.commitPrevalidatedProxySession(
        serverConfig: serverA,
        token: renewed,
        user: userOf(renewed)!,
      ),
    ).isTrue();
    renewal.release.complete();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(device.server.endedTokens).deepEquals([renewed]);
    await device.checkSignedOut('a', began);
    await device.checkSignedOut('a', renewed);
    await device.checkKept('b', tokenB);
    check(device.markerSet).isFalse();
    final after = await process.settled();
    check(after.token).isNull();
    check(after.status).equals(AuthStatus.unauthenticated);
    check(device.hostToldSignedOut).deepEquals(['a']);
  });

  for (final serverToldFirst in [true, false]) {
    test('a renewal of A\'s session committed while the app\'s data is wiped '
        '${serverToldFirst ? 'after the server was told' : 'before the '
                  'server could be told (the marker unwritten)'} is still '
        'the session being wiped: the wipe goes on, and A ends signed '
        'out', () async {
      final preferences = _FenceWriteFailsOnce(fails: !serverToldFirst);
      PreferencesStore.debugOverride(preferences);
      await device.twoAccounts(a: began);
      final process = await device.start();

      final clearing = process.auth.logoutAndClearAppData(
        keepServerDetails: false,
        beforeClear: () async {
          check(
            await process.auth.commitPrevalidatedProxySession(
              serverConfig: serverA,
              token: renewed,
              user: userOf(renewed)!,
            ),
          ).isTrue();
        },
      );
      if (serverToldFirst) {
        await device.server.asked.future;
        device.server.answer.complete();
      }

      check(await clearing).equals(FullAppDataClearOutcome.cleared);
      check(device.server.endedTokens).deepEquals([?serverToldFirst ? began : null]);
      final stored = await device.secure.readAll();
      check(stored.values).not((it) => it.contains(renewed));
      final after = await process.settled();
      check(after.token).isNull();
      check(after.status).equals(AuthStatus.unauthenticated);
    });
  }

  group('a commit of a token read before the renewal keeps the renewal in '
      'storage, the client and the auth state alike', () {
    Future<void> checkAgree(SignOutProcess process, {bool saved = true}) async {
      final stored = await device.secure.readAll();
      check(process.current.token).equals(renewed);
      check(process.container.read(apiAuthTokenMirrorProvider))
          .equals(renewed);
      check(stored['auth_token_v2']).equals(renewed);
      if (saved) {
        final credentials = jsonDecode(stored['user_credentials_v2']!) as Map;
        check(credentials['password']).equals(renewed);
      }
    }

    test('a sign-in with it', () async {
      await device.twoAccounts(a: renewed);
      final process = await device.start();

      check(
        await process.auth.loginWithApiKey(began, rememberCredentials: true),
      ).isTrue();

      await checkAgree(process);
    });

    test('a proxy sign-in, a silent sign-in\'s commit, with it', () async {
      await device.twoAccounts(a: renewed);
      final process = await device.start();

      check(
        await process.auth.commitPrevalidatedProxySession(
          serverConfig: serverA,
          token: began,
          user: userOf(began)!,
        ),
      ).isTrue();

      await checkAgree(process, saved: false);
    });

    test('a refresh that reads it from storage', () async {
      await device.twoAccounts(a: renewed);
      final process = await device.start();
      await device.storage.saveAuthToken(began);

      await process.auth.refresh();

      await process.settled();
      check(process.current.token).equals(renewed);
      check(process.container.read(apiAuthTokenMirrorProvider))
          .equals(renewed);
    });
  });
}

/// Preferences whose first write of the incomplete-sign-out marker fails
/// when [fails]: the wipe then goes on without having told the server.
final class _FenceWriteFailsOnce extends InMemoryKeyValueStore {
  _FenceWriteFailsOnce({required this.fails});

  bool fails;

  @override
  Future<bool> setBool(String key, bool value) {
    if (fails && key == PreferenceKeys.incompleteLogoutFence) {
      fails = false;
      throw StateError('preferences unavailable');
    }
    return super.setBool(key, value);
  }
}
