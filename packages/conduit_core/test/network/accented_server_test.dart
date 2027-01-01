import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/webview_origin.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/io/public_health_probe.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart';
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
