import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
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

  @override
  Future<List<Model>> getLocalModels() async => const [
    _serverDefault,
    _oldDefault,
  ];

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
    this.firstAnswer, {
    this.modelsAnswer,
  }) : super(serverConfig: _server, workerManager: workerManager);

  final Future<String?> firstAnswer;
  final Future<List<Model>>? modelsAnswer;
  final asked = Completer<void>();
  var calls = 0;

  @override
  Future<String?> getDefaultModel() {
    calls++;
    if (!asked.isCompleted) asked.complete();
    return calls == 1 ? firstAnswer : Future.value(_serverDefault.id);
  }

  @override
  Future<List<Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) => modelsAnswer ?? Future.value(const [_serverDefault]);
}

final class _Models extends Models {
  @override
  Future<List<Model>> build() async => const [_serverDefault, _oldDefault];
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
  }) async {
    final workerManager = WorkerManager();
    final api = _DefaultModelApi(
      workerManager,
      answer,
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
        modelsProvider.overrideWith(_Models.new),
        hermesConfigProvider.overrideWith(_Hermes.new),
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

  test('automatic selection replaces a previously cached choice with the server default', () async {
    final storage = _Storage()..cached = _oldDefault;
    final (c, api) = await signedIn(Future.value(_serverDefault.id), storage);
    check(await c.read(defaultModelProvider.future)).equals(_serverDefault);
    check(c.read(selectedModelProvider)).equals(_serverDefault);
    check(storage.cached).equals(_serverDefault);
    check(api.calls).equals(1);
  });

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

  test('a stalled request falls back before the host deadline and cannot overwrite the result', () {
    fakeAsync((clock) {
      final answer = Completer<String?>();
      final storage = _Storage()..cached = _oldDefault;
      Model? selected;
      signedIn(answer.future, storage).then((pair) async {
        selected = await pair.$1.read(defaultModelProvider.future);
      });
      clock.flushMicrotasks();
      check(selected).isNull();
      clock.elapse(const Duration(seconds: 4));
      check(selected).equals(_oldDefault);
      answer.complete(_serverDefault.id);
      clock.flushMicrotasks();
      check(storage.cached).equals(_oldDefault);
    });
  });

  test('a stalled model-list lookup during server-default resolution also falls back to cache within the deadline', () {
    fakeAsync((clock) {
      final models = Completer<List<Model>>();
      final storage = _Storage()..cached = _oldDefault;
      Model? selected;
      signedIn(
        Future.value(_remoteOnlyDefault.id),
        storage,
        modelsAnswer: models.future,
      ).then((pair) async {
        selected = await pair.$1.read(defaultModelProvider.future);
      });
      clock.flushMicrotasks();
      check(selected).isNull();
      clock.elapse(const Duration(seconds: 4));
      check(selected).equals(_oldDefault);
      models.complete(const [_remoteOnlyDefault]);
      clock.flushMicrotasks();
      check(storage.cached).equals(_oldDefault);
    });
  });

  test(
    'an explicit preference still wins without looking up a server default',
    () async {
      final (c, api) = await signedIn(
        Future.value(_serverDefault.id),
        _Storage(),
        preference: _oldDefault.id,
      );
      check(await c.read(defaultModelProvider.future)).equals(_oldDefault);
      check(api.calls).equals(0);
    },
  );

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
