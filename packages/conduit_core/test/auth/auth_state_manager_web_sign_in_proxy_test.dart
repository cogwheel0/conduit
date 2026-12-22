import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/openwebui_web_sign_in.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/fake_sign_in_proxy.dart';
import '../support/sign_out_device.dart';

/// A web sign-in on Open WebUI 0.14.2 and later behind a sign-in proxy whose
/// session, kept with the account, has run out: the core says so, the host
/// signs in at the proxy, and the sign-in begins again with what that left.
void main() {
  late SignOutDevice device;
  late FakeOpenWebUiSessions server;
  late FakeSignInProxy proxy;
  const email = 'a@example.test';
  const kept = 'proxy_session=first';
  const account = ServerConfig(
    id: 'a',
    name: 'A',
    url: 'https://a.example',
    customHeaders: {'Cookie': kept, 'X-Team': 'blue'},
  );
  const other = ServerConfig(
    id: 'b',
    name: 'B',
    url: 'https://b.example',
    customHeaders: {'Cookie': 'proxy_session=other'},
  );
  const fresh = {'proxy_session': 'second'};

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open();
    server = FakeOpenWebUiSessions()
      ..users[email] = (id: 'user-a', password: 'invented-password-a');
    proxy = FakeSignInProxy(server);
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
    OpenWebUiServerVersions.debugReset();
  });

  Future<SignOutProcess> started([ServerConfig account = account]) async {
    await device.storage.saveServerConfigs([account, other]);
    await device.storage.setActiveServerId(account.id);
    return device.start(openWebUi: proxy);
  }

  Future<Map<String, String?>> cookies() async => {
    for (final config in await device.storage.getServerConfigsStrict())
      config.id: config.customHeaders['Cookie'],
  };
  final untouched = {'a': kept, 'b': 'proxy_session=other'};

  Future<void> failsWith(
    Future<Object?> attempt,
    OpenWebUiWebSignInFailure failure,
  ) => check(attempt).throws<OpenWebUiWebSignInException>(
    (e) => e.has((e) => e.failure, 'failure').equals(failure),
  );

  String approved() => server.approve(server.webSignIns.keys.last, email);

  for (final plainly in [false, true]) {
    test(
      'a proxy that turns the request away'
      '${plainly ? ' with a bare 401' : ''} is told apart from the server, '
      'and with its fresh cookies the account signs in and keeps them',
      () async {
        final process = await started();
        proxy
          ..live = 'second'
          ..refusesPlainly = plainly;

        await failsWith(
          process.auth.beginOpenWebUiWebSignIn(),
          OpenWebUiWebSignInFailure.proxySignInRequired,
        );
        check(server.webSignIns).isEmpty();
        check(await cookies()).deepEquals(untouched);

        await process.auth.beginOpenWebUiWebSignIn(
          // The proxy's window is a browser: Open WebUI's own come along.
          proxyCookies: {...fresh, 'token': 'web', 'owui-session': 'web'},
        );
        check(await cookies()).deepEquals(untouched);
        check(await process.auth.completeOpenWebUiWebSignIn(approved()))
            .isTrue();

        check(await cookies())
            .deepEquals({'a': 'proxy_session=second', 'b': untouched['b']});
        await process.container.read(activeServerProvider.future);
        final api = process.container.read(apiServiceProvider)!;
        check(api.serverConfig.customHeaders)
            .deepEquals({'Cookie': 'proxy_session=second', 'X-Team': 'blue'});
        check(api.authToken).equals(process.current.token);
        check(process.current.isAuthenticated).isTrue();
      },
    );
  }

  test(
    'cancelled, refused by the server or by the proxy again, or overtaken '
    'by another account, it leaves the account\'s cookies as they were',
    () async {
      final process = await started();
      proxy.live = 'second';
      Future<void> begin() =>
          process.auth.beginOpenWebUiWebSignIn(proxyCookies: fresh);

      await failsWith(
        process.auth.beginOpenWebUiWebSignIn(
          proxyCookies: {'proxy_session': 'wrong'},
        ),
        OpenWebUiWebSignInFailure.proxySignInRequired,
      );
      check(await cookies()).deepEquals(untouched);

      await begin();
      final cancelled = approved();
      process.auth.cancelOpenWebUiWebSignIn();
      await failsWith(
        process.auth.completeOpenWebUiWebSignIn(cancelled),
        OpenWebUiWebSignInFailure.expired,
      );
      check(await cookies()).deepEquals(untouched);

      await begin();
      final refused = approved();
      server.webSignIns.values.last['consumed'] = true;
      await failsWith(
        process.auth.completeOpenWebUiWebSignIn(refused),
        OpenWebUiWebSignInFailure.refused,
      );
      check(await cookies()).deepEquals(untouched);

      await begin();
      final late = approved();
      await device.storage.setActiveServerId(other.id);
      await failsWith(
        process.auth.completeOpenWebUiWebSignIn(late),
        OpenWebUiWebSignInFailure.superseded,
      );
      check(await cookies()).deepEquals(untouched);
    },
  );

  test('a commit that fails puts the earlier cookies back', () async {
    final process = await started();
    proxy.live = 'second';
    await process.auth.beginOpenWebUiWebSignIn(proxyCookies: fresh);
    device.commitFailsAfterShown = true;

    try {
      check(await process.auth.completeOpenWebUiWebSignIn(approved()))
          .isFalse();
    } catch (_) {
      // Told either way: what matters is what is left.
    }

    check(process.current.isAuthenticated).isFalse();
    check(await cookies()).deepEquals(untouched);
  });

  test('an account with no proxy cookie keeps none, whatever a window held, '
      'and a refusal is not taken for a proxy\'s', () async {
    const plain = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
    final process = await started(plain);

    await check(
      process.auth.beginOpenWebUiWebSignIn(proxyCookies: fresh),
    ).throws<Object>((e) => e.not((e) => e.isA<OpenWebUiWebSignInException>()));
    check(server.webSignIns).isEmpty();
    check((await cookies())['a']).isNull();
  });

  test(
    'Open WebUI refusing the request itself is not the proxy\'s refusal',
    () async {
      final process = await started();
      server.bearerSessions = false;
      await failsWith(
        process.auth.beginOpenWebUiWebSignIn(),
        OpenWebUiWebSignInFailure.disabled,
      );
    },
  );
}
