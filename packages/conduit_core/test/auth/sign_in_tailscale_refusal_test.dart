import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show kTailscaleNotConnectedMessage;
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import '../support/openwebui_session_tokens.dart';
import '../support/sign_out_device.dart';

/// A sign-in whose token is checked with the server says why when that
/// check is refused for a server set to Always use Tailscale (#1860),
/// rather than a failed sign-in or a connection issue.
void main() {
  late SignOutDevice device;
  final token = sessionToken(user: 'user-a', session: 'session-a');

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open();
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
  });

  // What the router throws for the check, before anything is sent.
  const refused = TailscaleRouteRefused(
    TailscaleRefusalReason.off,
    always: true,
  );

  test('a session-token sign-in', () async {
    await device.twoAccounts(a: token);
    final process = await device.start();
    device.server.userFailure = refused;

    await check(process.auth.loginWithApiKey(token)).throws<Object>();

    check(process.current.error).equals(kTailscaleNotConnectedMessage);
  });

  test('a silent sign-in with a saved session token', () async {
    await device.twoAccounts(a: token);
    await device.storage.saveCredentials(
      serverId: 'a',
      username: 'jwt_user',
      password: token,
      authType: 'token',
    );
    final process = await device.start();
    // Nothing held: requests other than the check are answered at once.
    device.server.answer.complete();
    device.server.userFailure = refused;

    await process.auth.silentLogin();

    check(process.current.error).equals(kTailscaleNotConnectedMessage);
  });

  group('Retry on a kept session\'s connection issue', () {
    late SignOutProcess process;

    setUp(() async {
      await device.twoAccounts(a: token);
      process = await device.start();
      process.auth.onAuthIssue();
    });

    void keptWithError(String? error) => check(process.current)
      ..has((it) => it.status, 'status').equals(AuthStatus.error)
      ..has((it) => it.token, 'token').equals(token)
      ..has((it) => it.error, 'error').equals(error);

    test('says why, until a later Retry is answered another way', () async {
      device.server.userFailure = refused;
      await process.auth.retryConnectionIssue();
      keptWithError(kTailscaleNotConnectedMessage);

      // Tailscale connected meanwhile; the server now fails otherwise.
      device.server.userFailure = StateError('the server failed');
      await process.auth.retryConnectionIssue();
      keptWithError(null);
    });

    test('stops saying why once the server answers for another user', () async {
      device.server.userFailure = refused;
      await process.auth.retryConnectionIssue();

      device.server.userFailure = null;
      device.server.answerUser = (_) async => User(
        id: 'user-z',
        username: 'z',
        email: 'z@example.test',
        role: 'user',
      );
      await process.auth.retryConnectionIssue();
      keptWithError(null);
    });

    test(
      'says why the latest Retry was refused, whatever answers last',
      () async {
        final reached = Completer<void>();
        final held = Completer<void>();
        var calls = 0;
        device.server.answerUser = (_) async {
          calls++;
          if (calls == 1) {
            reached.complete();
            await held.future;
            throw StateError('the server failed');
          }
          throw DioException(
            requestOptions: RequestOptions(path: '/api/v1/auths/'),
            error: refused,
          );
        };
        // Two windows: the first one's answer comes last.
        final first = process.auth.retryConnectionIssue();
        await reached.future;
        await process.auth.retryConnectionIssue();
        held.complete();
        await first;
        keptWithError(kTailscaleNotConnectedMessage);
      },
    );
  });
}
