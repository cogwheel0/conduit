import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Listed extends Models {
  _Listed(this.models);
  final List<Model> models;

  @override
  Future<List<Model>> build() async => models;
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

    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        directModelRegistryProvider.overrideWithValue(registry),
        apiServiceProvider.overrideWithValue(
          ApiService(
            serverConfig: const ServerConfig(
              id: 'lab',
              name: 'Lab',
              url: 'http://localhost:0',
            ),
            workerManager: WorkerManager(),
          ),
        ),
        modelsProvider.overrideWith(
          () => _Listed([own, direct, other, hidden, hermes]),
        ),
        temporaryChatEnforcedProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final listed = await container.read(modelsProvider.future);

    check([
      for (final model in [...listed, agent])
        if (comparisonOffers(container.read, model)) model.id,
    ]).deepEquals(['heron', 'egret']);
    // A chat can have been saved with one the pickers hide.
    check(comparisonLeavesOut(container.read, [hidden, own])).isEmpty();
    check(comparisonLeavesOut(container.read, [own, direct, hermes, gone]))
        .deepEquals([direct.id, hermes.id, 'gone']);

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
          ..has((e) => e.reason, 'reason')
              .equals(ComparisonAdmissionFailure.modelUnavailable)
          ..has((e) => e.modelIds, 'models').deepEquals([
            for (final model in chosen)
              if (model != own) model.id,
          ]),
      );
    }
  });
}
