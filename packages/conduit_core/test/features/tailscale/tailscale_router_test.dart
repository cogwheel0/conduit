import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:test/test.dart';

import 'package:conduit_core/auth/openwebui_server_address.dart'
    show upgradeSchemeLessServerUrl;
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';

void main() {
  late TailscaleRouter router;

  const connectedStatus = TailscaleStatus(
    state: TailscaleConnectionState.connected,
    backendState: 'Running',
    selfIp: '100.64.0.1',
    selfDnsName: 'conduit-mac.tail1234.ts.net',
    tailnetName: 'example.ts.net',
    magicDnsSuffix: 'tail1234.ts.net',
    proxyPort: 54321,
    proxyUsername: 'u-session',
    proxyPassword: 'p-secret',
    peers: <TailscalePeer>[
      TailscalePeer(
        id: 'peer-1',
        hostName: 'homelab',
        dnsName: 'homelab.tail1234.ts.net',
        tailscaleIps: <String>['100.64.1.20', 'fd7a:115c:a1e0::20'],
        os: 'linux',
        online: true,
      ),
    ],
  );

  setUp(() {
    router = TailscaleRouter();
    router.updateState(
      config: const TailscaleConfig(enabled: true),
      status: connectedStatus,
    );
  });

  test('an HTTPS request carries the proxy credentials on its first CONNECT', () async {
    final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(proxy.close);
    final head = Completer<String>();
    proxy.listen((socket) {
      final received = StringBuffer();
      socket.listen((bytes) {
        received.write(latin1.decode(bytes));
        if (!head.isCompleted && received.toString().contains('\r\n\r\n')) {
          head.complete(received.toString());
          socket.write('HTTP/1.1 407 Proxy Authentication Required\r\n\r\n');
          unawaited(socket.close());
        }
      });
    });
    router.updateState(
      config: const TailscaleConfig(enabled: true),
      status: connectedStatus.copyWith(proxyPort: proxy.port),
    );
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    applyTailscaleProxyToHttpClient(client, router: router);

    try {
      await client.getUrl(Uri.parse('https://homelab.tail1234.ts.net/api'));
    } catch (_) {
      // No TLS server behind the fake proxy; only the CONNECT matters.
    }

    final request = await head.future;
    check(request).startsWith('CONNECT homelab.tail1234.ts.net:443');
    check(request.toLowerCase()).contains(
      'proxy-authorization: basic ${base64.encode(utf8.encode('u-session:p-secret'))}'
          .toLowerCase(),
    );
  });

  test('a scheme-less address set to Always is probed through the node', () async {
    final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(proxy.close);
    final requestLine = Completer<String>();
    proxy.listen((socket) {
      final received = StringBuffer();
      socket.listen((bytes) {
        received.write(latin1.decode(bytes));
        if (!requestLine.isCompleted &&
            received.toString().contains('\r\n\r\n')) {
          requestLine.complete(received.toString().split('\r\n').first);
          socket.write(
            'HTTP/1.1 301 Moved Permanently\r\n'
            'Location: https://ai.internal.lan/health\r\n'
            'Content-Length: 0\r\nConnection: close\r\n\r\n',
          );
          unawaited(socket.close());
        }
      });
    });
    // The probe's client follows the process-wide router.
    TailscaleRouter.instance.updateState(
      config: const TailscaleConfig(enabled: true),
      status: connectedStatus.copyWith(proxyPort: proxy.port),
    );
    addTearDown(TailscaleRouter.instance.reset);

    final upgraded = await upgradeSchemeLessServerUrl(
      'http://ai.internal.lan',
      routing: ServerTailscaleRouting.always,
    );

    check(await requestLine.future).startsWith('GET http://ai.internal.lan');
    check(upgraded).equals('https://ai.internal.lan');
  });

  group('TailscaleRouter.decide', () {
    test('routes *.ts.net, CGNAT IPv4, Tailscale IPv6, and known peer names in smartAuto', () {
      for (final url in const [
        'https://openwebui.tail1234.ts.net/api/v1/models',
        'http://100.64.1.20:3000/api/health',
        'http://100.127.255.254:8080/',
        'http://[fd7a:115c:a1e0::20]:11434/api/tags',
        'http://homelab:3000/api/config',
        'wss://homelab.tail1234.ts.net/ws/socket.io/',
      ]) {
        final decision = router.decide(Uri.parse(url));
        check(decision).isA<TailscaleProxyRoute>();
        final proxy = decision as TailscaleProxyRoute;
        check(proxy.host).equals('127.0.0.1');
        check(proxy.port).equals(54321);
        check(proxy.host).equals('127.0.0.1');
      }
    });

    test('keeps public internet and non-CGNAT IPs direct in smartAuto', () {
      for (final url in const [
        'https://api.openai.com/v1/chat/completions',
        'https://openrouter.ai/api/v1/models',
        'http://192.168.1.50:11434/api/tags',
        'http://100.63.255.1:8080/',
        'http://100.128.0.1:8080/',
        'http://127.0.0.1:8080/',
        'http://localhost:3000/',
      ]) {
        check(router.decide(Uri.parse(url))).isA<TailscaleDirectRoute>();
      }
    });

    test('never sends the control server through the node, even on the tailnet', () {
      router.updateState(
        config: const TailscaleConfig(
          enabled: true,
          controlUrl: 'https://headscale.tail1234.ts.net',
        ),
        status: connectedStatus,
      );

      check(
        router.decide(Uri.parse('https://headscale.tail1234.ts.net/ts2021')),
      ).isA<TailscaleDirectRoute>();
      check(
        router.decide(Uri.parse('https://chat.tail1234.ts.net/')),
      ).isA<TailscaleProxyRoute>();
    });

    test('respects per-server always and never overrides', () {
      router.setServerOverrides([
        (
          url: 'https://ai.internal.lan',
          routing: ServerTailscaleRouting.always,
        ),
        (
          url: 'https://homelab.tail1234.ts.net',
          routing: ServerTailscaleRouting.never,
        ),
      ]);

      check(
        router.decide(Uri.parse('https://ai.internal.lan/api/models')),
      ).isA<TailscaleProxyRoute>();
      check(
        router.decide(Uri.parse('https://homelab.tail1234.ts.net/api/models')),
      ).isA<TailscaleDirectRoute>();
      check(
        router.decide(Uri.parse('wss://homelab.tail1234.ts.net/ws/socket.io/')),
      ).isA<TailscaleDirectRoute>();
      // Another server on the same host keeps its own (automatic) route.
      check(
        router.decide(Uri.parse('http://homelab.tail1234.ts.net:11434/api')),
      ).isA<TailscaleProxyRoute>();

      // Explicit override beats registered override.
      check(
        router.decide(
          Uri.parse('https://homelab.tail1234.ts.net/api/models'),
          explicitOverride: ServerTailscaleRouting.always,
        ),
      ).isA<TailscaleProxyRoute>();

      // A proxy that cannot exclude (Android's reverse bypass) is given no
      // Direct only host, nor a wildcard that covers one.
      check(router.webViewProxiedDomains())
        ..contains('ai.internal.lan')
        ..contains('100.64.1.20')
        ..not((it) => it.contains('homelab.tail1234.ts.net'))
        ..not((it) => it.contains('*.ts.net'))
        ..not((it) => it.contains('*.tail1234.ts.net'));
    });

    test('a device on the tailnet is named only by its MagicDNS name or '
        'Tailscale address', () {
      for (final url in const [
        'https://homelab.tail1234.ts.net/photo.png',
        'http://100.64.1.20:8080/photo.png',
        'http://[fd7a:115c:a1e0:0::20]/photo.png',
      ]) {
        check(because: url, router.peerRoute(Uri.parse(url)))
            .isA<TailscaleProxyRoute>();
      }
      for (final url in const [
        // A short name may be looked up in ordinary DNS by the node.
        'http://homelab/photo.png',
        // On the tailnet's suffix, or in its range, but no device listed.
        'https://nas.tail1234.ts.net/photo.png',
        'http://100.64.9.9/photo.png',
        'https://example.com/photo.png',
      ]) {
        check(because: url, router.peerRoute(Uri.parse(url))).isNull();
      }

      router.setServerOverrides([
        (
          url: 'https://homelab.tail1234.ts.net',
          routing: ServerTailscaleRouting.never,
        ),
        (
          url: 'http://[fd7a:115c:a1e0::20]',
          routing: ServerTailscaleRouting.never,
        ),
      ]);
      check(
        router.peerRoute(Uri.parse('https://homelab.tail1234.ts.net/a.png')),
      ).isNull();
      // Saved as Direct only under another spelling of the same address.
      check(
        router.peerRoute(Uri.parse('http://[fd7a:115c:a1e0:0::20]/a.png')),
      ).isNull();
    });

    test('Direct only wins between routes saved for one address, in either '
        'order', () {
      const direct = (
        url: 'http://[fd7a:115c:a1e0::20]',
        routing: ServerTailscaleRouting.never,
      );
      const always = (
        url: 'http://[fd7a:115c:a1e0:0::20]',
        routing: ServerTailscaleRouting.always,
      );
      for (final saved in [
        [direct, always],
        [always, direct],
      ]) {
        router.setServerOverrides(saved);
        check(
          router.decide(Uri.parse('http://[fd7a:115c:a1e0::20]/api')),
        ).isA<TailscaleDirectRoute>();
      }
    });

    test('Direct only keeps a shared host out of web view rules', () {
      router.setServerOverrides([
        (
          url: 'https://box.tail1234.ts.net',
          routing: ServerTailscaleRouting.never,
        ),
        (
          url: 'http://box.tail1234.ts.net:11434',
          routing: ServerTailscaleRouting.always,
        ),
      ]);

      // Requests keep each server's own choice.
      check(
        router.decide(Uri.parse('https://box.tail1234.ts.net/api')),
      ).isA<TailscaleDirectRoute>();
      check(
        router.decide(Uri.parse('http://box.tail1234.ts.net:11434/api')),
      ).isA<TailscaleProxyRoute>();
      // A web view rule names a host, not a port, so Direct only wins.
      check(router.directOnlyHosts).contains('box.tail1234.ts.net');
      check(router.webViewExcludedDomains()).contains('box.tail1234.ts.net');
    });

    test('returns direct when disabled or disconnected', () {
      router.updateState(
        config: const TailscaleConfig(enabled: false),
        status: connectedStatus,
      );
      check(
        router.decide(Uri.parse('https://homelab.tail1234.ts.net/')),
      ).isA<TailscaleDirectRoute>();

      router.updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
          authUrl: 'https://login.tailscale.com/a/abc',
        ),
      );
      check(
        router.decide(Uri.parse('https://homelab.tail1234.ts.net/')),
      ).isA<TailscaleDirectRoute>();
    });

    test('validates proxy credentials only for active loopback port', () {
      final creds = router.credentialsForProxy('127.0.0.1', 54321);
      check(creds).isNotNull();
      check(creds!.username).equals('u-session');
      check(creds.password).equals('p-secret');

      check(router.credentialsForProxy('127.0.0.1', 9999)).isNull();
      check(router.credentialsForProxy('192.168.1.2', 54321)).isNull();
    });

    test('preferredServerUrl uses MagicDNS HTTPS and falls back to IP HTTP', () {
      const withDns = TailscalePeer(
        id: '1',
        hostName: 'box',
        dnsName: 'box.tail1234.ts.net.',
        tailscaleIps: <String>['100.64.0.9'],
      );
      check(withDns.preferredServerUrl).equals('https://box.tail1234.ts.net');

      const ipOnly = TailscalePeer(
        id: '2',
        hostName: 'box',
        dnsName: '',
        tailscaleIps: <String>['100.64.0.9'],
      );
      check(ipOnly.preferredServerUrl).equals('http://100.64.0.9');
    });
  });
}
