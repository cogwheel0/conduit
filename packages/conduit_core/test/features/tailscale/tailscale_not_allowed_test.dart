/// A server whose device turned this one away on the tailnet (#3576): a request
/// to it fails with that reason, however its server is routed, and what waits
/// for it goes again once one got through. The node's proxy is a stand-in on
/// this machine that answers as native/tailscale/not_allowed.go does.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/auth/address_check_client.dart'
    show refuseSignInPageOfAlways;
import 'package:conduit_core/features/tailscale/services/tailscale_host_key.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';

void main() {
  const url = 'http://100.64.0.7:3000';
  const refusal =
      'HTTP/1.1 502 Bad Gateway\r\n'
      'Conduit-Tailscale-Not-Reached: not-allowed\r\nContent-Length: 4\r\n\r\nno.\n';
  const tunnelRefusal =
      'HTTP/1.1 502 Tailscale Not Allowed\r\nContent-Length: 0\r\n\r\n';
  const failed =
      'HTTP/1.1 502 Bad Gateway\r\n'
      'Conduit-Tailscale-Not-Reached: failed\r\nContent-Length: 0\r\n\r\n';
  const serverFailed = 'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n';
  late String answer;
  // What one host answers, or the tunnel to it, instead of [answer].
  final answers = <String, String>{};
  // How often a client connected to the node, and what it asks for first.
  var connections = 0;
  final asks = <String>[];
  // Where a tunnel leads; none is refused as [answer] says.
  int? tunnelTo;
  late TailscaleRouter router;
  late HttpClient client;

  setUp(() async {
    answer = refusal;
    answers.clear();
    connections = 0;
    asks.clear();
    tunnelTo = null;
    final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(proxy.close);
    proxy.listen((socket) {
      connections++;
      final heard = StringBuffer();
      Socket? server;
      socket.listen(
        (bytes) async {
          if (server case final server?) return server.add(bytes);
          heard.write(latin1.decode(bytes));
          if (!'$heard'.contains('\r\n\r\n')) return;
          final asked = '$heard'.split(' ')[1].replaceFirst('http://', '');
          if (asks.isNotEmpty) {
            heard.clear();
            return socket.write(asks.removeAt(0));
          }
          final tunnel = '$heard'.startsWith('CONNECT ') ? tunnelTo : null;
          heard.clear();
          if (tunnel == null) {
            return socket.write(
              answers[asked.split(RegExp('[:/]')).first] ?? answer,
            );
          }
          server = await Socket.connect(InternetAddress.loopbackIPv4, tunnel);
          server!.listen(socket.add, onDone: socket.destroy, onError: (_) {});
          socket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
        },
        onDone: () => server?.destroy(),
        onError: (_) {},
      );
    });
    router = TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: TailscaleStatus(
          state: TailscaleConnectionState.connected,
          proxyPort: proxy.port,
          proxyUsername: 'any',
          proxyTailnetUsername: 'tailnet',
          proxyPassword: 'secret',
        ),
      );
    addTearDown(router.reset);
    client = TailscaleHttpOverrides(router: router).createHttpClient(null);
    addTearDown(() => client.close(force: true));
  });

  Future<int> get(String url) async {
    final response = await (await client.getUrl(Uri.parse(url))).close();
    await response.drain<void>();
    return response.statusCode;
  }

  Future<Object> errorOf(Future<Object?> Function() request) async {
    try {
      await request();
    } catch (error) {
      return error;
    }
    throw StateError('It went through.');
  }

  void isNotAllowed(Subject<Object> it) => it.isA<TailscaleRouteRefused>()
    ..has((it) => it.reason, 'reason').equals(TailscaleRefusalReason.notAllowed)
    ..has((it) => it.saysWhy, 'saysWhy').isTrue();

  for (final routing in ServerTailscaleRouting.values.take(2)) {
    test(
      'is said by a request, a tunnel and a web socket ($routing)',
      () async {
        router.setServerOverrides([(url: url, routing: routing)]);
        isNotAllowed(check(await errorOf(() => get('$url/health'))));
        isNotAllowed(
          check(
            // Else one client serves every web socket of the isolate.
            await errorOf(
              () => WebSocket.connect(
                'ws://100.64.0.7:3000/ws',
                customClient: client,
              ),
            ),
          ),
        );
        answer = tunnelRefusal;
        isNotAllowed(
          check(await errorOf(() => get('https://100.64.0.7/health'))),
        );
      },
    );
  }

  test('is not made of another failure', () async {
    answer = failed;
    check(await get('$url/health')).equals(502);
    check(await errorOf(() => get('https://100.64.0.7/health')))
        .isA<HttpException>();
    check(router.originsNotAllowed).isEmpty();
  });

  test('is kept for the address until something gets through', () async {
    final container = ProviderContainer(
      overrides: [tailscaleRouterProvider.overrideWithValue(router)],
    );
    addTearDown(container.dispose);
    container.listen(tailscaleReleasesProvider, (_, _) {});
    final uri = Uri.parse('$url/api');
    final elsewhere = Uri.parse('http://100.64.0.7:8080/api');

    check(await errorOf(() => get('$url/health'))).isA<TailscaleRouteRefused>();
    check(router.alwaysRefusalFor(uri))
        .equals(TailscaleRefusalReason.notAllowed);
    check(router.alwaysRefusalFor(elsewhere)).isNull();
    check(container.read(tailscaleReleasesProvider)).equals(0);

    // It did not get there, whatever else is wrong now.
    answer = failed;
    check(await get('$url/health')).equals(502);
    await pumpEventQueue();
    check(router.alwaysRefusalFor(uri))
        .equals(TailscaleRefusalReason.notAllowed);
    check(container.read(tailscaleReleasesProvider)).equals(0);

    // The server's own word, if not a good one.
    answer = serverFailed;
    check(await get('$url/health')).equals(502);
    await pumpEventQueue();
    check(router.alwaysRefusalFor(uri)).isNull();
    check(container.read(tailscaleReleasesProvider)).equals(1);
  });

  test(
    'is not for a server to claim, asked over https or sent on there',
    () async {
      final made = await Directory.systemTemp.createTemp('not-allowed-');
      addTearDown(() => made.delete(recursive: true));
      final identity = await Process.run('openssl', [
        ...'req -x509 -newkey rsa:2048 -nodes -keyout key -out crt'.split(' '),
        ...'-subj /CN=synthetic -days 1'.split(' '),
      ], workingDirectory: made.path);
      check(
        because: 'openssl makes the certificate',
        identity.exitCode,
      ).equals(0);
      final server = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        SecurityContext()
          ..useCertificateChain('${made.path}/crt')
          ..usePrivateKey('${made.path}/key'),
      );
      addTearDown(() => server.close(force: true));
      server.listen((request) {
        request.response
          ..headers.set('Conduit-Tailscale-Not-Reached', 'not-allowed')
          ..write('mine')
          ..close();
      });
      tunnelTo = server.port;
      client.badCertificateCallback = (_, _, _) => true;

      check(await get('https://100.64.0.7/health')).equals(200);
      answer =
          'HTTP/1.1 302 Found\r\nLocation: https://100.64.0.7/health\r\n'
          'Content-Length: 0\r\n\r\n';
      check(await get('$url/health')).equals(200);
      check(router.originsNotAllowed).isEmpty();
    },
  );

  // Each address of the request, and whether the node takes it there; the last
  // one turns it away, or claims to.
  group('over a request that is sent on', () {
    const a = 'http://100.64.0.1/', b = 'http://100.64.0.2/';
    const c = 'http://100.64.0.3/', secure = 'https://100.64.0.3/';

    for (final (name, hops, refusedAt) in [
      ('by the node, to the node', [a, c], c),
      ('by the node, to a tunnel', [a, secure], secure),
      ('by the node, twice', [a, b, c], c),
      ('by the node, to this computer', [a, 'here'], null),
      ('by this computer, to the node', ['here', c], c),
      ('by this computer, to a tunnel', ['here', secure], secure),
    ]) {
      test('is its last address\'s ($name)', () async {
        // Turned away before, as is remembered.
        for (final hop in hops.where((hop) => hop.startsWith('http:'))) {
          await errorOf(() => get(hop));
        }
        final here = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => here.close(force: true));
        final urls = [
          for (final hop in hops)
            hop == 'here' ? 'http://127.0.0.1:${here.port}/' : hop,
        ];
        here.listen((request) {
          final response = request.response..contentLength = 0;
          if (hops.first == 'here') {
            response
              ..statusCode = 302
              ..headers.set('Location', urls[1]);
          } else {
            response.headers.set(
              'Conduit-Tailscale-Not-Reached',
              'not-allowed',
            );
          }
          response.close();
        });
        for (final (at, url) in urls.indexed) {
          answers[Uri.parse(url).host] = at + 1 < urls.length
              ? 'HTTP/1.1 302 Found\r\nLocation: ${urls[at + 1]}\r\n'
                    'Content-Length: 0\r\n\r\n'
              : url.startsWith('https')
              ? tunnelRefusal
              : refusal;
        }

        if (refusedAt == null) {
          check(await get(urls.first)).equals(200);
        } else {
          final error = await errorOf(() => get(urls.first));
          isNotAllowed(check(error));
          check('${(error as TailscaleRouteRefused).uri}').equals(refusedAt);
        }
        check(router.originsNotAllowed).deepEquals({
          if (refusedAt != null) tailscaleOriginKey(Uri.parse(refusedAt)),
        });
      });
    }
  });

  test('is the redirected request\'s own over a connection that another one '
      'opened', () async {
    String found(String url) =>
        'HTTP/1.1 302 Found\r\nLocation: $url\r\nContent-Length: 0\r\n\r\n';
    answers['100.64.0.1'] = serverFailed;
    answers['100.64.0.2'] = found('http://100.64.0.3/');
    check(await get('http://100.64.0.1/')).equals(502);
    final error = await errorOf(() => get('http://100.64.0.2/'));
    check(because: 'the premise: one connection', connections).equals(1);
    isNotAllowed(check(error));
    check('${(error as TailscaleRouteRefused).uri}')
        .equals('http://100.64.0.3/');
    check(router.originsNotAllowed).deepEquals({'http://100.64.0.3:80'});
  });

  test(
    'is not taken back as a tunnel is asked for with a new password',
    () async {
      answer = tunnelRefusal;
      const secure = 'https://100.64.0.7/health';
      isNotAllowed(check(await errorOf(() => get(secure))));
      asks.add(
        'HTTP/1.1 407 Proxy Authentication Required\r\n'
        'Proxy-Authenticate: Basic realm="node"\r\nContent-Length: 0\r\n\r\n',
      );
      isNotAllowed(check(await errorOf(() => get(secure))));
      check(asks).isEmpty();
      check(router.originsNotAllowed).deepEquals({'https://100.64.0.7:443'});
    },
  );

  test('is over once the server answered, though that led nowhere', () async {
    for (final (what, location) in [
      ('nowhere', ''),
      ('to itself', 'Location: $url/health\r\n'),
    ]) {
      answer = refusal;
      await errorOf(() => get('$url/health'));
      answer = 'HTTP/1.1 302 Found\r\n${location}Content-Length: 0\r\n\r\n';
      check(
        because: what,
        await errorOf(() => get('$url/health')),
      ).isA<RedirectException>();
      check(because: what, router.originsNotAllowed).isEmpty();
    }
  });

  test('keeps no sign-in page shut: the page asks anew', () async {
    final container = ProviderContainer(
      overrides: [tailscaleRouterProvider.overrideWithValue(router)],
    );
    addTearDown(container.dispose);
    router.setServerOverrides([
      (url: url, routing: ServerTailscaleRouting.always),
    ]);
    await errorOf(() => get('$url/health'));
    check(router.alwaysRefusalFor(Uri.parse(url)))
        .equals(TailscaleRefusalReason.notAllowed);
    check(() => refuseSignInPageOfAlways(container, url)).returnsNormally();
  });

  test('is forgotten with the node that said it', () async {
    await errorOf(() => get('$url/health'));
    router.updateState(
      config: const TailscaleConfig(enabled: true),
      status: const TailscaleStatus(state: TailscaleConnectionState.starting),
    );
    check(router.originsNotAllowed).isEmpty();
  });
}
