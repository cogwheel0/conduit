import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_web_sign_in.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/auth/webview_origin.dart';
import 'package:conduit_core/features/artifacts/artifact_page.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_server.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_http_session.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_webview_rules.dart';
import 'package:conduit_core/features/integrations/personal_connection_drafts.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_sso.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/features/terminal/services/terminal_port_preview.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/io/public_health_probe.dart';
import 'package:conduit_core/network/network_address.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart';
import 'package:conduit_core/network/server_origin.dart';
import 'package:conduit_core/services/server_tls_http_client_factory.dart';
import 'package:dio/dio.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

/// A server saved as its name was typed, before such names were converted.
const _saved = 'http://b\u00fccher.example:8080';
const _name = 'xn--bcher-kva.example';

void main() {
  for (final routing in [
    ServerTailscaleRouting.always,
    ServerTailscaleRouting.never,
  ]) {
    test('a server saved under a name with an accent is asked for by the name '
        'lookups know: ${routing.name} through Tailscale', () async {
      final always = routing == ServerTailscaleRouting.always;
      final listener = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => listener.close(force: true));
      final asked = <String?>[];
      listener.listen((request) {
        // A proxy is told the whole address.
        asked.add(always ? request.uri.host : null);
        asked.add(request.headers.value(HttpHeaders.hostHeader));
        request.response.close();
      });
      final router = TailscaleRouter();
      addTearDown(router.reset);
      router
        ..setServerOverrides([(url: _saved, routing: routing)])
        ..updateState(
          config: const TailscaleConfig(enabled: true),
          status: TailscaleStatus(
            state: TailscaleConnectionState.connected,
            proxyPort: listener.port,
            proxyUsername: 'synthetic',
            proxyPassword: 'synthetic',
            proxyTailnetUsername: 'synthetic-tailnet',
          ),
        );
      final client = TailscaleHttpOverrides(router: router)
          .createHttpClient(null);
      addTearDown(() => client.close(force: true));
      final lookups = <Object?>[];
      await IOOverrides.runZoned(
        () async {
          final request = await client.getUrl(Uri.parse('$_saved/health'));
          await (await request.close()).drain<void>();
        },
        socketStartConnect: (host, _, {sourceAddress, sourcePort = 0}) {
          lookups.add(host);
          return Zone.root.run(
            () => Socket.startConnect(
              InternetAddress.loopbackIPv4,
              listener.port,
            ),
          );
        },
      );
      check(asked).deepEquals([always ? _name : null, '$_name:8080']);
      if (!always) check(lookups).deepEquals([_name]);
    });
  }

  test('its own certificate is accepted under that name, and no other\'s', () {
    final client = _Client();
    HttpOverrides.runZoned(
      () => ServerTlsHttpClientFactory.createHttpClient(
        const ServerConfig(
          id: 'harbour',
          name: 'Harbour',
          url: 'https://b\u00fccher.example',
          allowSelfSignedCertificates: true,
        ),
      ),
      createHttpClient: (_) => client,
    );
    bool accepts(String host) => client.accepts!(_Certificate(), host, 443);
    check(accepts(_name)).isTrue();
    check(accepts('bcher.example')).isFalse();
  });

  test('what it says of itself by that name is its own', () {
    final saved = Uri.parse('http://b\u00fccher.example/api/models');
    for (final (host, own) in [(_name, true), ('xn--bcher-abc.example', false)]) {
      final there = Uri.parse('http://$host/api/models/');
      final secure = there.replace(scheme: 'https', path: saved.path);
      check(because: host, {
        'redirect': isCredentialSafeRedirectTarget(saved, there),
        'redirect to https': redirectsToHttps(
          Response<void>(
            requestOptions: RequestOptions(path: '$saved'),
            statusCode: 301,
            headers: Headers.fromMap({
              'location': ['$secure'],
            }),
          ),
        ),
        'server': requestUsesServerConnectivityOrigin(there, saved),
        'sign-in page': hasExactWebViewOrigin(there, saved),
        'sign-in page at https': hasTrustedWebViewCaptureOrigin(secure, saved),
      }.entries.where((entry) => entry.value != own).map((e) => e.key)).isEmpty();
    }
    check(webViewCookieLookupUrl('https://b\u00fccher.example'))
        .equals('https://$_name/');
  });

  test('wherever its address is compared, that name is the same server, and no '
      'name like it is', () {
    const saved = 'http://b\u00fccher.example';
    final places = <String, bool Function(String there)>{
      'the one comparison': (there) =>
          sameServerOrigin(Uri.parse(there), Uri.parse(saved)),
      'a picture': (there) => imageUrlIsServerOrigin(saved, '$there/a.png'),
      'a link in an answer': (there) =>
          pathOnServer(saved, '$there/api/v1/files/f1') != null,
      'a link to a chat': (there) =>
          parseChatLink('$there/s/0b6f2c1e-6a53-4f0e-8f55-000000000001')!
              .isOn(saved),
      'LibreChat': (there) =>
          const LibreChatServer(baseUrl: saved).owns(Uri.parse('$there/api')),
      'LibreChat, back from a provider': (there) =>
          libreChatSsoNavigation(
            Uri.parse('$there/oauth/harbour/callback'),
            serverOrigins: [Uri.parse(saved)],
          ) ==
          LibreChatSsoNavigation.providerReturned,
      'an MCP server': (there) =>
          sameDirectMcpCredentialEndpoint('$saved/mcp', '$there/mcp'),
      'a connection of the account': (there) =>
          !personalConnectionKeyMoves('$saved/v1', '$there/v1'),
      'the preview of a port': (there) =>
          TerminalPreviewNavigator.proxy(terminalBaseUri: Uri.parse('$saved/t'))
                  .decide(Uri.parse('$there/elsewhere'))
              is TerminalPreviewBlock,
    };
    for (final MapEntry(key: place, value: isOwn) in places.entries) {
      check(because: place, isOwn('http://$_name')).isTrue();
      check(because: place, isOwn('http://$_name:80')).isTrue();
      check(because: place, _others.where(isOwn)).isEmpty();
    }
  });

  test('a sign-in page in front is on its host, whatever the port', () {
    bool isInFront(String there) => sentToProxySignIn(
      _sentOn('http://b\u00fccher.example/api/models', '$there/login'),
    );
    check(isInFront('http://$_name')).isTrue();
    check(isInFront('http://$_name:8080')).isTrue();
    check(isInFront('http://harbour.example/?rd=http://$_name')).isTrue();
    check(
      _others.where((there) => Uri.parse(there).host != _name).where(isInFront),
    ).isEmpty();
  });

  test(
    'a sign-in page of its own on this device opens, and no other there',
    () {
      WebSignInNavigation to(String url) => classifyToolSignInNavigation(
        url,
        callback: 'https://harbour.example/callback',
        signInUrl: 'http://b\u00fccher.localhost/sign-in',
      );
      check(to('http://xn--bcher-kva.localhost/sign-in'))
          .equals(WebSignInNavigation.allow);
      for (final other in ['bcher', 'xn--bcher-abc', 'b\u00fccher']) {
        check(
          because: other,
          to('http://$other.localhost/sign-in'),
        ).equals(WebSignInNavigation.block);
      }
    },
  );

  test('a browser and the server are told its address by that name', () {
    const saved = 'https://b\u00fccher.example';
    final dashboard = hermesDashboardRoot('$saved/v1');
    check(dashboard.toString()).equals('https://$_name');
    check(
      hermesDashboardRequestHeaderScript(
        root: dashboard,
        accessHeaders: const {'X-Gate': 'open'},
      ),
    ).contains('const dashboardOrigin = "https://$_name";');
    final cookie = parseHermesDashboardSetCookie(
      's=1; Domain=$_name',
      Uri.parse(saved),
    );
    check(cookie).isNotNull();
    for (final domain in ['bcher.example', 'xn--bcher-abc.example']) {
      check(
        because: domain,
        parseHermesDashboardSetCookie('s=1; Domain=$domain', Uri.parse(saved)),
      ).isNull();
    }
    final base = libreChatSsoBase(saved, null);
    check(base.origin).equals('https://$_name');
    check(libreChatSsoCookieUrl(base).toString()).equals('https://$_name/');
    check(webClientAddress(Uri.parse(saved), '/a').origin)
        .equals('https://$_name');
  });
}

