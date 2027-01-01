import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Listed extends Models {
  @override
  Future<List<Model>> build() async => const [];

  void show(List<Model> models) => state = AsyncData(models);
}

void main() {
  test(
    'a default saved by the id Open WebUI knows it by is told by the id it is '
    'listed with, once it is',
    () async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final registry = DirectModelRegistry();
      final container = ProviderContainer(
        overrides: [
          modelsProvider.overrideWith(_Listed.new),
          directModelRegistryProvider.overrideWithValue(registry),
        ],
      );
      addTearDown(container.dispose);
      final events = EventBus();
      final settings = CoreSettingsService(container, events: events);
      addTearDown(settings.dispose);
      await settings.set(const AppSettingsPatch(defaultModel: 'pier.cove'));
      await pumpEventQueue();
      check(settings.get().defaultModel).equals('pier.cove');

      final told = <String>[];
      events.tap((name, _, _) => told.add(name));
      final model = registry
          .replaceProfileModels(
            DirectConnectionProfile(
              id: 'pier',
              name: 'Pier',
              adapterKey: kOpenAiCompatibleAdapterKey,
              baseUrl: 'https://pier.example/v1',
              modelIdPrefix: 'pier',
            ),
            [DirectRemoteModel(id: 'cove')],
            source: DirectModelSource.openWebUi,
            openWebUiUrlIndex: 0,
          )
          .single;
      (container.read(modelsProvider.notifier) as _Listed).show([model]);
      await pumpEventQueue();
      check(settings.get().defaultModel).equals(model.id);
      check(told).deepEquals([ConduitEvents.settingsChanged]);
    },
  );
}
