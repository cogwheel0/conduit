import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/ports/tailscale_runtime_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';

const _tailnetAddress = 'http://100.64.0.7:9119/api/sessions';
const _always = 'https://notes.example';

/// A device of the tailnet, by a name only the tailnet's list of devices
/// tells from another.
const _peer = 'http://ferry:9119/';

/// The node: each start gives its proxy another port, connected once [up].
final class _Node implements TailscaleRuntimePort {
  final _events = StreamController<TailscaleRuntimeEvent>.broadcast(sync: true);
  int starts = 0;
  int rebinds = 0;
  int nextPort = 41000;

  /// While set, a start fails.
  bool fails = false;

  /// While set, a stop never ends.
  bool hangs = false;

  /// While set, a node that was started says so long after that it failed.
  Duration? errorAfter;

  /// While false, a node that was started stays starting.
  bool up = true;

  Future<int> Function()? bind;

  /// What the node says when asked.
  TailscaleStatus? refreshed;

  @override
  bool get isAvailable => true;

  @override
  Stream<TailscaleRuntimeEvent> get events => _events.stream;

  @override
  Future<void> start(TailscaleStartParams params) async {
    starts++;
    if (fails) throw StateError('no node');
    // As the library's: nothing of the tailnet is known yet.
    _events.add(
      const TailscaleStatusRuntimeEvent(
        TailscaleStatus(state: TailscaleConnectionState.starting),
      ),
    );
    final port = await (bind?.call() ?? Future.value(nextPort++));
    if (up) connected(port);
    if (errorAfter case final wait?) {
      Timer(
        wait,
        () => _events.add(
          const TailscaleStatusRuntimeEvent(
            TailscaleStatus(
              state: TailscaleConnectionState.error,
              errorMessage: 'no route',
            ),
          ),
        ),
      );
    }
  }

  void connected(int port) => _events.add(
    TailscaleStatusRuntimeEvent(
      TailscaleStatus(
        state: TailscaleConnectionState.connected,
        proxyPort: port,
        proxyUsername: 'conduit',
        proxyTailnetUsername: 'conduit-tailnet',
        proxyPassword: 'invented',
        peers: const [
          TailscalePeer(
            id: 'ferry',
            hostName: 'ferry',
            dnsName: 'ferry.tail.example',
            tailscaleIps: ['100.64.0.7'],
          ),
        ],
      ),
    ),
  );

  @override
  Future<void> stop() => hangs ? Completer<void>().future : Future.value();

  @override
  Future<TailscaleStatus?> refreshStatus() async => refreshed;

  @override
  Future<TailscaleRouteAnswer> routeTo(String host, int port) async =>
      TailscaleRouteAnswer.tailnet;

  @override
  void setTailnetOnlyHosts(Map<String, bool>? hosts) {}

  @override
  void rebind() => rebinds++;

  @override
  Future<void> logout() async {}

  @override
  void dispose() {}
}

final class _App implements AppLifecyclePort {
  final _changes = StreamController<AppLifecyclePhase>.broadcast(sync: true);

  @override
  AppLifecyclePhase? get current => null;

  @override
  Stream<AppLifecyclePhase> get changes => _changes.stream;

  void comesToFront() => _changes.add(AppLifecyclePhase.resumed);

  /// As iOS and Android tell it: one phase after the other.
  void leaves() => [
    AppLifecyclePhase.inactive,
    AppLifecyclePhase.hidden,
    AppLifecyclePhase.paused,
  ].forEach(_changes.add);

  void comesBack() => [
    AppLifecyclePhase.hidden,
    AppLifecyclePhase.inactive,
    AppLifecyclePhase.resumed,
  ].forEach(_changes.add);
}

