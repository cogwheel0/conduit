import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show defaultModelProvider, modelsProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';

final class _Hermes extends HermesConfigController {
  _Hermes(this._config);
  final HermesConfig _config;
  @override
  HermesConfig build() => _config;
}

void main() {
  for (final (what, apiKey, loading, shows) in [
    ('Hermes as the Default Model', 'key', false, kHermesDefaultModelId),
    ('a Hermes whose key is still being read', null, true, null),
    ('a Hermes without a key, which is off', null, false, 'reef'),
  ]) {
    test('with a Direct connection chosen at setup and no account, New Chat '
        'shows ${shows ?? 'none'} for $what', () async {
      final root = Directory.systemTemp.createTempSync('new-chat-default');
      addTearDown(() => root.deleteSync(recursive: true));
      final runtime = await startTestCore(
        root,
        overrides: [
          hermesConfigProvider.overrideWith(
            () => _Hermes(
              HermesConfig(
                enabled: true,
                baseUrl: 'http://127.0.0.1:9/v1',
                apiKey: apiKey,
              ),
            ),
          ),
        ],
      );
      addTearDown(runtime.dispose);
      final container = runtime.container;
      container.read(hermesSecretsLoadingProvider.notifier).set(loading);
      final saved = await DirectService(container).save(
        const DirectConnectionEdit(
          name: 'Rig',
          kind: DirectKind.openai,
          baseUrl: 'http://127.0.0.1:9/v1',
          manualModelIds: ['reef'],
        ),
      );
      final reef = DirectModelId.encode(saved.connections.single.id, 'reef');
      await container
          .read(preferredBackendProvider.notifier)
          .set(PreferredBackend.direct);
      final models = ModelsService(container, events: EventBus());
      addTearDown(models.dispose);
      await container
          .read(appSettingsProvider.notifier)
          .setDefaultModel(kHermesDefaultModelId);
      await container.read(directModelDiscoveryProvider.future);
      await container.read(modelsProvider.future);
      await container.read(defaultModelProvider.future);
      await pumpEventQueue();

      check((await models.list()).selectedId)
          .equals(shows == 'reef' ? reef : shows);
    });
  }
}
