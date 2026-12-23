/// A server set to Always use Tailscale that the tailnet has no route to is
/// refused with that reason, and never reached over the ordinary network
/// (#1864). The node's proxy is a stand-in on this machine that records what
/// reaches it, and with which credentials.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/ports/tailscale_runtime_port.dart';

void main() {
  const always = 'http://always.example';
  const other = 'http://other.example';
  late HttpServer proxy;
  late TailscaleRouter router;
  late HttpClient client;

  /// The hosts the node says it has no route to.
  late Set<String> without;
  late List<String> asked;

  /// What reached the proxy: "<user> <host>".
  late List<String> reached;

  /// What the router told the node to keep on the tailnet, last.
  late Map<String, bool>? told;

  TailscaleStatus status({List<String> subnetRoutes = const []}) =>
      TailscaleStatus(
        state: TailscaleConnectionState.connected,
        proxyPort: proxy.port,
        proxyUsername: 'any',
        proxyTailnetUsername: 'tailnet',
        proxyPassword: 'secret',
        subnetRoutes: subnetRoutes,
      );
  void connected({List<String> subnetRoutes = const []}) => router.updateState(
    config: const TailscaleConfig(enabled: true),
    status: status(subnetRoutes: subnetRoutes),
  );

  void attach({bool untold = false}) => router.attachNode(
    askNode: (host, port) async {
      asked.add('$host:$port');
      if (untold) return TailscaleRouteAnswer.unknown;
      return without.contains(host)
          ? TailscaleRouteAnswer.none
          : TailscaleRouteAnswer.tailnet;
    },
    tellTailnetOnly: (hosts) => told = hosts,
  );

  setUp(() async {
    without = {'always.example'};
    asked = [];
    reached = [];
    proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => proxy.close(force: true));
    proxy.listen((request) {
      final auth = request.headers.value('proxy-authorization') ?? '';
      final user = utf8
          .decode(base64.decode(auth.split(' ').last))
          .split(':')
          .first;
      reached.add('$user ${request.requestedUri.host}');
      if (request.uri.path == '/moved') {
        request.response
          ..statusCode = 302
          ..headers.set('location', '$other/file');
      }
      unawaited(request.response.close());
    });
    router = TailscaleRouter();
    // Else it goes on asking about a host left without a route.
    addTearDown(router.reset);
    attach();
    router.setServerOverrides([
      (url: always, routing: ServerTailscaleRouting.always),
    ]);
    connected();
    client = TailscaleHttpOverrides(router: router).createHttpClient(null);
    addTearDown(() => client.close(force: true));
  });

  Future<void> get(String url) async {
    final request = await client.getUrl(Uri.parse(url));
    await (await request.close()).drain<void>();
  }

  Future<TailscaleRouteRefused> refusalOf(Future<Object?> request) async {
    try {
      await request;
    } on TailscaleRouteRefused catch (refusal) {
      return refusal;
    }
    throw StateError('The request was not refused.');
  }

  test('is refused before anything is sent, with the reason', () async {
    final refusal = await refusalOf(get('$always/api'));
    check(refusal)
      ..has((it) => it.reason, 'reason').equals(TailscaleRefusalReason.noRoute)
      ..has((it) => it.always, 'always').isTrue()
      ..has((it) => it.pending, 'pending').isFalse();
    check(reached).isEmpty();
    check(asked).deepEquals(['always.example:80']);
    // What waits for the server without asking says so too.
    check(router.alwaysRefusalFor(Uri.parse('$always/api')))
        .equals(TailscaleRefusalReason.noRoute);
  });

  test('is refused for a socket too', () async {
    final refusal = await HttpOverrides.runWithHttpOverrides(
      () => refusalOf(WebSocket.connect('ws://always.example/ws')),
      TailscaleHttpOverrides(router: router),
    );
    check(refusal.reason).equals(TailscaleRefusalReason.noRoute);
    check(reached).isEmpty();
  });

  test('is asked for anew by each request, so one with a route goes', () async {
    await refusalOf(get('$always/api'));
    without = {};
    await get('$always/api');
    check(reached).deepEquals(['tailnet always.example']);
    check(router.alwaysRefusalFor(Uri.parse('$always/api'))).isNull();
  });

  test('goes to the proxy for the tailnet only when the node cannot tell',
      () async {
    router.attachNode(
      askNode: (_, _) async => TailscaleRouteAnswer.unknown,
      tellTailnetOnly: (_) {},
    );
    await get('$always/api');
    check(reached).deepEquals(['tailnet always.example']);
  });

  test('a server on this device set to Always is refused as well', () async {
    without = {'localhost'};
    final own = TailscaleHttpOverrides(router: router).createHttpClient(null);
    addTearDown(() => own.close(force: true));
    applyTailscaleProxyToHttpClient(
      own,
      router: router,
      explicitOverride: ServerTailscaleRouting.always,
    );
    final refusal = await refusalOf(
      own.getUrl(Uri.parse('http://localhost:${proxy.port}/')),
    );
    check(refusal.reason).equals(TailscaleRefusalReason.noRoute);
    check(reached).isEmpty();
  });

  test('its own redirect elsewhere stays on the tailnet; another client\'s '
      'request there goes its own way', () async {
    without = {};
    final own = TailscaleHttpOverrides(router: router).createHttpClient(null);
    addTearDown(() => own.close(force: true));
    applyTailscaleProxyToHttpClient(
      own,
      router: router,
      explicitOverride: ServerTailscaleRouting.always,
    );
    final request = await own.getUrl(Uri.parse('$always/moved'));
    await (await request.close()).drain<void>();
    check(reached)
        .deepEquals(['tailnet always.example', 'tailnet other.example']);
    check(router.decide(Uri.parse('$other/file'))).isA<TailscaleDirectRoute>();
  });

  test('a tailnet address set to Automatic is neither asked for nor kept on '
      'the tailnet', () async {
    await get('http://lab.tail1234.ts.net/');
    check(asked).isEmpty();
    check(reached).deepEquals(['any lab.tail1234.ts.net']);
  });

  test('tells the node the hosts web views may reach over the tailnet only',
      () {
    check(told).isNotNull().deepEquals({'always.example': true});
    final letGo = router.holdDraft(
      'https://draft.example',
      ServerTailscaleRouting.always,
    );
    // A draft ends nothing that runs.
    check(told)
        .isNotNull()
        .deepEquals({'always.example': true, 'draft.example': false});
    letGo();
    check(told).isNotNull().deepEquals({'always.example': true});
    // Every host, while a list that may hold a server set to Always is unread.
    router.setServerOverrides(const [], heldBack: true);
    check(told).isNull();
    check(router.decide(Uri.parse('http://lab.tail1234.ts.net/')))
        .isA<TailscaleProxyRoute>()
        .has((it) => it.username, 'username')
        .equals('tailnet');
    // A list still loading that holds none is no reason to: an Automatic
    // server's request may leave over the ordinary network meanwhile.
    router.setServerOverrides([
      (url: always, routing: ServerTailscaleRouting.always),
    ], complete: false);
    check(told).isNotNull().deepEquals({'always.example': true});
    router.setServerOverrides(const []);
    check(told).isNotNull().isEmpty();
  });

  test('a redirect to a host that had no route goes by what the node says '
      'now', () async {
    without = {'other.example'};
    final own = TailscaleHttpOverrides(router: router).createHttpClient(null);
    addTearDown(() => own.close(force: true));
    applyTailscaleProxyToHttpClient(
      own,
      router: router,
      explicitOverride: ServerTailscaleRouting.always,
    );
    await refusalOf(own.getUrl(Uri.parse('$other/file')));
    without = {};
    final request = await own.getUrl(Uri.parse('$always/moved'));
    await (await request.close()).drain<void>();
    check(reached)
        .deepEquals(['tailnet always.example', 'tailnet other.example']);
  });

  test('says so too once the wait for the saved servers has run out', () {
    fakeAsync((time) {
      router.setServerOverrides([
        (url: always, routing: ServerTailscaleRouting.always),
      ], complete: false);
      TailscaleRouteRefused? refusal;
      refusalOf(get('$always/api')).then((it) => refusal = it).ignore();
      time.elapse(kTailscaleNodeWait);
      check(refusal)
          .isNotNull()
          .has((it) => it.reason, 'reason')
          .equals(TailscaleRefusalReason.noRoute);
      router.reset();
    });
  });

  test('a client closed while the node is asked lets go of its request', () async {
    final answer = Completer<TailscaleRouteAnswer>();
    final isAsked = Completer<void>();
    router.attachNode(
      askNode: (_, _) {
        isAsked.complete();
        return answer.future;
      },
      tellTailnetOnly: (_) {},
    );
    Object? failure;
    final request = client.getUrl(Uri.parse('$always/api')).then<void>(
      (_) {},
      onError: (Object error) => failure = error,
    );
    await isAsked.future;
    client.close(force: true);
    await pumpEventQueue();
    check(failure).isA<StateError>();
    answer.complete(TailscaleRouteAnswer.tailnet);
    await request;
    check(reached).isEmpty();
  });

  test('the node is asked again about a host without a route while nothing '
      'else asks, and what waits is let go', () {
    fakeAsync((time) {
      var changes = 0;
      router.changes.listen((_) => changes++);
      router.askForRoute(Uri.parse('$always/api'));
      time.flushMicrotasks();
      check(router.hostsWithoutRoute).deepEquals({'always.example'});
      changes = 0;
      // A check that cannot be answered does not stop the asking.
      attach(untold: true);
      time.elapse(const Duration(seconds: 20));
      check(router.hostsWithoutRoute).deepEquals({'always.example'});
      attach();
      asked.removeRange(1, asked.length);
      time.elapse(const Duration(seconds: 10));
      check(asked).length.equals(2);
      check(changes).equals(0);
      without = {};
      time.elapse(const Duration(seconds: 10));
      check(router.hostsWithoutRoute).isEmpty();
      check(changes).equals(1);
      // Nothing left to ask about.
      time.elapse(const Duration(minutes: 5));
      check(asked).length.equals(3);
      check(time.pendingTimers).isEmpty();

      // Nor about a host that is no longer set to Always, or was only tried.
      without = {'always.example', 'tried.example'};
      router
        ..askForRoute(Uri.parse('$always/api'))
        ..askForRoute(Uri.parse('http://tried.example/'));
      time.flushMicrotasks();
      time.elapse(const Duration(seconds: 10));
      check(asked).length.equals(6);
      check(asked.last).equals('always.example:80');
      router.setServerOverrides(const []);
      time.elapse(const Duration(minutes: 5));
      check(asked).length.equals(6);
      check(time.pendingTimers).isEmpty();
    });
  });

  test('an older answer changes nothing once a newer question is answered',
      () async {
    final answers = <Completer<TailscaleRouteAnswer>>[];
    router.attachNode(
      askNode: (_, _) {
        answers.add(Completer());
        return answers.last.future;
      },
      tellTailnetOnly: (_) {},
    );
    final uri = Uri.parse('$always/api');
    final first = router.askForRoute(uri);
    final second = router.askForRoute(uri);
    answers[1].complete(TailscaleRouteAnswer.tailnet);
    await second;
    answers[0].complete(TailscaleRouteAnswer.none);
    check(await first).equals(TailscaleRouteAnswer.none);
    check(router.hostsWithoutRoute).isEmpty();
    // One that could not be told is no answer: the refusal before it stands,
    // and is asked about again.
    final refused = router.askForRoute(uri);
    final untold = router.askForRoute(uri);
    answers[2].complete(TailscaleRouteAnswer.none);
    await refused;
    answers[3].complete(TailscaleRouteAnswer.unknown);
    await untold;
    check(router.hostsWithoutRoute).deepEquals({'always.example'});
    // Nor once the router has let go of everything.
    final late = router.askForRoute(uri);
    router.reset();
    answers[4].complete(TailscaleRouteAnswer.none);
    await late;
    check(router.hostsWithoutRoute).isEmpty();
  });

  test('nothing is asked while Tailscale is off; what was known stays, and is '
      'asked about once it is back', () {
    fakeAsync((time) {
      router.askForRoute(Uri.parse('$always/api'));
      time.flushMicrotasks();
      check(asked).length.equals(1);
      router.updateState(
        config: const TailscaleConfig(),
        status: const TailscaleStatus(),
      );
      time.elapse(const Duration(minutes: 5));
      check(asked).length.equals(1);
      check(time.pendingTimers).isEmpty();
      check(router.hostsWithoutRoute).deepEquals({'always.example'});

      connected();
      time.flushMicrotasks();
      check(asked).length.equals(2);
      time.elapse(const Duration(seconds: 10));
      check(asked).length.equals(3);
    });
  });

  test('a route that appears lets go what waits for it', () async {
    final container = ProviderContainer(
      overrides: [tailscaleRouterProvider.overrideWithValue(router)],
    );
    addTearDown(container.dispose);
    container.listen(tailscaleReleasesProvider, (_, _) {});
    // Its controller attached the container's own node, which has none.
    attach();
    await refusalOf(get('$always/api'));
    check(container.read(tailscaleReleasesProvider)).equals(0);

    // A change that gives it none.
    connected(subnetRoutes: ['10.1.0.0/24']);
    await pumpEventQueue();
    check(container.read(tailscaleReleasesProvider)).equals(0);

    without = {};
    connected(subnetRoutes: ['10.1.0.0/24', '10.77.0.0/24']);
    await pumpEventQueue();
    check(container.read(tailscaleReleasesProvider)).equals(1);
    check(router.alwaysRefusalFor(Uri.parse('$always/api'))).isNull();
  });

  test('a server no longer set to Always lets go what waits for it', () async {
    final container = ProviderContainer(
      overrides: [tailscaleRouterProvider.overrideWithValue(router)],
    );
    addTearDown(container.dispose);
    container.listen(tailscaleReleasesProvider, (_, _) {});
    attach();
    await refusalOf(get('$always/api'));
    check(container.read(tailscaleReleasesProvider)).equals(0);
    router.setServerOverrides([
      (url: always, routing: ServerTailscaleRouting.never),
    ]);
    await pumpEventQueue();
    check(container.read(tailscaleReleasesProvider)).equals(1);
  });

  test('a check of an address about to be saved takes no news from what '
      'waits', () async {
    final container = ProviderContainer(
      overrides: [tailscaleRouterProvider.overrideWithValue(router)],
    );
    addTearDown(container.dispose);
    container.listen(tailscaleReleasesProvider, (_, _) {});
    attach();
    await refusalOf(get('$always/api'));
    without = {};
    router.withSaved(const []);
    await pumpEventQueue();
    // Nobody would have heard of it.
    check(router.hostsWithoutRoute).deepEquals({'always.example'});
    connected(subnetRoutes: ['10.77.0.0/24']);
    await pumpEventQueue();
    check(container.read(tailscaleReleasesProvider)).equals(1);
  });

  test('the check of an address about to be saved says so too', () async {
    router.setServerOverrides(const []);
    final own = TailscaleHttpOverrides(router: router).createHttpClient(null);
    addTearDown(() => own.close(force: true));
    applyTailscaleProxyToHttpClient(
      own,
      routerFor: () => router.withSaved([
        (url: always, routing: ServerTailscaleRouting.always),
      ]),
      explicitOverride: ServerTailscaleRouting.always,
    );
    final refusal = await refusalOf(own.getUrl(Uri.parse('$always/health')));
    check(refusal.reason).equals(TailscaleRefusalReason.noRoute);
    check(reached).isEmpty();
  });
}
