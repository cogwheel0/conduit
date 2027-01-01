import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/views/settings_page_view.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/features/settings_pages/settings_page_parts.dart'
    show settingsWordToCome;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('a word still to come has its room, and is not read out', (
    tester,
  ) async {
    NativeSheetItemConfig plain(String id, String value) =>
        NativeSheetItemConfig(
          id: id,
          title: 'Default Model',
          subtitle: value,
          sfSymbol: 'cube',
        );
    NativeSheetItemConfig picker(String id, String value) =>
        NativeSheetItemConfig(
          id: id,
          title: 'Default Model',
          sfSymbol: 'cube',
          kind: NativeSheetItemKind.dropdown,
          value: 'chosen',
          options: [NativeSheetOptionConfig(id: 'chosen', label: value)],
        );
    final semantics = tester.ensureSemantics();
    try {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: SettingsPageView(
              detail: NativeSheetDetailConfig(
                id: 'chats',
                title: 'Chats',
                items: [
                  plain('row', settingsWordToCome),
                  plain('row-named', 'Reader'),
                  picker('picker', settingsWordToCome),
                  picker('picker-named', 'Reader'),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Finder row(String id) =>
          find.byKey(ValueKey<String>('settings-row-$id'));
      for (final id in ['row', 'picker']) {
        check(tester.getSize(row(id)).height)
            .equals(tester.getSize(row('$id-named')).height);
        check(tester.getSemantics(row(id)).label).equals('Default Model');
      }
    } finally {
      semantics.dispose();
    }
  });
}
