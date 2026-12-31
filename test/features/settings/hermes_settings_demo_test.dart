import 'dart:convert';
import 'dart:io';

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
import 'package:conduit_core/ports/browser_auth_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:conduit/core/services/native_settings_readers.dart';
import 'package:conduit/core/utils/native_sheet_utils.dart';
import 'package:conduit/features/settings/pages/direct_connection_page_ids.dart';
import 'package:conduit/features/settings/pages/hermes_job_settings_pages.dart';
import 'package:conduit/features/settings/pages/hermes_mcp_settings_pages.dart';
import 'package:conduit/features/settings/pages/hermes_page_ids.dart';
import 'package:conduit/features/settings/pages/librechat_memory_settings_pages.dart';
import 'package:conduit/features/settings/pages/push_page_ids.dart';
import 'package:conduit/features/settings/pages/server_address_settings_pages.dart';
import 'package:conduit_core/navigation/route_redirect.dart';
import 'package:conduit_core/features/automations/providers/automation_providers.dart'
    show scheduledTasksEntryVisibleProvider;
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart'
    show calendarAvailableProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatDataControlsEntryVisibleProvider;
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart'
    show personalConnectionsEntryVisibleProvider;
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show notificationsWithoutAccountProvider;
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart'
    show workspaceCapabilitiesProvider;
import 'package:conduit_core/providers/primary_account_providers.dart';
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

/// A gateway that signs in through the browser.
Future<HttpServer> _gateway() async {
  final blocked = HttpOverrides.current;
  HttpOverrides.global = _RealHttp();
  addTearDown(() => HttpOverrides.global = blocked);
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((request) async {
    request.response
      ..headers.contentType = ContentType.json
      ..write(switch (request.uri.path) {
        '/api/status' =>
          '{"auth_required":true,"auth_flows":["cookie","native_pkce"]}',
        '/auth/native/token' => jsonEncode({
          'access_token': 'access',
          'refresh_token': 'refresh',
          'expires_at': DateTime.utc(2100).millisecondsSinceEpoch ~/ 1000,
        }),
        '/api/profiles' => '{"profiles":[{"name":"default"}]}',
        _ => '{}',
      });
    await request.response.close();
  });
  return server;
}

class _RealHttp extends HttpOverrides {}

/// The browser's sign-in sheet: gone through, or closed.
final class _Browser implements BrowserAuthPort {
  _Browser({required this.goesThrough});

  final bool goesThrough;

  @override
  bool get isSupported => true;

  @override
  Future<BrowserAuthResult> authorize(
    Uri url, {
    required Uri redirectUri,
    bool preferEphemeral = false,
  }) async {
    if (!goesThrough) return const BrowserAuthResult.cancelled();
    final asked = url.queryParameters;
    final client = HttpClient();
    try {
      final request = await client.getUrl(
        Uri.parse(asked['redirect_uri']!).replace(
          queryParameters: {'code': 'code', 'state': asked['state']!},
        ),
      );
      request.followRedirects = false;
      final response = await request.close();
      await response.drain<void>();
      return BrowserAuthResult(
        outcome: BrowserAuthOutcome.success,
        callbackUri: Uri.parse(
          response.headers.value(HttpHeaders.locationHeader)!,
        ),
      );
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> cancel() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final auth in [
    HermesDesktopAuthKind.legacyToken,
    HermesDesktopAuthKind.dashboardCookie,
    // Without its tokens: its chats ask for the sign-in.
    HermesDesktopAuthKind.nativePkce,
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

      List<String> rows() => [
        for (final section
            in container
                .read(settingsPagesProvider)[hermesSettingsPageId]!
                .sections)
          for (final item in section.items) item.id,
      ];

      await pages.handleChange(hermesSettingsRowId('enabled'), true, _l10n);

      check(container.read(hermesConfigProvider).isUsable).isTrue();
      check(container.read(reviewerModeProvider)).isFalse();
      check(container.read(preferredBackendProvider))
          .equals(PreferredBackend.hermes);
      check(rows()).contains(hermesHiddenChatsPageId);

      // What is on its server is nobody's in the demo.
      container.read(reviewerModeProvider.notifier).state = true;
      await pages.hydrate(hermesSettingsPageId, _l10n);
      check(rows()).not((it) => it.contains(hermesHiddenChatsPageId));
    });
  }

