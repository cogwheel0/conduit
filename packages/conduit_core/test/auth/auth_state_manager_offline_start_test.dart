import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/jwt_claims.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/sign_out_device.dart';

/// An Open WebUI 0.14.2 session this app renews, started again after its
/// access token ran out while the app was closed: on fake time, over the
/// real storage with every box in memory, against a fake of the server's
/// session routes.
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

  /// Runs [body] on fake time, an hour of it at most, and fails unless it
  /// finished.
  void onFakeTime(Future<void> Function() body) {
    var done = false;
    Object? error;
    StackTrace? stackTrace;
    fakeAsync((async) {
      body().then(
        (_) => done = true,
        onError: (Object e, StackTrace s) {
          error = e;
          stackTrace = s;
          done = true;
        },
      );
      async
        ..elapse(const Duration(hours: 1))
        ..flushMicrotasks();
    });
    if (error != null) Error.throwWithStackTrace(error!, stackTrace!);
    check(because: 'still running after an hour', done).isTrue();
  }

  /// Signed in, then the app closed for [closedFor] with the server out of
  /// reach (so nothing renewed it), then started again.
  Future<({SignOutProcess process, String began})> startedAfter(
    Duration closedFor, {
    required bool online,
    void Function()? beforeStart,
  }) async {
    await device.storage.saveServerConfigs([account]);
    await device.storage.setActiveServerId(account.id);
    final first = await device.start(openWebUi: server);
    check(await first.auth.login(email, password, rememberCredentials: true))
        .isTrue();
    final began = first.current.token!;
    server.offline = true;
    await device.restart();
    await Future<void>.delayed(closedFor);
    server.offline = !online;
    beforeStart?.call();
    final process = await device.start(openWebUi: server);
    // Past the start's own check of the token, retries included.
    await Future<void>.delayed(const Duration(seconds: 30));
    return (process: process, began: began);
  }

  test('opened offline after its token ran out, the account is signed in '
      'with what it holds; once the server answers, its refusal renews the '
      'session and the request is sent again, with no sign-in', () {
    onFakeTime(() async {
      final (:process, :began) = await startedAfter(
        const Duration(minutes: 20),
        online: false,
      );

      check(process.current.status).equals(AuthStatus.authenticated);
      check(process.current.token).equals(began);
      check(process.current.user?.id).equals('user-a');
      check((await device.secure.readAll())['auth_token_v2']).equals(began);
      check(server.refreshes).isEmpty();

      server.offline = false;
      final api = process.container.read(apiServiceProvider)!;
      check((await api.getCurrentUser()).id).equals('user-a');

      final renewed = process.current.token!;
      check(renewed).not((it) => it.equals(began));
      check(sameOpenWebUiSession(renewed, began)).isTrue();
      check(process.current.status).equals(AuthStatus.authenticated);
      check((await device.secure.readAll())['auth_token_v2']).equals(renewed);
      check(server.refreshes).length.equals(1);
    });
  });

  test('opened offline after its token ran out, the account renews on its '
      'own once the server answers, with no request asking', () {
    onFakeTime(() async {
      final (:process, :began) = await startedAfter(
        const Duration(minutes: 20),
        online: false,
      );

      server.offline = false;
      // Four fifths of the token's 15 minutes after it was kept, then
      // every 30 seconds while it stays.
      await Future<void>.delayed(const Duration(minutes: 13));

      final renewed = process.current.token!;
      check(renewed).not((it) => it.equals(began));
      check(sameOpenWebUiSession(renewed, began)).isTrue();
      check(process.current.status).equals(AuthStatus.authenticated);
    });
  });

  test('started online after its token ran out, the session is renewed '
      'without a sign-in', () {
    onFakeTime(() async {
      final (:process, :began) = await startedAfter(
        const Duration(minutes: 20),
        online: true,
      );

      final token = process.current.token!;
      check(token).not((it) => it.equals(began));
      check(sameOpenWebUiSession(token, began)).isTrue();
      check(process.current.status).equals(AuthStatus.authenticated);
      check(server.refreshes).length.equals(1);
    });
  });

  test('started while the server refuses the token and its refresh cannot '
      'get through: the account stays open with what it holds, and renews '
      'by itself once the network lets it, with no sign-in', () {
    onFakeTime(() async {
      final (:process, :began) = await startedAfter(
        const Duration(minutes: 20),
        online: true,
        beforeStart: () => server.refreshOffline = true,
      );

      check(process.current.status).equals(AuthStatus.authenticated);
      check(process.current.token).equals(began);
      check(process.current.user?.id).equals('user-a');
      check((await device.secure.readAll())['auth_token_v2']).equals(began);
      check(server.refreshes).isEmpty();

      server.refreshOffline = false;
      await Future<void>.delayed(const Duration(minutes: 13));

      final renewed = process.current.token!;
      check(renewed).not((it) => it.equals(began));
      check(sameOpenWebUiSession(renewed, began)).isTrue();
      check(process.current.status).equals(AuthStatus.authenticated);
      check(process.current.user?.id).equals('user-a');
    });
  });

  test('refused while open and its refresh cannot get through: the account '
      'stays open, and renews by itself once the network lets it', () {
    onFakeTime(() async {
      await device.storage.saveServerConfigs([account]);
      await device.storage.setActiveServerId(account.id);
      final process = await device.start(openWebUi: server);
      check(
        await process.auth.login(email, password, rememberCredentials: true),
      ).isTrue();
      final began = process.current.token!;
      server
        ..expireAccessTokens()
        ..refreshOffline = true;

      await check(
        process.container.read(apiServiceProvider)!.getCurrentUser(),
      ).throws<Object>();
      await Future<void>.delayed(const Duration(seconds: 30));
      check(process.current.status).equals(AuthStatus.authenticated);
      check(process.current.token).equals(began);

      server.refreshOffline = false;
      await Future<void>.delayed(const Duration(minutes: 13));

      final renewed = process.current.token!;
      check(renewed).not((it) => it.equals(began));
      check(sameOpenWebUiSession(renewed, began)).isTrue();
      check(process.current.status).equals(AuthStatus.authenticated);
    });
  });

  test('started after its token ran out while its saved sign-in cannot be '
      'read: the token is kept, and the next start opens the account', () {
    onFakeTime(() async {
      final (:process, :began) = await startedAfter(
        const Duration(minutes: 20),
        online: false,
        beforeStart: () => device.secure.unreadableKey = 'user_credentials_v2',
      );

      check(process.current.status)
          .not((it) => it.equals(AuthStatus.unauthenticated));
      check((await device.secure.readAll())['auth_token_v2']).equals(began);

      device.secure.unreadableKey = null;
      await process.auth.refresh();
      await Future<void>.delayed(const Duration(seconds: 30));
      check(process.current.status).equals(AuthStatus.authenticated);
      check(process.current.token).equals(began);
    });
  });

  test('revoked while the app was closed, the session signs out at start '
      'with the reason, and keeps nothing', () {
    onFakeTime(() async {
      await device.storage.saveServerConfigs([account]);
      await device.storage.setActiveServerId(account.id);
      final first = await device.start(openWebUi: server);
      check(await first.auth.login(email, password, rememberCredentials: true))
          .isTrue();
      server.revoke(jwtClaims(first.current.token!)!['sid'] as String);
      await device.restart();
      await Future<void>.delayed(const Duration(minutes: 20));
      final process = await device.start(openWebUi: server);
      await Future<void>.delayed(const Duration(seconds: 30));

      check(process.current.status).equals(AuthStatus.credentialError);
      check(classifySignInFailure(process.current.error ?? ''))
          .equals(SignInFailure.openWebUiSessionEnded);
      check(process.current.token).isNull();
      final stored = await device.secure.readAll();
      check(stored['auth_token_v2']).isNull();
      check(stored['user_credentials_v2']).isNull();
    });
  });
}