void main() {
  late _Node node;
  late _App app;
  late TailscaleRouter router;
  late ProviderContainer container;

  /// The ports the system took away.
  late Set<int> gone;
  late bool alwaysGone;

  /// The app with Tailscale on and connected.
  Future<void> connect({bool realPorts = false}) async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    app = _App();
    router = TailscaleRouter()
      ..setServerOverrides(const [
        (url: _always, routing: ServerTailscaleRouting.always),
      ]);
    container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        tailscaleRuntimePortProvider.overrideWithValue(node),
        tailscaleRouterProvider.overrideWithValue(router),
        appLifecycleProvider.overrideWithValue(app),
        if (!realPorts)
          tailscaleProxyAnswersProvider.overrideWithValue(
            (port) async => !alwaysGone && !gone.contains(port),
          ),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(tailscaleControllerProvider.notifier);
    await controller.bootstrap();
    await controller.connect();
    check(router.status.hasProxyReady).isTrue();
    check(node.starts).equals(1);
  }

  setUp(() {
    node = _Node();
    gone = {};
    alwaysGone = false;
  });

  Future<void> later(Duration wait) => Future<void>.delayed(wait);

  fakeTimeTest('back in front with the port gone, the node starts anew, once; '
      'with it there, it does not', () async {
    await connect();
    app.comesToFront();
    await later(Duration.zero);
    check(node.starts).equals(1);

    gone.add(router.status.proxyPort);
    app
      ..comesToFront()
      ..comesToFront();
    await later(const Duration(minutes: 5));
    check(node.starts).equals(2);
    check(router.status.hasProxyReady).isTrue();
    check(gone).not((it) => it.contains(router.status.proxyPort));
  });

  fakeTimeTest('back after 30 seconds or more, the node makes its connections '
      'anew, once, and is not started again', () async {
    await connect();
    app.comesToFront();
    for (final (away, rebinds) in [
      (const Duration(seconds: 29), 0),
      (const Duration(seconds: 30), 1),
      (Duration.zero, 1),
      (const Duration(minutes: 40), 2),
    ]) {
      app.leaves();
      await later(away);
      app
        ..comesBack()
        ..comesToFront();
      await later(const Duration(seconds: 1));
      check(because: 'away for $away', node.rebinds).equals(rebinds);
    }
    // Out of sight for long, but never away.
    await later(const Duration(minutes: 5));
    app.comesToFront();
    check(node.rebinds).equals(2);
    check(node.starts).equals(1);
  });

  fakeTimeTest('back after a while with no node connected, or turned off, '
      'nothing is made anew', () async {
    await connect();
    Future<void> away() async {
      app.leaves();
      await later(const Duration(minutes: 5));
      app.comesBack();
      await later(const Duration(seconds: 1));
    }

    for (final state in [
      TailscaleConnectionState.starting,
      TailscaleConnectionState.needsLogin,
      TailscaleConnectionState.error,
    ]) {
      node._events.add(
        TailscaleStatusRuntimeEvent(TailscaleStatus(state: state)),
      );
      await away();
    }
    node.connected(41007);
    await container.read(tailscaleControllerProvider.notifier).disconnect();
    await away();
    check(node.rebinds).equals(0);
  });

  fakeTimeTest('until the new node is connected, nothing that needs the '
      'tailnet goes over the ordinary network', () async {
    await connect();
    final needs = [_tailnetAddress, _always, _peer].map(Uri.parse).toList();
    for (final uri in needs) {
      check(router.decide(uri)).isA<TailscaleProxyRoute>();
    }
    final seen = <TailscaleRouteDecision>[];
    final changes = router.changes.listen(
      (_) => seen.addAll(needs.map(router.decide)),
    );
    node.up = false;
    gone.add(router.status.proxyPort);
    app.comesToFront();
    await later(const Duration(seconds: 30));
    check(node.starts).equals(2);
    check(seen).isNotEmpty();
    // Held back, each to wait for the node.
    check(seen.where((it) => !(it is TailscaleRefusedRoute && it.pending)))
        .isEmpty();
    seen.clear();
    node.connected(42000);
    await later(Duration.zero);
    check(seen).isNotEmpty();
    check(seen).every((it) => it.isA<TailscaleProxyRoute>());
    unawaited(changes.cancel());
  });

  fakeTimeTest('a status asked for while the node starts anew does not make '
      'the tailnet forgotten', () async {
    await connect();
    node
      ..up = false
      ..refreshed = const TailscaleStatus(
        state: TailscaleConnectionState.connecting,
      );
    gone.add(router.status.proxyPort);
    app.comesToFront();
    await later(const Duration(seconds: 3));
    await container.read(tailscaleControllerProvider.notifier).refreshStatus();
    check(router.status.state).equals(TailscaleConnectionState.connecting);
    for (final uri in [_tailnetAddress, _always, _peer]) {
      check(router.decide(Uri.parse(uri))).isA<TailscaleRefusedRoute>();
    }
    await container.read(tailscaleControllerProvider.notifier).disconnect();
    check(router.status.peers).isEmpty();
    check(router.decide(Uri.parse(_peer))).isA<TailscaleDirectRoute>();
  });

  fakeTimeTest('a node that tells its error only after it was started is '
      'started again, four times in all', () async {
    await connect();
    node
      ..up = false
      ..errorAfter = const Duration(seconds: 2);
    gone.add(router.status.proxyPort);
    app.comesToFront();
    await later(const Duration(seconds: 9));
    check(node.starts - 1).equals(1);
    await later(const Duration(seconds: 3));
    check(node.starts - 1).equals(2);
    await later(const Duration(minutes: 50));
    check(node.starts - 1).equals(4);
  });

  fakeTimeTest('back in front, the next start does not wait for the pause set '
      'before', () async {
    await connect();
    node.fails = true;
    gone.add(router.status.proxyPort);
    app.comesToFront();
    // Started at once, after 10 s and after 40 s; next after two minutes.
    await later(const Duration(seconds: 45));
    check(node.starts - 1).equals(3);
    // Ten seconds after the last start again, not two minutes.
    app.comesToFront();
    await later(const Duration(seconds: 6));
    check(node.starts - 1).equals(4);
  });

  for (final comesUp in [false, true]) {
    fakeTimeTest(
      'a node that ${comesUp ? 'comes up and is gone at once' : 'does '
                'not come up'} is started four times in all, ever later, then '
      'again once the app comes to the front',
      () async {
        await connect();
        gone.add(router.status.proxyPort);
        node.fails = !comesUp;
        alwaysGone = true;
        final asking = Timer.periodic(const Duration(seconds: 1), (_) {
          router.nodeWatch!.refused(router.status.proxyPort);
        });
        app.comesToFront();
        await later(const Duration(seconds: 9));
        check(node.starts - 1).equals(1);
        await later(const Duration(seconds: 3));
        check(node.starts - 1).equals(2);
        await later(const Duration(minutes: 50));
        check(node.starts - 1).equals(4);

        app.comesToFront();
        await later(Duration.zero);
        check(node.starts - 1).equals(5);
        asking.cancel();
      },
    );
  }

  fakeTimeTest(
    'a node that never ends its stop does not hold up the new one',
    () async {
      await connect();
      node.hangs = true;
      gone.add(router.status.proxyPort);
      app.comesToFront();
      await later(const Duration(seconds: 3));
      check(node.starts).equals(2);
      check(router.status.hasProxyReady).isTrue();
    },
  );

  fakeTimeTest('turned off, or not signed in, nothing is started', () async {
    await connect();
    alwaysGone = true;
    node._events.add(
      const TailscaleStatusRuntimeEvent(
        TailscaleStatus(state: TailscaleConnectionState.needsLogin),
      ),
    );
    app.comesToFront();
    await later(const Duration(minutes: 5));
    await container.read(tailscaleControllerProvider.notifier).disconnect();
    app.comesToFront();
    await later(const Duration(minutes: 5));
    check(node.starts).equals(1);
  });

  group('over real sockets,', () {
    late List<HttpServer> proxies;
    late List<(int proxy, String path)> asked;

    setUp(() {
      proxies = [];
      asked = [];
      node.bind = () async {
        final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => proxy.close(force: true));
        proxies.add(proxy);
        final which = proxies.length;
        proxy.listen((request) async {
          asked.add((which, request.uri.path));
          if (WebSocketTransformer.isUpgradeRequest(request)) {
            await WebSocketTransformer.upgrade(request);
            return;
          }
          if (request.uri.path.endsWith('refused')) {
            request.response.statusCode = HttpStatus.badGateway;
          }
          request.response.write('proxy $which');
          await request.response.close();
        });
        return proxy.port;
      };
    });

    HttpClient client() {
      final client = TailscaleHttpOverrides(router: router)
          .createHttpClient(null);
      addTearDown(() => client.close(force: true));
      return client;
    }

    Future<(int, String)> get(HttpClient client, String url) async {
      final response = await (await client.getUrl(Uri.parse(url))).close();
      return (response.statusCode, await utf8.decodeStream(response));
    }

    test(
      'the very request a tap brings goes through the new node, before the '
      'app is said to be in front, and none through what was left open',
      () async {
        await connect(realPorts: true);
        final http = client();
        check(await get(http, _tailnetAddress)).equals((200, 'proxy 1'));
        final socket = await WebSocket.connect(
          'ws://100.64.0.7:9119/api/ws',
          customClient: http,
        );
        final socketEnds = socket.drain<void>().then((_) {}, onError: (_) {});

        // Its connections stay as they are, and tell nobody.
        await proxies.first.close();
        final minutesLater = Clock(
          () => DateTime.now().add(const Duration(minutes: 3)),
        );

        check(await withClock(minutesLater, () => get(http, _tailnetAddress)))
            .equals((200, 'proxy 2'));
        check(node.starts).equals(2);
        await socketEnds;
        check(asked.map((it) => it.$1).toList()).deepEquals([1, 1, 2]);
      },
    );

    test('a request refused at the node\'s own port has the node started '
        'anew, and the next goes through', () async {
      // Held, so that the port counts as just looked at.
      await withClock(Clock.fixed(DateTime(2026)), () async {
        await connect(realPorts: true);
        final http = client();
        check(await get(http, '$_tailnetAddress/refused'))
            .equals((502, 'proxy 1'));
        // Just looked at, the port is asked without another look.
        await proxies.first.close(force: true);
        await check(get(client(), _tailnetAddress)).throws<SocketException>();
        check(await get(client(), _tailnetAddress)).equals((200, 'proxy 2'));
        check(node.starts).equals(2);
      });
    });

    test(
      'once what watched the node is gone, a request goes without it',
      () async {
        await connect(realPorts: true);
        container.dispose();
        check(await get(client(), _tailnetAddress)).equals((200, 'proxy 1'));
      },
    );

    test('what goes through another proxy, as the system sets one, stays when '
        'the node starts anew', () async {
      await connect(realPorts: true);
      final other = await node.bind!();
      final http = client()
        ..findProxy = (uri) => uri.host == 'files.example'
            ? 'PROXY 127.0.0.1:$other'
            : router.findProxyForUri(uri);
      final socket = await WebSocket.connect(
        'ws://files.example/live',
        customClient: http,
      );
      var ended = false;
      socket.listen((_) {}, onDone: () => ended = true);
      check(await get(http, _tailnetAddress)).equals((200, 'proxy 1'));

      await proxies.first.close();
      final later = Clock(() => DateTime.now().add(const Duration(minutes: 3)));
      check(await withClock(later, () => get(http, _tailnetAddress)))
          .equals((200, 'proxy 3'));
      await pumpEventQueue();
      check(ended).isFalse();
      await socket.close();
    });

    test('a server that refuses is no reason: neither through the node nor '
        'beside it', () async {
      await connect(realPorts: true);
      final http = client();
      check(await get(http, '$_tailnetAddress/refused'))
          .equals((502, 'proxy 1'));
      final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = closed.port;
      await closed.close();
      await check(get(http, 'http://127.0.0.1:$port/'))
          .throws<SocketException>();
      await pumpEventQueue();
      check(node.starts).equals(1);
      check(await get(http, _tailnetAddress)).equals((200, 'proxy 1'));
    });
  });
}
