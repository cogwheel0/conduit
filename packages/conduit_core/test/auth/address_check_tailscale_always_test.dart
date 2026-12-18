import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_server_address.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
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

  final states = <String, (TailscaleStatus, ServerAddressProblem)>{
    'switch off': (
      const TailscaleStatus(),
      ServerAddressProblem.tailscaleAlwaysNotConnected,
    ),
    'no library': (
      const TailscaleStatus(state: TailscaleConnectionState.unavailable),
      ServerAddressProblem.tailscaleAlwaysNotInBuild,
    ),
  };
  for (final MapEntry(key: state, value: (status, problem)) in states.entries) {
    test('$state: the address check of a draft set to Always is refused, '
        'with nothing dialled, and says why', () async {
      TailscaleRouter.instance.updateState(
        config: const TailscaleConfig(),
        status: status,
      );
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
      check(
            classifyServerConnectionError(
              failure!,
              sensitiveValues: const [],
              hasMutualTlsInput: false,
            ),
          )
          .isA<ServerAddressProblemFailure>()
          .has((it) => it.problem, 'problem')
          .equals(problem);
    });
  }

  test('a tailnet address set to Automatic is still unreachable', () {
    check(
          classifyServerConnectionError(
            DioException(
              requestOptions: RequestOptions(path: '/health'),
              error: const TailscaleRouteRefused(TailscaleRefusalReason.off),
            ),
            sensitiveValues: const [],
            hasMutualTlsInput: false,
          ),
        )
        .isA<ServerAddressProblemFailure>()
        .has((it) => it.problem, 'problem')
        .equals(ServerAddressProblem.unreachable);
  });
}
