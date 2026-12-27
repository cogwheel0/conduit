import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_failure.dart';
import 'package:conduit_core/auth/jwt_claims.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/proxy_renewal.dart';
import 'package:conduit_core/auth/proxy_session.dart';
import 'package:conduit_core/models/browser_sign_in_session.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:test/test.dart';

import '../support/cookie_proxy.dart';
import '../support/fake_openwebui_sessions.dart';
import '../support/sign_out_device.dart';

/// How the account signs in again.
enum _Saved { session, password, browser, token }

/// What the renewal meets behind the proxy's new session.
enum _Server {
  issuesAndAccepts,
  issuesAndRefuses,
  issuesForAnother,
  endsTheSession,
  refusesThePassword,
  givesNoAnswer,
}

enum _Outcome { renewed, ended, asBefore }

/// What becomes of the new cookie and of the account, for every kind of saved
/// sign-in and every answer. A cookie stays with a session renewed through it,
/// or where the session is over; whatever else happens leaves all as it was.
void main() {
  const email = 'a@example.test';
  late SignOutDevice device;
  late FakeOpenWebUiSessions server;
  late CookieProxy proxy;
  late SignOutProcess process;
  late String began;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open();
    server = FakeOpenWebUiSessions(version: '0.14.3')
      ..users[email] = (id: 'user-a', password: 'invented-password-a')
      ..users['b@example.test'] = (id: 'user-b', password: 'invented-b');
    proxy = await CookieProxy.start(server);
    final account = ServerConfig(
      id: 'a',
      name: 'A',
      url: proxy.url,
      customHeaders: const {'Cookie': 'proxy_session=old'},
    );
    await device.storage.saveServerConfigs([account]);
    await device.storage.setActiveServerId(account.id);
    process = await device.start(openWebUi: Loopback());
    check(
      await process.auth.login(
        email,
        'invented-password-a',
        rememberCredentials: true,
      ),
    ).isTrue();
    began = process.current.token!;
    OpenWebUiServerVersions.heard(account.url, '0.14.3');
    proxy.people
      ..remove('proxy_session=old')
      ..['proxy_session=renewed'] = email
      ..['proxy_session=other'] = 'b@example.test';
    process.auth.onAuthIssue(AuthFailureKind.proxySessionExpired);
  });

  tearDown(() async {
    await proxy.close();
    await device.close();
    OpenWebUiServerVersions.debugReset();
    PreferencesStore.debugReset();
  });

  Future<void> save(_Saved kind) => switch (kind) {
    _Saved.session => Future.value(),
    _Saved.password => device.storage.saveCredentials(
      serverId: 'a',
      username: email,
      password: 'invented-password-a',
    ),
    _Saved.browser => device.storage.saveCredentials(
      serverId: 'a',
      username: 'jwt_user',
      password: began,
      authType: AuthTypes.ssoBrowser,
    ),
    _Saved.token => device.storage.saveCredentials(
      serverId: 'a',
      username: 'jwt_user',
      password: began,
      authType: AuthTypes.token,
    ),
  };

  /// Has the server answer [kind] so; the cookie the user came back with.
  String answers(_Saved kind, _Server answer) {
    device.browserRenews = () => (
      token: server.issueTo('user-a'),
      session: const BrowserSignInSession(
        serverId: 'server',
        provider: 'oidc',
        clientId: 'conduit',
        issuer: 'https://id.example.test',
        tokenEndpoint: 'https://id.example.test/token',
        refreshToken: 'invented-refresh',
        owuiUserId: 'user-a',
      ),
    );
    // A kept token with time left is all that a token sign-in has to show.
    final live =
        kind == _Saved.token &&
        answer != _Server.endsTheSession &&
        answer != _Server.givesNoAnswer;
    if (!live) server.expireAccessTokens();
    switch (answer) {
      case _Server.issuesAndAccepts:
        break;
      case _Server.issuesAndRefuses:
        return 'other';
      case _Server.issuesForAnother:
        proxy.signsInItsOwn = true;
        return 'other';
      case _Server.endsTheSession:
        server.revoke(jwtClaims(began)!['sid'] as String);
        device.browserRenewalFails = BrowserSignInFailure.refreshExpired;
      case _Server.refusesThePassword:
        server.users[email] = (id: 'user-a', password: 'invented-other');
      case _Server.givesNoAnswer:
        proxy.unanswered = switch (kind) {
          _Saved.session => '/api/v1/auths/sessions/refresh',
          _Saved.password => '/api/v1/auths/signin',
          _Saved.token => '/api/v1/auths/',
          _Saved.browser => null,
        };
        device.browserRenewalFails = BrowserSignInFailure.network;
    }
    return 'renewed';
  }

  _Outcome expected(_Saved kind, _Server answer) => switch (answer) {
    _Server.issuesAndAccepts => _Outcome.renewed,
    // A password outlives the session it opened.
    _Server.endsTheSession =>
      kind == _Saved.password ? _Outcome.renewed : _Outcome.ended,
    _Server.refusesThePassword => _Outcome.ended,
    _ => _Outcome.asBefore,
  };

  Future<void> renew(String cookie) async => renewProxySessionInPlace(
    process.container,
    activeServer: (await device.storage.getServerConfigsStrict()).single,
    capture: ProxyAuthCapture(cookies: {'proxy_session': cookie}),
  );

  for (final kind in _Saved.values) {
    for (final answer in _Server.values) {
      if (answer == _Server.refusesThePassword && kind != _Saved.password) {
        continue;
      }
      for (final clears in [true, false]) {
        for (final alone in [true, false]) {
          test('${kind.name}, the server ${answer.name}'
              '${clears ? '' : ', nothing can be cleared'}'
              '${alone ? '' : ', another silent sign-in at the same time'}',
              () async {
            await save(kind);
            final saved = await device.storage.getSavedCredentialsStrict();
            final cookie = answers(kind, answer);
            if (!clears) {
              device.secure.alwaysRefusedDeleteKey = 'user_credentials_v2';
            }
            Future<void>? other;
            if (!alone) {
              proxy.hooks['GET /api/v1/auths/'] = () async {
                other = process.auth.silentLogin().then((_) {});
              };
            }

            Object? failed;
            try {
              await renew(cookie);
            } catch (error) {
              failed = error;
            }
            await other;
            final after = await process.settled();
            final stored = (await device.storage.getServerConfigsStrict())
                .single
                .customHeaders['Cookie'];
            final savedNow = await device.storage.getSavedCredentialsStrict();
            final tokenNow = (await device.secure.readAll())['auth_token_v2'];

            void isAsBefore() {
              check(stored).equals('proxy_session=old');
              check(after.token).equals(began);
              check(after.user?.id).equals('user-a');
              check(after.status).equals(AuthStatus.error);
              check(tokenNow).equals(began);
              check(savedNow).isNotNull().deepEquals(saved!);
            }

            void isAs(_Outcome outcome) {
              switch (outcome) {
                case _Outcome.asBefore:
                  isAsBefore();
                case _Outcome.renewed:
                  check(stored).equals('proxy_session=renewed');
                  // A session that needed no renewal is shown again by the
                  // check that follows, which leaves the issue to a sign-in
                  // begun meanwhile.
                  if (alone || kind != _Saved.token) {
                    check(after.status).equals(AuthStatus.authenticated);
                  }
                  check(after.user?.id).equals('user-a');
                  check(tokenNow).equals(after.token);
                  check(savedNow).isNotNull();
                case _Outcome.ended:
                  check(stored).equals('proxy_session=renewed');
                  check(after.status).equals(AuthStatus.credentialError);
                  check(after.token).isNull();
                  check(tokenNow).isNull();
                  // Not read any more, also when it can't be deleted.
                  check(savedNow).isNull();
              }
            }

            final outcome = expected(kind, answer);
            // A live token refused is told as it was refused.
            if (alone &&
                !(kind == _Saved.token && answer == _Server.issuesAndRefuses)) {
              check(failed is ProxyRenewalWrongUser).equals(cookie == 'other');
            }
            // The other sign-in can have taken the session over: then the
            // renewal leaves all to it, and never half of its own.
            if (!alone && failed != null) {
              isAsBefore();
            } else {
              check(failed == null).equals(outcome != _Outcome.asBefore);
              isAs(outcome);
            }

            // Nothing that was needed for it is lost: the right person's
            // sign-in at the proxy, with the server back, renews it.
            if (stored == 'proxy_session=old' &&
                (outcome != _Outcome.ended)) {
              proxy
                ..unanswered = null
                ..signsInItsOwn = false;
              device
                ..browserRenewalFails = null
                ..secure.alwaysRefusedDeleteKey = null;
              if (kind != _Saved.token) {
                await renew('renewed');
                check((await process.settled()).status)
                    .equals(AuthStatus.authenticated);
              }
            }
          });
        }
      }
    }
  }
}
