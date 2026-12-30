import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/saved_servers_always_marker.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show serverConfigsProvider;
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/ports/tailscale_runtime_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart'
    show webEmbedBlockedNetworkScript;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/event_bus.dart';
import 'package:conduit_services/src/tailscale_service.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _TestTailscaleRuntime implements TailscaleRuntimePort {
  final _events = StreamController<TailscaleRuntimeEvent>.broadcast();

  @override
  bool get isAvailable => true;

  @override
  Stream<TailscaleRuntimeEvent> get events => _events.stream;

  void emitStatus(TailscaleStatus status) =>
      _events.add(TailscaleStatusRuntimeEvent(status));

  @override
  Future<void> start(TailscaleStartParams params) async {
    emitStatus(
      const TailscaleStatus(
        state: TailscaleConnectionState.connected,
        backendState: 'Running',
        selfIp: '100.64.0.10',
        tailnetName: 'demo.ts.net',
        proxyPort: 50000,
        proxyUsername: 'u',
        proxyTailnetUsername: 'u-tailnet',
        proxyPassword: 'p',
        peers: <TailscalePeer>[
          TailscalePeer(
            id: 'p1',
            hostName: 'nas',
            dnsName: 'nas.demo.ts.net',
            tailscaleIps: <String>['100.64.0.11'],
            os: 'linux',
            online: true,
          ),
        ],
      ),
    );
  }

  @override
  Future<TailscaleStatus?> refreshStatus() async => null;

  @override
  Future<TailscaleRouteAnswer> routeTo(String host, int port) async =>
      TailscaleRouteAnswer.tailnet;

  @override
  void setTailnetOnlyHosts(Map<String, bool>? hosts) {}

  @override
  void rebind() {}

  @override
  Future<void> logout() async {}

  @override
  Future<void> stop() async {}

  @override
  void dispose() => unawaited(_events.close());
}

/// The accounts' addresses, read once the accounts are: none is unused.
final _addressesOfAccounts = openWebUiSavedAddressesProvider.overrideWith(
  (ref) async => [
    for (final account in await ref.watch(serverConfigsProvider.future))
      (
        serverId: account.id,
        endpointId: account.id,
        url: account.url,
        routing: account.tailscaleRouting,
      ),
  ],
);

