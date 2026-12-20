import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/proxy_renewal.dart';
import 'package:conduit_core/auth/proxy_session.dart';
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

  /// What a renewal of A's session commits, the way any commit does.
  Future<bool> commitRenewal(SignOutProcess process) => process.auth
      .commitPrevalidatedProxySession(
        serverConfig: serverA,
        token: renewed,
        user: userOf(renewed)!,
      )
      .then((committed) => committed, onError: (Object _) => false);

  test('a later token of A\'s session committed while the sign-out runs is '
      'refused: every token of it goes, the server is told, and A ends '
      'signed out', () async {
    await device.twoAccounts(a: began);
    final process = await device.start();
    final renewal = device.holdNextRenewalHold();

    final signingOut = process.auth.logout();
    await renewal.reached.future;
    check(await commitRenewal(process)).isFalse();
    renewal.release.complete();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(device.server.endedTokens).deepEquals([began]);
    await device.checkSignedOut('a', began);
    await device.checkSignedOut('a', renewed);
    await device.checkKept('b', tokenB);
    check(device.markerSet).isFalse();
    final after = await process.settled();
    check(after.token).isNull();
    check(after.status).equals(AuthStatus.unauthenticated);
    check(device.hostToldSignedOut).deepEquals(['a']);
  });

  test('a later token of A\'s session committed while the app\'s data is '
      'wiped, after the server was told, is refused: the wipe goes on, and '
      'A ends signed out', () async {
    await device.twoAccounts(a: began);
    final process = await device.start();

    bool? committed;
    final clearing = process.auth.logoutAndClearAppData(
      keepServerDetails: false,
      beforeClear: () async => committed ??= await commitRenewal(process),
    );
    await device.server.asked.future;
    device.server.answer.complete();

    check(await clearing).equals(FullAppDataClearOutcome.cleared);
    check(committed).equals(false);
    check(device.server.endedTokens).deepEquals([began]);
    final stored = (await device.secure.readAll()).values;
    check(stored.contains(renewed) || stored.contains(began)).isFalse();
    final after = await process.settled();
    check(after.token).isNull();
    check(after.status).equals(AuthStatus.unauthenticated);
  });

  test('a later token of A\'s session committed while the app\'s data is '
      'wiped before the server could be told (the marker unwritten) is the '
      'session being wiped: the wipe goes on, and the server is still told, '
      'with that token', () async {
    PreferencesStore.debugOverride(_FenceWriteFailsOnce());
    await device.twoAccounts(a: began);
    final process = await device.start();
    device.server.answer.complete();

    bool? committed;
    final clearing = process.auth.logoutAndClearAppData(
      keepServerDetails: false,
      beforeClear: () async => committed ??= await commitRenewal(process),
    );

    check(await clearing).equals(FullAppDataClearOutcome.cleared);
    check(committed).equals(true);
    check(device.server.endedTokens).deepEquals([renewed]);
    final stored = (await device.secure.readAll()).values;
    check(stored.contains(renewed) || stored.contains(began)).isFalse();
    final after = await process.settled();
    check(after.token).isNull();
    check(after.status).equals(AuthStatus.unauthenticated);
  });

  test('a wipe that begins with no client (the server reloading) wipes A\'s '
      'session from storage, takes a later token of it committed meanwhile '
      'for its own, and tells the server with that token', () async {
    await device.twoAccounts(a: began);
    final process = await device.start();
    device.server.answer.complete();
    device.clientless = true;
    process.container.invalidate(apiServiceProvider);

    bool? committed;
    final clearing = process.auth.logoutAndClearAppData(
      keepServerDetails: false,
      beforeClear: () async => committed ??= await commitRenewal(process),
    );

    check(await clearing).equals(FullAppDataClearOutcome.cleared);
    check(committed).equals(true);
    check(device.server.endedTokens).deepEquals([renewed]);
    final stored = (await device.secure.readAll()).values;
    check(stored.contains(renewed) || stored.contains(began)).isFalse();
  });

  test('a wipe that begins with a client holding no token tells the server '
      'with the token storage keeps for the account', () async {
    await device.twoAccounts(a: began);
    final process = await device.start();
    device.server.answer.complete();
    process.container.read(apiServiceProvider)!.updateAuthToken(null);

    final outcome = await process.auth.logoutAndClearAppData(
      keepServerDetails: false,
      beforeClear: () async {},
    );

    check(outcome).equals(FullAppDataClearOutcome.cleared);
    check(device.server.endedTokens).deepEquals([began]);
    check((await device.secure.readAll()).values.contains(began)).isFalse();
  });

  test('a proxy renewal that finds the session renewed while it checked '
      'still asks the server again, as Retry does, and the account signs '
      'in', () async {
    final proxied = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => proxied.close(force: true));
    late SignOutProcess process;
    proxied.listen((request) async {
      // While the server answers who the kept session is, it renews, and
      // the connection issue shows again, with the renewed token.
      check(await process.auth.loginWithApiKey(renewed)).isTrue();
      process.auth.onAuthIssue(AuthFailureKind.proxySessionExpired);
      request.response
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'id': 'user-a',
            'email': 'a@example.test',
            'name': 'a',
            'role': 'user',
          }),
        );
      await request.response.close();
    });
    final local = serverA.copyWith(url: 'http://127.0.0.1:${proxied.port}');
    await device.twoAccounts(a: began, aServer: local);
    process = await device.start();
    process.auth.onAuthIssue(AuthFailureKind.proxySessionExpired);
    check(process.current.status).equals(AuthStatus.error);

    await renewProxySessionInPlace(
      process.container,
      activeServer: local,
      capture: const ProxyAuthCapture(cookies: {'proxy_session': 'renewed'}),
    );

    final after = await process.settled();
    check(after.status).equals(AuthStatus.authenticated);
    check(after.token).equals(renewed);
  });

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
      final savedBefore = (await device.secure.readAll())['user_credentials_v2'];

      check(
        await process.auth.commitPrevalidatedProxySession(
          serverConfig: serverA,
          token: began,
          user: userOf(began)!,
        ),
      ).isTrue();

      await checkAgree(process, saved: false);
      // A proxy sign-in keeps no saved sign-in: the password saved before
      // goes with it, as it always did, and holds no token either way.
      check(savedBefore).isNotNull();
      check((await device.secure.readAll())['user_credentials_v2']).isNull();
    });

    test('a refresh that reads it from storage gives the client and the '
        'auth state the later token, and writes nothing to storage', () async {
      await device.twoAccounts(a: renewed);
      final process = await device.start();
      // An earlier token put back in storage behind the auth state's back.
      await device.storage.saveAuthToken(began);
      final savedBefore = (await device.secure.readAll())['user_credentials_v2'];

      await process.auth.refresh();

      await process.settled();
      check(process.current.token).equals(renewed);
      check(process.container.read(apiAuthTokenMirrorProvider))
          .equals(renewed);
      check(process.container.read(apiServiceProvider)?.authToken)
          .equals(renewed);
      // A refresh reads storage and writes nothing: the token it found
      // stays, and the saved sign-in with it.
      final stored = await device.secure.readAll();
      check(stored['auth_token_v2']).equals(began);
      check(stored['user_credentials_v2']).equals(savedBefore);
    });

    test('a commit rolled back after it was shown puts the earlier token back '
        'everywhere: storage, the client and the auth state', () async {
      await device.twoAccounts(a: began);
      final process = await device.start();
      device.commitFailsAfterShown = true;

      await check(process.auth.loginWithApiKey(renewed)).throws<Object>();

      await process.settled();
      check(process.current.token).equals(began);
      check(process.container.read(apiAuthTokenMirrorProvider)).equals(began);
      check(process.container.read(apiServiceProvider)?.authToken)
          .equals(began);
      check((await device.secure.readAll())['auth_token_v2']).equals(began);
    });
  });
}

/// Preferences whose first write of the incomplete-sign-out marker fails:
/// the wipe then goes on without having told the server.
final class _FenceWriteFailsOnce extends InMemoryKeyValueStore {
  var fails = true;

  @override
  Future<bool> setBool(String key, bool value) {
    if (fails && key == PreferenceKeys.incompleteLogoutFence) {
      fails = false;
      throw StateError('preferences unavailable');
    }
    return super.setBool(key, value);
  }
}
