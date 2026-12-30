@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/ports/tailscale_runtime_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:test/test.dart';

import 'support/core.dart';

/// A node that gives its proxy another port each time it is started.
final class _Node implements TailscaleRuntimePort {
  final _events = StreamController<TailscaleRuntimeEvent>.broadcast(sync: true);
  int starts = 0;

  @override
  bool get isAvailable => true;

  @override
  Stream<TailscaleRuntimeEvent> get events => _events.stream;

  @override
  Future<void> start(TailscaleStartParams params) async => _events.add(
    TailscaleStatusRuntimeEvent(
      TailscaleStatus(
        state: TailscaleConnectionState.connected,
        proxyPort: 41000 + ++starts,
        proxyUsername: 'conduit',
        proxyTailnetUsername: 'conduit-tailnet',
        proxyPassword: 'invented',
      ),
    ),
  );

  @override
  Future<void> stop() async {}

  @override
  Future<void> logout() async {}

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
  void dispose() {}
}

/// As the computer wakes, a window says that the network is there, though it
/// never said that it had gone. Tailscale is looked after then.
void main() {
  for (final offlineBefore in [false, true]) {
    test('a window that says the network is there'
        '${offlineBefore ? ', offline before,' : ', as it was all along,'} has '
        'a node started anew whose proxy is gone, and leaves one that is '
        'there', () async {
      final temporary = Directory.systemTemp.createTempSync('after-wake');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final node = _Node();
      final gone = <int>{};
      final runtime = await startTestCore(
        temporary,
        overrides: [
          tailscaleRuntimePortProvider.overrideWithValue(node),
          tailscaleProxyAnswersProvider.overrideWithValue(
            (port) async => !gone.contains(port),
          ),
        ],
      );
      addTearDown(runtime.dispose);
      await runtime.container
          .read(tailscaleControllerProvider.notifier)
          .connect();
      check(node.starts).equals(1);

      runtime
        ..reportNetwork(online: true)
        ..reportNetwork(online: true);
      await pumpEventQueue();
      check(node.starts).equals(1);

      gone.add(41001);
      if (offlineBefore) {
        runtime.reportNetwork(online: false);
        await pumpEventQueue();
        check(node.starts).equals(1);
      }
      runtime.reportNetwork(online: true);
      await pumpEventQueue();
      check(node.starts).equals(2);
    });
  }
}
