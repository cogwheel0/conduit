import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/pages/hermes_settings_pages.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final _l10n = lookupAppLocalizations(const Locale('en'));
const _id = 'aaaaaaaa-0000-4000-8000-000000000001';

/// The demo, which is on as the app starts.
final class _DemoOn extends ReviewerMode {
  @override
  bool build() => true;

  @override
  Future<void> setEnabled(bool enabled) async => state = enabled;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final auth in [
    HermesDesktopAuthKind.legacyToken,
    HermesDesktopAuthKind.dashboardCookie,
  ]) {
    test('switched on in Settings, a connection signed in with ${auth.name} '
        'ends the demo', () async {
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore({
          PreferenceKeys.hermesEnabled: false,
          PreferenceKeys.hermesConnections: HermesConnectionsDocument(
            connections: [
              HermesConnectionProfile(
                id: _id,
                name: 'Harbour agent',
                baseUrl: 'https://harbour.example',
                mode: HermesBackendMode.desktopGateway,
                desktopAuthKind: auth,
                documentTrustPrincipalId:
                    'aaaaaaaa-0000-4000-8000-000000000000',
              ),
            ],
          ).encode(),
          PreferenceKeys.hermesActiveConnectionId: _id,
        }),
      );
      addTearDown(PreferencesStore.debugReset);
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          secureStorageProvider.overrideWithValue(
            InMemorySecureKeyValueStore({}),
          ),
          reviewerModeProvider.overrideWith(_DemoOn.new),
        ],
      );
      addTearDown(container.dispose);
      final hermes = container.read(hermesConfigProvider.notifier);
      await hermes.waitForSecretsHydration();
      if (auth == HermesDesktopAuthKind.legacyToken) {
        await hermes.saveConnection(
          connectionId: _id,
          baseUrl: 'https://harbour.example',
          desktopCredentialsChanged: true,
          desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
        );
      }
      final pages = container
          .read(settingsPageModulesProvider)
          .whereType<HermesSettingsPages>()
          .single;
      container.read(settingsPagesProvider.notifier).register([
        NativeSheetDetailConfig(id: hermesSettingsPageId, title: ''),
      ]);

      await pages.handleChange(hermesSettingsRowId('enabled'), true, _l10n);

      check(container.read(hermesConfigProvider).isUsable).isTrue();
      check(container.read(reviewerModeProvider)).isFalse();
      check(container.read(preferredBackendProvider))
          .equals(PreferredBackend.hermes);
    });
  }
}
