import 'dart:async';
import 'dart:convert';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/hermes/views/hermes_settings_page.dart';
import 'package:conduit/features/settings/pages/hermes_settings_pages.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _agent = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
final _key = Uri.encodeComponent(_agent);
final _advanced = '$hermesConnectionAdvancedPagePrefix$_key';
const _urlField = ValueKey<String>('hermes-server-url-field');
const _retry = ValueKey<String>('hermes-retry-load-connection');

/// The device's secure storage. A read answers once the [opened] it began with
/// is complete, and fails while [locked].
class _Storage extends InMemorySecureKeyValueStore {
  _Storage()
    : super({
        'hermes_api_key_v1:$_agent': 'key',
        'hermes_desktop_credentials_v1:$_agent': jsonEncode({
          'access_headers': {'X-Gate': 'saved'},
        }),
      });

  /// Made in the test's own zone, whose clock it then follows.
  late var opened = Completer<void>();
  bool locked = false;

  @override
  Future<String?> read({required String key}) async {
    await opened.future;
    if (locked) throw StateError('locked');
    return super.read(key: key);
  }
}

/// Signs out without the dashboard's cookies, which only a device has.
class _SignsOut extends HermesConfigController {
  @override
  Future<void> signOutDesktop() async =>
      state = state.copyWith(desktopCredentials: null);
}

/// The Hermes pages of Settings in [container].
class _Settings {
  _Settings(this.container)
    : _pages = container
          .read(settingsPageModulesProvider)
          .whereType<HermesSettingsPages>()
          .single {
    addTearDown(_pages.settingsClosed);
  }

  final ProviderContainer container;
  final HermesSettingsPages _pages;
  final _l10n = AppLocalizationsEn();

  Future<void> open(String id) {
    container.read(settingsPagesProvider.notifier).register([
      NativeSheetDetailConfig(id: id, title: ''),
    ]);
    return _pages.hydrate(id, _l10n);
  }

  Future<void> change(String row, Object value) =>
      _pages.handleChange(hermesConnectionRowId(row, _key), value, _l10n);

  /// What the Advanced page shows.
  String get advanced =>
      jsonEncode(container.read(settingsPagesProvider)[_advanced]!.toMap());
}

/// The editor of the connection in use, opened before the device's secure
/// storage has answered, as right after the app starts.
void main() {
  late _Storage storage;
  late ProviderContainer container;

  setUp(() {
    PreferencesStore.debugOverride(
      InMemoryKeyValueStore({
        PreferenceKeys.hermesEnabled: true,
        PreferenceKeys.hermesConnections: HermesConnectionsDocument(
          connections: const [
            HermesConnectionProfile(
              id: _agent,
              name: 'Agent',
              baseUrl: 'https://old.example',
              mode: HermesBackendMode.desktopGateway,
              desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
              documentTrustPrincipalId: 'aaaaaaaa-0000-4000-8000-000000000000',
            ),
          ],
        ).encode(),
        PreferenceKeys.hermesActiveConnectionId: _agent,
      }),
    );
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        secureStorageProvider.overrideWithValue(storage = _Storage()),
      ],
    );
  });
  tearDown(() {
    container.dispose();
    PreferencesStore.debugReset();
  });

  test('in Settings it opens with the saved headers', () async {
    final l10n = AppLocalizationsEn();
    final settings = _Settings(container);
    final opening = settings.open(hermesConnectionPageId(_agent));
    await pumpEventQueue();
    storage.opened.complete();
    await opening;
    await settings.open(_advanced);
    expect(settings.advanced, contains('X-Gate'));

    await settings.change('url', 'https://new.example');
    expect(settings.advanced, contains(l10n.savedHeadersNotSent('X-Gate')));
  });

  for (final (where, page) in [
    (
      'in the account sheet',
      HermesSettingsPage(connectionId: _agent, onFinished: () {}),
    ),
    ('at the first start', const HermesSettingsPage(isOnboarding: true)),
  ]) {
    testWidgets('$where it waits for them, and can try again', (tester) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            home: Scaffold(
              body: page.isOnboarding
                  ? page
                  : SingleChildScrollView(child: page),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(_urlField), findsNothing);

      storage
        ..locked = true
        ..opened.complete();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.byKey(_urlField), findsNothing);

      storage.locked = false;
      await tester.tap(find.byKey(_retry));
      await tester.pump();
      await tester.pump();
      expect(find.byKey(_urlField), findsOneWidget);
      expect(find.text('X-Gate'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
    });
  }

  for (final (what, use) in [
    (
      'the form opens with the saved headers',
      (HermesConfigController config) => config.savedConnectionConfig(_agent),
    ),
    (
      'a save keeps the saved headers',
      (HermesConfigController config) =>
          config.saveConnection(baseUrl: 'https://old.example', name: 'New'),
    ),
  ]) {
    test('$what when the read it waits for is replaced', () async {
      final config = container.read(hermesConfigProvider.notifier);
      storage.locked = true;
      storage.opened.complete();
      await pumpEventQueue();
      expect(container.read(hermesSecretsErrorProvider), isNotNull);

      storage.locked = false;
      final first = storage.opened = Completer<void>();
      unawaited(config.retrySecrets());
      final used = use(config);
      await pumpEventQueue();
      final second = storage.opened = Completer<void>();
      unawaited(config.retrySecrets());
      first.complete();
      await pumpEventQueue();
      second.complete();
      final result = await used;

      final shown = result is HermesConfig
          ? result
          : container.read(hermesConfigProvider);
      expect(shown.accessHeaders, {'X-Gate': 'saved'});
      expect(
        await storage.read(key: 'hermes_desktop_credentials_v1:$_agent'),
        contains('X-Gate'),
      );
    });
  }

  test('Sign Out takes the removed headers out of the open editor', () async {
    storage.opened.complete();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        secureStorageProvider.overrideWithValue(storage),
        hermesConfigProvider.overrideWith(_SignsOut.new),
        hermesInstalledSkillsProvider.overrideWith((ref) async => const []),
        hermesToolsetsProvider.overrideWith((ref) async => const []),
        hermesServerStatusProvider.overrideWith((ref) async => const {}),
      ],
    );
    addTearDown(container.dispose);
    final settings = _Settings(container);
    await settings.open(hermesConnectionPageId(_agent));
    await settings.open(_advanced);
    expect(settings.advanced, contains('X-Gate'));

    await settings.change('sign-out', true);
    expect(settings.advanced, isNot(contains('X-Gate')));
  });
}
