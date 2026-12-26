import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_failure.dart';
import 'package:conduit_core/auth/jwt_claims.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/proxy_renewal.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/auth/proxy_session.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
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
  // Renewed over the chat, the account stays signed in throughout: the router
  // would take the chat away for a sign-in under way.
  for (final (version, adopted, overChat) in [
    ('0.14.3', false, false),
    ('0.14.1', true, false),
    ('0.14.1', true, true),
  ]) {
    test(
      'on $version the captured token '
      '${adopted ? 'is adopted' : 'is ignored and the kept session goes on'}'
      '${overChat ? ', with the account signed in throughout' : ''}',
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
        if (!overChat) {
        process.auth.onAuthIssue(AuthFailureKind.proxySessionExpired);
        }
        final signedIn = <bool>[];
        process.container.listen(
          authStateManagerProvider,
          (_, now) => signedIn.add(now.value?.isAuthenticated ?? false),
        );

        // As the app asks, whether the session its window opened for is still
        // the one in use: not of the session this very renewal brings.
        final renewed = await renewProxySessionInPlace(
          process.container,
          activeServer: local,
          capture: ProxyAuthCapture(
            cookies: const {'proxy_session': 'renewed'},
            token: captured,
          ),
          canCommit: sessionStillInUse(process.container),
        );
        check(renewed).isTrue();
        check((await device.secure.readAll())['auth_token_v2'])
            .equals(adopted ? captured : kept);
        check(
          (await device.storage.getServerConfigsStrict())
              .singleWhere((it) => it.id == local.id)
              .customHeaders['Cookie'],
        ).equals('proxy_session=renewed');

        final after = await process.settled();
        if (overChat) check(signedIn).every((it) => it.isTrue());
        check(after.status).equals(AuthStatus.authenticated);
        check(after.token).equals(adopted ? captured : kept);
        check(asked).isNotEmpty();
        check(asked.first).equals('Bearer ${adopted ? captured : kept}');
      },
    );
  }

  // Before 0.14.2, where the window's own session is adopted.
  test('an adoption that throws puts the earlier proxy cookie back', () async {
    final proxied = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => proxied.close(force: true));
    proxied.listen((request) async {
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
    OpenWebUiServerVersions.heard(local.url, '0.14.1');
    await device.twoAccounts(a: kept, aServer: local);
    final process = await device.start();
    process.auth.onAuthIssue(AuthFailureKind.proxySessionExpired);
    device.proxyCommitThrows = true;

    await check(
      renewProxySessionInPlace(
        process.container,
        activeServer: local,
        capture: ProxyAuthCapture(
          cookies: const {'proxy_session': 'renewed'},
          token: captured,
        ),
      ),
    ).throws<Object>();

    final saved = await device.storage.getServerConfigsStrict();
    check(saved.firstWhere((c) => c.id == local.id).customHeaders)
        .deepEquals(local.customHeaders);
    final after = await process.settled();
    check(after.status).equals(AuthStatus.error);
    check(after.token).equals(kept);
  });

  // The renewal is the renewed account's alone: a change saved meanwhile to
  // another connection is not written over with the list it read before.
  test(
    'another connection edited while the renewal works keeps its edit',
    () async {
      final proxied = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => proxied.close(force: true));
      proxied.listen((request) async {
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
      OpenWebUiServerVersions.heard(local.url, '0.14.3');
      await device.twoAccounts(a: kept, aServer: local);
      final process = await device.start();
      process.auth.onAuthIssue(AuthFailureKind.proxySessionExpired);
      Future<ServerConfig?>? edit;

      await renewProxySessionInPlace(
        process.container,
        activeServer: local,
        capture: ProxyAuthCapture(
          cookies: const {'proxy_session': 'renewed'},
          token: captured,
        ),
        stillWanted: () {
          // Saved by another window just before the renewal writes.
          edit = device.storage.editServerConfig(
            serverB.id,
            (stored) => stored.copyWith(name: 'B, renamed'),
          );
          return true;
        },
      );
      await edit;

      final saved = await device.storage.getServerConfigsStrict();
      check(saved.firstWhere((c) => c.id == serverB.id).name)
          .equals('B, renamed');
      check(saved.firstWhere((c) => c.id == local.id).customHeaders)
          .deepEquals({'Cookie': 'proxy_session=renewed'});
    },
  );

  // The renewed cookie belongs to the route the proxy sign-in renewed,
  // whatever the app selects meanwhile; every other route keeps its own,
  // one at the same address with other headers too. (A route moved or
  // removed meanwhile is a row of the interleavings below.)
  final keptToken = kept;
  for (final (meanwhile, kept) in [
    ('nothing', true),
    ('another address selected', true),
    ('the same address with other headers selected', true),
  ]) {
    test('a route renewed while $meanwhile', () async {
      final proxied = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => proxied.close(force: true));
      proxied.listen((request) async {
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
      OpenWebUiServerVersions.heard(local.url, '0.14.3');
      await device.twoAccounts(a: keptToken, aServer: local);
      final storage = device.storage;
      final serverId = (await storage.getOpenWebUiRegistryStrict())
          .account('a')!
          .serverId;
      final lan = OpenWebUiEndpoint(id: 'lan', url: 'http://10.0.0.2:3000');
      final gate = OpenWebUiEndpoint(
        id: 'gate',
        url: local.url,
        customHeaders: const {'X-Gate': 'b'},
      );
      await storage.editServerEndpoints(
        serverId,
        (endpoints) => [...endpoints, lan, gate],
      );
      final renewed = (await storage.getOpenWebUiRegistryStrict())
          .server(serverId)!
          .endpoints
          .first;
      for (final (route, cookie) in [(lan, 'lan'), (gate, 'gate')]) {
        check(
          await storage.saveEndpointSessionHeaders(
            accountId: 'a',
            route: route,
            headers: {'Cookie': 'proxy_session=$cookie'},
            sessionRevision: storage.sessionRevocationRevision,
          ),
        ).isTrue();
      }
      final activeServer = (await storage.getServerConfigsStrict()).firstWhere(
        (c) => c.id == 'a',
      );
      check(activeServer.url).equals(local.url);
      check(activeServer.customHeaders.containsKey('X-Gate')).isFalse();
      final process = await device.start();
      process.auth.onAuthIssue(AuthFailureKind.proxySessionExpired);
      Future<void>? change;

      final reported = await renewProxySessionInPlace(
        process.container,
        activeServer: activeServer,
        capture: const ProxyAuthCapture(cookies: {'proxy_session': 'renewed'}),
        stillWanted: () {
          change = switch (meanwhile) {
            'another address selected' => storage.selectEndpoint(
              serverId,
              lan.id,
            ),
            'the same address with other headers selected' =>
              storage.selectEndpoint(serverId, gate.id),
            _ => null,
          };
          return true;
        },
      );
      await change;

      final captured = (await storage.getOpenWebUiRegistryStrict())
          .account('a')!
          .capturedHeaders;
      check(captured[lan.id])
          .isNotNull()
          .deepEquals({'Cookie': 'proxy_session=lan'});
      check(captured[gate.id])
          .isNotNull()
          .deepEquals({'Cookie': 'proxy_session=gate'});
      if (kept) {
        check(captured[renewed.id])
            .isNotNull()
            .deepEquals({'Cookie': 'proxy_session=renewed'});
      } else {
        check(captured[renewed.id]?['Cookie'])
            .not((it) => it.equals('proxy_session=renewed'));
      }
      // Reported renewed, and its route's refusals forgotten, only when kept.
      check(reported).equals(kept);
    });
  }

  // On 0.14.2 and later the access token runs out within minutes and its
  // session renews it. A proxy that signs its user in to Open WebUI by a
  // trusted header (`X-Forwarded-Email`) is how Open WebUI tells whose proxy
  // session a request comes through: a token of another user is refused,
  // "User mismatch. Please sign in again.".
  group('on 0.14.3, behind a proxy that signs in by its header', () {
    const email = 'a@example.test';
    late FakeOpenWebUiSessions server;
    late _CookieProxy proxy;
    late SignOutProcess process;
    late String began;

    Future<List<String?>> storedCookies() async => [
      for (final config in await device.storage.getServerConfigsStrict())
        config.customHeaders['Cookie'],
    ];

    Future<void> renew(String cookie) async => renewProxySessionInPlace(
      process.container,
      activeServer: (await device.storage.getServerConfigsStrict()).single,
      capture: ProxyAuthCapture(
        cookies: {'proxy_session': cookie},
        token: captured,
      ),
    );

    setUp(() async {
      server = FakeOpenWebUiSessions(version: '0.14.3')
        ..users[email] = (id: 'user-a', password: 'invented-password-a')
        ..users['b@example.test'] = (id: 'user-b', password: 'invented-b');
      proxy = await _CookieProxy.start(server);
      addTearDown(proxy.close);
      final account = ServerConfig(
        id: 'a',
        name: 'A',
        url: proxy.url,
        customHeaders: const {'Cookie': 'proxy_session=old'},
      );
      await device.storage.saveServerConfigs([account]);
      await device.storage.setActiveServerId(account.id);
      process = await device.start(openWebUi: _Loopback());
      check(
        await process.auth.login(
          email,
          'invented-password-a',
          rememberCredentials: true,
        ),
      ).isTrue();
      began = process.current.token!;
      OpenWebUiServerVersions.heard(account.url, '0.14.3');

      // The proxy's session ends; the user signs in at it again.
      proxy.people
        ..remove('proxy_session=old')
        ..['proxy_session=renewed'] = email
        ..['proxy_session=other'] = 'b@example.test';
      process.auth.onAuthIssue(AuthFailureKind.proxySessionExpired);
      check(process.current.status).equals(AuthStatus.error);
    });

    test('with the access token run out, the new proxy cookie is saved and '
        'the account\'s session renews through it', () async {
      server.expireAccessTokens();

      await renew('renewed');

      final after = await process.settled();
      check(after.status).equals(AuthStatus.authenticated);
      check(after.token).isNotNull().not((it) => it.equals(began));
      check(sameOpenWebUiSession(after.token, began)).isTrue();
      check(await storedCookies()).deepEquals(['proxy_session=renewed']);
      check(process.container.read(apiServiceProvider)?.authToken)
          .equals(after.token);
    });

    // oauth2-proxy splits a session too long for one cookie, and reads a
    // whole one left beside the parts first.
    test('a cookie the proxy has dropped goes, and a header typed by hand '
        'stays', () async {
      final [account] = await device.storage.getServerConfigsStrict();
      await device.storage.saveServerConfigs([
        account.copyWith(
          customHeaders: {...account.customHeaders, 'X-Tenant': 't'},
        ),
      ]);
      proxy.people['proxy_session_0=renewed'] = email;

      await renewProxySessionInPlace(
        process.container,
        activeServer: (await device.storage.getServerConfigsStrict()).single,
        capture: const ProxyAuthCapture(
          cookies: {'proxy_session_0': 'renewed', 'proxy_session_1': 'rest'},
        ),
      );

      final [saved] = await device.storage.getServerConfigsStrict();
      check(saved.customHeaders).deepEquals({
        'X-Tenant': 't',
        'Cookie': 'proxy_session_0=renewed; proxy_session_1=rest',
      });
      check((await process.settled()).status).equals(AuthStatus.authenticated);
    });

    // Live, the token is refused through another person's proxy session at
    // once: nothing is kept, and the account keeps its session.
    test('with the access token live, another person\'s proxy session is '
        'not kept', () async {
      await check(renew('other')).throws<Object>();

      check(await storedCookies()).deepEquals(['proxy_session=old']);
      check(process.current.token).equals(began);
      check((await device.secure.readAll()).values.contains(began)).isTrue();
    });

    // Run out, the token says nothing of whose proxy session it went
    // through: the session renews through it first, and Open WebUI refuses
    // the renewed token there ("User mismatch. Please sign in again."). The
    // earlier cookie goes back, and the account signs in again, as the
    // server asks; nothing of the other person's session stays on it.
    for (final stuck in [false, true]) {
    test('with the access token run out, another person\'s proxy session '
        'is not kept, and the account signs in again'
        '${stuck ? ', though its saved sign-in can\'t be cleared' : ''}', () async {
      server.expireAccessTokens();
      if (stuck) device.secure.alwaysRefusedDeleteKey = 'user_credentials_v2';

      await check(renew('other')).throws<Object>();

      check(await storedCookies()).deepEquals(['proxy_session=old']);
      check(process.current.status)
          .not((it) => it.equals(AuthStatus.authenticated));
      check(process.current.token).isNull();
    });
    }

    // The session renews, then the proxy turns the last question away. The
    // rotated token is the only one the server still takes: it stays, behind
    // the connection issue, as the earlier cookie no longer reaches the
    // server.
    for (final (meanwhile, cookie, status) in [
      ('nothing else happens', 'old', AuthStatus.error),
      ('the route gets another header', 'old', AuthStatus.error),
      ('the earlier cookie cannot be written back', 'renewed', AuthStatus.error),
      (
        'a newer proxy sign-in saves its own cookie',
        'newer',
        AuthStatus.authenticated,
      ),
      // Signed in at the same proxy with the same cookie, and reached with a
      // header this one lacks: it may well work.
      (
        'the app moves to another route at the same address',
        'old',
        AuthStatus.authenticated,
      ),
    ]) {
    test('a renewal that fails once the session renewed keeps that session, '
        'behind the connection issue unless a newer sign-in or another route took over: '
        '$meanwhile', () async {
      server.expireAccessTokens();
      proxy.hooks['POST /api/v1/auths/sessions/refresh'] = () async {
        // The renewal's own check of the new token is let through; the last
        // question is not.
        proxy.hooks['GET /api/v1/auths/'] = () async =>
            proxy.hooks['GET /api/v1/auths/'] = () async {
          proxy.people.remove('proxy_session=renewed');
          switch (meanwhile) {
            case 'the route gets another header':
              final registry =
                  await device.storage.getOpenWebUiRegistryStrict();
              await device.storage.editServerEndpoints(
                registry.account('a')!.serverId,
                (routes) => [
                  OpenWebUiEndpoint(
                    id: routes.single.id,
                    url: routes.single.url,
                    customHeaders: const {'X-Tenant': 't'},
                  ),
                ],
              );
            case 'the earlier cookie cannot be written back':
              device.secure.unwritableKey =
                  'openwebui_registry_v1';
            case 'a newer proxy sign-in saves its own cookie':
              proxy.people['proxy_session=newer'] = email;
              final registry =
                  await device.storage.getOpenWebUiRegistryStrict();
              await device.storage.saveEndpointSessionHeaders(
                accountId: 'a',
                route: registry
                    .server(registry.account('a')!.serverId)!
                    .endpoints
                    .single,
                headers: const {'Cookie': 'proxy_session=newer'},
                sessionRevision: device.storage.sessionRevocationRevision,
              );
            case 'the app moves to another route at the same address':
              final serverId = (await device.storage
                      .getOpenWebUiRegistryStrict())
                  .account('a')!
                  .serverId;
              final other = OpenWebUiEndpoint(
                id: 'r2',
                url: proxy.url,
                customHeaders: const {'X-Tenant': 't'},
              );
              await device.storage
                  .editServerEndpoints(serverId, (routes) => [...routes, other]);
              await device.storage.saveEndpointSessionHeaders(
                accountId: 'a',
                route: other,
                headers: const {'Cookie': 'proxy_session=old'},
                sessionRevision: device.storage.sessionRevocationRevision,
              );
              check(await device.storage.selectEndpoint(serverId, 'r2'))
                  .isTrue();
          }
        };
      };

      await check(renew('renewed')).throws<Object>();

      final after = await process.settled();
      device.secure.unwritableKey = null;
      check(after.status).equals(status);
      check(sameOpenWebUiSession(after.token, began)).isTrue();
      check(after.token).isNotNull().not((it) => it.equals(began));
      check(await storedCookies()).deepEquals(['proxy_session=$cookie']);
      check((await device.secure.readAll())['auth_token_v2'])
          .equals(after.token);
    });
    }

    // Every write a renewal makes to its route (the install, the confirming
    // write, the rollback) is a compare-and-set against what it last read or
    // wrote there. Here, at each moment of a renewal, something else writes
    // the same route first: a newer sign-in, an edit moving the route to
    // another origin, one replacing it by another route at its place, or a
    // sign-out. In every row the renewal is not reported renewed, nothing it
    // holds is written over the other's, and no proxy cookie of this origin
    // reaches another.
    for (final moment in [
      'before its route is read',
      'before its install',
      'between its install and its confirming write',
      'between its install and its rollback',
    ]) {
      for (final other in [
        'a newer sign-in',
        'a move',
        'a replacement',
        'a sign-out',
      ]) {
        test('$other $moment', () async {
          final storage = device.storage;
          final registry = await storage.getOpenWebUiRegistryStrict();
          final serverId = registry.account('a')!.serverId;
          final route = registry.server(serverId)!.endpoints.single;
          const elsewhere = 'http://127.0.0.1:1';
          proxy.people['proxy_session=newer'] = email;
          Future<void>? signOut;
          Future<void> interfere() async {
            switch (other) {
              case 'a newer sign-in':
                await storage.saveEndpointSessionHeaders(
                  accountId: 'a',
                  route: route,
                  headers: const {'Cookie': 'proxy_session=newer'},
                  sessionRevision: storage.sessionRevocationRevision,
                );
              case 'a move':
                await storage.editServerEndpoints(
                  serverId,
                  (_) => [OpenWebUiEndpoint(id: route.id, url: elsewhere)],
                );
              case 'a replacement':
                await storage.editServerEndpoints(
                  serverId,
                  (_) => [OpenWebUiEndpoint(id: 'r2', url: elsewhere)],
                );
              case 'a sign-out':
                // It waits for a renewal under way; not awaited here.
                signOut = process.auth.logout();
            }
          }

          final runOut = moment.startsWith('between');
          final cookie = moment.endsWith('rollback') ? 'other' : 'renewed';
          if (runOut) server.expireAccessTokens();
          bool Function()? stillWanted;
          switch (moment) {
            case 'before its route is read':
              proxy.hooks['GET /api/v1/auths/'] = interfere;
            case 'before its install':
              stillWanted = () {
                unawaited(interfere());
                return true;
              };
            default:
              proxy.hooks['POST /api/v1/auths/sessions/refresh'] = interfere;
          }

          Object? outcome;
          try {
            outcome = await renewProxySessionInPlace(
              process.container,
              activeServer: (await storage.getServerConfigsStrict()).single,
              capture: ProxyAuthCapture(cookies: {'proxy_session': cookie}),
              stillWanted: stillWanted,
            );
          } catch (error) {
            outcome = error;
          }
          await signOut?.catchError((Object _) {});
          await process.settled();

          // A sign-out's own timing decides whether the renewal finished
          // first; where its cookies end up is checked below either way.
          if (other != 'a sign-out') {
            check(outcome).not((it) => it.equals(true));
          }
          final after = await storage.getOpenWebUiRegistryStrict();
          final account = after.account('a');
          final routes = account == null
              ? const <OpenWebUiEndpoint>[]
              : after.server(account.serverId)!.endpoints;
          for (final saved in routes) {
            final kept = account!.capturedHeaders[saved.id]?['Cookie'];
            if (saved.url != proxy.url) {
              check(because: '${saved.id} at another origin', kept).isNull();
            } else if (other == 'a newer sign-in') {
              check(kept).equals('proxy_session=newer');
            } else {
              check(kept).not((it) => it.equals('proxy_session=$cookie'));
            }
          }
          if (other == 'a sign-out') {
            check(
              account?.capturedHeaders.values.any((h) => h.isNotEmpty) ?? false,
            ).isFalse();
          }
        });
      }
    }

    // The version is known only once a client has heard it, or from the config
    // kept of the account in use. The kept token says it too.
    test('with the access token run out, the session renews on a server whose '
        'version is not known', () async {
      server.expireAccessTokens();
      OpenWebUiServerVersions.debugReset();

      await renew('renewed');

      final after = await process.settled();
      check(after.status).equals(AuthStatus.authenticated);
      check(sameOpenWebUiSession(after.token, began)).isTrue();
      check(await storedCookies()).deepEquals(['proxy_session=renewed']);
    });

    // Open WebUI itself answers through the new cookies, and wants its own
    // sign-in: without them, the app would ask for the proxy's again, for ever.
    for (final runOut in [true, false]) {
      test('a session the server ended${runOut ? ', its token run out,' : ''} '
          'keeps the new cookie, and the account signs in to Open WebUI',
          () async {
        if (runOut) server.expireAccessTokens();
        server.revoke(jwtClaims(began)!['sid'] as String);

        await renew('renewed');

        check(await storedCookies()).deepEquals(['proxy_session=renewed']);
        check(process.current.status).equals(AuthStatus.credentialError);
        check(process.current.token).isNull();
        check(
          await process.auth.login(
            email,
            'invented-password-a',
            rememberCredentials: true,
          ),
        ).isTrue();
        check(await storedCookies()).deepEquals(['proxy_session=renewed']);
      });
    }

    // A password sign-in from before the app kept such sessions, or a token
    // pasted in: nothing renews it, and the server has refused it.
    test('a session nothing renews ends once its token has run out, and the '
        'new cookie stays', () async {
      await device.storage.deleteSavedCredentials();
      server.expireAccessTokens();

      await renew('renewed');

      check(process.current.token).isNull();
      check(process.current.status)
          .not((it) => it.equals(AuthStatus.authenticated));
      check(await storedCookies()).deepEquals(['proxy_session=renewed']);
    });

    // The password is sent through the new cookies, and only there.
    for (final (cookie, changed, stuck, stored) in [
      ('renewed', false, false, 'proxy_session=renewed'),
      ('renewed', true, false, 'proxy_session=renewed'),
      ('renewed', true, true, 'proxy_session=renewed'),
      ('other', false, false, 'proxy_session=old'),
      ('other', false, true, 'proxy_session=old'),
    ]) {
      test('a session with a saved password signs in again with it: '
          'the cookie "$cookie"${changed ? ', the password changed since' : ''}'
          '${stuck ? ', and it can\'t be cleared' : ''}', () async {
        await device.storage.saveCredentials(
          serverId: 'a',
          username: email,
          password: 'invented-password-a',
        );
        server.expireAccessTokens();
        if (stuck) device.secure.alwaysRefusedDeleteKey = 'user_credentials_v2';
        if (changed) {
          server.users[email] = (id: 'user-a', password: 'invented-other');
        }

        await (cookie == 'other'
            ? check(renew(cookie)).throws<Object>()
            : renew(cookie));

        check(await storedCookies()).deepEquals([stored]);
        if (cookie == 'other' || changed) {
          check(process.current.token).isNull();
          check(process.current.status)
              .not((it) => it.equals(AuthStatus.authenticated));
          return;
        }
        final after = await process.settled();
        check(after.status).equals(AuthStatus.authenticated);
        check(after.user?.id).equals('user-a');
      });
    }

    // A password that never reached Open WebUI, or a proxy's error in its
    // place, says nothing of the session: all stays for the next try.
    test('a saved password that finds no network keeps the session and the '
        'earlier cookie, and the next renewal signs in with it', () async {
      await device.storage.saveCredentials(
        serverId: 'a',
        username: email,
        password: 'invented-password-a',
      );
      final saved = await device.storage.getSavedCredentialsStrict();
      server.expireAccessTokens();
      proxy.unanswered = '/api/v1/auths/signin';

      await check(renew('renewed')).throws<Object>();

      check(process.current.status).equals(AuthStatus.error);
      check(process.current.token).equals(began);
      check(process.current.user?.id).equals('user-a');
      check(await storedCookies()).deepEquals(['proxy_session=old']);
      check(await device.storage.getSavedCredentialsStrict())
          .isNotNull()
          .deepEquals(saved!);

      proxy.unanswered = null;
      await renew('renewed');
      check((await process.settled()).status).equals(AuthStatus.authenticated);
      check(await storedCookies()).deepEquals(['proxy_session=renewed']);
    });

    // The identity provider's refresh token renews a browser sign-in: refused
    // for good it ended, as a session Open WebUI refuses does.
    for (final failure in [
      BrowserSignInFailure.refreshExpired,
      BrowserSignInFailure.network,
    ]) {
      final ended = failure.isTerminal;
      test('a browser sign-in whose renewal fails (${failure.name}) '
          '${ended ? 'ends, and the new cookie stays' : 'stays, with the '
              'earlier cookie'}', () async {
        await device.storage.saveCredentials(
          serverId: 'a',
          username: 'jwt_user',
          password: began,
          authType: AuthTypes.ssoBrowser,
        );
        device.browserRenewalFails = failure;
        server.expireAccessTokens();

        await (ended
            ? renew('renewed')
            : check(renew('renewed')).throws<Object>());

        check(process.current.token).equals(ended ? null : began);
        check(process.current.status)
            .equals(ended ? AuthStatus.credentialError : AuthStatus.error);
        check(await storedCookies())
            .deepEquals(['proxy_session=${ended ? 'renewed' : 'old'}']);
      });
    }

    // On an http address, what renews the session is held back as a password
    // is: asked first, with nothing of the user's.
    for (final leadsToHttps in [false, true]) {
      test('at an http address that ${leadsToHttps ? 'only leads to https, '
          'nothing is renewed: the session and the earlier cookie stay' : 'is '
          'served there, the session renews'}', () async {
        final before = HttpOverrides.current;
        HttpOverrides.global = _AtPort80(proxy);
        addTearDown(() => HttpOverrides.global = before);
        final [account] = await device.storage.getServerConfigsStrict();
        await device.storage.saveServerConfigs([
          account.copyWith(url: 'http://chat.example'),
        ]);
        process.container.invalidate(serverConfigsProvider);
        process.container.invalidate(activeServerProvider);
        await process.container.read(activeServerProvider.future);
        proxy.people['proxy_session=old'] = email;
        check(
          await process.auth.login(
            email,
            'invented-password-a',
            rememberCredentials: true,
          ),
        ).isTrue();
        final began = process.current.token!;
        proxy.people.remove('proxy_session=old');
        process.auth.onAuthIssue(AuthFailureKind.proxySessionExpired);
        server.expireAccessTokens();
        proxy.refreshLeadsToHttps = leadsToHttps;

        await (leadsToHttps
            ? check(renew('renewed')).throws<Object>()
            : renew('renewed'));

        check(proxy.askedBeforeRenewal).isGreaterThan(0);
        check(server.refreshes.length).equals(leadsToHttps ? 0 : 1);
        check(await storedCookies())
            .deepEquals(['proxy_session=${leadsToHttps ? 'old' : 'renewed'}']);
        check(sameOpenWebUiSession(process.current.token, began)).isTrue();
        check(process.current.status).equals(
          leadsToHttps ? AuthStatus.error : AuthStatus.authenticated,
        );
      });
    }

    // Nobody said that the session ended: it stays, and so does the issue.
    test('a renewal that finds no network keeps the session and the earlier '
        'cookie', () async {
      server
        ..expireAccessTokens()
        ..refreshOffline = true;

      await check(renew('renewed')).throws<Object>();

      check(process.current.status).equals(AuthStatus.error);
      check(process.current.token).equals(began);
      check(await storedCookies()).deepEquals(['proxy_session=old']);
    });
  });
}

