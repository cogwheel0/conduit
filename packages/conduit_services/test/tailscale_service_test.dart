import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/ports/tailscale_runtime_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/event_bus.dart';
import 'package:conduit_services/src/tailscale_service.dart';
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
  Future<void> logout() async {}

  @override
  Future<void> stop() async {}

  @override
  void dispose() => unawaited(_events.close());
}

void main() {
  test('TailscaleService handles configure, connect, disconnect, and emits changed events', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    final runtime = _TestTailscaleRuntime();
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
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

    TailscaleRouter.instance.setServerOverrides(const []);
    final nothingRefused = await service.webviewProxy(
      const TailscaleWebViewProxyRequest(targetUrl: 'https://nas.demo.ts.net'),
    );
    check(nothingRefused.enabled).isFalse();
  });
}
