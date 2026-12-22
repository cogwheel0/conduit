@TestOn('vm')
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Listed extends Models {
  _Listed(this.models);
  List<core.Model> models;

  @override
  Future<List<core.Model>> build() async => models;

  void show(List<core.Model> next) => state = AsyncData(next);
}

final class _Discovery extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();
}

void main() {
  test("a window's chat whose Direct model is gone names that model for its "
      'turn, never another, until it is back or another is picked', () async {
    final registry = DirectModelRegistry();
    core.Model mint(String profile) => registry.replaceProfileModels(
      DirectConnectionProfile(
        id: profile,
        name: profile,
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://$profile.example',
      ),
      [DirectRemoteModel(id: 'sample')],
    ).single;
    final cloud = mint('cloud');
    final localId = DirectModelId.encode('local', 'sample');
    final listed = _Listed([cloud]);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        openWebUiAccountAvailableProvider.overrideWithValue(false),
        modelsProvider.overrideWith(() => listed),
        directModelRegistryProvider.overrideWithValue(registry),
        directModelDiscoveryProvider.overrideWith(_Discovery.new),
        defaultModelProvider.overrideWith((ref) async => cloud),
        loadConversationProvider.overrideWith(
          (ref, id) async => Conversation(
            id: id,
            title: 'Harbour',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            model: localId,
          ),
        ),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    container.listen(modelsProvider, (_, _) {});
    final models = ModelsService(container);
    addTearDown(models.dispose);
    const chat = ModelListQuery(chatId: 'chat');

    check((await models.list(chat)).selectedId).isNull();
    check(await models.modelFor('chat')).equals(localId);

    listed.show([cloud, mint('local')]);
    check((await models.list(chat)).selectedId).equals(localId);
    check(await models.modelFor('chat')).equals(localId);

    registry.removeProfile('local');
    listed.show([cloud]);
    await models.select(cloud.id, chatId: 'chat');
    check(await models.modelFor('chat')).equals(cloud.id);
  });
}
