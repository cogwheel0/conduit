import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/proxy_renewal.dart';
import 'package:conduit_core/auth/proxy_session.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:test/test.dart';

import '../support/openwebui_session_tokens.dart';
import '../support/sign_out_device.dart';

/// A renewal of an expired proxy session whose sign-in window also signed in
/// to Open WebUI, so it captured a token there.
void main() {
  late SignOutDevice device;

  final kept = sessionToken(user: 'user-a', session: 'session-a');
  final captured = sessionToken(user: 'user-a', session: 'window-session');

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open();
  });

  tearDown(() async {
    await device.close();
    OpenWebUiServerVersions.debugReset();
    PreferencesStore.debugReset();
  });

  // From 0.14.2 the window's token is its own browser session, which the
  // app cannot renew; before it, the token is the account's session.
  for (final (version, adopted) in [('0.14.3', false), ('0.14.1', true)]) {
    test(
      'on $version the captured token '
      '${adopted ? 'is adopted' : 'is ignored and the kept session goes on'}',
      () async {
        final asked = <String?>[];
        final proxied = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => proxied.close(force: true));
        proxied.listen((request) async {
          asked.add(request.headers.value(HttpHeaders.authorizationHeader));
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
        OpenWebUiServerVersions.heard(local.url, version);
        await device.twoAccounts(a: kept, aServer: local);
        final process = await device.start();
        process.auth.onAuthIssue(AuthFailureKind.proxySessionExpired);

        await renewProxySessionInPlace(
          process.container,
          activeServer: local,
          capture: ProxyAuthCapture(
            cookies: const {'proxy_session': 'renewed'},
            token: captured,
          ),
        );

        final after = await process.settled();
        check(after.status).equals(AuthStatus.authenticated);
        check(after.token).equals(adopted ? captured : kept);
        check(asked).isNotEmpty();
        check(asked.first).equals('Bearer ${adopted ? captured : kept}');
      },
    );
  }
}
