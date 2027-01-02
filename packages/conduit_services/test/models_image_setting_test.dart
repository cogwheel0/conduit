@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';

final class _Catalog extends Models {
  static List<core.Model> _offers(bool images, [String name = 'A']) => [
    core.Model(
      id: 'a',
      name: name,
      capabilities: {'openrouter': true, 'image_generation': images},
    ),
    const core.Model(
      id: 'b',
      name: 'B',
      capabilities: {'image_generation': true},
    ),
  ];

  @override
  Future<List<core.Model>> build() async => _offers(false);

  bool none = false;

  @override
  bool get openWebUiHasNone => none;

  /// The same list, of a server that now says that it has none of its own.
  void sayNone() {
    none = true;
    state = AsyncData(_offers(false));
  }

  void rename(String name) => state = AsyncData(_offers(false, name));

  void updateImages(bool images) => state = AsyncData(_offers(images));

  /// The same ids and names, of a gateway whose model now has a Fast tier.
  void addFastTier() => state = AsyncData([
    _offers(false).first.copyWith(metadata: const {'hermesFast': true}),
    _offers(false).last,
  ]);
}

final class _GatewayDefault extends AppSettingsNotifier {
  @override
  AppSettings build() => AppSettings(
    defaultModel: hermesDesktopModel(
      modelId: 'harbour-large',
      name: 'Harbour Large',
      provider: 'harbour',
    ).id,
  );
}

final class _Hermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    mode: HermesBackendMode.desktopGateway,
    baseUrl: 'https://hermes.example.test',
    desktopProfile: 'default',
  );
}

final class _Config extends BackendConfigNotifier {
  @override
  Future<BackendConfig?> build() async => _with(images: true);

  static BackendConfig _with({required bool images, bool search = true}) =>
      BackendConfig(
        serverId: 'harbour',
        enableImageGeneration: images,
        enableWebSearch: search,
      );

  void updateImages(bool images) => state = AsyncData(_with(images: images));

  void updateSearch(bool search) =>
      state = AsyncData(_with(images: true, search: search));
}

void main() {
  test('windows hear that the server switched pictures or web search, and that the '
      'account may not call', () async {
    final permissions = Completer<Map<String, dynamic>>();
    final container = ProviderContainer(
      overrides: [
        modelsProvider.overrideWith(_Catalog.new),
        currentUserProvider2.overrideWithValue(null),
        activeServerProvider.overrideWith(
          (ref) async => const ServerConfig(
            id: 'harbour',
            name: 'Harbour',
            url: 'https://harbour.example.test',
          ),
        ),
        backendConfigProvider.overrideWith(_Config.new),
        userPermissionsProvider.overrideWith((ref) => permissions.future),
      ],
    );
    addTearDown(container.dispose);
    final bus = EventBus();
    final changes = <String>[];
    final models = ModelsService(container, events: bus);
    addTearDown(models.dispose);
    await container.read(activeServerProvider.future);
    await container.read(backendConfigProvider.future);
    await container.read(modelsProvider.future);
    await pumpEventQueue();
    bus.tap((name, _, _) => changes.add(name));
    final config = container.read(backendConfigProvider.notifier) as _Config;
    for (final images in [false, true]) {
      config.updateImages(images);
      await pumpEventQueue();
      expect(changes, [ConduitEvents.modelsChanged]);
      changes.clear();
      config.updateImages(images);
      await pumpEventQueue();
      expect(changes, isEmpty);
    }
    for (final search in [false, true]) {
      config.updateSearch(search);
      await pumpEventQueue();
      expect(changes, [ConduitEvents.modelsChanged]);
      changes.clear();
    }
    permissions.complete({
      'chat': {'call': false},
    });
    await pumpEventQueue();
    expect(changes, [ConduitEvents.modelsChanged]);
  });

  test('windows hear that the service of the Default Model said what it offers, '
      'also where that changes no list', () async {
    final listed = Completer<List<core.Model>>();
    final container = ProviderContainer(
      overrides: [
        ...signedOut,
        modelsProvider.overrideWith(_Catalog.new),
        appSettingsProvider.overrideWith(_GatewayDefault.new),
        hermesConfigProvider.overrideWith(_Hermes.new),
        hermesDesktopModelsProvider.overrideWith((ref) => listed.future),
      ],
    );
    addTearDown(container.dispose);
    final bus = EventBus();
    final changes = <String>[];
    bus.tap((name, _, _) {
      if (name == ConduitEvents.modelsChanged) changes.add(name);
    });
    final models = ModelsService(container, events: bus);
    addTearDown(models.dispose);
    expect((await models.list()).defaultUnread, isTrue);
    await pumpEventQueue();
    changes.clear();
    listed.complete(const []);
    await pumpEventQueue();
    expect(changes, isNotEmpty);
    expect((await models.list()).defaultUnread, isFalse);
  });

  test('stable ids announce image support and model name changes', () async {
    final container = ProviderContainer(
      overrides: [...signedOut, modelsProvider.overrideWith(_Catalog.new)],
    );
    addTearDown(container.dispose);
    final bus = EventBus();
    final changes = <String>[];
    bus.tap((name, _, _) {
      if (name == ConduitEvents.modelsChanged) changes.add(name);
    });
    final models = ModelsService(container, events: bus);
    addTearDown(models.dispose);
    final catalog = container.read(modelsProvider.notifier) as _Catalog;
    Future<bool> offered() async =>
        (await models.list()).showImageGenerationModel;
    expect(await offered(), isFalse);
    changes.clear();
    catalog.updateImages(true);
    expect(changes, [ConduitEvents.modelsChanged]);
    expect(await offered(), isTrue);
    changes.clear();
    catalog.updateImages(true);
    expect(changes, isEmpty);
    catalog.updateImages(false);
    expect(changes, [ConduitEvents.modelsChanged]);
    expect(await offered(), isFalse);
    changes.clear();
    catalog.rename('Tide');
    expect(changes, [ConduitEvents.modelsChanged]);
    catalog.rename('A');
    changes.clear();
    catalog.addFastTier();
    expect(changes, [ConduitEvents.modelsChanged]);
    catalog.rename('A');
    changes.clear();
    // The default can change with it, though the list does not.
    catalog.sayNone();
    expect(changes, [ConduitEvents.modelsChanged]);
  });
}
