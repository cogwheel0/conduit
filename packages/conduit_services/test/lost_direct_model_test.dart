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
    await check(models.modelFor('chat')).throws<RpcError>(
      (it) => it
        ..has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound)
        ..has((e) => e.args['model'], 'model').equals(localId),
    );

    listed.show([cloud, mint('local')]);
    check((await models.list(chat)).selectedId).equals(localId);
    check(await models.modelFor('chat')).equals(localId);

    registry.removeProfile('local');
    listed.show([cloud]);
    await models.select(cloud.id, chatId: 'chat');
    check(await models.modelFor('chat')).equals(cloud.id);
  });

  for (final (name, fallback, refused) in [
    ('the server\'s', const core.Model(id: 'harbor', name: 'Harbor'), false),
    ('a Direct connection\'s', null, true),
  ]) {
    test('a window\'s Open WebUI chat whose model is gone, with $name model as '
        'the default, ${refused ? 'refuses its turn' : 'takes it'}', () async {
      final registry = DirectModelRegistry();
      final direct = registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'cloud',
          name: 'cloud',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'http://cloud.example',
        ),
        [DirectRemoteModel(id: 'sample')],
      ).single;
      final standIn = fallback ?? direct;
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          openWebUiAccountAvailableProvider.overrideWithValue(false),
          modelsProvider.overrideWith(() => _Listed([standIn])),
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(_Discovery.new),
          defaultModelProvider.overrideWith((ref) async => standIn),
          loadConversationProvider.overrideWith(
            (ref, id) async => Conversation(
              id: id,
              title: 'Harbour',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              model: 'retired',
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
      if (refused) {
        check((await models.list(chat)).selectedId).isNull();
        await check(models.modelFor('chat')).throws<RpcError>(
          (it) =>
              it.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
        );
      } else {
        check((await models.list(chat)).selectedId).equals(standIn.id);
        check(await models.modelFor('chat')).equals(standIn.id);
      }
      // A new chat has no service to keep to.
      check(await models.modelFor(null)).equals(standIn.id);
    });
  }

  test(
    'a Direct model picked in one window\'s chat and gone since stands in no '
    'other chat\'s way',
    () async {
      final registry = DirectModelRegistry();
      final gone = registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'local',
          name: 'local',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'http://local.example',
        ),
        [DirectRemoteModel(id: 'sample')],
      ).single;
      const harbor = core.Model(id: 'harbor', name: 'Harbor');
      const agent = 'agent:north:codex:gpt';
      final listed = _Listed([harbor, gone]);
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          openWebUiAccountAvailableProvider.overrideWithValue(false),
          modelsProvider.overrideWith(() => listed),
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(_Discovery.new),
          defaultModelProvider.overrideWith((ref) async => harbor),
          loadConversationProvider.overrideWith(
            (ref, id) async => Conversation(
              id: id,
              title: 'Harbour',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              model: id == 'agent-chat' ? agent : null,
            ),
          ),
        ],
        retry: (_, _) => null,
      );
      addTearDown(container.dispose);
      container.listen(modelsProvider, (_, _) {});
      final models = ModelsService(container);
      addTearDown(models.dispose);
      await models.select(gone.id, chatId: 'picked-chat');
      registry.removeProfile('local');
      listed.show([harbor]);

      await check(models.modelFor('picked-chat')).throws<RpcError>();
      check(await models.modelFor('plain-chat')).equals(harbor.id);
      check(await models.modelFor(null)).equals(harbor.id);
      check(await models.modelFor('agent-chat')).equals(agent);
    },
  );
}
