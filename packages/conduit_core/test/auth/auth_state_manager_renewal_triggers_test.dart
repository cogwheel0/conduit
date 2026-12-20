import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/on_fake_time.dart';
import '../support/sign_out_device.dart';

/// Which triggers renew an Open WebUI 0.14.2 session this app keeps in the
/// auth states where one may not: the timer ahead of expiry, a return to
/// the app, a request's refusal, and the start's check of the token. On
/// fake time, over the real storage with every box in memory, against a
/// fake of the server's session routes. A signed-in account renewing on
/// every trigger is covered beside each trigger's own tests.
void main() {
  late SignOutDevice device;
  late FakeOpenWebUiSessions server;
  const account = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
  const email = 'a@example.test';
  const password = 'invented-password-a';

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open(inMemory: true);
    server = FakeOpenWebUiSessions()
      ..users[email] = (id: 'user-a', password: password);
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
  });

  Future<SignOutProcess> signedIn() async {
    await device.storage.saveServerConfigs([account]);
    await device.storage.setActiveServerId(account.id);
    final process = await device.start(openWebUi: server);
    check(
      await process.auth.login(email, password, rememberCredentials: true),
    ).isTrue();
    return process;
  }

  /// Signed in, then the app closed for 20 minutes with the server out of
  /// reach (so nothing renewed it), its cached user gone, and started again
  /// with the server as [online] says, before it settles; the start's check
  /// of the token held when [holdCheck].
  Future<({SignOutProcess process, String began})> startedWithNoUser({
    required bool online,
    bool holdCheck = false,
  }) async {
    final first = await signedIn();
    final began = first.current.token!;
    server.offline = true;
    await device.restart();
    await Future<void>.delayed(const Duration(minutes: 20));
    await device.storage.saveLocalUser(null);
    server.offline = !online;
    if (holdCheck) {
      server
        ..holdUserChecks = Completer<void>()
        ..userCheckAsked = Completer<void>();
    }
    final process = await device.start(openWebUi: server, settle: false);
    return (process: process, began: began);
  }

  test('loading at start: a return to the app renews nothing while the '
      'start checks the token, and the refusal that check meets renews the '
      'session, with no sign-in', () {
    onFakeTime(() async {
      final (:process, :began) = await startedWithNoUser(
        online: true,
        holdCheck: true,
      );
      await server.userCheckAsked.future;
      check(process.current.status).equals(AuthStatus.loading);

      await process.auth.renewBrowserSessionIfExpiring();
      check(server.refreshes).isEmpty();

      server.holdUserChecks!.complete();
      final after = await process.settled();
      check(after.status).equals(AuthStatus.authenticated);
      check(after.user?.id).equals('user-a');
      check(after.token).not((it) => it.equals(began));
      check(sameOpenWebUiSession(after.token!, began)).isTrue();
      check(server.refreshes).length.equals(1);
    });
  });

  for (final showLoading in [true, false]) {
    test('a sign-in under way, ${showLoading ? '' : 'not '}showing loading: '
        'neither the timer, a return to the app nor a refusal renews the '
        'token it replaces, and the sign-in signs in', () {
      onFakeTime(() async {
        final process = await signedIn();
        final kept = process.current.token!;
        // Just short of the timer, at four fifths of the token's 15 minutes.
        await Future<void>.delayed(const Duration(minutes: 11, seconds: 50));
        server
          ..holdSignIns = Completer<void>()
          ..signInAsked = Completer<void>();
        final signingIn = process.auth.login(
          email,
          password,
          rememberCredentials: true,
          showLoading: showLoading,
        );
        await server.signInAsked.future;

        await Future<void>.delayed(const Duration(seconds: 20));
        await process.auth.renewBrowserSessionIfExpiring();
        check(await process.auth.renewOpenWebUiSession(kept)).isNull();
        check(server.refreshes).isEmpty();

        server.holdSignIns!.complete();
        check(await signingIn).isTrue();
        check(process.current.status).equals(AuthStatus.authenticated);
        check(sameOpenWebUiSession(process.current.token!, kept)).isFalse();
        check(server.refreshes).isEmpty();
      });
    });
  }

  test('the connection issue a sign-in proxy\'s page shows: neither the '
      'timer nor a return to the app renews, and a refusal does', () {
    onFakeTime(() async {
      final process = await signedIn();
      final api = process.container.read(apiServiceProvider)!;
      server.proxyPageOnUserChecks = true;
      await check(api.getCurrentUser()).throws<Object>();
      check(process.current.status).equals(AuthStatus.error);
      final kept = process.current.token!;

      await Future<void>.delayed(const Duration(minutes: 13));
      await process.auth.renewBrowserSessionIfExpiring();
      check(server.refreshes).isEmpty();

      server
        ..proxyPageOnUserChecks = false
        ..expireAccessTokens();
      check((await api.getCurrentUser()).id).equals('user-a');
      check(process.current.status).equals(AuthStatus.authenticated);
      check(process.current.token).not((it) => it.equals(kept));
      check(sameOpenWebUiSession(process.current.token!, kept)).isTrue();
      check(server.refreshes).length.equals(1);
    });
  });

  test('signed out: no trigger renews the session that ended', () {
    onFakeTime(() async {
      final process = await signedIn();
      final ended = process.current.token!;
      await process.auth.logout();
      check(process.current.status).equals(AuthStatus.unauthenticated);

      await Future<void>.delayed(const Duration(minutes: 13));
      await process.auth.renewBrowserSessionIfExpiring();
      check(await process.auth.renewOpenWebUiSession(ended)).isNull();
      check(server.refreshes).isEmpty();
    });
  });

  test('signed out after a start offline with no cached user, the token '
      'kept: the first refusal once online renews the session', () {
    onFakeTime(() async {
      final (:process, :began) = await startedWithNoUser(online: false);
      check((await process.settled()).status)
          .equals(AuthStatus.unauthenticated);
      check(process.current.token).equals(began);

      server.offline = false;
      final api = process.container.read(apiServiceProvider)!;
      check((await api.getCurrentUser()).id).equals('user-a');
      check(process.current.status).equals(AuthStatus.authenticated);
      check(sameOpenWebUiSession(process.current.token!, began)).isTrue();
      check(server.refreshes).length.equals(1);
    });
  });
}
