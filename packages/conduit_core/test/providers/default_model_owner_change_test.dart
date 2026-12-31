import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'model_catalog_fixture.dart';

const _server = ServerConfig(
  id: 'account',
  name: 'Home',
  url: 'https://owui.example',
);

const _serverDefault = Model(id: 'server-default', name: 'Server default');

const _remoteOnlyDefault = Model(
  id: 'remote-only-default',
  name: 'Remote-only default',
);

const _oldDefault = Model(id: 'old', name: 'Old default');

final class _Storage implements OptimizedStorageService {
  Model? cached;
  List<Model> models = const [_serverDefault, _oldDefault];

  @override
  Future<List<Model>> getLocalModels() async => models;

  @override
  Future<Model?> getLocalDefaultModel() async => cached;

  @override
  Future<void> saveLocalDefaultModel(Model? model) async {
    cached = model;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

/// The server's default arrives when the test says, the first time.
final class _DefaultModelApi extends ApiService {
  _DefaultModelApi(
    WorkerManager workerManager,
    this.firstAnswer,
    this.models, {
    this.modelsAnswer,
  }) : super(serverConfig: _server, workerManager: workerManager);

  final Future<String?> firstAnswer;
  final List<Model> models;
  final Future<List<Model>>? modelsAnswer;
  final asked = Completer<void>();
  var calls = 0;

  @override
  Future<String?> getDefaultModel({List<Model>? listed}) {
    calls++;
    if (!asked.isCompleted) asked.complete();
    return calls == 1 ? firstAnswer : Future.value(_serverDefault.id);
  }

  @override
  Future<List<Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) => modelsAnswer ?? Future.value(models);
}

final class _Models extends Models {
  _Models(this.models);
  final List<Model> models;
  @override
  Future<List<Model>> build() async => models;
}

final class _Preferred extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.owui;
}

final class _Hermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig();
}

