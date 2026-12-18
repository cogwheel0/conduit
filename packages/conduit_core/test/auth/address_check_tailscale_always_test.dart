import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_server_address.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:hive_ce/hive.dart';
import 'package:riverpod/riverpod.dart';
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

  test('a server set to Always that answered its health check, then lost '
      'Tailscale, says why rather than "not Open WebUI"', () async {
    final temporary = await Directory.systemTemp.createTemp('address-check');
    addTearDown(() => temporary.delete(recursive: true));
    Hive.init(temporary.path);
    addTearDown(Hive.close);
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
    addTearDown(PreferencesStore.debugReset);
    final workerManager = WorkerManager(maxConcurrentTasks: 1);
    addTearDown(workerManager.dispose);
    final storage = OptimizedStorageService(
      secureStorage: InMemorySecureKeyValueStore(),
      boxes: HiveBoxes(
        preferences: await Hive.openBox<dynamic>(HiveBoxNames.preferences),
        caches: await Hive.openBox<dynamic>(HiveBoxNames.caches),
        attachmentQueue: await Hive.openBox<dynamic>(
          HiveBoxNames.attachmentQueue,
        ),
        metadata: await Hive.openBox<dynamic>(HiveBoxNames.metadata),
      ),
      workerManager: workerManager,
    );
    final container = ProviderContainer(
      overrides: [optimizedStorageServiceProvider.overrideWithValue(storage)],
    );
    addTearDown(container.dispose);
    await storage.saveServerConfigs([
      const ServerConfig(id: 'a', name: 'Lab', url: 'http://ai.internal.lan'),
    ]);

    // The node's proxy, on this device: it answers the health check, and
    // Tailscale drops as it does.
    final node = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => node.close(force: true));
    final asked = <String>[];
    node.listen((request) async {
      asked.add(request.uri.path);
      TailscaleRouter.instance.updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      );
      request.response
        ..headers.contentType = ContentType.json
        ..write('{"status":true}');
      await request.response.close();
    });
    TailscaleRouter.instance.updateState(
      config: const TailscaleConfig(enabled: true),
      status: TailscaleStatus(
        state: TailscaleConnectionState.connected,
        proxyPort: node.port,
        proxyUsername: 'u',
        proxyPassword: 'p',
      ),
    );

    final checked = await checkServerAddressDraft(
      container,
      serverId: 'a',
      endpointId: null,
      draft: ServerAddressDraft(
        url: 'http://ai.internal.lan',
        tailscaleRouting: ServerTailscaleRouting.always,
      ),
    );

    check(asked).deepEquals(['/health']);
    check(checked)
        .isA<ServerAddressUnusable>()
        .has((it) => it.failure, 'failure')
        .equals(
          const ServerAddressProblemFailure(
            ServerAddressProblem.tailscaleAlwaysNotConnected,
          ),
        );
  });
}