/// Names one could take for [_name], and that name on another port or scheme.
final _others = [
  // Without its accent, and with another letter in its place.
  'http://bcher.example',
  'http://bucher.example',
  'http://xn--bcher-abc.example',
  // With a Cyrillic c, and with a full-width b.
  'http://b\u00fc\u0441her.example',
  'http://\uff42\u00fccher.example',
  'http://www.$_name',
  'http://$_name.other.example',
  'http://$_name:8080',
  'https://$_name',
];

DioException _sentOn(String from, String to) {
  final options = RequestOptions(path: from);
  return DioException(
    requestOptions: options,
    response: Response(
      requestOptions: options,
      statusCode: 302,
      headers: Headers.fromMap({
        'location': [to],
      }),
    ),
  );
}

final class _Client extends Fake implements HttpClient {
  bool Function(X509Certificate, String, int)? accepts;

  @override
  set badCertificateCallback(
    bool Function(X509Certificate cert, String host, int port)? callback,
  ) => accepts = callback;

  @override
  set idleTimeout(Duration value) {}

  @override
  set findProxy(String Function(Uri url)? f) {}

  @override
  set authenticateProxy(
    Future<bool> Function(String host, int port, String scheme, String? realm)?
    f,
  ) {}
}

final class _Certificate extends Fake implements X509Certificate {}
