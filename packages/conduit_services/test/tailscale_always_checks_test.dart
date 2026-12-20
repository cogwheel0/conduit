/// A check that tells a failure in its answer (`hermes.test`,
/// `hermes.connections.test`, `direct.test`) fails the call instead when
/// its server is set to Always use Tailscale and Tailscale isn't connected,
/// so the window says why (#1860). A tailnet address set to Automatic keeps
/// its answer. Over the real core and its router, with nothing dialled.
@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/tailscale_refusal_error.dart';
import 'package:test/test.dart';

import 'support/core.dart';

/// Every client's connections, noted and never made.
final class _Dials extends HttpOverrides {
  final List<String> dialed = [];

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, proxyHost, proxyPort) {
          dialed.add(uri.host);
          return Future.error(const SocketException('test stops here'));
        };
}

void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late HermesService hermes;
  late HermesAdminService admin;
  late DirectService direct;
  late _Dials dials;

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('tailscale-always-test');
    runtime = await startTestCore(temporary);
    final events = EventBus();
    hermes = HermesService(runtime.container, events: events);
    admin = HermesAdminService(
      runtime.container,
      events: events,
      hermes: hermes,
    );
    direct = DirectService(runtime.container);
  });

  tearDownAll(() async {
    admin.dispose();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  setUp(() {
    // Inbuilt Tailscale on, and its account signed out.
    TailscaleRouter.instance.updateState(
      config: const TailscaleConfig(enabled: true),
      status: const TailscaleStatus(state: TailscaleConnectionState.needsLogin),
    );
    addTearDown(TailscaleRouter.instance.reset);
    dials = _Dials();
  });

  Future<T> call<T>(Future<T> Function() run) => HttpOverrides.runZoned(
    () => withTailscaleRefusals(run),
    // Routed as the daemon routes every client.
    createHttpClient: TailscaleHttpOverrides(previous: dials).createHttpClient,
  );

  Future<void> saysWhy(Future<Object?> Function() run) async {
    await check(call(run)).throws<RpcError>(
      (it) => it
        ..has(
          (it) => it.code,
          'code',
        ).equals(ConduitErrorCodes.tailscaleNotConnected)
        ..has(
          (it) => it.args,
          'args',
        ).deepEquals({'reason': 'needsLogin', 'routing': 'always'}),
    );
    check(dials.dialed).isEmpty();
  }

  // A server set to Always, and a tailnet address set to Automatic.
  const always = (url: 'https://agent.internal.lan:8642', routing: 'always');
  const automatic = (url: 'https://100.101.102.103:8642', routing: 'auto');

  test('hermes.test', () async {
    HermesSettingsEdit edit(({String url, String routing}) server) =>
        HermesSettingsEdit(
          baseUrl: server.url,
          apiKey: 'sample-key',
          tailscaleRouting: server.routing,
        );
    await saysWhy(() => hermes.test(edit(always)));
    // A Desktop Gateway's status check fails with its own error.
    await saysWhy(
      () => hermes.test(
        edit(always).copyWith(mode: 'desktop', legacyToken: 'sample-token'),
      ),
    );
    check((await call(() => hermes.test(edit(automatic)))).reason)
        .equals('unreachable');
    check(dials.dialed).isEmpty();
  });

  test('hermes.connections.test', () async {
    HermesConnectionEdit edit(({String url, String routing}) server) =>
        HermesConnectionEdit(
          baseUrl: server.url,
          apiKey: 'sample-key',
          tailscaleRouting: server.routing,
        );
    await saysWhy(() => admin.testConnection(edit(always)));
    // A Desktop Gateway's health check swallows the refusal it met.
    await saysWhy(
      () => admin.testConnection(
        edit(always).copyWith(mode: 'desktop', legacyToken: 'sample-token'),
      ),
    );
    check((await call(() => admin.testConnection(edit(automatic)))).reason)
        .equals('unreachable');
    check(dials.dialed).isEmpty();
  });

  test('direct.test', () async {
    DirectConnectionEdit edit(({String url, String routing}) server) =>
        DirectConnectionEdit(
          name: 'Lab models',
          kind: DirectKind.openai,
          baseUrl: '${server.url}/v1',
          apiKey: 'sample-key',
          tailscaleRouting: server.routing,
        );
    await saysWhy(() => direct.test(edit(always)));
    check((await call(() => direct.test(edit(automatic)))).reachable).isFalse();
    check(dials.dialed).isEmpty();
  });
}