void main() {
  // The marker keeps what this process last read of each list: a file run
  // before this one in the same isolate must not decide these tests.
  setUp(SavedServersAlwaysMarker.debugReset);
  tearDown(SavedServersAlwaysMarker.debugReset);

  test('TailscaleService handles configure, connect, disconnect, and emits changed events', () async {
    // No list may hold a server set to Always: none is held back.
    PreferencesStore.debugOverride(
      InMemoryKeyValueStore({
        for (final list in SavedServerList.values)
          SavedServersAlwaysMarker.keyOf(list): false,
      }),
    );
    final runtime = _TestTailscaleRuntime();
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        // The saved servers, read as a host reads them.
        serverConfigsProvider.overrideWith((ref) async => const []),
        _addressesOfAccounts,
        libreChatRegistryProvider.overrideWith(_Registry.new),
        directConnectionProfilesProvider.overrideWith(_Profiles.new),
        hermesConnectionsProvider.overrideWithValue(const []),
      ],
    );
    final bus = EventBus();
    final service = TailscaleService(container, events: bus);
    addTearDown(() {
      service.close();
      bus.close();
      container.dispose();
      runtime.dispose();
      TailscaleRouter.instance.reset();
      PreferencesStore.debugReset();
    });

    final initial = await service.get();
    check(initial.config.enabled).isFalse();
    check(initial.status.nativeAvailable).isTrue();

    final snapshots = <TailscaleSnapshotDto>[];
    final received = <TailscaleSnapshotDto>[];
    final watch = container.listen(tailscaleControllerProvider, (_, next) {
      snapshots.add(TailscaleService.toDto(next));
    });
    addTearDown(watch.close);
    bus.attach('window', (event) {
      if (event.event == ConduitEvents.tailscaleChanged) {
        received.add(TailscaleSnapshotDto.fromJson(event.payload));
      }
    });
    expect(received, isEmpty);
    final configured = await service.configure(
      const TailscaleConfigPatchDto(
        enabled: true,
        hostname: 'conduit-test',
        controlUrl: 'https://headscale.example.com',
      ),
    );
    if (!container.read(tailscaleControllerProvider).status.isConnected) {
      final connected = Completer<void>();
      final sub = container.listen(tailscaleControllerProvider, (_, next) {
        if (next.status.isConnected && !connected.isCompleted) {
          connected.complete();
        }
      });
      await connected.future;
      sub.close();
    }
    final live = await service.get();

    check(configured.config.enabled).isTrue();
    check(live.status.state).equals('connected');
    check(live.status.selfIp).equals('100.64.0.10');
    check(live.status.peers.length).equals(1);
    check(live.status.peers.first.preferredServerUrl)
        .equals('https://nas.demo.ts.net');

    final proxy = await service.webviewProxy(
      const TailscaleWebViewProxyRequest(targetUrl: 'https://nas.demo.ts.net'),
    );
    check(proxy.enabled).isTrue();
    check(proxy.host).equals('127.0.0.1');
    check(proxy.port).equals(50000);
    check(proxy.username).equals('u');
    check(proxy.password).equals('p');
    check(proxy.excludedDomains).contains('headscale.example.com');
    check(proxy.pageScript).isEmpty();

    // A sign-in that starts on a public server can still be sent on to a
    // tailnet one, so the window gets the node's rules; a server saved as
    // Direct only is kept off them.
    TailscaleRouter.instance.setServerOverrides([
      (url: 'https://lab.demo.ts.net', routing: ServerTailscaleRouting.never),
      (url: 'https://ai.internal.lan', routing: ServerTailscaleRouting.always),
    ]);
    final fromPublic = await service.webviewProxy(
      const TailscaleWebViewProxyRequest(targetUrl: 'https://chat.example.com'),
    );
    check(fromPublic.enabled).isTrue();
    check(fromPublic.matchDomains).contains('nas.demo.ts.net');
    check(fromPublic.matchDomains).not((it) => it.contains('chat.example.com'));
    check(fromPublic.excludedDomains).contains('lab.demo.ts.net');
    // A redirect can land on a server saved as Always.
    check(fromPublic.matchDomains).contains('ai.internal.lan');
    check(fromPublic.pageScript).contains('ai.internal.lan');

    // A tailnet address written short is named as the web view loads it.
    final short = await service.webviewProxy(
      const TailscaleWebViewProxyRequest(targetUrl: 'http://100.64.1/'),
    );
    check(short.matchDomains)
      ..contains('100.64.0.1')
      ..not((it) => it.contains('100.64.1'));

    // Always wins over this device and the control server: such a server
    // is matched, not excluded.
    TailscaleRouter.instance.setServerOverrides([
      (
        url: 'https://headscale.example.com',
        routing: ServerTailscaleRouting.always,
      ),
      (url: 'http://localhost:8080', routing: ServerTailscaleRouting.always),
    ]);
    final always = await service.webviewProxy(
      const TailscaleWebViewProxyRequest(targetUrl: 'https://chat.example.com'),
    );
    check(always.matchDomains)
      ..contains('headscale.example.com')
      ..contains('localhost');
    check(always.excludedDomains)
      ..not((it) => it.contains('headscale.example.com'))
      ..not((it) => it.contains('localhost'))
      ..contains('127.0.0.1');
    TailscaleRouter.instance.setServerOverrides([
      (url: 'https://lab.demo.ts.net', routing: ServerTailscaleRouting.never),
      (url: 'https://ai.internal.lan', routing: ServerTailscaleRouting.always),
    ]);

    // A server being added is not saved yet: the window names its routing,
    // and the rule counts it as a saved server with that routing.
    Future<TailscaleWebViewProxyDto> draft(String url, String routing) =>
        service.webviewProxy(
          TailscaleWebViewProxyRequest(targetUrl: url, routing: routing),
        );
    final added = await draft('https://draft.internal.lan/', 'always');
    check(added.matchDomains).contains('draft.internal.lan');
    check(added.pageScript).equals(webEmbedBlockedNetworkScript);
    // Also once a check of it has found no route: left out, the window would
    // reach it over the ordinary network.
    TailscaleRouter.instance.attachNode(
      askNode: (_, _) async => TailscaleRouteAnswer.none,
      tellTailnetOnly: (_) {},
    );
    await TailscaleRouter.instance.askForRoute(
      Uri.parse('https://draft.internal.lan/'),
    );
    final unreachable = await draft('https://draft.internal.lan/', 'always');
    check(unreachable.matchDomains).contains('draft.internal.lan');
    check(unreachable.username).equals(added.username);
    // Over the tailnet or not at all.
    check(added.username).equals('u-tailnet');
    final draftHere = await draft('http://localhost:3000/', 'always');
    check(draftHere.matchDomains).contains('localhost');
    check(draftHere.excludedDomains).not((it) => it.contains('localhost'));
    final draftDirect = await draft('https://lab2.demo.ts.net/', 'never');
    check(draftDirect.excludedDomains).contains('lab2.demo.ts.net');
    // Always wins at a host saved as Always.
    check((await draft('https://ai.internal.lan/', 'never')).excludedDomains)
        .not((it) => it.contains('ai.internal.lan'));
    // An excluded domain names the hosts under it: Always wins beneath one,
    // a draft's or a saved server's, and beneath the control server.
    final overlapping = [
      (
        url: 'https://api.lab.example.test',
        routing: ServerTailscaleRouting.always,
      ),
      (url: 'https://docs.example.test', routing: ServerTailscaleRouting.never),
    ];
    Future<void> alwaysWinsBeneath() async {
      check((await draft('https://lab.example.test/', 'never')).excludedDomains)
          .not((it) => it.contains('lab.example.test'));
      check(
        (await draft(
          'https://wiki.docs.example.test/',
          'always',
        )).excludedDomains,
      ).not((it) => it.contains('docs.example.test'));
      check(
        (await draft(
          'https://chat.headscale.example.com/',
          'always',
        )).excludedDomains,
      ).not((it) => it.contains('headscale.example.com'));
    }

    TailscaleRouter.instance.setServerOverrides(overlapping);
    await alwaysWinsBeneath();
    TailscaleRouter.instance.setServerOverrides([
      (url: 'https://lab.demo.ts.net', routing: ServerTailscaleRouting.never),
      (url: 'https://ai.internal.lan', routing: ServerTailscaleRouting.always),
    ]);

    final disconnected = await service.disconnect();
    check(disconnected.config.enabled).isFalse();
    expect(snapshots, isNotEmpty);
    expect(received, snapshots);
    check(disconnected.status.state).equals('disabled');

    // Off, the server saved as Always is sent nowhere instead of on the
    // ordinary network (#1860); the tailnet is left to the system app.
    final proxyAfterDisconnect = await service.webviewProxy(
      const TailscaleWebViewProxyRequest(targetUrl: 'https://nas.demo.ts.net'),
    );
    check(proxyAfterDisconnect.enabled).isTrue();
    check(proxyAfterDisconnect.port).equals(kRefusingLoopbackPort);
    check(proxyAfterDisconnect.username).isEmpty();
    check(proxyAfterDisconnect.matchDomains).deepEquals(['ai.internal.lan']);
    // A match domain names the hosts under it too: a sign-in page on a host
    // beneath the server set to Always, which goes direct, is left out of
    // the refusal, and the server itself is not.
    final child = await service.webviewProxy(
      const TailscaleWebViewProxyRequest(
        targetUrl: 'https://login.ai.internal.lan/',
      ),
    );
    check(child.matchDomains).deepEquals(['ai.internal.lan']);
    check(child.excludedDomains).contains('login.ai.internal.lan');
    final itself = await service.webviewProxy(
      const TailscaleWebViewProxyRequest(targetUrl: 'https://ai.internal.lan/'),
    );
    check(itself.excludedDomains).not((it) => it.contains('ai.internal.lan'));
    // Not a page above it: leaving that out would leave the server out too.
    final above = await service.webviewProxy(
      const TailscaleWebViewProxyRequest(targetUrl: 'https://internal.lan/'),
    );
    check(above.excludedDomains).not((it) => it.contains('internal.lan'));
    // The same page as a server being added and set to Always is refused,
    // not left out.
    final childAlways = await service.webviewProxy(
      const TailscaleWebViewProxyRequest(
        targetUrl: 'https://login.ai.internal.lan/',
        routing: 'always',
      ),
    );
    check(childAlways.matchDomains)
        .deepEquals(['ai.internal.lan', 'login.ai.internal.lan']);
    check(childAlways.excludedDomains)
        .not((it) => it.contains('login.ai.internal.lan'));

    final draftOff = await service.webviewProxy(
      const TailscaleWebViewProxyRequest(
        targetUrl: 'https://draft.internal.lan/',
        routing: 'always',
      ),
    );
    check(draftOff.port).equals(kRefusingLoopbackPort);
    check(draftOff.matchDomains)
        .deepEquals(['ai.internal.lan', 'draft.internal.lan']);

    TailscaleRouter.instance.setServerOverrides(const []);
    final nothingRefused = await service.webviewProxy(
      const TailscaleWebViewProxyRequest(targetUrl: 'https://nas.demo.ts.net'),
    );
    check(nothingRefused.enabled).isFalse();
    final onlyTheDraft = await service.webviewProxy(
      const TailscaleWebViewProxyRequest(
        targetUrl: 'https://draft.internal.lan/',
        routing: 'always',
      ),
    );
    check(onlyTheDraft.enabled).isTrue();
    check(onlyTheDraft.port).equals(kRefusingLoopbackPort);
    check(onlyTheDraft.matchDomains).deepEquals(['draft.internal.lan']);

    // Off, as connected.
    TailscaleRouter.instance.setServerOverrides(overlapping);
    await alwaysWinsBeneath();
  });

  // A sign-in window's rule, asked for while a saved list is still loading,
  // would name none of its servers: the daemon waits for the list, as a
  // request does, then answers from what it knows.
  group('a web view rule asked for while the saved servers load', () {
    late Completer<List<ServerConfig>> saved;
    late TailscaleService service;
    late EventBus bus;
    late _TestTailscaleRuntime runtime;

    /// [mayHold] is every list's marker; null leaves them absent.
    void start(FakeAsync time, {bool? mayHold}) {
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore({
          if (mayHold != null)
            for (final list in SavedServerList.values)
              SavedServersAlwaysMarker.keyOf(list): mayHold,
        }),
      );
      saved = Completer<List<ServerConfig>>();
      runtime = _TestTailscaleRuntime();
      final container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(
            InMemorySecureKeyValueStore(),
          ),
          tailscaleRuntimePortProvider.overrideWithValue(runtime),
          tailscaleRouterProvider.overrideWithValue(TailscaleRouter()),
          serverConfigsProvider.overrideWith((ref) => saved.future),
          _addressesOfAccounts,
          libreChatRegistryProvider.overrideWith(_Registry.new),
          directConnectionProfilesProvider.overrideWith(_Profiles.new),
          hermesConnectionsProvider.overrideWithValue(const []),
        ],
      );
      bus = EventBus();
      service = TailscaleService(container, events: bus);
      addTearDown(() {
        service.close();
        container.dispose();
        runtime.dispose();
        PreferencesStore.debugReset();
      });
      time.elapse(Duration.zero);
    }

    const request = TailscaleWebViewProxyRequest(
      targetUrl: 'https://ai.internal.lan/',
    );

    test('waits for them, then answers with their rule', () {
      fakeAsync((time) {
        start(time);
        TailscaleWebViewProxyDto? rule;
        service.webviewProxy(request).then((it) => rule = it);
        time.elapse(const Duration(seconds: 2));
        check(rule).isNull();

        saved.complete(const [
          ServerConfig(
            id: 'lab',
            name: 'Lab',
            url: 'https://ai.internal.lan',
            tailscaleRouting: ServerTailscaleRouting.always,
          ),
        ]);
        time.elapse(Duration.zero);
        check(rule).isNotNull()
          ..has((it) => it.enabled, 'enabled').isTrue()
          ..has(
            (it) => it.matchDomains,
            'matchDomains',
          ).contains('ai.internal.lan');
      });
    });

    // An open sign-in window follows tailscale.changed, so a saved
    // server's routing changing must reach it there.
    test('the saved servers changing is told as a Tailscale change', () {
      fakeAsync((time) {
        start(time);
        final told = <String>[];
        bus.attach('window', (event) => told.add(event.event));
        saved.complete(const [
          ServerConfig(
            id: 'lab',
            name: 'Lab',
            url: 'https://ai.internal.lan',
            tailscaleRouting: ServerTailscaleRouting.always,
          ),
        ]);
        time.elapse(Duration.zero);
        check(told).contains(ConduitEvents.tailscaleChanged);
      });
    });

    test('a node that connects during the wait gets its working rule', () {
      fakeAsync((time) {
        start(time);
        service.configure(const TailscaleConfigPatchDto(enabled: true));
        time.elapse(Duration.zero);
        runtime.emitStatus(
          const TailscaleStatus(state: TailscaleConnectionState.needsLogin),
        );
        time.elapse(Duration.zero);

        TailscaleWebViewProxyDto? rule;
        service.webviewProxy(request).then((it) => rule = it);
        time.elapse(const Duration(seconds: 1));
        runtime.emitStatus(
          const TailscaleStatus(
            state: TailscaleConnectionState.connected,
            backendState: 'Running',
            proxyPort: 50000,
            proxyUsername: 'u',
            proxyTailnetUsername: 'u-tailnet',
            proxyPassword: 'p',
          ),
        );
        saved.complete(const []);
        time.elapse(Duration.zero);
        check(rule).isNotNull().has((it) => it.port, 'port').equals(50000);
      });
    });

    test('names a tailnet address through a connected node when a list is '
        'still loading at the end of the wait, its marker saying no', () {
      fakeAsync((time) {
        start(time, mayHold: false);
        service.configure(const TailscaleConfigPatchDto(enabled: true));
        time.elapse(Duration.zero);
        runtime.emitStatus(
          const TailscaleStatus(
            state: TailscaleConnectionState.connected,
            backendState: 'Running',
            proxyPort: 50000,
            proxyUsername: 'u',
            proxyTailnetUsername: 'u-tailnet',
            proxyPassword: 'p',
          ),
        );
        time.elapse(Duration.zero);

        TailscaleWebViewProxyDto? rule;
        service
            .webviewProxy(
              const TailscaleWebViewProxyRequest(
                targetUrl: 'http://100.64.1.20/',
              ),
            )
            .then((it) => rule = it);
        time.elapse(const Duration(seconds: 11));
        check(rule)
            .isNotNull()
            .has((it) => it.matchDomains, 'matchDomains')
            .contains('100.64.1.20');
      });
    });

    test('answers from what it knows when they are still loading at the '
        'end of the wait, their markers saying no', () {
      fakeAsync((time) {
        start(time, mayHold: false);
        TailscaleWebViewProxyDto? rule;
        service.webviewProxy(request).then((it) => rule = it);
        time.elapse(const Duration(seconds: 9));
        check(rule).isNull();
        time.elapse(const Duration(seconds: 2));
        check(rule).isNotNull().has((it) => it.enabled, 'enabled').isFalse();
      });
    });

    // #1864: held back, the Mac's rule leaves no host out, a draft set to
    // Direct only included: WebKit's excluded domain names the hosts under
    // it too, where a server set to Always in the unread list may be.
    test('held back, no host is left out, a draft set to Direct only '
        'included', () {
      fakeAsync((time) {
        start(time, mayHold: true);
        final rules = <String, TailscaleWebViewProxyDto>{};
        for (final (name, target, routing) in [
          ('direct draft', 'https://direct.internal.lan/', 'never'),
          ('automatic draft', 'https://auto.internal.lan/', 'auto'),
          ('no routing', 'https://plain.internal.lan/', null),
        ]) {
          service
              .webviewProxy(
                TailscaleWebViewProxyRequest(
                  targetUrl: target,
                  routing: routing,
                ),
              )
              .then((it) => rules[name] = it);
        }
        time.elapse(const Duration(seconds: 11));
        for (final name in rules.keys) {
          check(because: name, rules[name]).isNotNull()
            ..has((it) => it.matchDomains, 'matchDomains').isEmpty()
            ..has((it) => it.excludedDomains, 'excludedDomains').isEmpty()
            // Still loading: nothing says that they can't be read.
            ..has((it) => it.serversUnread, 'serversUnread').isFalse();
        }
        check(rules).length.equals(3);
      });
    });

    // #1864: a list that may hold a server set to Always, unread: no host
    // is known to go direct, so the rule names none (every host) and
    // leaves none out.
    for (final mayHold in [true, null]) {
      final marker = mayHold == null ? 'absent' : 'yes';
      test('marker $marker, a list still loading at the end of the wait: '
          'every host is refused while the node is not ready', () {
        fakeAsync((time) {
          start(time, mayHold: mayHold);
          TailscaleWebViewProxyDto? rule;
          service.webviewProxy(request).then((it) => rule = it);
          time.elapse(const Duration(seconds: 11));
          check(rule).isNotNull()
            ..has((it) => it.enabled, 'enabled').isTrue()
            ..has((it) => it.port, 'port').equals(kRefusingLoopbackPort)
            ..has((it) => it.matchDomains, 'matchDomains').isEmpty()
            ..has((it) => it.excludedDomains, 'excludedDomains').isEmpty();
        });
      });

      test('marker $marker, a list that failed: the window is told that it '
          'is why no page shows', () {
        fakeAsync((time) {
          start(time, mayHold: mayHold);
          saved.completeError(StateError('the store is unreadable'));
          time.elapse(Duration.zero);
          TailscaleWebViewProxyDto? rule;
          service.webviewProxy(request).then((it) => rule = it);
          time.elapse(const Duration(seconds: 11));
          check(rule).isNotNull()
            ..has((it) => it.port, 'port').equals(kRefusingLoopbackPort)
            ..has((it) => it.serversUnread, 'serversUnread').isTrue();
        });
      });

      test('marker $marker, a list that fails long after the wait, with the '
          'same servers known: told as a Tailscale change', () {
        fakeAsync((time) {
          start(time, mayHold: mayHold);
          final told = <String>[];
          bus.attach('window', (event) => told.add(event.event));
          TailscaleWebViewProxyDto? rule;
          void ask() => service.webviewProxy(request).then((it) => rule = it);
          ask();
          time.elapse(const Duration(seconds: 11));
          check(rule)
              .isNotNull()
              .has((it) => it.serversUnread, 'unread')
              .isFalse();
          told.clear();
          saved.completeError(StateError('the store is unreadable'));
          time.elapse(Duration.zero);
          check(told).contains(ConduitEvents.tailscaleChanged);
          ask();
          time.elapse(Duration.zero);
          check(rule)
              .isNotNull()
              .has((it) => it.serversUnread, 'unread')
              .isTrue();
        });
      });

      test('marker $marker, a list that failed: every host goes through a '
          'connected node', () {
        fakeAsync((time) {
          start(time, mayHold: mayHold);
          service.configure(const TailscaleConfigPatchDto(enabled: true));
          time.elapse(Duration.zero);
          runtime.emitStatus(
            const TailscaleStatus(
              state: TailscaleConnectionState.connected,
              backendState: 'Running',
              proxyPort: 50000,
              proxyUsername: 'u',
              proxyTailnetUsername: 'u-tailnet',
              proxyPassword: 'p',
            ),
          );
          saved.completeError(StateError('the store is unreadable'));
          time.elapse(Duration.zero);
          TailscaleWebViewProxyDto? rule;
          service.webviewProxy(request).then((it) => rule = it);
          time.elapse(Duration.zero);
          check(rule).isNotNull()
            ..has((it) => it.port, 'port').equals(50000)
            // Over the tailnet or not at all: any host could be set to
            // Always.
            ..has((it) => it.username, 'username').equals('u-tailnet')
            ..has((it) => it.serversUnread, 'serversUnread').isFalse()
            ..has((it) => it.matchDomains, 'matchDomains').isEmpty()
            ..has((it) => it.excludedDomains, 'excludedDomains').isEmpty();
        });
      });

      test('marker $marker: a list read with the same servers lets go, told '
          'as a Tailscale change', () {
        fakeAsync((time) {
          start(time, mayHold: mayHold);
          final told = <String>[];
          bus.attach('window', (event) => told.add(event.event));
          saved.complete(const []);
          time.elapse(Duration.zero);
          check(told).contains(ConduitEvents.tailscaleChanged);
        });
      });
    }
  });
}

final class _Registry extends LibreChatRegistryController {
  @override
  Future<LibreChatRegistry> build() async =>
      const LibreChatRegistry(accounts: <LibreChatAccount>[]);
}

final class _Profiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}
