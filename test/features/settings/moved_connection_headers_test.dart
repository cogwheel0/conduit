import 'dart:convert';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/pages/direct_connection_page_ids.dart';
import 'package:conduit/features/settings/pages/direct_connection_settings_pages.dart';
import 'package:conduit/features/settings/pages/hermes_settings_pages.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_draft.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_time.dart';

final _l10n = AppLocalizationsEn();
const _agent = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

/// Settings' surface, whose question before a save is answered with [answer].
class _Surface extends SettingsSurface {
  _Surface(super.ref);

  static String? answer;
  static final asked = <String?>[];

  @override
  Future<String?> ask({
    required String title,
    String? message,
    required List<NativeSheetAlertAction> actions,
  }) async {
    asked.add(message);
    return answer;
  }
}

/// What the pages of one editor say when its connection, with two saved
/// headers, moves to another server.
Future<void> _moves({
  required List<Override> overrides,
  required SettingsPageModule Function(ProviderContainer container) module,
  required Future<void> Function(ProviderContainer container) loaded,
  required String editor,
  required String advanced,
  required String Function(String field, [String? extra]) row,
  bool signsIn = false,
  _Profiles? saves,
}) async {
  final container = ProviderContainer(
    overrides: [
      settingsSurfaceProvider.overrideWith(_Surface.new),
      ...overrides,
    ],
    retry: (_, _) => null,
  );
  addTearDown(container.dispose);
  _Surface.asked.clear();
  final pages = module(container);
  addTearDown(pages.settingsClosed);
  await loaded(container);

  Future<void> open(String id) async {
    container.read(settingsPagesProvider.notifier).register([
      NativeSheetDetailConfig(id: id, title: ''),
    ]);
    await pages.hydrate(id, _l10n);
  }

  Future<void> change(String field, [Object? value = true]) =>
      pages.handleChange(row(field), value, _l10n);
  String shown(String id) =>
      jsonEncode(container.read(settingsPagesProvider)[id]!.toMap());
  Object? value(String page, String field) => [
    for (final section in container.read(settingsPagesProvider)[page]!.sections)
      for (final item in section.items)
        if (item.id == row(field)) item.value,
  ].single;
  final both = _l10n.savedHeadersNotSent('X-Gate, X-Tenant');

  await open(editor);
  await open(advanced);
  await change('url', 'https://old.example/elsewhere');
  expect(shown(advanced), isNot(contains(both)), reason: 'only another path');

  // Advanced, open since before the address changed, follows it.
  await change('url', 'https://new.example');
  expect(shown(advanced), contains(both));
  expect(shown(advanced), isNot(contains(row('header-remove', 'X-Gate'))));

  await change('save');
  expect(_Surface.asked, isEmpty, reason: 'the key is missing first');
  expect(shown(editor), contains(both));
  await change('api-key', 'new-key');

  _Surface.answer = 'cancel';
  await change('save');
  expect(_Surface.asked, [both]);
  expect(shown(editor), contains(both), reason: 'still on the page');
  // What Save would send is still in its field after the page was drawn again.
  expect(value(editor, 'api-key'), 'new-key');

  await change('header-name', 'X-Gate');
  await change('header-value', 'old-gate');
  await change('header-add');
  await change('save');
  expect(_Surface.asked.last, _l10n.savedHeadersNotSent('X-Tenant'));

  if (signsIn) {
    await change('memory-key', 'new-memory');
    await open(advanced);
    expect(value(advanced, 'memory-key'), 'new-memory');
    await change('mode', HermesBackendMode.desktopGateway.name);
    await change('auth', HermesDesktopAuthKind.legacyToken.name);
    await change('legacy-token', 'new-token');
    await change('test');
    expect(value(editor, 'legacy-token'), 'new-token');
    await change('auth', HermesDesktopAuthKind.dashboardCookie.name);
    final before = _Surface.asked.length;
    await change('sign-in-dashboard');
    await change('sign-in-native');
    expect(_Surface.asked.skip(before), [
      _l10n.savedHeadersNotSent('X-Tenant'),
      _l10n.savedHeadersNotSent('X-Tenant'),
    ], reason: 'a sign-in saves first');
  }

  await change('url', 'https://old.example');
  expect(shown(advanced), isNot(contains('X-Tenant.')));
  expect(shown(advanced), contains(row('header-remove', 'X-Tenant')));

  if (saves != null) {
    await change('url', 'http://new.example');
    _Surface.asked.clear();
    _Surface.answer = 'cancel';
    await change('test');
    await change('save');
    expect(_Surface.asked, [
      _l10n.hermesInsecureCredentialsMessage,
      _l10n.hermesInsecureCredentialsMessage,
    ]);
    expect((saves.probed, saves.kept), (null, null));

    // One question before all that is saved, and it says what is.
    await change('url', 'https://new.example');
    _Surface.asked.clear();
    await change('test');
    expect(saves.probed?.customHeaders, {'X-Gate': 'old-gate'});
    expect(_Surface.asked, isEmpty, reason: 'nothing saved goes along');
    _Surface.answer = 'save';
    await change('save');
    expect(_Surface.asked, [_l10n.savedHeadersNotSent('X-Tenant')]);
    expect(saves.kept?.baseUrl, 'https://new.example');
    expect(saves.kept?.apiKey, 'new-key');
    expect(saves.kept?.customHeaders, {'X-Gate': 'old-gate'});
  }
}

