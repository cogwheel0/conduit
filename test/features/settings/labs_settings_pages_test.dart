import 'dart:async';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/pages/labs_settings_pages.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/features/native_screens/native_screen_choice.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final AppLocalizations _l10n = AppLocalizationsEn();

void main() {
  tearDown(PreferencesStore.debugReset);

  Future<ProviderContainer> open(WidgetTester tester, List<String>? stored) {
    PreferencesStore.debugOverride(
      InMemoryKeyValueStore({PreferenceKeys.nativeScreens: ?stored}),
    );
    final container = ProviderContainer(
      overrides: [
        nativeScreensOfferedProvider.overrideWith((ref) async => true),
      ],
    );
    addTearDown(container.dispose);
    container.read(settingsPagesProvider.notifier).register([
      NativeSheetDetailConfig(id: NativeSheetRoutes.labs, title: ''),
    ]);
    return settle(
      tester,
      () => labs(container).hydrate(NativeSheetRoutes.labs, _l10n),
    ).then((_) => container);
  }

  NativeSheetItemConfig archivedRow(ProviderContainer container) => container
      .read(settingsPagesProvider)[NativeSheetRoutes.labs]!
      .sections
      .single
      .items
      .single;

  testWidgets('the page shows the switch as stored, with what Labs is for', (
    tester,
  ) async {
    final container = await open(tester, ['archived_chats']);

    final page = container.read(settingsPagesProvider)[NativeSheetRoutes.labs]!;
    expect(page.title, _l10n.labsTitle);
    expect(page.sections.single.footer, _l10n.labsFooter);
    final row = archivedRow(container);
    expect(row.title, _l10n.labsArchivedChats);
    expect(row.kind, NativeSheetItemKind.toggle);
    expect(row.value, isTrue);
  });

  testWidgets('the switch chooses the native screen and back, keeping it '
      'device-wide, and the page follows', (tester) async {
    final container = await open(tester, null);
    expect(archivedRow(container).value, isFalse);
    expect(
      container.read(nativeScreenChosenProvider(archivedChatsScreen)),
      isFalse,
    );

    await settle(
      tester,
      () => labs(container).handleChange(labsArchivedChatsRowId, true, _l10n),
    );
    expect(archivedRow(container).value, isTrue);
    expect(PreferencesStore.getStringList(PreferenceKeys.nativeScreens), [
      'archived_chats',
    ]);
    await settle(
      tester,
      () => container.read(nativeScreensOfferedProvider.future),
    );
    expect(
      container.read(nativeScreenChosenProvider(archivedChatsScreen)),
      isTrue,
    );

    await settle(
      tester,
      () => labs(container).handleChange(labsArchivedChatsRowId, false, _l10n),
    );
    expect(archivedRow(container).value, isFalse);
    expect(
      PreferencesStore.getStringList(PreferenceKeys.nativeScreens),
      isEmpty,
    );
  });

  testWidgets('another page\'s row is not its', (tester) async {
    final container = await open(tester, null);
    late bool handled;
    await settle(tester, () async {
      handled = await labs(container)
          .handleChange('chats.advanced', true, _l10n);
    });
    expect(handled, isFalse);
  });
}

SettingsPageModule labs(ProviderContainer container) => container
    .read(settingsPageModulesProvider)
    .whereType<LabsSettingsPages>()
    .single;

/// Pumps until [work] is done: the page update goes over the platform
/// channel, which answers between frames.
Future<void> settle(
  WidgetTester tester,
  Future<Object?> Function() work,
) async {
  var done = false;
  final running = work();
  unawaited(running.whenComplete(() => done = true));
  while (!done) {
    await tester.pump(const Duration(milliseconds: 10));
  }
  await running;
}
