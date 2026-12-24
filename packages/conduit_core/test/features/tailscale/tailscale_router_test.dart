import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:fake_async/fake_async.dart';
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
    proxyTailnetUsername: 'u-session-tailnet',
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

  // #1860: every routing x node state x host kind. A request that needs the
  // node (Always, or a tailnet address with inbuilt Tailscale on) is refused
  // while the node is not ready, never sent on the ordinary network. Labels
  // come from the outcome's type, so this runs against the router before the
  // change too.
  group('the routing table', () {
    String outcome(TailscaleRouteDecision decision) {
      final type = decision.runtimeType.toString();
      if (type == 'TailscaleDirectRoute') return 'direct';
      if (type == 'TailscaleProxyRoute') return 'node';
      final dynamic refused = decision;
      final pending = refused.pending == true ? ', waits' : '';
      // An enum's `name` is an extension, out of reach of a dynamic call.
      final reason = '${refused.reason}'.split('.').last;
      return 'refused ($reason$pending)';
    }

    final states = <String, TailscaleRouter Function()>{
      'unread': TailscaleRouter.new,
      'off': () => TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(),
          status: const TailscaleStatus(),
        ),
      'not in this build': () => TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(enabled: true),
          status: const TailscaleStatus.unavailable(),
        ),
      'starting': () => TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(enabled: true),
          status: const TailscaleStatus(
            state: TailscaleConnectionState.starting,
          ),
        ),
      'connecting': () => TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(enabled: true),
          status: const TailscaleStatus(
            state: TailscaleConnectionState.connecting,
          ),
        ),
      'needs login': () => TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(enabled: true),
          status: const TailscaleStatus(
            state: TailscaleConnectionState.needsLogin,
          ),
        ),
      'error': () => TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(enabled: true),
          status: const TailscaleStatus(state: TailscaleConnectionState.error),
        ),
      'connected': () => TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(enabled: true),
          status: connectedStatus,
        ),
    };
    final hosts = {
      'tailnet': Uri.parse('https://homelab.tail1234.ts.net/api/models'),
      'tailnet IP': Uri.parse('http://100.64.1.20:8080/api/models'),
      'ordinary': Uri.parse('https://chat.example.com/api/models'),
    };
    const waits = 'refused (starting, waits)';
    final expected = <(ServerTailscaleRouting, String), String>{
      for (final state in states.keys)
        (ServerTailscaleRouting.never, state): 'direct',
      (ServerTailscaleRouting.always, 'unread'): waits,
      (ServerTailscaleRouting.always, 'off'): 'refused (off)',
      (ServerTailscaleRouting.always, 'not in this build'):
          'refused (notInBuild)',
      (ServerTailscaleRouting.always, 'starting'): waits,
      (ServerTailscaleRouting.always, 'connecting'): waits,
      (ServerTailscaleRouting.always, 'needs login'): 'refused (needsLogin)',
      (ServerTailscaleRouting.always, 'error'): 'refused (error)',
      (ServerTailscaleRouting.always, 'connected'): 'node',
    };
    // Automatic: a tailnet address needs the node only while inbuilt
    // Tailscale is on; an ordinary address never does.
    final automaticTailnet = {
      'unread': waits,
      'off': 'direct',
      'not in this build': 'direct',
      'starting': waits,
      'connecting': waits,
      'needs login': 'refused (needsLogin)',
      'error': 'refused (error)',
      'connected': 'node',
    };

    for (final routing in ServerTailscaleRouting.values) {
      for (final MapEntry(key: state, value: make) in states.entries) {
        for (final MapEntry(key: kind, value: uri) in hosts.entries) {
          final want = routing == ServerTailscaleRouting.auto
              ? (kind == 'ordinary' ? 'direct' : automaticTailnet[state]!)
              : expected[(routing, state)]!;
          test('${routing.name}, $state, $kind: $want', () {
            check(outcome(make().decide(uri, explicitOverride: routing)))
                .equals(want);
          });
        }
      }
    }
  });

  // #1860: a refused request fails before dart:io opens a connection or
  // looks its host up, which it does only through the connection factory.
  group('a refused request', () {
    TailscaleRouter notReady(TailscaleConnectionState state) =>
        TailscaleRouter()..updateState(
          config: const TailscaleConfig(enabled: true),
          status: TailscaleStatus(state: state),
        );

    test('fails before any connection or lookup, from a plain client and '
        'from the app-wide one', () async {
      final router = notReady(TailscaleConnectionState.needsLogin);
      final plain = HttpClient();
      final waiting = TailscaleHttpOverrides(router: router)
          .createHttpClient(null);
      for (final client in [plain, waiting]) {
        addTearDown(() => client.close(force: true));
        applyTailscaleProxyToHttpClient(
          client,
          router: router,
          explicitOverride: ServerTailscaleRouting.always,
        );
        var touched = false;
        client.connectionFactory = (uri, proxyHost, proxyPort) {
          touched = true;
          throw StateError('the network was touched');
        };
        await check(
          client.getUrl(Uri.parse('https://chat.example.com/api/models')),
        ).throws<TailscaleRouteRefused>(
          (it) => it
            ..has(
              (it) => it.reason,
              'reason',
            ).equals(TailscaleRefusalReason.needsLogin)
            ..has((it) => it.pending, 'pending').isFalse(),
        );
        check(touched).isFalse();
      }
    });

    group('while the node starts', () {
      ({HttpClient client, List<String> dialed}) startingClient(
        TailscaleRouter router,
      ) {
        final client = TailscaleHttpOverrides(router: router)
            .createHttpClient(null);
        applyTailscaleProxyToHttpClient(
          client,
          router: router,
          explicitOverride: ServerTailscaleRouting.always,
        );
        final dialed = <String>[];
        client.connectionFactory = (uri, proxyHost, proxyPort) {
          dialed.add('$proxyHost:$proxyPort');
          return Future.error(const SocketException('test stops here'));
        };
        return (client: client, dialed: dialed);
      }

      test('waits, and goes through the node once it connects', () {
        fakeAsync((time) {
          final router = notReady(TailscaleConnectionState.starting);
          final (:client, :dialed) = startingClient(router);
          Object? failure;
          client
              .getUrl(Uri.parse('https://chat.example.com/api/models'))
              .then<void>((_) {}, onError: (Object e) => failure = e);

          time.elapse(const Duration(seconds: 3));
          check(dialed).isEmpty();
          router.updateState(
            config: const TailscaleConfig(enabled: true),
            status: connectedStatus,
          );
          time.elapse(const Duration(milliseconds: 10));

          check(dialed).deepEquals(['127.0.0.1:54321']);
          check(failure).isA<SocketException>();
          client.close(force: true);
        });
      });

      test('is refused at ten seconds when the node never connects, having '
          'touched nothing', () {
        fakeAsync((time) {
          final router = notReady(TailscaleConnectionState.connecting);
          final (:client, :dialed) = startingClient(router);
          Object? failure;
          client
              .getUrl(Uri.parse('https://chat.example.com/api/models'))
              .then<void>((_) {}, onError: (Object e) => failure = e);

          time.elapse(const Duration(milliseconds: 9990));
          check(failure).isNull();
          time.elapse(const Duration(milliseconds: 20));

          check(failure).isA<TailscaleRouteRefused>()
            ..has(
              (it) => it.reason,
              'reason',
            ).equals(TailscaleRefusalReason.starting)
            ..has((it) => it.pending, 'pending').isFalse();
          check(dialed).isEmpty();
          client.close(force: true);
        });
      });

      test('stops waiting at once when the node needs a login', () {
        fakeAsync((time) {
          final router = notReady(TailscaleConnectionState.starting);
          final (:client, :dialed) = startingClient(router);
          Object? failure;
          client
              .getUrl(Uri.parse('https://chat.example.com/api/models'))
              .then<void>((_) {}, onError: (Object e) => failure = e);

          time.elapse(const Duration(seconds: 2));
          router.updateState(
            config: const TailscaleConfig(enabled: true),
            status: const TailscaleStatus(
              state: TailscaleConnectionState.needsLogin,
            ),
          );
          time.elapse(const Duration(milliseconds: 10));

          check(failure)
              .isA<TailscaleRouteRefused>()
              .has((it) => it.reason, 'reason')
              .equals(TailscaleRefusalReason.needsLogin);
          check(dialed).isEmpty();
          client.close(force: true);
        });
      });

      // On this device and at the coordination server too (#1864): a server
      // there may be set to Always, which has no exceptions.
      test('a request naming no routing waits for the saved servers, and '
          'is refused as soon as they say it needs the node', () {
        for (final server in const [
          'https://chat.example.com',
          'http://127.0.0.1:8080',
          'https://headscale.internal.lan',
        ]) {
          fakeAsync((time) {
            final router = TailscaleRouter()
              ..updateState(
                config: const TailscaleConfig(
                  enabled: true,
                  controlUrl: 'https://headscale.internal.lan',
                ),
                status: const TailscaleStatus(
                  state: TailscaleConnectionState.needsLogin,
                ),
              )
              ..setServerOverrides(const [], complete: false);
            final client = TailscaleHttpOverrides(router: router)
                .createHttpClient(null);
            final dialed = <String>[];
            client.connectionFactory = (uri, proxyHost, proxyPort) {
              dialed.add('$proxyHost:$proxyPort');
              return Future.error(const SocketException('test stops here'));
            };
            Object? failure;
            client
                .getUrl(Uri.parse('$server/api/models'))
                .then<void>((_) {}, onError: (Object e) => failure = e);

            time.elapse(const Duration(seconds: 1));
            check(because: server, failure).isNull();
            check(because: server, dialed).isEmpty();
            router.setServerOverrides([
              (url: server, routing: ServerTailscaleRouting.always),
            ]);
            // Woken by the saved servers, long before the wait runs out.
            time.elapse(const Duration(milliseconds: 10));

            check(because: server, failure).isA<TailscaleRouteRefused>()
              ..has(
                (it) => it.reason,
                'reason',
              ).equals(TailscaleRefusalReason.needsLogin)
              ..has((it) => it.pending, 'pending').isFalse();
            check(because: server, dialed).isEmpty();
            client.close(force: true);
          });
        }
      });

      test('a forced close ends the wait at once, having opened nothing', () {
        fakeAsync((time) {
          final router = notReady(TailscaleConnectionState.starting);
          final (:client, :dialed) = startingClient(router);
          Object? failure;
          client
              .getUrl(Uri.parse('https://chat.example.com/api/models'))
              .then<void>((_) {}, onError: (Object e) => failure = e);

          time.elapse(const Duration(seconds: 1));
          check(failure).isNull();
          client.close(force: true);
          time.elapse(const Duration(milliseconds: 10));

          check(failure).isA<StateError>();
          check(dialed).isEmpty();
        });
      });

      test('after a close, a new open fails at once, without a wait', () {
        fakeAsync((time) {
          final router = notReady(TailscaleConnectionState.starting);
          final (:client, :dialed) = startingClient(router);
          client.close();
          Object? failure;
          client
              .getUrl(Uri.parse('https://chat.example.com/api/models'))
              .then<void>((_) {}, onError: (Object e) => failure = e);
          time.elapse(const Duration(milliseconds: 10));

          check(failure).isA<StateError>();
          check(dialed).isEmpty();
        });
      });
    });

    // A request to a host other than the account's own server (a picture
    // in a chat, say) is decided as any other, in every state.
    test('a host other than the account\'s server is refused while the node '
        'needs a login, even unknown to it, and an Always server elsewhere '
        'goes through the node once it is ready', () {
      final router = notReady(TailscaleConnectionState.needsLogin);
      for (final url in [
        'http://100.64.9.30/tide.png',
        'https://lab.tail1234.ts.net/tide.png',
      ]) {
        check(router.peerDecision(Uri.parse(url)))
            .isA<TailscaleRefusedRoute>()
            .has((it) => it.reason, 'reason')
            .equals(TailscaleRefusalReason.needsLogin);
      }

      router
        ..setServerOverrides(const [
          (
            url: 'https://ai.internal.lan',
            routing: ServerTailscaleRouting.always,
          ),
        ])
        ..updateState(
          config: const TailscaleConfig(),
          status: const TailscaleStatus(),
        );
      check(router.peerDecision(Uri.parse('https://ai.internal.lan/tide.png')))
          .isA<TailscaleRefusedRoute>()
          .has((it) => it.reason, 'reason')
          .equals(TailscaleRefusalReason.off);

      router.updateState(
        config: const TailscaleConfig(enabled: true),
        status: connectedStatus,
      );
      check(router.peerDecision(Uri.parse('https://ai.internal.lan/tide.png')))
          .isA<TailscaleProxyRoute>();
      // A short name the node may look up in ordinary DNS stays off it.
      check(router.peerDecision(Uri.parse('http://homelab/tide.png')))
          .isA<TailscaleDirectRoute>();
    });
  });

  // #1860: while the node is not ready, web views are sent nowhere for what
  // needs it, instead of the ordinary network.
  test('web views refuse Always servers while the node is not ready, and '
      'the tailnet too while inbuilt Tailscale is on; a Direct only host is '
      'excluded by name, and on Android, which cannot exclude, the '
      'wildcards are split around it and the address ranges stay', () {
    final router = TailscaleRouter()
      ..setServerOverrides([
        (
          url: 'https://ai.internal.lan',
          routing: ServerTailscaleRouting.always,
        ),
        (
          url: 'https://nas.tail1234.ts.net',
          routing: ServerTailscaleRouting.never,
        ),
      ])
      ..updateState(
        config: const TailscaleConfig(),
        status: const TailscaleStatus(),
      );
    check(router.webViewRefusedDomains()).deepEquals(['ai.internal.lan']);
    check(router.webViewRefusedProxiedDomains())
        .deepEquals(['ai.internal.lan', 'ai.internal.lan.']);

    // Starting: no peers yet, only the tailnet's wildcards.
    router.updateState(
      config: const TailscaleConfig(enabled: true),
      status: const TailscaleStatus(
        state: TailscaleConnectionState.connecting,
        magicDnsSuffix: 'tail1234.ts.net',
      ),
    );
    check(router.webViewRefusedDomains())
      ..contains('ai.internal.lan')
      ..contains('*.ts.net')
      ..contains('*.tail1234.ts.net');
    check(router.webViewExcludedDomains()).contains('nas.tail1234.ts.net');
    // Android cannot exclude: the wildcards covering the Direct only host
    // are split around it, and the Tailscale address ranges stand in for
    // devices reached by address.
    check(router.webViewRefusedProxiedDomains())
      ..contains('ai.internal.lan')
      ..contains('tail1234.ts.net')
      ..contains('100.64.0.0/10')
      ..contains('fd7a:115c:a1e0::/48')
      ..not((it) => it.contains('*.ts.net'))
      ..not((it) => it.contains('nas.tail1234.ts.net'));

    router
      ..setServerOverrides(const [])
      ..updateState(
        config: const TailscaleConfig(),
        status: const TailscaleStatus(),
      );
    check(router.webViewRefusedDomains()).isEmpty();

    // A switch not read yet, or that failed to read, is not off.
    router.updateState(
      config: const TailscaleConfig(),
      status: const TailscaleStatus(),
      configLoaded: false,
    );
    check(router.webViewRefusedDomains()).contains('*.ts.net');
    check(router.webViewRefusedProxiedDomains()).contains('100.64.0.0/10');
  });

  // The app sends a server saved as Direct only on a Tailscale address
  // direct; Android's web view must not refuse it either.
  test('Android\'s refused ranges leave out a Direct only server\'s '
      'address, and keep the rest of the tailnet refused', () {
    final router = TailscaleRouter()
      ..setServerOverrides(const [
        (url: 'http://100.64.9.30:8080', routing: ServerTailscaleRouting.never),
        (
          url: 'http://[fd7a:115c:a1e0::5]',
          routing: ServerTailscaleRouting.never,
        ),
      ])
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      );
    check(router.decide(Uri.parse('http://100.64.9.30:8080/')))
        .isA<TailscaleDirectRoute>();

    final rules = router.webViewRefusedProxiedDomains();
    final ranges = rules.where((rule) => rule.contains('/')).toList();
    check(_inAny(ranges, '100.64.9.30')).isFalse();
    check(_inAny(ranges, 'fd7a:115c:a1e0::5')).isFalse();
    for (final refused in [
      '100.64.9.31',
      '100.64.9.29',
      '100.64.0.1',
      '100.127.255.254',
      'fd7a:115c:a1e0::4',
      'fd7a:115c:a1e0:ffff::1',
    ]) {
      check(because: refused, _inAny(ranges, refused)).isTrue();
    }
    // One address costs a block per bit below the range's prefix.
    check(ranges.length).equals((32 - 10) + (128 - 48));
  });

  // #1864: Android's rules cannot say "but not this host", and leaving out
  // the whole wildcard let every other name on the tailnet go direct.
  test('Android refuses the tailnet\'s other names beside Direct only '
      'servers there', () {
    final router = TailscaleRouter()
      ..setServerOverrides(const [
        (
          url: 'https://nas.tail1234.ts.net',
          routing: ServerTailscaleRouting.never,
        ),
        (
          url: 'https://as.tail1234.ts.net',
          routing: ServerTailscaleRouting.never,
        ),
        (url: 'https://box.reef.lan', routing: ServerTailscaleRouting.never),
        (url: 'http://[fd12::ab]', routing: ServerTailscaleRouting.always),
      ])
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.connecting,
          magicDnsSuffix: 'reef.lan',
        ),
      );
    final rules = router.webViewRefusedProxiedDomains();
    for (final (host, refused) in [
      ('nas.tail1234.ts.net', false),
      ('as.tail1234.ts.net', false),
      ('box.reef.lan', false),
      ('s.tail1234.ts.net', true),
      ('nas2.tail1234.ts.net', true),
      ('my-nas.tail1234.ts.net', true),
      ('app.nas.tail1234.ts.net', true),
      ('pi.tail1234.ts.net', true),
      ('nas.tail1235.ts.net', true),
      ('nas.other.ts.net', true),
      ('tub.reef.lan', true),
      ('chat.example.com', false),
      ('ts.net.example.com', false),
      ('reefslan', false),
    ]) {
      // Also as written with the root's dot, by which Chromium compares it.
      check(because: '$host.', _matchesAny(rules, '$host.')).equals(refused);
      check(because: host, _matchesAny(rules, host)).equals(refused);
      check(
        because: '$host, asked for by the app',
        router.decide(Uri.parse('https://$host/')) is TailscaleRefusedRoute,
      ).equals(refused);
    }
    // Every sign Chromium keeps in a host but `,` and `;`, and how it writes
    // those it escapes, before the whole suffix and inside a left-out name.
    for (final sign in [
      ...'-._!"\$&\'()+=`{}~'.split(''),
      '%20',
      '%2A',
      '%7B',
    ]) {
      for (final host in ['tub$sign.reef.lan', 'b${sign}x.reef.lan']) {
        check(because: host, _matchesAny(rules, host)).isTrue();
        check(because: '$host.', _matchesAny(rules, '$host.')).isTrue();
      }
    }
    // It splits its rules at `,` and `;`: `*,.reef.lan` would name every host.
    // A `:` is a port, but in brackets.
    check(rules).contains('[fd12::ab]');
    check(
      rules.where((rule) => !rule.contains('/') && !rule.startsWith('[')),
    ).every((rule) => rule.not((it) => it.contains(RegExp('[,;:]'))));
  });

  // #1860, PR 2: only a refusal for a server set to Always is told as one.
  test('a refusal says whether its server was set to Always', () {
    final router = TailscaleRouter()
      ..setServerOverrides(const [
        (
          url: 'https://ai.internal.lan',
          routing: ServerTailscaleRouting.always,
        ),
      ])
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      );
    Object? refusalOf(Uri uri, {ServerTailscaleRouting? routing}) {
      try {
        router.findProxyForUri(uri, explicitOverride: routing);
      } on TailscaleRouteRefused catch (refusal) {
        return refusal;
      }
      return null;
    }

    check(refusalOf(Uri.parse('https://ai.internal.lan/api/models')))
        .isA<TailscaleRouteRefused>()
        .has((it) => it.always, 'always')
        .isTrue();
    check(
      refusalOf(
        Uri.parse('https://lab.tail1234.ts.net/api/models'),
        routing: ServerTailscaleRouting.auto,
      ),
    ).isA<TailscaleRouteRefused>().has((it) => it.always, 'always').isFalse();

    // What a screen says instead of waiting: why, for Always only, and only
    // once the refusal is final.
    final saved = Uri.parse('https://ai.internal.lan/api');
    final public = Uri.parse('https://chat.example.com/');
    check(router.alwaysRefusalFor(saved))
        .equals(TailscaleRefusalReason.needsLogin);
    check(
      router.alwaysRefusalFor(public, routing: ServerTailscaleRouting.always),
    ).equals(TailscaleRefusalReason.needsLogin);
    check(router.alwaysRefusalFor(saved, routing: ServerTailscaleRouting.never))
        .isNull();
    check(router.alwaysRefusalFor(Uri.parse('https://lab.tail1234.ts.net/')))
        .isNull();
    check(router.alwaysRefusalFor(public)).isNull();
    router.updateState(
      config: const TailscaleConfig(enabled: true),
      status: const TailscaleStatus(state: TailscaleConnectionState.starting),
    );
    check(router.alwaysRefusalFor(saved)).isNull();
  });

  // #1864: a name's key can read like an address (`100.64.0.1..` keys as
  // `100.64.0.1`); whether a host is an address is read from the host.
  test('a name ending in an address is no address', () {
    check(TailscaleRouter.isLoopbackHost('127.0.0.1..')).isFalse();
    check(TailscaleRouter.isLoopbackHost('127.1')).isTrue();
    check(TailscaleRouter.isTailscaleIpv4('100.64.0.1..')).isFalse();
    check(TailscaleRouter.isTailscaleIpv4('100.64.1')).isTrue();
    // An IPv4-mapped IPv6 address is its IPv4 address, as its key is.
    check(TailscaleRouter.isTailscaleIpv4('::ffff:100.64.1.5')).isTrue();
    check(TailscaleRouter.isLoopbackHost('::ffff:127.0.0.1')).isTrue();

    final router = TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      )
      ..setServerOverrides([
        (url: 'http://100.64.0.1..', routing: ServerTailscaleRouting.never),
      ]);
    check(router.webViewRefusedProxiedDomains()).contains('100.64.0.0/10');
    // A request to a tailnet address written IPv4-mapped needs the node.
    check(router.decide(Uri.parse('http://[::ffff:100.64.1.5]/api')))
        .isA<TailscaleRefusedRoute>();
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
        // Names, with two trailing dots, whose keys read as a tailnet
        // address if read again.
        'http://1681916161../',
        'http://100.64.1../',
        // A name ending in a whole address, with two trailing dots.
        'http://100.64.0.1../',
      ]) {
        check(
          because: url,
          router.decide(Uri.parse(url)),
        ).isA<TailscaleDirectRoute>();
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

    test('a server set to Always needs the node even on this device or at '
        'the control server; set otherwise, those stay direct', () {
      const headscale = 'https://headscale.internal.lan';
      const config = TailscaleConfig(enabled: true, controlUrl: headscale);
      for (final server in [
        'http://localhost:8080',
        'http://127.0.0.1:8080',
        headscale,
      ]) {
        final uri = Uri.parse('$server/api/models');
        final host = uri.host;
        final router = TailscaleRouter()
          ..setServerOverrides([
            (url: server, routing: ServerTailscaleRouting.always),
          ])
          ..updateState(
            config: config,
            status: const TailscaleStatus(
              state: TailscaleConnectionState.needsLogin,
            ),
          );
        check(because: server, router.decide(uri))
            .isA<TailscaleRefusedRoute>()
            .has((it) => it.always, 'always')
            .isTrue();
        check(
          because: server,
          router.webViewExcludedDomains(),
        ).not((it) => it.contains(host));

        router.updateState(config: config, status: connectedStatus);
        check(because: server, router.decide(uri)).isA<TailscaleProxyRoute>();

        // A draft set to Always, before it is saved.
        router.setServerOverrides(const []);
        check(
          because: server,
          router.decide(uri, explicitOverride: ServerTailscaleRouting.always),
        ).isA<TailscaleProxyRoute>();

        router.setServerOverrides([
          (url: server, routing: ServerTailscaleRouting.auto),
        ]);
        check(because: server, router.decide(uri)).isA<TailscaleDirectRoute>();
        check(because: server, router.webViewExcludedDomains()).contains(host);
      }
    });

    test('web views keep a server set to Always under the default control '
        'domains, and still exclude the control server itself', () {
      final router = TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(),
          status: const TailscaleStatus(),
        )
        ..setServerOverrides([
          (
            url: 'https://chat.tailscale.com',
            routing: ServerTailscaleRouting.always,
          ),
        ]);
      check(router.webViewExcludedDomains())
        ..not((it) => it.contains('*.tailscale.com'))
        ..not((it) => it.contains('chat.tailscale.com'))
        ..contains('controlplane.tailscale.com')
        ..contains('login.tailscale.com')
        ..contains('*.tailscale.io');
      check(router.webViewRefusedDomains()).contains('chat.tailscale.com');
    });

    test('web views exclude no domain that names a host set to Always, '
        'saved or a draft, beneath it', () {
      final router = TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(),
          status: const TailscaleStatus(),
        )
        ..setServerOverrides([
          (
            url: 'https://lab.example.test',
            routing: ServerTailscaleRouting.never,
          ),
          (
            url: 'https://api.docs.example.test',
            routing: ServerTailscaleRouting.always,
          ),
          (
            url: 'https://docs.example.test',
            routing: ServerTailscaleRouting.never,
          ),
        ]);
      check(router.webViewExcludedDomains())
        ..contains('lab.example.test')
        ..not((it) => it.contains('docs.example.test'));
      // A draft set to Always counts as a saved one.
      check(
          router.webViewExcludedDomains(
            alsoAlways: const ['wiki.lab.example.test', 'chat.tailscale.com'],
          ),
        )
        ..not((it) => it.contains('lab.example.test'))
        ..not((it) => it.contains('*.tailscale.com'))
        ..contains('controlplane.tailscale.com');
      router.updateState(
        config: const TailscaleConfig(
          controlUrl: 'https://gateway.example.test',
        ),
        status: const TailscaleStatus(),
      );
      check(
        router.webViewExcludedDomains(
          alsoAlways: const ['chat.gateway.example.test'],
        ),
      ).not((it) => it.contains('gateway.example.test'));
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
        // A name whose key reads like a listed device's address: the node
        // would look the name up, not dial that address.
        'http://100.64.1.20../photo.png',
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

    // #1860: an address saved both as an Always server and as a Direct only
    // connection is never reached over the ordinary network by a request
    // that names no routing of its own. A connection's own requests name
    // theirs, so the Direct only one still goes direct.
    test('Always wins between routes saved for one address, in either '
        'order', () {
      for (final (direct, always) in [
        ('http://[fd7a:115c:a1e0::20]', 'http://[fd7a:115c:a1e0:0::20]'),
        ('http://127.0.0.1:8080', 'http://127.0.0.1:8080'),
      ]) {
        final uri = Uri.parse('$direct/api');
        for (final saved in [
          [
            (url: direct, routing: ServerTailscaleRouting.never),
            (url: always, routing: ServerTailscaleRouting.always),
          ],
          [
            (url: always, routing: ServerTailscaleRouting.always),
            (url: direct, routing: ServerTailscaleRouting.never),
          ],
        ]) {
          final router = TailscaleRouter()
            ..setServerOverrides(saved)
            ..updateState(
              config: const TailscaleConfig(enabled: true),
              status: const TailscaleStatus(
                state: TailscaleConnectionState.needsLogin,
              ),
            );
          for (final named in [null, ServerTailscaleRouting.auto]) {
            check(
                  because: '$saved, naming $named',
                  router.decide(uri, explicitOverride: named),
                )
                .isA<TailscaleRefusedRoute>()
                .has((it) => it.always, 'always')
                .isTrue();
          }
          check(
            because: '$saved',
            router.decide(uri, explicitOverride: ServerTailscaleRouting.never),
          ).isA<TailscaleDirectRoute>();
        }
      }
    });

    // A web view rule names a host, not a port, so on a host shared by an
    // Always server and a Direct only one, Always wins there; requests keep
    // each server's own.
    test('on a host shared by Always and Direct only, requests keep each '
        'server\'s own route and web views refuse the host', () {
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

      check(router.decide(Uri.parse('https://box.tail1234.ts.net/api')))
          .isA<TailscaleDirectRoute>();
      check(router.decide(Uri.parse('http://box.tail1234.ts.net:11434/api')))
          .isA<TailscaleProxyRoute>();
      check(router.alwaysHosts).contains('box.tail1234.ts.net');
      check(router.directOnlyHosts)
          .not((it) => it.contains('box.tail1234.ts.net'));
      check(router.webViewExcludedDomains())
          .not((it) => it.contains('box.tail1234.ts.net'));

      // The node needs a login: the Always server and a port no saved
      // server owns are refused, the Direct only server still goes.
      router.updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      );
      check(router.decide(Uri.parse('http://box.tail1234.ts.net:11434/api')))
          .isA<TailscaleRefusedRoute>();
      check(router.decide(Uri.parse('http://box.tail1234.ts.net:8443/')))
          .isA<TailscaleRefusedRoute>();
      check(router.decide(Uri.parse('https://box.tail1234.ts.net/api')))
          .isA<TailscaleDirectRoute>();
      check(router.webViewRefusedDomains()).contains('box.tail1234.ts.net');

      // Capy's case: the built-in switch off, two ports of one address.
      router
        ..setServerOverrides(const [
          (
            url: 'http://100.64.1.5:8080',
            routing: ServerTailscaleRouting.always,
          ),
          (url: 'http://100.64.1.5:443', routing: ServerTailscaleRouting.never),
        ])
        ..updateState(
          config: const TailscaleConfig(),
          status: const TailscaleStatus(),
        );
      check(router.webViewRefusedDomains()).deepEquals(['100.64.1.5']);
      check(router.webViewExcludedDomains())
          .not((it) => it.contains('100.64.1.5'));
    });

    final spellings = <String, (String saved, String asked)>{
      'IPv6, compressed then expanded': (
        'http://[fd7a:115c:a1e0::20]:8080',
        'http://[fd7a:115c:a1e0:0:0:0:0:20]:8443/',
      ),
      'IPv6, expanded then compressed': (
        'http://[FD7A:115C:A1E0:0:0:0:0:20]:8080',
        'http://[fd7a:115c:a1e0::20]:8443/',
      ),
      'IPv4, then IPv4-mapped IPv6': (
        'http://100.64.1.5:8080',
        'http://[::ffff:100.64.1.5]:8443/',
      ),
      'IPv6 with a zone': (
        'http://[fe80::1]:8080',
        'http://[fe80::1%25en0]:8443/',
      ),
      'a name in capitals with a trailing dot': (
        'https://AI.Internal.LAN:8080',
        'https://ai.internal.lan.:8443/',
      ),
      'an international name, then its A-label': (
        'https://bücher.example:8080',
        'https://xn--bcher-kva.example:8443/',
      ),
    };
    for (final MapEntry(key: kind, value: (saved, asked))
        in spellings.entries) {
      test('$kind: another port is Always, a saved one keeps its own, and '
          'web views name the host once', () {
        final savedUri = Uri.parse(saved);
        final directOnly = savedUri.replace(port: 9000).toString();
        router
          ..setServerOverrides([
            (url: saved, routing: ServerTailscaleRouting.always),
            (url: directOnly, routing: ServerTailscaleRouting.never),
          ])
          ..updateState(
            config: const TailscaleConfig(),
            status: const TailscaleStatus(),
          );
        final askedUri = Uri.parse(asked);

        check(router.decide(askedUri, waited: true))
            .isA<TailscaleRefusedRoute>();
        check(router.decide(askedUri.replace(port: 9000), waited: true))
            .isA<TailscaleDirectRoute>();
        check(router.webViewRefusedDomains()).length.equals(1);
      });
    }

    test('returns direct when disabled, and refuses a tailnet address while '
        'the node needs a login', () {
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
      ).isA<TailscaleRefusedRoute>();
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

  // #1864: while a saved-server list that may hold a server set to Always
  // is unread, no host is known not to be one, tailnet names included.
  group('held back, a request that names no routing never goes direct', () {
    final hosts = <String, Uri>{
      'a listed Direct only host': Uri.parse('https://direct.harbor.test/'),
      'an unlisted host': Uri.parse('https://pictures.example.org/tide.png'),
      'an unlisted ts.net name': Uri.parse('https://photos.example.ts.net/'),
      'an unlisted tailnet address': Uri.parse('http://100.64.7.7/'),
      'this device': Uri.parse('http://127.0.0.1:8080/'),
      'the coordination server': Uri.parse(
        'https://controlplane.tailscale.com/',
      ),
    };
    final nodes = <String, (TailscaleConfig, TailscaleStatus)>{
      'ready': (const TailscaleConfig(enabled: true), connectedStatus),
      'needing a login': (
        const TailscaleConfig(enabled: true),
        const TailscaleStatus(state: TailscaleConnectionState.needsLogin),
      ),
      'off': (const TailscaleConfig(), const TailscaleStatus()),
    };

    for (final MapEntry(key: node, value: (config, status)) in nodes.entries) {
      for (final MapEntry(key: name, value: uri) in hosts.entries) {
        test('node $node, $name', () {
          final held = TailscaleRouter()
            ..updateState(config: config, status: status)
            ..setServerOverrides(const [
              (
                url: 'https://direct.harbor.test',
                routing: ServerTailscaleRouting.never,
              ),
            ], heldBack: true);
          check(
            because: 'decide',
            held.decide(uri, waited: true),
          ).not((it) => it.isA<TailscaleDirectRoute>());
          check(
            because: 'peerDecision',
            held.peerDecision(uri),
          ).not((it) => it.isA<TailscaleDirectRoute>());
          // Its own routing is still its own.
          if (name == 'a listed Direct only host') {
            check(
              held.decide(uri, explicitOverride: ServerTailscaleRouting.never),
            ).isA<TailscaleDirectRoute>();
          }
        });
      }
    }
  });
}

