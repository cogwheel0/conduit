import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';

void _addOwnedApiCleanup(
  ProviderContainer container,
  ApiService api,
  WorkerManager workerManager,
) {
  addTearDown(() {
    container.dispose();
    api.dispose();
    workerManager.dispose();
  });
}

const _modelsServer = ServerConfig(
  id: 'models-test',
  name: 'Models test',
  url: 'https://openwebui.example',
);

/// A [HermesConfigController] stand-in yielding a fixed config without touching
/// shared preferences or secure storage.
class _FakeHermesConfigController extends HermesConfigController {
  _FakeHermesConfigController(this._config);

  final HermesConfig _config;

  @override
  HermesConfig build() => _config;
}

/// `defaultModelProvider` reads the storage service at the top but never calls a
/// method on it before the Hermes-only branch returns, so an empty fake is fine.
class _FakeOptimizedStorageService extends Fake
    implements OptimizedStorageService {
  @override
  Future<List<Model>> getLocalModels() async => const <Model>[];

  @override
  Future<void> saveLocalModels(List<Model> models) async {}

  @override
  Future<Model?> getLocalDefaultModel() async => null;

  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}
}

class _MutableHermesConfigController extends HermesConfigController {
  _MutableHermesConfigController(this._initial);

  final HermesConfig _initial;

  @override
  HermesConfig build() => _initial;

  void setConfig(HermesConfig config) => state = config;
}

class _MutableReviewerMode extends ReviewerMode {
  @override
  bool build() => false;

  @override
  Future<void> setEnabled(bool enabled) async => state = enabled;
}

class _MutableModels extends Models {
  @override
  Future<List<Model>> build() async => const [];

  void publish(List<Model> models) => state = AsyncData(models);
}

class _PendingInitialAuthStateManager extends AuthStateManager {
  _PendingInitialAuthStateManager(this._result, this.started);

  final Future<AuthState> _result;
  final Completer<void> started;

  @override
  Future<AuthState> build() {
    if (!started.isCompleted) started.complete();
    return _result;
  }
}

class _PendingDirectDiscovery extends DirectModelDiscoveryController {
  _PendingDirectDiscovery(this._result, this.started);

  final Future<DirectModelDiscoveryState> _result;
  final Completer<void> started;

  @override
  Future<DirectModelDiscoveryState> build() {
    if (!started.isCompleted) started.complete();
    return _result;
  }

  @override
  Future<void> refresh() async {}
}

class _FakePreferredBackendController extends PreferredBackendController {
  _FakePreferredBackendController(this._backend);

  final PreferredBackend _backend;

  @override
  PreferredBackend build() => _backend;
}

class _ModelsApiService extends ApiService {
  _ModelsApiService(this.workerManager, {this.responseGate})
    : super(serverConfig: _modelsServer, workerManager: workerManager);

  final WorkerManager workerManager;
  final Completer<void>? responseGate;
  final Completer<void> getModelsStarted = Completer<void>();
  int getModelsCalls = 0;
  bool fail = false;

  @override
  Future<List<Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    getModelsCalls += 1;
    if (!getModelsStarted.isCompleted) getModelsStarted.complete();
    await responseGate?.future;
    if (fail) throw StateError('temporary models outage');
    return const <Model>[Model(id: 'owui-model', name: 'OpenWebUI model')];
  }
}

class _PendingDefaultModelApi extends ApiService {
  _PendingDefaultModelApi(this.workerManager, this._defaultModel, this.started)
    : super(serverConfig: _modelsServer, workerManager: workerManager);

  final WorkerManager workerManager;
  final Future<String?> _defaultModel;
  final Completer<void> started;

  @override
  Future<String?> getDefaultModel() {
    if (!started.isCompleted) started.complete();
    return _defaultModel;
  }

  @override
  Future<List<Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) async => const [Model(id: 'owui/stale', name: 'Stale OpenWebUI model')];
}

class _UnreachableDefaultApi extends ApiService {
  _UnreachableDefaultApi(this.workerManager)
    : super(serverConfig: _modelsServer, workerManager: workerManager);

  final WorkerManager workerManager;

  @override
  Future<String?> getDefaultModel() async =>
      throw StateError('proxy session expired');
}

class _FixedModels extends Models {
  _FixedModels(this.models);

  final List<Model> models;

  @override
  Future<List<Model>> build() async => models;
}

class _PendingModels extends Models {
  _PendingModels(this.models, {this.started});

  final Future<List<Model>> models;
  final Completer<void>? started;

  @override
  Future<List<Model>> build() {
    final started = this.started;
    if (started != null && !started.isCompleted) started.complete();
    return models;
  }
}

class _InvalidatedModels extends Models {
  _InvalidatedModels(this.firstBuild, this.firstBuildStarted);

  final Completer<List<Model>> firstBuild;
  final Completer<void> firstBuildStarted;
  int builds = 0;

  @override
  Future<List<Model>> build() {
    builds += 1;
    if (builds == 1) {
      firstBuildStarted.complete();
      return firstBuild.future;
    }
    return Future<List<Model>>.value(const [
      Model(id: 'owui-model', name: 'OpenWebUI model'),
    ]);
  }
}

const _usableHermes = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example/v1',
  apiKey: 'secret-key',
);

const _incompleteHermes = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example/v1',
);

const _usableDesktopHermes = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example',
  mode: HermesBackendMode.desktopGateway,
);

class _GatewayEpoch extends Notifier<int> {
  @override
  int build() => 0;

  void bump() => state++;
}

final _gatewayEpochProvider = NotifierProvider<_GatewayEpoch, int>(
  _GatewayEpoch.new,
);

/// The models listed once the Desktop gateway's list has arrived and joined
/// them: it is not waited for.
Future<List<Model>> _modelsWithDesktopList(ProviderContainer container) async {
  await container.read(modelsProvider.future);
  await container.read(hermesDesktopModelsProvider.future);
  await Future<void>.delayed(Duration.zero);
  return container.read(modelsProvider).requireValue;
}

/// A signed-in Open WebUI account beside a usable Desktop gateway whose
/// model list [gatewayModels] answers.
ProviderContainer _openWebUiWithDesktopGateway(
  Future<List<Model>> Function(Ref ref) gatewayModels, {
  List<Override> overrides = const [],
}) {
  final workerManager = WorkerManager();
  final api = _ModelsApiService(workerManager);
  final container = ProviderContainer(
    overrides: [
      reviewerModeProvider.overrideWithValue(false),
      isAuthenticatedProvider2.overrideWithValue(true),
      apiServiceProvider.overrideWithValue(api),
      optimizedStorageServiceProvider.overrideWithValue(
        _FakeOptimizedStorageService(),
      ),
      hermesConfigProvider.overrideWith(
        () => _FakeHermesConfigController(_usableDesktopHermes),
      ),
      hermesDesktopModelsProvider.overrideWith(gatewayModels),
      ...overrides,
    ],
  );
  _addOwnedApiCleanup(container, api, workerManager);
  return container;
}