  for (final goesThrough in [true, false]) {
    test('a connection whose native sign-in '
        '${goesThrough ? 'went through ends' : 'was called off leaves'} the '
        'demo', () async {
      final gateway = await _gateway();
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore({
          PreferenceKeys.hermesEnabled: true,
          PreferenceKeys.hermesConnections: HermesConnectionsDocument(
            connections: [
              HermesConnectionProfile(
                id: _id,
                name: 'Harbour agent',
                baseUrl: 'http://127.0.0.1:${gateway.port}',
                mode: HermesBackendMode.desktopGateway,
                desktopAuthKind: HermesDesktopAuthKind.nativePkce,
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
          browserAuthPortProvider.overrideWithValue(
            _Browser(goesThrough: goesThrough),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container
          .read(hermesConfigProvider.notifier)
          .waitForSecretsHydration();
      final pages = container
          .read(settingsPageModulesProvider)
          .whereType<HermesSettingsPages>()
          .single;
      final page = hermesConnectionPageId(_id);
      container.read(settingsPagesProvider.notifier).register([
        NativeSheetDetailConfig(id: page, title: ''),
      ]);
      await pages.hydrate(page, _l10n);

      await pages.handleChange(
        hermesConnectionRowId('sign-in-native', Uri.encodeComponent(_id)),
        true,
        _l10n,
      );
      check(container.read(reviewerModeProvider)).equals(!goesThrough);
    });
  }

  test('the demo closes each page that changes what an account or a connection '
      'from before has on its server', () {
    for (final id in [
      libreChatMemoriesPageId,
      libreChatMemoryNewPageId,
      '${libreChatMemoryPagePrefix}tea',
      hermesJobsPageId,
      '${hermesJobPagePrefix}a',
      '${hermesJobEditorPagePrefix}a',
      '${hermesJobDeliveryPagePrefix}a',
      hermesMcpPageId,
      hermesMcpAddPageId,
      '${hermesMcpServerPagePrefix}a',
      hermesHiddenChatsPageId,
      '${hermesConnectionServerPagePrefix}a',
      NativeSheetRoutes.notificationSettings,
      '${pushTargetPagePrefix}a',
      pushPrivacyPageId,
    ]) {
      check(because: id, isSettingsPageClosedInDemo(id)).isTrue();
    }
    for (final id in [
      nativeAccountsDetailId,
      hermesSettingsPageId,
      hermesConnectionPageId(_id),
      directConnectionsPageId,
      '${serverAddressesPagePrefix}a',
      NativeSheetRoutes.appearance,
      NativeSheetRoutes.chats,
      NativeSheetRoutes.voice,
    ]) {
      check(because: id, isSettingsPageClosedInDemo(id)).isFalse();
    }
  });

  test('Settings leaves out what is LibreChat\'s and who may notify in the '
      'demo', () {
    for (final demo in [true, false]) {
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(demo),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.libreChat,
          ),
          notificationsWithoutAccountProvider.overrideWithValue(true),
          calendarAvailableProvider.overrideWithValue(false),
          scheduledTasksEntryVisibleProvider.overrideWithValue(false),
          personalConnectionsEntryVisibleProvider.overrideWithValue(false),
          chatDataControlsEntryVisibleProvider.overrideWithValue(false),
          workspaceCapabilitiesProvider.overrideWithValue(
            const AsyncLoading(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final shown = readNativeProfileRootVisibility(container.read);
      check(shown.showLibreChatPersonalization).equals(!demo);
      check(shown.showNotificationsWithoutAccount).equals(!demo);
    }
  });
}
