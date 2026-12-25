import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directModelRegistryProvider;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/direct_connections/services/model_logo_catalog.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';

final class _These extends Models {
  _These(this.models);
  final List<core.Model> models;

  @override
  Future<List<core.Model>> build() async => models;
}

/// What a window is told about [models].
Future<List<ModelSummary>> _told(
  List<core.Model> models, {
  DirectModelRegistry? registry,
}) async {
  final container = ProviderContainer(
    overrides: [
      ...signedOut,
      modelsProvider.overrideWith(() => _These(models)),
      if (registry != null)
        directModelRegistryProvider.overrideWithValue(registry),
    ],
    retry: (_, _) => null,
  );
  addTearDown(container.dispose);
  return (await ModelsService(container).list()).models;
}

void main() {
  // The windows say "On this device, works offline" from these fields, so a
  // server must not be able to earn it.
  test('a server\'s model is never told as one of this device\'s', () async {
    installedModelLogoCatalog = ModelLogoCatalog.fromJson(const {
      'logos': {'openai': 'OpenAI'},
      'models': {'gpt-test': 'openai'},
    });
    addTearDown(() => installedModelLogoCatalog = null);
    for (final flag in ['apple_on_device', 'apple_pcc']) {
      final [told] = await _told([
        core.Model.fromJson(<String, dynamic>{
          'id': 'borrowed',
          'name': 'Borrowed',
          'description': 'The river desk',
          'capabilities': {flag: true, 'vision': true},
          'metadata': {
            'direct': true,
            'backend': 'direct',
            'directProfileName': 'Apple On-Device',
            'adapterKey': kApplePccAdapterKey,
            'remoteModelId': 'gpt-test',
          },
        }),
      ]);
      expect(told.capabilities, contains('vision'), reason: flag);
      expect(told.capabilities, isNot(contains(flag)));
      expect(told.connection, isNull, reason: flag);
      expect(told.fromDevice, isFalse, reason: flag);
      expect(told.logo, isNull, reason: flag);
      expect(told.description, 'The river desk');
    }
  });

  test('Apple\'s models, and those of a connection, are told as such',
      () async {
    final registry = DirectModelRegistry();
    final [told, river, relayed] = await _told([
      ...registry.replaceProfileModels(
        DirectConnectionProfile.appleOnDevice(),
        [
          DirectRemoteModel(
            id: kAppleOnDeviceRemoteModelId,
            capabilities: const {'apple_on_device': true},
          ),
        ],
      ),
      ...registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'river',
          name: 'River',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'http://river.example',
        ),
        [DirectRemoteModel(id: 'sample')],
      ),
      ...registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'weir',
          name: 'Weir',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'http://weir.example',
        ),
        [DirectRemoteModel(id: 'sample')],
        source: DirectModelSource.openWebUi,
        openWebUiUrlIndex: 0,
      ),
    ], registry: registry);
    expect(told.capabilities, contains('apple_on_device'));
    expect(told.connection, isNotNull);
    expect(river.connection, 'River');
    expect(told.fromDevice && river.fromDevice, isTrue);
    // A connection the server keeps: asked through it.
    expect(relayed.connection, 'Weir');
    expect(relayed.fromDevice, isFalse);
  });
}
