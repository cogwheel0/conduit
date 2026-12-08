import 'package:checks/checks.dart';
import 'package:test/test.dart';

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
      config: const TailscaleConfig(
        enabled: true,
        routingMode: TailscaleRoutingMode.smartAuto,
      ),
      status: connectedStatus,
    );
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
        check(proxy.findProxyDirective).equals('PROXY 127.0.0.1:54321');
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

    test('routes all non-loopback traffic in allTraffic mode except control plane', () {
      router.updateState(
        config: const TailscaleConfig(
          enabled: true,
          routingMode: TailscaleRoutingMode.allTraffic,
          controlUrl: 'https://headscale.example.org',
        ),
        status: connectedStatus,
      );

      check(
        router.decide(Uri.parse('https://chat.internal.example.com/')),
      ).isA<TailscaleProxyRoute>();
      check(
        router.decide(Uri.parse('https://headscale.example.org/ts2021')),
      ).isA<TailscaleDirectRoute>();
      check(
        router.decide(Uri.parse('http://127.0.0.1:8080/health')),
      ).isA<TailscaleDirectRoute>();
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