/// A sign-in proxy on loopback in front of [server]. Each cookie it takes
/// is one person's session ([people]), whose address it sends as a trusted
/// header; a request without one is sent to its sign-in page. Open WebUI
/// refuses a token of another user than that header names, word for word
/// as 0.14.3 does.
final class _CookieProxy {
  _CookieProxy._(this._http, this.server);

  final HttpServer _http;
  final FakeOpenWebUiSessions server;
  final people = <String, String>{'proxy_session=old': 'a@example.test'};

  /// While set, a request for this path gets the proxy's own error.
  String? unanswered;

  /// Run, and waited for, when the next request for that path arrives,
  /// before it is answered: something else happening at that moment.
  final hooks = <String, Future<void> Function()>{};

  String get url => 'http://127.0.0.1:${_http.port}';

  /// While set, the address of a renewal only leads to its https one.
  var refreshLeadsToHttps = false;

  /// How often that address was asked before a renewal.
  var askedBeforeRenewal = 0;

  static Future<_CookieProxy> start(FakeOpenWebUiSessions server) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = _CookieProxy._(http, server);
    http.listen(proxy._answer);
    return proxy;
  }

  Future<void> _answer(HttpRequest request) async {
    await hooks.remove('${request.method} ${request.uri.path}')?.call();
    if (request.uri.path == unanswered) {
      request.response.statusCode = HttpStatus.badGateway;
      await request.response.close();
      return;
    }
    if (request.uri.path == '/api/v1/auths/sessions/refresh') {
      if (request.method == 'GET') askedBeforeRenewal++;
      if (refreshLeadsToHttps) {
        request.response
          ..statusCode = HttpStatus.movedPermanently
          ..headers.set(
            HttpHeaders.locationHeader,
            'https://chat.example${request.uri.path}',
          );
        await request.response.close();
        return;
      }
    }
    final cookie = request.headers.value(HttpHeaders.cookieHeader) ?? '';
    final person = cookie
        .split(';')
        .map((c) => people[c.trim()])
        .nonNulls
        .firstOrNull;
    if (person == null) {
      request.response
        ..statusCode = HttpStatus.found
        ..headers.set(HttpHeaders.locationHeader, 'https://proxy.invalid/');
      await request.response.close();
      return;
    }
    final headers = <String, dynamic>{};
    request.headers.forEach((name, values) => headers[name] = values.join(','));
    if (headers['authorization'] case final String auth) {
      headers['Authorization'] = auth;
    }
    if (headers['cookie'] case final String cookies) {
      headers['Cookie'] = cookies;
    }
    final body = await request.fold<List<int>>(
      [],
      (all, part) => all..addAll(part),
    );
    ResponseBody answer;
    try {
      answer = await server.fetch(
        RequestOptions(
          method: request.method,
          path: request.uri.toString(),
          baseUrl: url,
          headers: headers,
        ),
        Stream.value(Uint8List.fromList(body)),
        null,
      );
    } on DioException {
      request.response.statusCode = HttpStatus.badGateway;
      await request.response.close();
      return;
    }
    var bytes = await answer.stream.fold<List<int>>(
      [],
      (all, part) => all..addAll(part),
    );
    if (request.method == 'GET' &&
        request.uri.path == '/api/v1/auths/' &&
        answer.statusCode == 200 &&
        (jsonDecode(utf8.decode(bytes)) as Map)['email'] != person) {
      answer = ResponseBody.fromString('', 401);
      bytes = utf8.encode(
        jsonEncode({'detail': 'User mismatch. Please sign in again.'}),
      );
    }
    request.response
      ..statusCode = answer.statusCode
      ..headers.contentType = ContentType.json
      ..add(bytes);
    await request.response.close();
  }

  Future<void> close() => _http.close(force: true);
}

/// Every client's own connection to loopback.
final class _Loopback implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    final adapter = HttpClientAdapter();
    return adapter
        .fetch(options, requestStream, cancelFuture)
        .whenComplete(adapter.close);
  }

  @override
  void close({bool force = false}) {}
}

/// Leads every http client to [proxy], whatever address it was given.
final class _AtPort80 extends HttpOverrides {
  _AtPort80(this.proxy);

  final _CookieProxy proxy;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (_, _, _) => Socket.startConnect(
          InternetAddress.loopbackIPv4,
          proxy._http.port,
        );
}
