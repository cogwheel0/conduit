import 'dart:convert';
import 'dart:io' show Platform;

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/auth/jwt_claims.dart';
import 'package:conduit_core/auth/openwebui_native_session.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/openwebui_web_sign_in.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/sign_out_device.dart';

/// A sign-in through a web window on Open WebUI 0.14.2 and later (SSO, a
/// trusted header, a sign-in proxy): the core asks the server for a
/// request, the window shows the server's page and catches its callback,
/// and the core trades the code for a session this app renews. Against a
/// fake of the server's session routes, over the real storage and the
/// production clients. The window is not here: the fake's `approve` is
/// what the server's page answers.
void main() {
  late SignOutDevice device;
  late FakeOpenWebUiSessions server;
  const account = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
  const other = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
  const email = 'a@example.test';

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open();
    server = FakeOpenWebUiSessions()
      ..users[email] = (id: 'user-a', password: 'invented-password-a');
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
    OpenWebUiServerVersions.debugReset();
  });

  Future<SignOutProcess> started() async {
    await device.storage.saveServerConfigs([account, other]);
    await device.storage.setActiveServerId(account.id);
    return device.start(openWebUi: server);
  }

  Iterable<String> exchanges() =>
      server.requests.where((r) => r == 'POST /api/v1/auths/sessions/exchange');

  Future<void> failsWith(
    Future<Object?> attempt,
    OpenWebUiWebSignInFailure failure,
  ) => check(attempt).throws<OpenWebUiWebSignInException>(
    (e) => e.has((e) => e.failure, 'failure').equals(failure),
  );

  for (final upgraded in [false, true]) {
    test(upgraded
        ? 'a server kept as 0.14.1 that now says 0.14.3 is asked for a web '
              'sign-in: what it says wins over what was kept'
        : 'a server from before 0.14.2, as it says and as kept, has no web '
              'sign-in, and is not asked for one', () async {
      server.version = upgraded ? '0.14.3' : '0.14.1';
      const proxied = ServerConfig(
        id: 'a',
        name: 'A',
        url: 'https://a.example',
        customHeaders: {'Cookie': 'token=proxy-own; theme=dark'},
      );
      await device.storage.saveServerConfigs([proxied]);
      await device.storage.setActiveServerId(proxied.id);
      await device.storage.saveLocalBackendConfig(
        const BackendConfig(version: '0.14.1', serverId: 'a'),
      );
      final process = await device.start(openWebUi: server);

      final beginning = process.auth.beginOpenWebUiWebSignIn();
      if (upgraded) {
        await beginning;
        check(server.webSignIns).length.equals(1);
        check(server.webSignInCookies).deepEquals(['theme=dark']);
      } else {
        await failsWith(beginning, OpenWebUiWebSignInFailure.unsupported);
        check(server.webSignInCookies).isEmpty();
      }
    });
  }

  for (final version in ['0.14.2', '0.14.3']) {
    test('on $version the account signs in with a session this app renews, '
        'named for the kind of device, from the callback the window caught; '
        'no other session is opened or ended', () async {
      server.version = version;
      final process = await started();

      final started_ = await process.auth.beginOpenWebUiWebSignIn(
        provider: 'oidc',
      );
      final requestId = server.webSignIns.keys.single;
      final asked = server.webSignIns[requestId]!;
      check(started_.approvalUrl.toString())
          .equals('https://a.example/auth/sessions/$requestId?provider=oidc');
      check(started_.callbackPrefix).equals(asked['redirect_uri'] as String);
      final name = openWebUiSessionNameFor(Platform.operatingSystem);
      check(asked['name']).equals(name);

      final callback = server.approve(requestId, email);
      check(
        classifyWebSignInNavigation(
          callback,
          callbackPrefix: started_.callbackPrefix,
        ),
      ).equals(WebSignInNavigation.callback);
      check(await process.auth.completeOpenWebUiWebSignIn(callback)).isTrue();

      final token = process.current.token!;
      check(jwtClaims(token)?['sid']).equals(requestId);
      check(process.container.read(apiServiceProvider)?.authToken)
          .equals(token);
      check((await device.secure.readAll())['auth_token_v2']).equals(token);
      final saved = jsonDecode(
        (await device.secure.readAll())['user_credentials_v2']!,
      ) as Map<String, dynamic>;
      check(saved['authType']).equals(AuthTypes.openWebUiSession);
      check(OpenWebUiNativeSession.tryDecode(saved['password'] as String?))
          .isNotNull()
          .has((s) => s.sessionId, 'session')
          .equals(requestId);
      check(server.liveSessionNames('user-a')).deepEquals([name]);
      check(exchanges()).length.equals(1);
      check(
        server.requests.where(
          (r) => r == 'POST /api/v1/auths/sessions' || r.startsWith('DELETE'),
        ),
      ).isEmpty();
    });
  }

  test('a callback with another state ends the sign-in without asking the '
      'server; the right one after it finds nothing waiting', () async {
    final process = await started();
    final begun = await process.auth.beginOpenWebUiWebSignIn();
    final callback = server.approve(server.webSignIns.keys.single, email);
    final forged = Uri.parse(callback).replace(
      queryParameters: {
        ...Uri.parse(callback).queryParameters,
        'state': 'a' * 43,
      },
    );
    check(
      classifyWebSignInNavigation(
        forged.toString(),
        callbackPrefix: begun.callbackPrefix,
      ),
    ).equals(WebSignInNavigation.callback);

    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(forged.toString()),
      OpenWebUiWebSignInFailure.unexpectedAnswer,
    );
    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(callback),
      OpenWebUiWebSignInFailure.expired,
    );

    check(exchanges()).isEmpty();
    check(process.current.token).isNull();
  });

  test('a callback 600 seconds after the sign-in began is too late, and the '
      'server is not asked', () async {
    final process = await started();
    final began = DateTime.now().toUtc();
    final callback = await withClock(Clock.fixed(began), () async {
      await process.auth.beginOpenWebUiWebSignIn();
      return server.approve(server.webSignIns.keys.single, email);
    });

    await withClock(
      Clock.fixed(began.add(openWebUiWebSignInLifetime)),
      () => failsWith(
        process.auth.completeOpenWebUiWebSignIn(callback),
        OpenWebUiWebSignInFailure.expired,
      ),
    );

    check(exchanges()).isEmpty();
    check(process.current.token).isNull();
  });

  test('a sign-in cancelled, or begun again, takes no callback of the one '
      'before', () async {
    final process = await started();
    await process.auth.beginOpenWebUiWebSignIn();
    final cancelled = server.approve(server.webSignIns.keys.single, email);
    process.auth.cancelOpenWebUiWebSignIn();
    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(cancelled),
      OpenWebUiWebSignInFailure.expired,
    );

    await process.auth.beginOpenWebUiWebSignIn();
    final first = server.approve(server.webSignIns.keys.last, email);
    await process.auth.beginOpenWebUiWebSignIn();
    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(first),
      OpenWebUiWebSignInFailure.unexpectedAnswer,
    );

    check(exchanges()).isEmpty();
    check(process.current.token).isNull();
  });

  test('a code the server refuses (spent, or not this request\'s) signs '
      'nothing in', () async {
    final process = await started();
    await process.auth.beginOpenWebUiWebSignIn();
    final requestId = server.webSignIns.keys.single;
    final callback = server.approve(requestId, email);
    server.webSignIns[requestId]!['consumed'] = true;

    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(callback),
      OpenWebUiWebSignInFailure.refused,
    );

    check(exchanges()).length.equals(1);
    check(process.current.token).isNull();
    check(server.liveSessionNames('user-a')).isEmpty();
  });

  test('another account in use when the callback comes: the sign-in is '
      'not for it, and the server is not asked', () async {
    final process = await started();
    await process.auth.beginOpenWebUiWebSignIn();
    final callback = server.approve(server.webSignIns.keys.single, email);
    await PreferencesStore.put(PreferenceKeys.activeServerId, other.id);

    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(callback),
      OpenWebUiWebSignInFailure.superseded,
    );

    check(exchanges()).isEmpty();
  });

  test('a sign-in of another kind that finished while the window waited '
      'keeps its session; the callback is not asked for', () async {
    final process = await started();
    await process.auth.beginOpenWebUiWebSignIn();
    final callback = server.approve(server.webSignIns.keys.single, email);
    check(await process.auth.login(email, 'invented-password-a')).isTrue();
    final signedIn = process.current.token;

    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(callback),
      OpenWebUiWebSignInFailure.superseded,
    );

    check(exchanges()).isEmpty();
    check(process.current.token).equals(signedIn);
  });

  test('a server that lets no app keep a session, or has no web sign-in '
      'for apps (0.14.1), says so before any window opens', () async {
    final process = await started();
    server.bearerSessions = false;
    await failsWith(
      process.auth.beginOpenWebUiWebSignIn(),
      OpenWebUiWebSignInFailure.disabled,
    );

    server
      ..bearerSessions = true
      ..version = '0.14.1';
    await failsWith(
      process.auth.beginOpenWebUiWebSignIn(),
      OpenWebUiWebSignInFailure.unsupported,
    );
    check(server.webSignIns).isEmpty();
  });
}
