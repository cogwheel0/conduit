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
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';

void main() {
  const url = 'http://100.64.0.7:3000';
  const refusal = 'HTTP/1.1 502 Bad Gateway\r\n'
      'Conduit-Tailscale-Not-Allowed: 1\r\nContent-Length: 4\r\n\r\nno.\n';
  const tunnelRefusal =
      'HTTP/1.1 502 Tailscale Not Allowed\r\nContent-Length: 0\r\n\r\n';
  const failed = 'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n';
  const fine = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok';
  late String answer;
  late TailscaleRouter router;
  late HttpClient client;

  setUp(() async {
    answer = refusal;
    final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(proxy.close);
    proxy.listen((socket) {
      final heard = StringBuffer();
      socket.listen((bytes) {
        heard.write(latin1.decode(bytes));
        if (!'$heard'.contains('\r\n\r\n')) return;
        heard.clear();
        socket.write(answer);
      }, onError: (_) {});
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
    test('is said by a request, a tunnel and a web socket ($routing)', () async {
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
      isNotAllowed(check(await errorOf(() => get('https://100.64.0.7/health'))));
    });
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

    answer = fine;
    check(await get('$url/health')).equals(200);
    await pumpEventQueue();
    check(router.alwaysRefusalFor(uri)).isNull();
    check(container.read(tailscaleReleasesProvider)).equals(1);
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
