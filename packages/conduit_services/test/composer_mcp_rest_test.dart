@TestOn('vm')
library;

import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Listed extends Models {
  _Listed(this.models);
  final List<core.Model> models;

  @override
  Future<List<core.Model>> build() async => models;
}

void main() {
  test("a composer is told what its model can't have beside this device's MCP "
      'servers', () async {
    final registry = DirectModelRegistry();
    core.Model model(String id, String baseUrl, DirectOpenAiApiMode mode) =>
        registry.replaceProfileModels(
          DirectConnectionProfile(
            id: id,
            name: id,
            adapterKey: kOpenAiCompatibleAdapterKey,
            baseUrl: baseUrl,
            openAiApiMode: mode,
          ),
          [DirectRemoteModel(id: 'sample')],
        ).single;
    final both = model(
      'both',
      kOpenRouterApiBaseUrl,
      DirectOpenAiApiMode.chatCompletions,
    );
    final draws = model(
      'draws',
      kOpenRouterApiBaseUrl,
      DirectOpenAiApiMode.responses,
    );
    final plain = model(
      'plain',
      'http://marsh.example/v1',
      DirectOpenAiApiMode.chatCompletions,
    );
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(null),
        openWebUiAccountAvailableProvider.overrideWithValue(false),
        modelsProvider.overrideWith(() => _Listed([both, draws, plain])),
        directModelRegistryProvider.overrideWithValue(registry),
      ],
    );
    addTearDown(container.dispose);
    final composer = ComposerService(container);
    for (final (model, beside) in [
      (both, ['imageGeneration', 'webSearch']),
      // Their search runs on this device, as the servers do.
      (draws, ['imageGeneration']),
      (plain, <String>[]),
    ]) {
      final options = await composer.options(
        ComposerOptionsQuery(modelId: model.id),
      );
      expect(options.webSearch, isTrue, reason: model.id);
      expect(options.mcpRestsBeside, beside, reason: model.id);
    }
  });
}
