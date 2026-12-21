import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/proxy_renewal.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/auth/proxy_session.dart';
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

  // On 0.14.2 and later the access token runs out within minutes and its
  // session renews it. A proxy sign-in that found it run out still saves the
  // proxy's new cookie, and the session renews through it.
  test('on 0.14.3, with the access token run out, the new proxy cookie is '
      'saved and the account\'s session renews through it', () async {
    const email = 'a@example.test';
    final server = FakeOpenWebUiSessions(version: '0.14.3')
      ..users[email] = (id: 'user-a', password: 'invented-password-a');
    final proxy = await _CookieProxy.start(server);
    addTearDown(proxy.close);
    final account = ServerConfig(
      id: 'a',
      name: 'A',
      url: proxy.url,
      customHeaders: const {'Cookie': 'proxy_session=old'},
    );
    await device.storage.saveServerConfigs([account]);
    await device.storage.setActiveServerId(account.id);
    final process = await device.start(openWebUi: _Loopback());
    check(
      await process.auth.login(
        email,
        'invented-password-a',
        rememberCredentials: true,
      ),
    ).isTrue();
    final began = process.current.token!;
    OpenWebUiServerVersions.heard(account.url, '0.14.3');

    // The proxy's session ends, and so does the access token meanwhile.
    proxy.accepts = 'proxy_session=renewed';
    server.expireAccessTokens();
    process.auth.onAuthIssue(AuthFailureKind.proxySessionExpired);
    check(process.current.status).equals(AuthStatus.error);

    await renewProxySessionInPlace(
      process.container,
      activeServer: (await device.storage.getServerConfigsStrict()).single,
      capture: ProxyAuthCapture(
        cookies: const {'proxy_session': 'renewed'},
        token: captured,
      ),
    );

    final after = await process.settled();
    check(after.status).equals(AuthStatus.authenticated);
    check(after.token).isNotNull().not((it) => it.equals(began));
    check(sameOpenWebUiSession(after.token, began)).isTrue();
    check((await device.storage.getServerConfigsStrict()).single.customHeaders)
        .deepEquals({'Cookie': 'proxy_session=renewed'});
    check(process.container.read(apiServiceProvider)?.authToken)
        .equals(after.token);
  });
}

/// A sign-in proxy on loopback in front of [server]: a request without the
/// cookie it [accepts] is sent to its sign-in page.
final class _CookieProxy {
  _CookieProxy._(this._http, this.server);

  final HttpServer _http;
  final FakeOpenWebUiSessions server;
  String accepts = 'proxy_session=old';

  String get url => 'http://127.0.0.1:${_http.port}';

  static Future<_CookieProxy> start(FakeOpenWebUiSessions server) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = _CookieProxy._(http, server);
    http.listen(proxy._answer);
    return proxy;
  }

  Future<void> _answer(HttpRequest request) async {
    final cookie = request.headers.value(HttpHeaders.cookieHeader) ?? '';
    if (!cookie.split(';').map((c) => c.trim()).contains(accepts)) {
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
    final answer = await server.fetch(
      RequestOptions(
        method: request.method,
        path: request.uri.toString(),
        baseUrl: url,
        headers: headers,
      ),
      Stream.value(Uint8List.fromList(body)),
      null,
    );
    request.response.statusCode = answer.statusCode;
    answer.headers.forEach(
      (name, values) => request.response.headers.set(name, values.join(',')),
    );
    await request.response.addStream(answer.stream);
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
