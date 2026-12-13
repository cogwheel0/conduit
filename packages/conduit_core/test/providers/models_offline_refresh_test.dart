import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'model_catalog_fixture.dart';

const _server = ServerConfig(
  id: 'account',
  name: 'Home',
  url: 'https://owui.example',
);

const _cached = Model(id: 'cached-model', name: 'Cached model');

final class _Storage implements OptimizedStorageService {
  _Storage(this.cached);
  final List<Model> cached;
  @override
  Future<List<Model>> getLocalModels() async => cached;

  @override
  Future<void> saveLocalModels(List<Model> models) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

final class _Api extends ApiService {
  _Api(WorkerManager workerManager)
    : super(serverConfig: _server, workerManager: workerManager);

  var calls = 0;
  List<Model>? response;
  int? status;
  final started = Completer<void>();

  @override
  Future<List<Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    calls++;
    if (!started.isCompleted) started.complete();
    if (response case final models?) return models;
    if (status case final code?) {
      final request = RequestOptions(path: '/api/models');
      throw DioException.badResponse(
        statusCode: code,
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: code),
      );
    }
    throw DioException.connectionError(
      requestOptions: RequestOptions(path: '/api/models'),
      reason: 'No route to host',
    );
  }
}

final class _Preferred extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.owui;
}

final class _Hermes extends HermesConfigController {
  _Hermes(this.enabled);
  final bool enabled;

  @override
  HermesConfig build() => HermesConfig(
    enabled: enabled,
    baseUrl: 'https://hermes.example/v1',
    apiKey: 'synthetic',
  );
}

final class _Discovery extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();

  @override
  Future<void> refresh() async {}
}

Future<(ProviderContainer, _Api, List<Object>)> _setup({
  required bool hermes,
  List<Model> cached = const [_cached],
  String Function()? token,
}) async {
  final workerManager = WorkerManager();
  final api = _Api(workerManager);
  final escaped = <Object>[];
  late ProviderContainer container;
  // The container reports to the zone it was made in, as a host's does.
  runZonedGuarded(() {
    container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        preferredBackendProvider.overrideWith(_Preferred.new),
        isAuthenticatedProvider2.overrideWithValue(true),
        isAuthLoadingProvider2.overrideWithValue(false),
        authStatusProvider.overrideWithValue(AuthStatus.authenticated),
        authTokenProvider3.overrideWith((_) => token?.call() ?? 'token'),
        activeServerProvider.overrideWith((ref) async => _server),
        apiServiceProvider.overrideWithValue(api),
        optimizedStorageServiceProvider.overrideWithValue(_Storage(cached)),
        hermesConfigProvider.overrideWith(() => _Hermes(hermes)),
        directModelDiscoveryProvider.overrideWith(_Discovery.new),
      ],
    );
  }, (error, _) => escaped.add(error));
  addTearDown(() {
    container.dispose();
    api.dispose();
    workerManager.dispose();
  });
  await container.read(activeServerProvider.future);

  return (container, api, escaped);
}

void main() {
  for (final row
      in (modelCatalog['refresh'] as List).cast<Map<String, dynamic>>()) {
    test('model catalog / ${row['case']}', () async {
      final (container, api, escaped) = await _setup(
        hermes: false,
        cached: cachedCatalog,
      );
      api.status = row['status'] as int?;
      if (row['response'] case final List response) {
        api.response = catalogRows(response);
      } else if (api.status == null) {
        expect(row['failure'], 'connection');
      }
      final initial = await container.read(modelsProvider.future);
      expect(initial.map((m) => m.id), modelCatalog['visible']);
      await api.started.future;
      await container.pump();
      Iterable<String> visible() =>
          container.read(modelsProvider).requireValue.map((m) => m.id);
      expect(visible(), row['after']);
      api.response = catalogRows(row['retry'] as List);
      final notifier = container.read(modelsProvider.notifier);
      await Future.wait([notifier.retryAfterPull(), notifier.retryAfterPull()]);
      await notifier.retryAfterPull();
      expect(visible(), row['final']);
      expect(api.calls, row['calls']);
      expect(escaped, isEmpty);
    });
  }

  test('a change of session retires a failed catalog read', () async {
    var token = 'first';
    final (container, api, _) = await _setup(hermes: true, token: () => token);
    await container.read(modelsProvider.future);
    await api.started.future;
    await container.pump();
    token = 'second';
    container.invalidate(authTokenProvider3);
    await container.read(modelsProvider.notifier).retryAfterPull();
    check(api.calls).equals(1);
  });

  for (final (hermes, status) in [
    (false, null),
    (true, null),
    (true, 503),
    (true, 403),
  ]) {
    test(
      'catalog recovery with Hermes enabled=$hermes and status=$status',
      () async {
        final (container, api, escaped) = await _setup(hermes: hermes);
        api.status = status;
        // As a headless host reads it: a listener held for the read only.
        final subscription = container.listen<Future<List<Model>>>(
          modelsProvider.future,
          (_, _) {},
        );
        final List<Model> models;
        try {
          models = await subscription.read();
        } finally {
          subscription.close();
        }
        check(models.first.id).equals(_cached.id);
        check(models.length).equals(hermes ? 2 : 1);

        // The refresh behind the cached list runs and fails.
        await api.started.future;
        await container.pump();
        check(escaped).isEmpty();
        final notifier = container.read(modelsProvider.notifier);
        if (status == 403) {
          await notifier.retryAfterPull();
          check(api.calls).equals(1);
          check(container.read(modelsProvider).value!.contains(_cached))
              .isFalse();
          return;
        }
        check(container.read(modelsProvider).value)
            .isNotNull()
            .deepEquals(models);
        const fresh = Model(id: 'new', name: 'Fresh');
        api.response = const [fresh];
        await Future.wait([
          notifier.retryAfterPull(),
          notifier.retryAfterPull(),
        ]);
        check(container.read(modelsProvider).requireValue.first).equals(fresh);
        await notifier.retryAfterPull();
        check(api.calls).equals(2);

        // A successful empty list is authoritative.
        api.response = const [];
        await notifier.refresh();
        check(container.read(modelsProvider).requireValue.contains(fresh))
            .isFalse();
      },
    );
  }
}
