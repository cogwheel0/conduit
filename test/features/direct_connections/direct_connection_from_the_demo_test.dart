import 'package:checks/checks.dart';
import 'package:conduit/features/direct_connections/controllers/direct_connection_editor_workflow.dart';
import 'package:conduit/features/direct_connections/controllers/riverpod_direct_connection_editor_gateway.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_draft.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Demo extends ReviewerMode {
  _Demo(this.on);

  final bool on;

  @override
  bool build() => on;

  @override
  Future<void> setEnabled(bool enabled) async => state = enabled;
}

final class _Hermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    apiKey: 'key',
  );
}

final _kiosk = DirectConnectionProfile(
  id: 'kiosk',
  name: 'Kiosk',
  adapterKey: 'openai-compatible',
  baseUrl: 'https://kiosk.example/v1',
);

/// A provider saved beside a Hermes that is alone. Hermes alone hides the Chats tab,
/// where the provider's chats are, so a new one takes the chats and Hermes joins it:
/// the same from the demo as without it.
void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  for (final demo in [true, false]) {
    for (final isNew in [true, false]) {
      test('${isNew ? 'a new' : 'an edited'} provider beside Hermes, '
          '${demo ? 'from the demo' : 'without it'}', () async {
        final container = ProviderContainer(
          retry: (_, _) => null,
          overrides: [
            secureStorageProvider.overrideWithValue(
              InMemorySecureKeyValueStore({}),
            ),
            reviewerModeProvider.overrideWith(() => _Demo(demo)),
            hermesConfigProvider.overrideWith(_Hermes.new),
            activeServerProvider.overrideWith((ref) async => null),
          ],
        );
        addTearDown(container.dispose);
        await container
            .read(preferredBackendProvider.notifier)
            .set(PreferredBackend.hermes);
        await container.read(directConnectionProfilesProvider.future);
        if (!isNew) {
          await container
              .read(directConnectionProfilesProvider.notifier)
              .upsert(_kiosk, secretsConfirmedForNewOrigin: true);
        }

        final gateway = riverpodDirectConnectionEditorGateway(
          container,
          isNew
              ? const DirectConnectionEditorMode.create()
              : const DirectConnectionEditorMode.edit(profileId: 'kiosk'),
        );
        if (gateway.resourceState case DirectEditorLoadData(:final resource)) {
          gateway.hydrate(resource);
        }
        await gateway.save(
          DirectEditorSaveIntent(
            draft: _kiosk.copyWith(name: 'Harbour kiosk'),
            authentication: DirectAuthenticationMode.none,
          ),
        );

        check(container.read(reviewerModeProvider)).isFalse();
        check(container.read(preferredBackendProvider))
            .equals(isNew ? PreferredBackend.direct : PreferredBackend.hermes);
        check(container.read(hermesOnlyModeProvider)).equals(!isNew);
      });
    }
  }
}
