import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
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
  // one at the same address with other headers too. A route moved or
  // removed meanwhile keeps nothing, and the renewal is not reported.
  final keptToken = kept;
  for (final (meanwhile, kept) in [
    ('nothing', true),
    ('another address selected', true),
    ('the same address with other headers selected', true),
    ('removed', false),
    ('moved to another address', false),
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
            'removed' => storage.editServerEndpoints(
              serverId,
              (endpoints) => [
                for (final e in endpoints)
                  if (e.id != renewed.id) e,
              ],
            ),
            'moved to another address' => storage.editServerEndpoints(
              serverId,
              (endpoints) => [
                for (final e in endpoints)
                  if (e.id == renewed.id)
                    OpenWebUiEndpoint(id: e.id, url: 'http://10.0.0.9:3000')
                  else
                    e,
              ],
            ),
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
    test('with the access token run out, another person\'s proxy session '
        'is not kept, and the account signs in again', () async {
      server.expireAccessTokens();

      await check(renew('other')).throws<Object>();

      check(await storedCookies()).deepEquals(['proxy_session=old']);
      check(process.current.status)
          .not((it) => it.equals(AuthStatus.authenticated));
      check(process.current.token).isNull();
    });

    test('a session the server ended keeps no new cookie', () async {
      server
        ..expireAccessTokens()
        ..revoke(jwtClaims(began)!['sid'] as String);

      await check(renew('renewed')).throws<Object>();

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

  String get url => 'http://127.0.0.1:${_http.port}';

  static Future<_CookieProxy> start(FakeOpenWebUiSessions server) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = _CookieProxy._(http, server);
    http.listen(proxy._answer);
    return proxy;
  }

  Future<void> _answer(HttpRequest request) async {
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
    var answer = await server.fetch(
      RequestOptions(
        method: request.method,
        path: request.uri.toString(),
        baseUrl: url,
        headers: headers,
      ),
      Stream.value(Uint8List.fromList(body)),
      null,
    );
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
