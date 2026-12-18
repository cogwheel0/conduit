import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show kTailscaleNotConnectedMessage;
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

  test('Retry on a kept session\'s connection issue', () async {
    await device.twoAccounts(a: token);
    final process = await device.start();
    process.auth.onAuthIssue();
    device.server.userFailure = refused;

    await process.auth.retryConnectionIssue();

    check(process.current)
      ..has((it) => it.status, 'status').equals(AuthStatus.error)
      ..has((it) => it.token, 'token').equals(token)
      ..has((it) => it.error, 'error').equals(kTailscaleNotConnectedMessage);
  });

  test(
    'a later Retry that fails another way no longer says Tailscale',
    () async {
      await device.twoAccounts(a: token);
      final process = await device.start();
      process.auth.onAuthIssue();
      device.server.userFailure = refused;
      await process.auth.retryConnectionIssue();
      check(process.current.error).equals(kTailscaleNotConnectedMessage);

      // Tailscale connected meanwhile; the server now fails otherwise.
      device.server.userFailure = StateError('the server failed');
      await process.auth.retryConnectionIssue();

      check(process.current)
        ..has((it) => it.status, 'status').equals(AuthStatus.error)
        ..has((it) => it.token, 'token').equals(token)
        ..has((it) => it.error, 'error').isNull();
    },
  );
}
