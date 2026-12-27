import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_core/testing/openwebui_storage_overrides.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(id: 'lab', name: 'Lab', url: 'http://localhost:0');

/// A server that has [models]; as Open WebUI's, the hidden ones only when asked.
final class _Api extends ApiService {
  _Api(this.models)
    : super(serverConfig: _server, workerManager: WorkerManager());

  final List<Model> models;

  @override
  Future<List<Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) async => [
    for (final model in models)
      if (includeHidden || !model.isHidden) model,
  ];
}

final class _Storage implements OptimizedStorageService {
  @override
  Future<List<Model>> getLocalModels() async => const [];

  @override
  Future<Model?> getLocalDefaultModel() async => null;

  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}

  @override
  Future<void> saveLocalModels(List<Model> models) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

final class _Hermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig();
}

final class _Discovery extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState(models: const []);
}

void main() {
  test('Compare Models offers the account\'s own models the pickers show, and '
      'a comparison names each model it can\'t hold', () async {
    final registry = DirectModelRegistry();
    final direct = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'pier',
        name: 'Pier',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://pier.example',
      ),
      [DirectRemoteModel(id: 'tide')],
    ).single;
    const own = Model(id: 'heron', name: 'Heron');
    const other = Model(id: 'egret', name: 'Egret');
    final hidden = Model.fromJson(const {
      'id': 'wren',
      'name': 'Wren',
      'info': {
        'meta': {'hidden': true},
      },
    });
    check(hidden.isHidden).isTrue();
    const agent = Model(id: 'agent:t1:codex:gpt-5', name: 'Codex');
    final hermes = hermesSyntheticModel();
    const gone = Model(id: 'gone', name: 'Gone');
    final hiddenAndGone = hidden.copyWith(id: 'dove');

    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        directModelRegistryProvider.overrideWithValue(registry),
        isAuthLoadingProvider2.overrideWithValue(false),
        authStatusProvider.overrideWithValue(AuthStatus.authenticated),
        authTokenProvider3.overrideWithValue('token'),
        activeServerProvider.overrideWith((ref) async => _server),
        apiServiceProvider.overrideWithValue(_Api([own, other, hidden])),
        socketServiceProvider.overrideWithValue(null),
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        hermesConfigProvider.overrideWith(_Hermes.new),
        directModelDiscoveryProvider.overrideWith(_Discovery.new),
        temporaryChatEnforcedProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
    container
        .read(openWebUiCertifiedDatabaseServerProvider.notifier)
        .set(_server.id);
    container.listen(modelsProvider, (_, _) {});
    check((await container.read(modelsProvider.future)).map((m) => m.id))
        .deepEquals(['heron', 'egret']);

    check([
      for (final model in [own, direct, other, hidden, hermes, agent])
        if (comparisonOffers(container.read, model)) model.id,
    ]).deepEquals(['heron', 'egret']);
    // A chat can have been saved with one the pickers hide.
    check(comparisonLeavesOut(container.read, [hidden, own])).isEmpty();
    check(
      comparisonLeavesOut(container.read, [
        own,
        direct,
        hermes,
        gone,
        hiddenAndGone,
      ]),
    ).deepEquals([direct.id, hermes.id, 'gone', 'dove']);

    for (final chosen in [
      [own, direct],
      [direct, own],
      [own, hermes],
      [own, gone],
    ]) {
      await check(
        durableCompareSend(container, 'Which rope?', null, models: chosen),
      ).throws<ComparisonAdmissionException>(
        (it) => it
          ..has(
            (e) => e.reason,
            'reason',
          ).equals(ComparisonAdmissionFailure.modelUnavailable)
          ..has((e) => e.chosen, 'chosen').deepEquals(chosen)
          ..has((e) => e.modelIds, 'models').deepEquals([
            for (final model in chosen)
              if (model != own) model.id,
          ]),
      );
    }
  });
}
