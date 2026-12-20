import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:test/test.dart';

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
  setUp(() {
    // The built-in switch off: a server set to Always has no route.
    TailscaleRouter.instance.updateState(
      config: const TailscaleConfig(),
      status: const TailscaleStatus(),
    );
    addTearDown(TailscaleRouter.instance.reset);
  });

  test('the address check of a draft set to Always is refused, with '
      'nothing dialled, while Tailscale is not connected', () async {
    final workerManager = WorkerManager();
    addTearDown(workerManager.dispose);
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'draft',
        name: 'Lab',
        url: 'http://ai.internal.lan',
        tailscaleRouting: ServerTailscaleRouting.always,
      ),
      workerManager: workerManager,
    );
    addTearDown(api.dispose);
    final dials = _Dials();

    Object? failure;
    await HttpOverrides.runWithHttpOverrides(() async {
      try {
        await api.checkHealthWithProxyDetection(throwOnConnectionError: true);
      } catch (error) {
        failure = error;
      }
    }, dials);

    check(dials.dialed).isEmpty();
    check(tailscaleRefusalIn(failure))
        .isNotNull()
        .has((it) => it.always, 'always')
        .isTrue();
  });
}
