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

  NativeSheetItemConfig row(ProviderContainer container, String id) => container
      .read(settingsPagesProvider)[NativeSheetRoutes.labs]!
      .sections
      .expand((section) => section.items)
      .singleWhere((item) => item.id == id);

  testWidgets('the page shows the switches as stored, with what Labs is for, '
      'what the chat list lacks and what the chat page needs', (tester) async {
    final container = await open(tester, ['chat_list']);

    final page = container.read(settingsPagesProvider)[NativeSheetRoutes.labs]!;
    expect(page.title, _l10n.labsTitle);
    expect(page.sections.map((section) => section.footer), [
      _l10n.labsFooter,
      _l10n.labsChatListFooter,
      _l10n.labsChatPageFooter,
    ]);
    final archived = row(container, labsArchivedChatsRowId);
    expect(archived.title, _l10n.labsArchivedChats);
    expect(archived.kind, NativeSheetItemKind.toggle);
    expect(archived.value, isFalse);
    final chatList = row(container, labsChatListRowId);
    expect(chatList.title, _l10n.labsChatList);
    expect(chatList.kind, NativeSheetItemKind.toggle);
    expect(chatList.value, isTrue);
    final chatPage = row(container, labsChatPageRowId);
    expect(chatPage.title, _l10n.labsChatPage);
    expect(chatPage.kind, NativeSheetItemKind.toggle);
    expect(chatPage.value, isFalse);
  });

  test('a release build offers no chat page switch', () {
    final ids = buildLabsPage(
      _l10n,
      chosen: const {},
      offerChatPage: false,
    ).sections.expand((section) => section.items).map((item) => item.id);
    expect(ids, [labsArchivedChatsRowId, labsChatListRowId]);
  });

  for (final (id, screen) in [
    (labsArchivedChatsRowId, archivedChatsScreen),
    (labsChatListRowId, chatListScreen),
    (labsChatPageRowId, chatPageScreen),
  ]) {
    testWidgets('the switch $id chooses its native screen and back, keeping '
        'it device-wide, and the page follows', (tester) async {
      final container = await open(tester, null);
      expect(row(container, id).value, isFalse);
      expect(container.read(nativeScreenChosenProvider(screen)), isFalse);

      await settle(tester, () => labs(container).handleChange(id, true, _l10n));
      expect(row(container, id).value, isTrue);
      expect(PreferencesStore.getStringList(PreferenceKeys.nativeScreens), [
        screen.id,
      ]);
      await settle(
        tester,
        () => container.read(nativeScreensOfferedProvider.future),
      );
      expect(container.read(nativeScreenChosenProvider(screen)), isTrue);

      await settle(
        tester,
        () => labs(container).handleChange(id, false, _l10n),
      );
      expect(row(container, id).value, isFalse);
      expect(
        PreferencesStore.getStringList(PreferenceKeys.nativeScreens),
        isEmpty,
      );
    });
  }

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