void main() {
  group('Hermes model surfacing without an OWUI server', () {
    test('late model availability retries startup auto-selection', () async {
      const model = Model(id: 'late-model', name: 'Late model');
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(true),
          modelsProvider.overrideWith(_MutableModels.new),
          optimizedStorageServiceProvider.overrideWithValue(
            _FakeOptimizedStorageService(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final autoSelection = container.listen<void>(
        defaultModelAutoSelectionProvider,
        (_, _) {},
      );
      addTearDown(autoSelection.close);

      check(await container.read(defaultModelProvider.future)).isNull();
      (container.read(modelsProvider.notifier) as _MutableModels).publish(
        const [model],
      );
      await Future<void>.delayed(Duration.zero);

      check(container.read(selectedModelProvider)).identicalTo(model);
    });

    test('synthetic model requires a usable Hermes connection', () {
      const remote = <Model>[Model(id: 'safe', name: 'Safe')];

      final incomplete = appendHermesModelIfUsable(
        remote,
        hermesUsable: _incompleteHermes.isUsable,
      );
      check(incomplete).length.equals(1);
      check(incomplete.any(isHermesModel)).isFalse();

      final usable = appendHermesModelIfUsable(
        remote,
        hermesUsable: _usableHermes.isUsable,
      );
      check(usable).length.equals(2);
      check(usable.any(isHermesModel)).isTrue();
    });

    test('Desktop discovery keeps the default and discovered models', () {
      final configured = hermesDesktopModel(
        modelId: 'gpt-5.6-sol',
        name: 'gpt-5.6-sol',
        provider: 'azure-foundry',
      );

      final models = appendHermesModelIfUsable(
        const [Model(id: 'owui-model', name: 'OpenWebUI model')],
        hermesUsable: true,
        hermesModels: [configured],
      );

      check(models.where(isHermesModel)).length.equals(2);
      check(models[1].name).equals('Hermes Agent');
      check(models[1].metadata?['hermesConfiguredDefault']).equals(true);
      check(models[2]).identicalTo(configured);
      check(configured.metadata?['hermesConfiguredDefault']).equals(false);
    });

    test('modelsProvider includes Desktop default and discovery', () async {
      final discovered = hermesDesktopModel(
        modelId: 'gpt-5.6-sol',
        name: 'gpt-5.6-sol',
        provider: 'azure-foundry',
      );
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          isAuthenticatedProvider2.overrideWithValue(false),
          optimizedStorageServiceProvider.overrideWithValue(
            _FakeOptimizedStorageService(),
          ),
          hermesConfigProvider.overrideWith(
            () => _FakeHermesConfigController(_usableDesktopHermes),
          ),
          hermesDesktopModelsProvider.overrideWith((_) async => [discovered]),
        ],
      );
      addTearDown(container.dispose);

      final models = await _modelsWithDesktopList(container);

      check(models).length.equals(2);
      check(models.first.name).equals('Hermes Agent');
      check(models.last).identicalTo(discovered);
    });

    test('switching to Responses removes cached Desktop models', () async {
      final discovered = hermesDesktopModel(
        modelId: 'gpt-5.6-sol',
        name: 'gpt-5.6-sol',
        provider: 'azure-foundry',
      );
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          isAuthenticatedProvider2.overrideWithValue(false),
          optimizedStorageServiceProvider.overrideWithValue(
            _FakeOptimizedStorageService(),
          ),
          hermesConfigProvider.overrideWith(
            () => _MutableHermesConfigController(_usableDesktopHermes),
          ),
          hermesDesktopModelsProvider.overrideWith((_) async => [discovered]),
        ],
      );
      addTearDown(container.dispose);

      check(await _modelsWithDesktopList(container)).length.equals(2);
      container.read(selectedModelProvider.notifier).set(discovered);
      container.read(isManualModelSelectionProvider.notifier).set(true);

      (container.read(
        hermesConfigProvider.notifier,
      ) as _MutableHermesConfigController).setConfig(_usableHermes);
      final responsesModels = await container.read(modelsProvider.future);
      await Future<void>.delayed(Duration.zero);

      check(responsesModels).length.equals(1);
      check(responsesModels.single.id).equals(kHermesDefaultModelId);
      check(container.read(selectedModelProvider)?.id)
          .equals(kHermesDefaultModelId);
    });

    test('refresh reloads Desktop model discovery', () async {
      final first = hermesDesktopModel(
        modelId: 'first',
        name: 'First',
        provider: 'provider',
      );
      var discovered = first;
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          isAuthenticatedProvider2.overrideWithValue(false),
          optimizedStorageServiceProvider.overrideWithValue(
            _FakeOptimizedStorageService(),
          ),
          hermesConfigProvider.overrideWith(
            () => _FakeHermesConfigController(_usableDesktopHermes),
          ),
          hermesDesktopModelsProvider.overrideWith((_) async => [discovered]),
        ],
      );
      addTearDown(container.dispose);

      check(
        (await _modelsWithDesktopList(container))
            .any((model) => identical(model, first)),
      ).isTrue();

      final second = hermesDesktopModel(
        modelId: 'second',
        name: 'Second',
        provider: 'provider',
      );
      discovered = second;
      await container.read(modelsProvider.notifier).refresh();

      final refreshed = await _modelsWithDesktopList(container);
      check(refreshed.any((model) => identical(model, second))).isTrue();
      check(refreshed.any((model) => identical(model, first))).isFalse();
    });

    test('fast tier stays distinct from model capability', () {
      check(hermesFastTierSelection(supported: true, selected: false))
          .equals(false);
      check(hermesFastTierSelection(supported: true, selected: true))
          .equals(true);
      check(hermesFastTierSelection(supported: false, selected: true)).isNull();
    });

    test('malicious server default cannot claim Hermes routing', () {
      const remote = [
        Model(id: '${kHermesModelIdPrefix}shadow', name: 'Looks like GPT'),
        Model(id: 'safe', name: 'Safe'),
      ];

      final selected = resolveSafeRemoteDefaultModel(
        remote,
        '${kHermesModelIdPrefix}shadow',
      );
      check(selected).isNotNull().has((m) => m.id, 'id').equals('safe');
      check(isHermesModel(selected!)).isFalse();
    });

    test('modelsProvider surfaces only the synthetic Hermes model', () async {
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          isAuthenticatedProvider2.overrideWithValue(false),
          hermesConfigProvider.overrideWith(
            () => _FakeHermesConfigController(_usableHermes),
          ),
        ],
      );
      addTearDown(container.dispose);

      final models = await container.read(modelsProvider.future);
      check(models).length.equals(1);
      check(isHermesModel(models.first)).isTrue();
    });

    test(
      'refresh preserves the synthetic model while unauthenticated',
      () async {
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            isAuthenticatedProvider2.overrideWithValue(false),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_usableHermes),
            ),
          ],
        );
        addTearDown(container.dispose);

        await container.read(modelsProvider.future);
        await container.read(modelsProvider.notifier).refresh();

        final models = container.read(modelsProvider).requireValue;
        check(models).length.equals(1);
        check(isHermesModel(models.single)).isTrue();
      },
    );

    test(
      'authenticated build preserves Hermes while the api is unavailable',
      () async {
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            isAuthenticatedProvider2.overrideWithValue(true),
            apiServiceProvider.overrideWithValue(null),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_usableHermes),
            ),
          ],
        );
        addTearDown(container.dispose);

        final models = await container.read(modelsProvider.future);

        check(models).length.equals(1);
        check(isHermesModel(models.single)).isTrue();
      },
    );

    test(
      'authenticated refresh preserves Hermes while the api is unavailable',
      () async {
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            isAuthenticatedProvider2.overrideWithValue(true),
            apiServiceProvider.overrideWithValue(null),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_usableHermes),
            ),
          ],
        );
        addTearDown(container.dispose);

        await container.read(modelsProvider.future);
        await container.read(modelsProvider.notifier).refresh();

        final models = container.read(modelsProvider).requireValue;
        check(models).length.equals(1);
        check(isHermesModel(models.single)).isTrue();
      },
    );

    test(
      'active server reload does not retire an in-flight models future',
      () async {
        final workerManager = WorkerManager();
        final responseGate = Completer<void>();
        final reloadGate = Completer<ServerConfig?>();
        final reloadStarted = Completer<void>();
        final api = _ModelsApiService(
          workerManager,
          responseGate: responseGate,
        );
        var activeServerBuilds = 0;
        addTearDown(() {
          if (!responseGate.isCompleted) responseGate.complete();
          if (!reloadGate.isCompleted) reloadGate.complete(_modelsServer);
        });
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            isAuthenticatedProvider2.overrideWithValue(true),
            activeServerProvider.overrideWith((_) {
              activeServerBuilds += 1;
              if (activeServerBuilds == 1) return _modelsServer;
              if (!reloadStarted.isCompleted) reloadStarted.complete();
              return reloadGate.future;
            }),
            apiServiceProvider.overrideWithValue(api),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_incompleteHermes),
            ),
          ],
        );
        _addOwnedApiCleanup(container, api, workerManager);

        check(await container.read(activeServerProvider.future))
            .equals(_modelsServer);
        final pendingModels = container.read(modelsProvider.future);
        await api.getModelsStarted.future;

        container.invalidate(activeServerProvider);
        await reloadStarted.future;

        final reloadingServer = container.read(activeServerProvider);
        check(reloadingServer.isLoading).isTrue();
        check(reloadingServer.value?.id).equals(_modelsServer.id);

        responseGate.complete();
        final models = await pendingModels;

        check(models.map((model) => model.id).toList())
            .deepEquals(<String>['owui-model']);
        check(api.getModelsCalls).equals(1);
      },
    );

    test(
      'defaultModelProvider auto-selects Hermes when there is no api',
      () async {
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            isAuthenticatedProvider2.overrideWithValue(false),
            apiServiceProvider.overrideWithValue(null),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_usableHermes),
            ),
          ],
        );
        addTearDown(container.dispose);

        final model = await container.read(defaultModelProvider.future);
        check(model).isNotNull();
        check(isHermesModel(model!)).isTrue();

        // The auto-select wrote through to the selected-model provider.
        final selected = container.read(selectedModelProvider);
        check(selected).isNotNull();
        check(isHermesModel(selected!)).isTrue();
      },
    );

    test(
      'default model survives account certification invalidating models',
      () async {
        final firstBuild = Completer<List<Model>>();
        final firstBuildStarted = Completer<void>();
        final models = _InvalidatedModels(firstBuild, firstBuildStarted);
        final workerManager = WorkerManager();
        final api = _ModelsApiService(workerManager);
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            preferredBackendProvider.overrideWith(
              () => _FakePreferredBackendController(PreferredBackend.owui),
            ),
            isAuthenticatedProvider2.overrideWithValue(true),
            isAuthLoadingProvider2.overrideWithValue(false),
            authStatusProvider.overrideWithValue(AuthStatus.authenticated),
            authTokenProvider3.overrideWithValue('token'),
            activeServerProvider.overrideWith((ref) async => _modelsServer),
            apiServiceProvider.overrideWithValue(api),
            appSettingsProvider.overrideWithValue(
              const AppSettings(defaultModel: 'owui-model'),
            ),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_incompleteHermes),
            ),
            modelsProvider.overrideWith(() => models),
          ],
        );
        _addOwnedApiCleanup(container, api, workerManager);
        addTearDown(() {
          if (!firstBuild.isCompleted) firstBuild.complete(const []);
        });
        await container.read(activeServerProvider.future);

        final autoSelection = container.listen<void>(
          defaultModelAutoSelectionProvider,
          (previous, next) {},
          fireImmediately: true,
        );
        addTearDown(autoSelection.close);
        final pendingDefault = container.read(defaultModelProvider.future);
        await firstBuildStarted.future;
        container.invalidate(modelsProvider);
        await Future<void>.delayed(Duration.zero);
        check(models.builds).equals(2);

        final selected = await pendingDefault.timeout(
          const Duration(seconds: 5),
        );
        check(selected)
            .isNotNull()
            .has((model) => model.id, 'id')
            .equals('owui-model');
        check(container.read(selectedModelProvider)).identicalTo(selected);
      },
    );

    // when an Open WebUI account's models fail to load (the login proxy
    // expired its cookie), the fallback picked the first remaining model, an
    // on-device or Direct one the user never chose for this account.
    test(
      'an Open WebUI account without models does not fall back to local ones',
      () async {
        final local = DirectModelRegistry().replaceProfileModels(
          DirectConnectionProfile(
            id: 'local-profile',
            name: 'On device',
            adapterKey: 'ollama',
            baseUrl: 'http://localhost:11434',
          ),
          [DirectRemoteModel(id: 'local-model')],
        ).single;
        final workerManager = WorkerManager();
        final api = _UnreachableDefaultApi(workerManager);
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            preferredBackendProvider.overrideWith(
              () => _FakePreferredBackendController(PreferredBackend.owui),
            ),
            isAuthenticatedProvider2.overrideWithValue(true),
            isAuthLoadingProvider2.overrideWithValue(false),
            authStatusProvider.overrideWithValue(AuthStatus.authenticated),
            authTokenProvider3.overrideWithValue('token'),
            activeServerProvider.overrideWith((ref) async => _modelsServer),
            apiServiceProvider.overrideWithValue(api),
            appSettingsProvider.overrideWithValue(const AppSettings()),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_usableHermes),
            ),
            modelsProvider.overrideWith(
              () => _FixedModels([local, hermesSyntheticModel()]),
            ),
          ],
        );
        _addOwnedApiCleanup(container, api, workerManager);
        await container.read(activeServerProvider.future);

        check(await container.read(defaultModelProvider.future)).isNull();
        check(container.read(selectedModelProvider)).isNull();
      },
    );

    test('a missing Open WebUI model is replaced only by another one', () {
      final local = DirectModelRegistry().replaceProfileModels(
        DirectConnectionProfile(
          id: 'local-profile',
          name: 'On device',
          adapterKey: 'ollama',
          baseUrl: 'http://localhost:11434',
        ),
        [DirectRemoteModel(id: 'local-model')],
      ).single;
      const missing = Model(id: 'owui-gone', name: 'Gone');
      const other = Model(id: 'owui-other', name: 'Other');

      check(
        replacementForUnavailableLocalModel(
          models: [local, hermesSyntheticModel()],
          current: missing,
        ),
      ).isNull();
      check(
        replacementForUnavailableLocalModel(
          models: [local, other],
          current: missing,
        ),
      ).identicalTo(other);
    });

    test(
      'authenticated default still selects Hermes when the api is unavailable',
      () async {
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            isAuthenticatedProvider2.overrideWithValue(true),
            apiServiceProvider.overrideWithValue(null),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_usableHermes),
            ),
          ],
        );
        addTearDown(container.dispose);

        final model = await container.read(defaultModelProvider.future);

        check(model).isNotNull();
        check(isHermesModel(model!)).isTrue();
        check(container.read(selectedModelProvider)).identicalTo(model);
      },
    );

    test(
      'default model stops safely when disposed during Hermes model loading',
      () async {
        final modelsCompleter = Completer<List<Model>>();
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            apiServiceProvider.overrideWithValue(null),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_usableHermes),
            ),
            modelsProvider.overrideWith(
              () => _PendingModels(modelsCompleter.future),
            ),
          ],
        );

        final pendingDefault = container.read(defaultModelProvider.future);
        container.dispose();
        modelsCompleter.complete(<Model>[hermesSyntheticModel()]);

        check(await pendingDefault).isNull();
      },
    );

    test('default model reacts when Hermes becomes usable', () async {
      final hermesController = _MutableHermesConfigController(
        _incompleteHermes,
      );
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          isAuthenticatedProvider2.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(null),
          optimizedStorageServiceProvider.overrideWithValue(
            _FakeOptimizedStorageService(),
          ),
          hermesConfigProvider.overrideWith(() => hermesController),
        ],
      );
      addTearDown(container.dispose);

      check(await container.read(defaultModelProvider.future)).isNull();

      hermesController.setConfig(_usableHermes);
      final model = await container.read(defaultModelProvider.future);

      check(model).isNotNull();
      check(isHermesModel(model!)).isTrue();
    });

    test('default model follows a switch while resolving', () async {
      final hermesController = _MutableHermesConfigController(
        _usableHermes.copyWith(
          connectionId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
          name: 'Alpha',
        ),
      );
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          preferredBackendProvider.overrideWith(
            () => _FakePreferredBackendController(PreferredBackend.hermes),
          ),
          isAuthenticatedProvider2.overrideWithValue(false),
          isAuthLoadingProvider2.overrideWithValue(false),
          authStatusProvider.overrideWithValue(AuthStatus.unauthenticated),
          apiServiceProvider.overrideWithValue(null),
          optimizedStorageServiceProvider.overrideWithValue(
            _FakeOptimizedStorageService(),
          ),
          hermesConfigProvider.overrideWith(() => hermesController),
        ],
      );
      addTearDown(container.dispose);
      // Let startup reconciliation settle, then clear the selection: with
      // nothing selected, no selection follows the switch below.
      container.read(selectedModelProvider);
      await pumpEventQueue();
      container.read(selectedModelProvider.notifier).set(null);

      final pendingDefault = container.read(defaultModelProvider.future);
      hermesController.setConfig(
        _usableHermes.copyWith(
          connectionId: 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
          name: 'Beta',
        ),
      );
      await pendingDefault;

      check(container.read(selectedModelProvider))
          .isNotNull()
          .has((model) => model.name, 'name')
          .equals('Beta');
    });

    test('default model reacts when reviewer mode is enabled', () async {
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWith(_MutableReviewerMode.new),
          isAuthenticatedProvider2.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(null),
          optimizedStorageServiceProvider.overrideWithValue(
            _FakeOptimizedStorageService(),
          ),
          hermesConfigProvider.overrideWith(
            () => _FakeHermesConfigController(_incompleteHermes),
          ),
        ],
      );
      addTearDown(container.dispose);

      check(await container.read(defaultModelProvider.future)).isNull();

      await container.read(reviewerModeProvider.notifier).setEnabled(true);
      final reviewerDefault = await container.read(defaultModelProvider.future);

      check(reviewerDefault).isNotNull();
      check(reviewerDefault!.id).equals('demo/gemma-2-mini');
    });

    test(
      'reviewer enable during Hermes handoff resolves reviewer model',
      () async {
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWith(_MutableReviewerMode.new),
            preferredBackendProvider.overrideWith(
              () => _FakePreferredBackendController(PreferredBackend.hermes),
            ),
            isAuthenticatedProvider2.overrideWithValue(false),
            isAuthLoadingProvider2.overrideWithValue(false),
            authStatusProvider.overrideWithValue(AuthStatus.unauthenticated),
            apiServiceProvider.overrideWithValue(null),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_usableHermes),
            ),
          ],
        );
        addTearDown(container.dispose);

        final pendingDefault = container.read(defaultModelProvider.future);
        var defaultSettled = false;
        unawaited(
          pendingDefault.then<void>((_) {
            defaultSettled = true;
          }),
        );
        // The Hermes fast path deliberately yields before publishing its local
        // model. Enter that real in-flight handoff before changing universes;
        // otherwise this can pass as a simple reviewer-first resolution test.
        await Future<void>.microtask(() {});
        check(defaultSettled).isFalse();
        await container.read(reviewerModeProvider.notifier).setEnabled(true);

        final resolved = await pendingDefault.timeout(
          const Duration(seconds: 5),
        );
        check(resolved)
            .isNotNull()
            .has((model) => model.id, 'id')
            .equals('demo/gemma-2-mini');
        check(container.read(selectedModelProvider)).identicalTo(resolved);
      },
    );

    test(
      'reviewer enable during final Hermes publish is re-resolved',
      () async {
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWith(_MutableReviewerMode.new),
            preferredBackendProvider.overrideWith(
              () => _FakePreferredBackendController(PreferredBackend.hermes),
            ),
            isAuthenticatedProvider2.overrideWithValue(false),
            isAuthLoadingProvider2.overrideWithValue(false),
            authStatusProvider.overrideWithValue(AuthStatus.unauthenticated),
            apiServiceProvider.overrideWithValue(null),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_usableHermes),
            ),
          ],
        );
        addTearDown(container.dispose);
        final selectionSub = container.listen<Model?>(selectedModelProvider, (
          previous,
          next,
        ) {
          if (next != null && isHermesModel(next)) {
            unawaited(
              container.read(reviewerModeProvider.notifier).setEnabled(true),
            );
          }
        });
        addTearDown(selectionSub.close);
        container.read(selectedModelProvider.notifier).clear();

        final resolved = await container
            .read(defaultModelProvider.future)
            .timeout(const Duration(seconds: 5));

        check(resolved)
            .isNotNull()
            .has((model) => model.id, 'id')
            .equals('demo/gemma-2-mini');
        check(container.read(selectedModelProvider)).identicalTo(resolved);
      },
    );

    test(
      'reviewer enable during Direct discovery resolves reviewer model',
      () async {
        final discoveryResult = Completer<DirectModelDiscoveryState>();
        final discoveryStarted = Completer<void>();
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWith(_MutableReviewerMode.new),
            preferredBackendProvider.overrideWith(
              () => _FakePreferredBackendController(PreferredBackend.direct),
            ),
            isAuthenticatedProvider2.overrideWithValue(false),
            isAuthLoadingProvider2.overrideWithValue(false),
            authStatusProvider.overrideWithValue(AuthStatus.unauthenticated),
            apiServiceProvider.overrideWithValue(null),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_incompleteHermes),
            ),
            directModelDiscoveryProvider.overrideWith(
              () => _PendingDirectDiscovery(
                discoveryResult.future,
                discoveryStarted,
              ),
            ),
          ],
        );
        addTearDown(container.dispose);

        final pendingDefault = container.read(defaultModelProvider.future);
        await discoveryStarted.future;
        await container.read(reviewerModeProvider.notifier).setEnabled(true);
        discoveryResult.complete(DirectModelDiscoveryState());

        final resolved = await pendingDefault.timeout(
          const Duration(seconds: 5),
        );
        check(resolved)
            .isNotNull()
            .has((model) => model.id, 'id')
            .equals('demo/gemma-2-mini');
        check(container.read(selectedModelProvider)).identicalTo(resolved);
      },
    );

    test(
      'new manual selection wins a reviewer transition during await',
      () async {
        final discoveryResult = Completer<DirectModelDiscoveryState>();
        final discoveryStarted = Completer<void>();
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWith(_MutableReviewerMode.new),
            preferredBackendProvider.overrideWith(
              () => _FakePreferredBackendController(PreferredBackend.direct),
            ),
            isAuthenticatedProvider2.overrideWithValue(false),
            isAuthLoadingProvider2.overrideWithValue(false),
            authStatusProvider.overrideWithValue(AuthStatus.unauthenticated),
            apiServiceProvider.overrideWithValue(null),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_incompleteHermes),
            ),
            directModelDiscoveryProvider.overrideWith(
              () => _PendingDirectDiscovery(
                discoveryResult.future,
                discoveryStarted,
              ),
            ),
          ],
        );
        addTearDown(container.dispose);

        final pendingDefault = container.read(defaultModelProvider.future);
        await discoveryStarted.future;
        const manual = Model(id: 'manual/new', name: 'New manual choice');
        container.read(selectedModelProvider.notifier).set(manual);
        container.read(isManualModelSelectionProvider.notifier).set(true);
        await container.read(reviewerModeProvider.notifier).setEnabled(true);
        discoveryResult.complete(DirectModelDiscoveryState());

        check(await pendingDefault.timeout(const Duration(seconds: 5)))
            .identicalTo(manual);
        check(container.read(selectedModelProvider)).identicalTo(manual);
      },
    );

    test(
      'reviewer enable during cold auth wait resolves reviewer model',
      () async {
        final authResult = Completer<AuthState>();
        final authStarted = Completer<void>();
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWith(_MutableReviewerMode.new),
            preferredBackendProvider.overrideWith(
              () => _FakePreferredBackendController(PreferredBackend.hermes),
            ),
            authStateManagerProvider.overrideWith(
              () => _PendingInitialAuthStateManager(
                authResult.future,
                authStarted,
              ),
            ),
            apiServiceProvider.overrideWithValue(null),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_usableHermes),
            ),
          ],
        );
        addTearDown(container.dispose);

        final pendingDefault = container.read(defaultModelProvider.future);
        await authStarted.future;
        await container.read(reviewerModeProvider.notifier).setEnabled(true);
        authResult.complete(
          const AuthState(status: AuthStatus.unauthenticated),
        );

        final resolved = await pendingDefault.timeout(
          const Duration(seconds: 5),
        );
        check(resolved)
            .isNotNull()
            .has((model) => model.id, 'id')
            .equals('demo/gemma-2-mini');
        check(container.read(selectedModelProvider)).identicalTo(resolved);
      },
    );

    test(
      'reviewer enable during API default wait resolves reviewer model',
      () async {
        final workerManager = WorkerManager();
        final apiResult = Completer<String?>();
        final apiStarted = Completer<void>();
        final api = _PendingDefaultModelApi(
          workerManager,
          apiResult.future,
          apiStarted,
        );
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWith(_MutableReviewerMode.new),
            preferredBackendProvider.overrideWith(
              () => _FakePreferredBackendController(PreferredBackend.owui),
            ),
            isAuthenticatedProvider2.overrideWithValue(true),
            isAuthLoadingProvider2.overrideWithValue(false),
            authStatusProvider.overrideWithValue(AuthStatus.authenticated),
            authTokenProvider3.overrideWithValue('token'),
            activeServerProvider.overrideWith((ref) async => _modelsServer),
            apiServiceProvider.overrideWithValue(api),
            appSettingsProvider.overrideWithValue(
              const AppSettings(defaultModel: ''),
            ),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_incompleteHermes),
            ),
          ],
        );
        _addOwnedApiCleanup(container, api, workerManager);
        await container.read(activeServerProvider.future);

        final pendingDefault = container.read(defaultModelProvider.future);
        await apiStarted.future.timeout(const Duration(seconds: 5));
        await container.read(reviewerModeProvider.notifier).setEnabled(true);
        apiResult.complete('owui/stale');

        final resolved = await pendingDefault.timeout(
          const Duration(seconds: 5),
        );
        check(resolved)
            .isNotNull()
            .has((model) => model.id, 'id')
            .equals('demo/gemma-2-mini');
        check(container.read(selectedModelProvider)).identicalTo(resolved);
      },
    );

    test(
      'reviewer on-off-on flap restarts the recursive off resolution',
      () async {
        const reviewerModel = Model(
          id: 'demo/reviewer-final',
          name: 'Reviewer final',
        );
        final reviewerModels = Completer<List<Model>>();
        final reviewerModelsStarted = Completer<void>();
        final workerManager = WorkerManager();
        final apiResult = Completer<String?>();
        final apiStarted = Completer<void>();
        final api = _PendingDefaultModelApi(
          workerManager,
          apiResult.future,
          apiStarted,
        );
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWith(_MutableReviewerMode.new),
            preferredBackendProvider.overrideWith(
              () => _FakePreferredBackendController(PreferredBackend.owui),
            ),
            isAuthenticatedProvider2.overrideWithValue(true),
            isAuthLoadingProvider2.overrideWithValue(false),
            authStatusProvider.overrideWithValue(AuthStatus.authenticated),
            authTokenProvider3.overrideWithValue('token'),
            activeServerProvider.overrideWith((ref) async => _modelsServer),
            apiServiceProvider.overrideWithValue(api),
            appSettingsProvider.overrideWithValue(
              const AppSettings(defaultModel: ''),
            ),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_incompleteHermes),
            ),
            modelsProvider.overrideWith(
              () => _PendingModels(
                reviewerModels.future,
                started: reviewerModelsStarted,
              ),
            ),
          ],
        );
        _addOwnedApiCleanup(container, api, workerManager);
        await container.read(activeServerProvider.future);
        await container.read(reviewerModeProvider.notifier).setEnabled(true);

        final pendingDefault = container.read(defaultModelProvider.future);
        await reviewerModelsStarted.future;
        await container.read(reviewerModeProvider.notifier).setEnabled(false);
        reviewerModels.complete(const <Model>[reviewerModel]);

        await apiStarted.future.timeout(const Duration(seconds: 5));
        await container.read(reviewerModeProvider.notifier).setEnabled(true);
        apiResult.complete('owui/stale');

        check(await pendingDefault.timeout(const Duration(seconds: 5)))
            .identicalTo(reviewerModel);
        check(container.read(selectedModelProvider)).identicalTo(reviewerModel);
      },
    );

    test('reviewer-off during model load resolves usable Hermes on the same future', () async {
      final modelsCompleter = Completer<List<Model>>();
      final modelsStarted = Completer<void>();
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWith(_MutableReviewerMode.new),
          preferredBackendProvider.overrideWith(
            () => _FakePreferredBackendController(PreferredBackend.hermes),
          ),
          isAuthenticatedProvider2.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(null),
          optimizedStorageServiceProvider.overrideWithValue(
            _FakeOptimizedStorageService(),
          ),
          hermesConfigProvider.overrideWith(
            () => _FakeHermesConfigController(_usableHermes),
          ),
          modelsProvider.overrideWith(
            () =>
                _PendingModels(modelsCompleter.future, started: modelsStarted),
          ),
        ],
      );
      addTearDown(container.dispose);

      await container.read(reviewerModeProvider.notifier).setEnabled(true);
      final pendingDefault = container.read(defaultModelProvider.future);
      await modelsStarted.future;

      await container.read(reviewerModeProvider.notifier).setEnabled(false);
      modelsCompleter.complete(const <Model>[
        Model(id: 'demo/stale', name: 'Stale reviewer model'),
      ]);

      final resolved = await pendingDefault;
      check(resolved).isNotNull();
      check(isHermesModel(resolved!)).isTrue();
      check(container.read(selectedModelProvider)).identicalTo(resolved);
    });

    test(
      'reviewer default preserves a manual selection made during model load',
      () async {
        final modelsCompleter = Completer<List<Model>>();
        final modelsStarted = Completer<void>();
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWith(_MutableReviewerMode.new),
            isAuthenticatedProvider2.overrideWithValue(false),
            apiServiceProvider.overrideWithValue(null),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_incompleteHermes),
            ),
            modelsProvider.overrideWith(
              () => _PendingModels(
                modelsCompleter.future,
                started: modelsStarted,
              ),
            ),
          ],
        );
        addTearDown(container.dispose);

        await container.read(reviewerModeProvider.notifier).setEnabled(true);
        final pendingDefault = container.read(defaultModelProvider.future);
        await modelsStarted.future;

        const manual = Model(id: 'manual/current', name: 'Manual selection');
        container.read(selectedModelProvider.notifier).set(manual);
        container.read(isManualModelSelectionProvider.notifier).set(true);
        modelsCompleter.complete(const <Model>[
          Model(id: 'demo/stale', name: 'Stale reviewer model'),
        ]);

        check(await pendingDefault).identicalTo(manual);
        check(container.read(selectedModelProvider)).identicalTo(manual);
      },
    );

    test(
      'unauthenticated rebuild clears a selected Hermes model when unusable',
      () async {
        final hermesController = _MutableHermesConfigController(_usableHermes);
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            isAuthenticatedProvider2.overrideWithValue(false),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(() => hermesController),
          ],
        );
        addTearDown(container.dispose);

        final initialModels = await container.read(modelsProvider.future);
        container
            .read(selectedModelProvider.notifier)
            .set(initialModels.single);
        container.read(isManualModelSelectionProvider.notifier).set(true);

        hermesController.setConfig(_incompleteHermes);
        final rebuiltModels = await container.read(modelsProvider.future);
        await Future<void>.delayed(Duration.zero);

        check(rebuiltModels).isEmpty();
        check(container.read(selectedModelProvider)).isNull();
        check(container.read(isManualModelSelectionProvider)).isFalse();
      },
    );

    test(
      'unauthenticated refresh clears a stale selected Hermes model',
      () async {
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            isAuthenticatedProvider2.overrideWithValue(false),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(
              () => _FakeHermesConfigController(_incompleteHermes),
            ),
          ],
        );
        addTearDown(container.dispose);

        await container.read(modelsProvider.future);
        container
            .read(selectedModelProvider.notifier)
            .set(hermesSyntheticModel());
        container.read(isManualModelSelectionProvider.notifier).set(true);

        await container.read(modelsProvider.notifier).refresh();

        check(container.read(selectedModelProvider)).isNull();
        check(container.read(isManualModelSelectionProvider)).isFalse();
      },
    );

    test('authenticated rebuild clears unusable Hermes selection', () async {
      final workerManager = WorkerManager();
      final api = _ModelsApiService(workerManager);
      final hermesController = _MutableHermesConfigController(_usableHermes);
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          isAuthenticatedProvider2.overrideWithValue(true),
          apiServiceProvider.overrideWithValue(api),
          optimizedStorageServiceProvider.overrideWithValue(
            _FakeOptimizedStorageService(),
          ),
          hermesConfigProvider.overrideWith(() => hermesController),
        ],
      );
      _addOwnedApiCleanup(container, api, workerManager);

      final initialModels = await container.read(modelsProvider.future);
      container
          .read(selectedModelProvider.notifier)
          .set(initialModels.firstWhere(isHermesModel));
      container.read(isManualModelSelectionProvider.notifier).set(true);

      hermesController.setConfig(_incompleteHermes);
      final rebuiltModels = await container.read(modelsProvider.future);
      await Future<void>.delayed(Duration.zero);

      check(rebuiltModels.map((model) => model.id).toList())
          .deepEquals(<String>['owui-model']);
      check(container.read(selectedModelProvider)).isNull();
      check(container.read(isManualModelSelectionProvider)).isFalse();
    });

    test(
      'failed authenticated rebuild still clears unusable Hermes selection',
      () async {
        final workerManager = WorkerManager();
        final api = _ModelsApiService(workerManager);
        final hermesController = _MutableHermesConfigController(_usableHermes);
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            isAuthenticatedProvider2.overrideWithValue(true),
            apiServiceProvider.overrideWithValue(api),
            optimizedStorageServiceProvider.overrideWithValue(
              _FakeOptimizedStorageService(),
            ),
            hermesConfigProvider.overrideWith(() => hermesController),
          ],
        );
        _addOwnedApiCleanup(container, api, workerManager);

        final initialModels = await container.read(modelsProvider.future);
        container
            .read(selectedModelProvider.notifier)
            .set(initialModels.firstWhere(isHermesModel));
        container.read(isManualModelSelectionProvider.notifier).set(true);

        api.fail = true;
        hermesController.setConfig(_incompleteHermes);
        await expectLater(
          container.read(modelsProvider.future),
          throwsA(isA<StateError>()),
        );
        await Future<void>.delayed(Duration.zero);

        check(container.read(selectedModelProvider)).isNull();
        check(container.read(isManualModelSelectionProvider)).isFalse();
      },
    );

    test('Open WebUI models and default load while the Desktop gateway answers nothing', () async {
      final gateway = Completer<List<Model>>();
      final container = _openWebUiWithDesktopGateway((_) => gateway.future);

      final models = await container.read(modelsProvider.future);
      check(models.map((model) => model.id))
          .deepEquals(['owui-model', kHermesDefaultModelId]);

      final resolved = await container.read(defaultModelProvider.future);
      check(resolved?.id).equals('owui-model');
      check(container.read(selectedModelProvider)?.id).equals('owui-model');
    });

    test('a Desktop gateway list that arrives later is merged', () async {
      final gateway = Completer<List<Model>>();
      final container = _openWebUiWithDesktopGateway((_) => gateway.future);
      await container.read(defaultModelProvider.future);

      final discovered = hermesDesktopModel(
        modelId: 'gpt-5.6-sol',
        name: 'gpt-5.6-sol',
        provider: 'azure-foundry',
      );
      gateway.complete([discovered]);
      await container.read(hermesDesktopModelsProvider.future);
      final models = await container.read(modelsProvider.future);

      check(models.map((model) => model.id))
          .deepEquals(['owui-model', kHermesDefaultModelId, discovered.id]);
      check(container.read(selectedModelProvider)?.id).equals('owui-model');
    });

    test('a failed Desktop gateway list changes nothing shown', () async {
      final gateway = Completer<List<Model>>();
      final container = _openWebUiWithDesktopGateway((_) => gateway.future);
      await container.read(defaultModelProvider.future);
      final before = await container.read(modelsProvider.future);

      gateway.completeError(StateError('connection refused'));
      await expectLater(
        container.read(hermesDesktopModelsProvider.future),
        throwsA(isA<StateError>()),
      );
      final after = await container.read(modelsProvider.future);

      check(after.map((model) => model.id))
          .deepEquals(before.map((model) => model.id));
      check(container.read(selectedModelProvider)?.id).equals('owui-model');
    });

    test(
      'a chosen Desktop model stays while the gateway list reloads',
      () async {
        final first = hermesDesktopModel(
          modelId: 'gpt-5.6-sol',
          name: 'gpt-5.6-sol',
          provider: 'azure-foundry',
        );
        final reload = Completer<List<Model>>();
        final container = _openWebUiWithDesktopGateway((ref) {
          return ref.watch(_gatewayEpochProvider) == 0
              ? Future.value([first])
              : reload.future;
        });
        await container.read(hermesDesktopModelsProvider.future);
        final models = await container.read(modelsProvider.future);
        final chosen = models.firstWhere((model) => model.id == first.id);
        container.read(selectedModelProvider.notifier).set(chosen);
        container.read(isManualModelSelectionProvider.notifier).set(true);

        container.read(_gatewayEpochProvider.notifier).bump();
        container.invalidate(modelsProvider);
        final whileLoading = await container.read(modelsProvider.future);
        await Future<void>.delayed(Duration.zero);

        check(whileLoading.map((model) => model.id))
            .not((ids) => ids.contains(first.id));
        check(container.read(selectedModelProvider)).identicalTo(chosen);

        reload.complete([
          hermesDesktopModel(
            modelId: 'gpt-5.6-sol',
            name: 'gpt-5.6-sol',
            provider: 'azure-foundry',
          ),
        ]);
        await container.read(hermesDesktopModelsProvider.future);
        await container.read(modelsProvider.future);
        await Future<void>.delayed(Duration.zero);

        check(container.read(selectedModelProvider)?.id).equals(first.id);
        check(container.read(isManualModelSelectionProvider)).isTrue();
      },
    );

    for (final fails in [false, true]) {
      test('a Direct model stays chosen when the gateway list '
          '${fails ? 'fails' : 'arrives'} before Direct discovery', () async {
        final direct = DirectModelRegistry().replaceProfileModels(
          DirectConnectionProfile(
            id: 'local-profile',
            name: 'On device',
            adapterKey: 'ollama',
            baseUrl: 'http://localhost:11434',
          ),
          [DirectRemoteModel(id: 'local-model')],
        ).single;
        final gateway = Completer<List<Model>>();
        final container = _openWebUiWithDesktopGateway(
          (_) => gateway.future,
          overrides: [
            directModelDiscoveryProvider.overrideWith(
              () => _PendingDirectDiscovery(
                Completer<DirectModelDiscoveryState>().future,
                Completer<void>(),
              ),
            ),
          ],
        );
        await container.read(modelsProvider.future);
        await Future<void>.delayed(Duration.zero);
        container.read(selectedModelProvider.notifier).set(direct);
        container.read(isManualModelSelectionProvider.notifier).set(true);

        if (fails) {
          gateway.completeError(StateError('connection refused'));
          await expectLater(
            container.read(hermesDesktopModelsProvider.future),
            throwsA(isA<StateError>()),
          );
        } else {
          gateway.complete([
            hermesDesktopModel(
              modelId: 'gpt-5.6-sol',
              name: 'gpt-5.6-sol',
              provider: 'azure-foundry',
            ),
          ]);
          await container.read(hermesDesktopModelsProvider.future);
        }
        await Future<void>.delayed(Duration.zero);

        check(container.read(selectedModelProvider)).identicalTo(direct);
        check(container.read(isManualModelSelectionProvider)).isTrue();
      });
    }

    test('a gateway list merged before a rebuild reconciles keeps the chosen Desktop model', () async {
      final first = hermesDesktopModel(
        modelId: 'gpt-5.6-sol',
        name: 'gpt-5.6-sol',
        provider: 'azure-foundry',
      );
      final reload = Completer<List<Model>>();
      final container = _openWebUiWithDesktopGateway((ref) {
        return ref.watch(_gatewayEpochProvider) == 0
            ? Future.value([first])
            : reload.future;
      });
      final models = await _modelsWithDesktopList(container);
      final chosen = models.firstWhere((model) => model.id == first.id);
      container.read(selectedModelProvider.notifier).set(chosen);
      container.read(isManualModelSelectionProvider.notifier).set(true);

      container.read(_gatewayEpochProvider.notifier).bump();
      container.invalidate(modelsProvider);
      // The rebuild lists no Desktop model and queues its reconciliation;
      // the gateway's list lands before that runs.
      await container.read(modelsProvider.future);
      reload.complete([
        hermesDesktopModel(
          modelId: 'gpt-5.6-sol',
          name: 'gpt-5.6-sol',
          provider: 'azure-foundry',
        ),
      ]);
      await container.read(hermesDesktopModelsProvider.future);
      await Future<void>.delayed(Duration.zero);

      check(container.read(selectedModelProvider)?.id).equals(first.id);
      check(container.read(isManualModelSelectionProvider)).isTrue();
    });

    test('a chosen Desktop model takes the options of a gateway list that arrives later', () async {
      final slow = hermesDesktopModel(
        modelId: 'gpt-5.6-sol',
        name: 'gpt-5.6-sol',
        provider: 'azure-foundry',
      );
      final refreshed = Completer<List<Model>>();
      final container = _openWebUiWithDesktopGateway((ref) {
        return ref.watch(_gatewayEpochProvider) == 0
            ? Future.value([slow])
            : refreshed.future;
      });
      final models = await _modelsWithDesktopList(container);
      final chosen = models.firstWhere((model) => model.id == slow.id);
      container.read(selectedModelProvider.notifier).set(chosen);
      container.read(isManualModelSelectionProvider.notifier).set(true);

      container.read(_gatewayEpochProvider.notifier).bump();
      container.read(hermesDesktopModelsProvider);
      refreshed.complete([
        hermesDesktopModel(
          modelId: 'gpt-5.6-sol',
          name: 'gpt-5.6-sol',
          provider: 'azure-foundry',
          supportsFast: true,
        ),
      ]);
      await container.read(hermesDesktopModelsProvider.future);
      await Future<void>.delayed(Duration.zero);

      final selected = container.read(selectedModelProvider);
      check(selected?.id).equals(slow.id);
      check(selected?.metadata?['hermesFast']).equals(true);
      check(container.read(isManualModelSelectionProvider)).isTrue();
    });

    test('Hermes alone selects its agent while the Desktop gateway answers nothing', () async {
      final gateway = Completer<List<Model>>();
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          preferredBackendProvider.overrideWith(
            () => _FakePreferredBackendController(PreferredBackend.hermes),
          ),
          isAuthenticatedProvider2.overrideWithValue(false),
          isAuthLoadingProvider2.overrideWithValue(false),
          authStatusProvider.overrideWithValue(AuthStatus.unauthenticated),
          apiServiceProvider.overrideWithValue(null),
          optimizedStorageServiceProvider.overrideWithValue(
            _FakeOptimizedStorageService(),
          ),
          hermesConfigProvider.overrideWith(
            () => _FakeHermesConfigController(_usableDesktopHermes),
          ),
          hermesDesktopModelsProvider.overrideWith((_) => gateway.future),
        ],
      );
      addTearDown(container.dispose);

      final resolved = await container.read(defaultModelProvider.future);
      check(resolved?.id).equals(kHermesDefaultModelId);

      final discovered = hermesDesktopModel(
        modelId: 'gpt-5.6-sol',
        name: 'gpt-5.6-sol',
        provider: 'azure-foundry',
      );
      gateway.complete([discovered]);
      await container.read(hermesDesktopModelsProvider.future);
      final models = await container.read(modelsProvider.future);

      check(models.map((model) => model.id))
          .deepEquals([kHermesDefaultModelId, discovered.id]);
      check(container.read(selectedModelProvider)?.id)
          .equals(kHermesDefaultModelId);
    });

    test('failed model refresh preserves the OpenWebUI selection', () async {
      final workerManager = WorkerManager();
      final api = _ModelsApiService(workerManager);
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          isAuthenticatedProvider2.overrideWithValue(true),
          apiServiceProvider.overrideWithValue(api),
          optimizedStorageServiceProvider.overrideWithValue(
            _FakeOptimizedStorageService(),
          ),
          hermesConfigProvider.overrideWith(
            () => _FakeHermesConfigController(_usableHermes),
          ),
        ],
      );
      _addOwnedApiCleanup(container, api, workerManager);

      final initialModels = await container.read(modelsProvider.future);
      final openWebUiModel = initialModels.firstWhere(
        (model) => model.id == 'owui-model',
      );
      container.read(selectedModelProvider.notifier).set(openWebUiModel);

      api.fail = true;
      await container.read(modelsProvider.notifier).refresh();

      check(container.read(modelsProvider).hasError).isTrue();
      check(container.read(selectedModelProvider)?.id).equals('owui-model');
    });
  });
}
