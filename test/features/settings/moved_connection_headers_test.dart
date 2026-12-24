import 'dart:async';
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

import '../direct_connections/direct_connections_ui_test_support.dart';

final _l10n = AppLocalizationsEn();
const _agent = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

/// What the pages of one editor do when its connection, with two saved
/// headers, moves to another server.
Future<void> _moves(
  WidgetTester tester, {
  required List<Override> overrides,
  required SettingsPageModule Function(ProviderContainer container) module,
  required String editor,
  required String advanced,
  required String Function(String field, [String? extra]) row,
  required String oldUrl,
  required (String, String) secret,
}) async {
  final container = ProviderContainer(
    overrides: overrides,
    retry: (_, _) => null,
  );
  addTearDown(container.dispose);
  final pages = module(container);
  addTearDown(pages.settingsClosed);
  // Hermes reads its connections and their secrets as it starts.
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }

  Future<void> settle(Future<Object?> work) async {
    var done = false;
    unawaited(work.whenComplete(() => done = true));
    for (var i = 0; i < 200 && !done; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    await work;
  }

  NativeSheetDetailConfig page(String id) =>
      container.read(settingsPagesProvider)[id]!;
  List<NativeSheetItemConfig> rows(String id) => [
    ...page(id).items,
    for (final section in page(id).sections) ...section.items,
  ];
  Future<void> open(String id) async {
    if (container.read(settingsPagesProvider)[id] == null) {
      container.read(settingsPagesProvider.notifier).register([
        NativeSheetDetailConfig(id: id, title: ''),
      ]);
    }
    await settle(pages.hydrate(id, _l10n));
    for (var i = 0; i < 50; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
  }

  Future<void> change(String id, [Object? value = true]) =>
      settle(pages.handleChange(id, value, _l10n));
  List<String> asking() => [
    for (final item in rows(advanced))
      if (item.id.contains('header-answer')) item.title,
  ];
  // The Hermes page says it under the address, the Direct one above its rows.
  bool saysReenter() => jsonEncode([
    page(editor).announcement,
    for (final item in rows(editor)) [item.title, item.subtitle],
  ]).contains(_l10n.directConnectionCredentialsReentryRequired);

  await open(editor);
  await open(advanced);
  expect(asking(), isEmpty);
  expect(saysReenter(), isFalse);

  await change(row('url'), '$oldUrl/elsewhere');
  await open(advanced);
  expect(asking(), isEmpty, reason: 'a path is not another server');

  await change(row('url'), 'https://new.example');
  expect(saysReenter(), isTrue, reason: 'said before Save is chosen');
  await open(advanced);
  expect(asking(), ['X-Gate', 'X-Tenant']);
  expect(
    jsonEncode([for (final item in rows(advanced)) item.toMap()]),
    isNot(contains('old-gate')),
  );

  await change(row(secret.$1), secret.$2);
  final gate = row('header-answer', 'X-Gate');
  await change(gate, 'dash\u2013ed');
  final refused = rows(advanced).singleWhere((item) => item.id == gate);
  expect(refused.value, '', reason: 'a refused value goes from its row');
  expect(refused.subtitle, isNotNull, reason: 'which says why');
  await change(row('test'));
  expect(saysReenter(), isTrue);
  await change(gate, 'new-gate');
  expect(saysReenter(), isTrue, reason: 'one still asks');
  await change(row('header-remove', 'X-Tenant'));
  expect(saysReenter(), isFalse);

  await change(row('url'), oldUrl);
  await open(advanced);
  expect(asking(), isEmpty, reason: 'the saved value is there again');
  Object? key() =>
      rows(editor).singleWhere((item) => item.id == row(secret.$1)).value;
  expect(key(), '', reason: 'the new key is not the old server\'s');

  await change(row('url'), 'https://third.example');
  expect(key(), '', reason: 'nor another one\'s');
  await open(advanced);
  expect(asking(), ['X-Gate', 'X-Tenant']);

  await change(row('url'), 'https://new.example');
  expect(key(), secret.$2);
}

void main() {
  tearDown(PreferencesStore.debugReset);

  testWidgets('Hermes asks for its headers again on another server', (
    tester,
  ) async {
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
              documentTrustPrincipalId: 'aaaaaaaa-0000-4000-8000-000000000000',
            ),
          ],
        ).encode(),
        PreferenceKeys.hermesActiveConnectionId: _agent,
      }),
    );
    final key = Uri.encodeComponent(_agent);
    await _moves(
      tester,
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
      module: (container) {
        container.read(hermesConfigProvider);
        return container
            .read(settingsPageModulesProvider)
            .whereType<HermesSettingsPages>()
            .single;
      },
      editor: hermesConnectionPageId(_agent),
      advanced: '$hermesConnectionAdvancedPagePrefix$key',
      row: (field, [extra]) => hermesConnectionRowId(field, key, extra),
      oldUrl: 'https://old.example',
      secret: ('api-key', 'new-key'),
    );
  });

  testWidgets('a Direct connection asks for its headers again on another '
      'server', (tester) async {
    const source = DirectConnectionEditorSource.local;
    final key = directConnectionEditorKey(source, 'provider');
    await _moves(
      tester,
      overrides: [
        directConnectionProfilesProvider.overrideWith(
          () => DirectTestStaticDirectProfiles([
            DirectConnectionProfile(
              id: 'provider',
              name: 'Provider',
              adapterKey: kOpenAiCompatibleAdapterKey,
              baseUrl: 'https://old.example',
              apiKey: 'old-key',
              customHeaders: const {'X-Gate': 'old-gate', 'X-Tenant': 'ada'},
            ),
          ]),
        ),
      ],
      module: (container) => container
          .read(settingsPageModulesProvider)
          .whereType<DirectConnectionSettingsPages>()
          .single,
      editor: directConnectionPageId(source, 'provider'),
      advanced: '$directConnectionAdvancedPagePrefix$key',
      row: (field, [extra]) => directConnectionRowId(field, key, extra),
      oldUrl: 'https://old.example',
      secret: ('api-key', 'new-key'),
    );
  });
}