/// Keeps what is tested, and what a save leaves stored.
final class _Profiles extends DirectConnectionProfilesController {
  _Profiles(this.profiles);

  final List<DirectConnectionProfile> profiles;
  DirectConnectionProfile? probed;
  DirectConnectionProfile? kept;

  @override
  Future<List<DirectConnectionProfile>> build() async => profiles;

  @override
  Future<DirectConnectionProbe> probe(DirectConnectionProfile profile) async {
    probed = profile;
    return const DirectConnectionProbe(reachable: true);
  }

  @override
  Future<void> upsert(
    DirectConnectionProfile profile, {
    DirectConnectionProfile? expectedPrevious,
    bool secretsConfirmedForNewOrigin = false,
    bool certificateConfirmedForNewOrigin = false,
  }) async => kept = DirectConnectionProfile.secureUpdate(
    previous: profiles.single,
    next: profile,
    secretsConfirmedForNewOrigin: secretsConfirmedForNewOrigin,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(PreferencesStore.debugReset);

  fakeTimeTest(
    'Hermes names the headers another server does not get',
    () async {
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore({
          PreferenceKeys.hermesEnabled: true,
          PreferenceKeys.hermesConnections: HermesConnectionsDocument(
            connections: const [
              HermesConnectionProfile(
                id: _agent,
                name: 'Agent',
                baseUrl: 'https://old.example',
                mode: HermesBackendMode.responsesApi,
                documentTrustPrincipalId:
                    'aaaaaaaa-0000-4000-8000-000000000000',
              ),
            ],
          ).encode(),
          PreferenceKeys.hermesActiveConnectionId: _agent,
        }),
      );
      final key = Uri.encodeComponent(_agent);
      await _moves(
        overrides: [
          secureStorageProvider.overrideWithValue(
            InMemorySecureKeyValueStore({
              'hermes_api_key_v1:$_agent': 'old-key',
              'hermes_desktop_credentials_v1:$_agent': jsonEncode(
                HermesDesktopCredentials(
                  accessHeaders: {'X-Gate': 'old-gate', 'X-Tenant': 'ada'},
                ).toJson(),
              ),
            }),
          ),
        ],
        module: (container) => container
            .read(settingsPageModulesProvider)
            .whereType<HermesSettingsPages>()
            .single,
        loaded: (container) => container
            .read(hermesConfigProvider.notifier)
            .waitForSecretsHydration(),
        editor: hermesConnectionPageId(_agent),
        advanced: '$hermesConnectionAdvancedPagePrefix$key',
        row: (field, [extra]) => hermesConnectionRowId(field, key, extra),
        signsIn: true,
      );
    },
  );

  fakeTimeTest('a Direct connection names the headers another server does not '
      'get', () async {
    const source = DirectConnectionEditorSource.local;
    final key = directConnectionEditorKey(source, 'provider');
    final profiles = _Profiles([
      DirectConnectionProfile(
        id: 'provider',
        name: 'Provider',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'https://old.example',
        apiKey: 'old-key',
        customHeaders: const {'X-Gate': 'old-gate', 'X-Tenant': 'ada'},
      ),
    ]);
    await _moves(
      overrides: [
        directConnectionProfilesProvider.overrideWith(() => profiles),
      ],
      module: (container) => container
          .read(settingsPageModulesProvider)
          .whereType<DirectConnectionSettingsPages>()
          .single,
      loaded: (container) =>
          container.read(directConnectionProfilesProvider.future),
      editor: directConnectionPageId(source, 'provider'),
      advanced: '$directConnectionAdvancedPagePrefix$key',
      row: (field, [extra]) => directConnectionRowId(field, key, extra),
      saves: profiles,
    );
  });
}