/// Whether [address] falls in any of [ranges] (CIDR blocks).
bool _inAny(List<String> ranges, String address) {
  final target = InternetAddress(address);
  BigInt valueOf(List<int> bytes) => bytes.fold(
    BigInt.zero,
    (value, byte) => (value << 8) | BigInt.from(byte),
  );
  for (final range in ranges) {
    final [base, prefix] = range.split('/');
    final block = InternetAddress(base);
    if (block.type != target.type) continue;
    final bits = block.rawAddress.length * 8;
    final shift = bits - int.parse(prefix);
    if (valueOf(block.rawAddress) >> shift ==
        valueOf(target.rawAddress) >> shift) {
      return true;
    }
  }
  return false;
}

/// Whether one of Chromium's host patterns in [rules] names [host]: a `*` in
/// one stands for any characters or none, a `?` for one or none
/// (base/strings/pattern.h), rules are lowercased but hosts are not, and one
/// that starts with a dot is read with a `*` before it
/// (scheme_host_port_matcher_rule.cc).
bool _matchesAny(List<String> rules, String host) => rules
    .where((rule) => !rule.contains('/'))
    .map((rule) => rule.startsWith('.') ? '*$rule' : rule)
    .map((rule) => rule.toLowerCase())
    .any(
      (rule) => RegExp(
        '^${RegExp.escape(rule).replaceAll(r'\*', '.*').replaceAll(r'\?', '.?')}\$',
      ).hasMatch(host),
    );