void main() {
  Future<(ProviderContainer, _DefaultModelApi)> signedIn(
    Future<String?> answer,
    _Storage storage, {
    String preference = '',
    Future<List<Model>>? modelsAnswer,
    DirectModelRegistry? registry,
  }) async {
    final workerManager = WorkerManager();
    final visible = storage.models.where((m) => !m.isHidden).toList();
    final api = _DefaultModelApi(
      workerManager,
      answer,
      visible,
      modelsAnswer: modelsAnswer,
    );
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        preferredBackendProvider.overrideWith(_Preferred.new),
        isAuthenticatedProvider2.overrideWithValue(true),
        isAuthLoadingProvider2.overrideWithValue(false),
        authStatusProvider.overrideWithValue(AuthStatus.authenticated),
        authTokenProvider3.overrideWithValue('token'),
        activeServerProvider.overrideWith((ref) async => _server),
        apiServiceProvider.overrideWithValue(api),
        appSettingsProvider.overrideWithValue(
          AppSettings(defaultModel: preference),
        ),
        optimizedStorageServiceProvider.overrideWithValue(storage),
        modelsProvider.overrideWith(() => _Models(visible)),
        hermesConfigProvider.overrideWith(_Hermes.new),
        if (registry != null)
          directModelRegistryProvider.overrideWithValue(registry),
      ],
    );
    addTearDown(() {
      container.dispose();
      api.dispose();
      workerManager.dispose();
    });
    await container.read(activeServerProvider.future);

    return (container, api);
  }

  for (final row
      in (modelCatalog['defaults'] as List).cast<Map<String, dynamic>>()) {
    test('default model / ${row['case']}', () {
      fakeAsync((clock) {
        final storage = _Storage()
          ..models = cachedCatalog
          ..cached = cachedCatalog
              .where((m) => m.id == row['cached'])
              .firstOrNull;
        final answer = Completer<String?>();
        late ProviderContainer container;
        late _DefaultModelApi api;
        var done = false;
        Model? resolved;
        signedIn(
          answer.future,
          storage,
          preference: row['preference'] as String? ?? '',
        ).then((pair) async {
          (container, api) = pair;
          resolved = await container.read(defaultModelProvider.future);
          done = true;
        });
        clock.flushMicrotasks();
        final delay = row['delayMs'] as int? ?? 0;
        final at = row['resolveMs'] as int? ?? 0;
        Timer(
          Duration(milliseconds: delay),
          () => answer.complete(row['answer'] as String?),
        );
        if (at > 0) {
          clock.elapse(Duration(milliseconds: at - 1));
          expect(done, isFalse);
        }
        clock.elapse(Duration(milliseconds: at > 0 ? 1 : 0));
        expect(done, isTrue);
        expect(resolved?.id, row['selected']);
        expect(container.read(selectedModelProvider)?.id, row['selected']);
        if (delay > at) clock.elapse(Duration(milliseconds: delay - at));
        expect(api.calls, row['calls']);
        final last = row['late'] ?? row['selected'];
        expect(storage.cached?.id, row['saved'] ?? last);
        expect(container.read(selectedModelProvider)?.id, last);
      });
    });
  }

  test(
    'offline New Chat restores the cached model when the server has no answer',
    () async {
      final storage = _Storage()..cached = _oldDefault;
      final (c, api) = await signedIn(Future.value(null), storage);
      await restoreDefaultModel(c);
      check(api.calls).equals(1);
      check(c.read(selectedModelProvider)).equals(_oldDefault);
      check(storage.cached).equals(_oldDefault);
    },
  );

  test('the account\'s Direct default is chosen though the server\'s model list '
      'fails', () async {
    final registry = DirectModelRegistry();
    final direct = registry
        .replaceProfileModels(
          DirectConnectionProfile(
            id: 'reeds',
            name: 'Reeds',
            adapterKey: kOllamaAdapterKey,
            baseUrl: 'https://reeds.example',
          ),
          [DirectRemoteModel(id: 'reed')],
          source: DirectModelSource.openWebUi,
          openWebUiUrlIndex: 0,
        )
        .single;
    for (final (wanted, chosen) in [
      (registry.resolve(direct)!.openWebUiModelId, direct.id),
      // Of the server's own nothing says that the account may use it.
      (_remoteOnlyDefault.id, _oldDefault.id),
    ]) {
      final storage = _Storage()
        ..cached = _oldDefault
        ..models = [_serverDefault, _oldDefault, direct];
      final (container, _) = await signedIn(
        Future.value(wanted),
        storage,
        modelsAnswer: Future<List<Model>>.error(StateError('no list'))
          ..ignore(),
        registry: registry,
      );
      final resolved = await container.read(defaultModelProvider.future);
      check(resolved?.id).equals(chosen);
    }
  });

  test('a stalled model-list lookup falls back before the host deadline, and its answer is kept for the next time', () {
    fakeAsync((clock) {
      final modelsAnswer = Completer<List<Model>>();
      final storage = _Storage()..cached = _oldDefault;
      Model? selected;
      signedIn(
        Future.value(_remoteOnlyDefault.id),
        storage,
        modelsAnswer: modelsAnswer.future,
      ).then((pair) async {
        selected = await pair.$1.read(defaultModelProvider.future);
      });
      clock.flushMicrotasks();
      check(selected).isNull();
      clock.elapse(const Duration(seconds: 4));
      check(selected).equals(_oldDefault);
      modelsAnswer.complete(const [_remoteOnlyDefault]);
      clock.flushMicrotasks();
      check(selected).equals(_oldDefault);
      check(storage.cached).equals(_remoteOnlyDefault);
    });
  });
  test(
    'a default looked up while the account settled is looked up again',
    () async {
      final answer = Completer<String?>();
      final (container, api) = await signedIn(answer.future, _Storage());
      final pending = container.read(defaultModelProvider.future);
      await api.asked.future.timeout(const Duration(seconds: 5));
      container
          .read(openWebUiCertifiedDatabaseServerProvider.notifier)
          .set(_server.id);
      answer.complete(_serverDefault.id);

      final resolved = await pending.timeout(const Duration(seconds: 5));

      check(resolved)
          .isNotNull()
          .has((model) => model.id, 'id')
          .equals(_serverDefault.id);
      check(container.read(selectedModelProvider))
          .isNotNull()
          .has((model) => model.id, 'id')
          .equals(_serverDefault.id);
      check(api.calls).equals(2);
    },
  );
}
