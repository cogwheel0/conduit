import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/services/native_sheet_refusal.dart';
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/features/settings/views/settings_page_view.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;

final class _Recording extends SettingsController {}

void main() {
  testWidgets(
    'a refusal goes as its field is filled, which keeps the keyboard',
    (tester) async {
      NativeSheetItemConfig field(
        String id,
        NativeSheetItemKind kind,
        String text,
      ) => NativeSheetItemConfig(
        id: id,
        title: id,
        sfSymbol: 'cube',
        kind: kind,
        value: text,
      );
      NativeSheetItemConfig refusal(String id) => NativeSheetItemConfig(
        id: nativeSheetRefusalId(id),
        title: 'Refused $id',
        sfSymbol: 'exclamationmark.triangle',
        kind: NativeSheetItemKind.info,
        destructive: true,
      );
      final container = ProviderContainer(
        overrides: [settingsControllerProvider.overrideWithValue(_Recording())],
      );
      addTearDown(container.dispose);
      final detail = NativeSheetDetailConfig(
        id: 'page',
        title: 'Page',
        sections: [
          NativeSheetSectionConfig(
            items: [
              field('name', NativeSheetItemKind.textField, ''),
              refusal('name'),
              field('prompt', NativeSheetItemKind.multilineTextField, ''),
              refusal('prompt'),
              field('schedule', NativeSheetItemKind.textField, 'whenever'),
              refusal('schedule'),
            ],
          ),
        ],
      );
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: SettingsPageView(detail: detail),
          ),
        ),
      );
      Finder input(String id) => find.descendant(
        of: find.byKey(ValueKey<String>('settings-row-$id')),
        matching: find.byType(EditableText),
      );
      for (final (id, text, blank) in [
        ('name', 'L', ' '),
        ('prompt', 'L', ' '),
        ('schedule', 'every day', 'whenever'),
      ]) {
        final said = find.text('Refused $id');
        await tester.showKeyboard(input(id));
        final focused = tester.widget<EditableText>(input(id)).focusNode;
        tester.testTextInput.enterText(blank);
        await tester.pump();
        check(said.evaluate()).isNotEmpty();
        tester.testTextInput.enterText(text);
        await tester.pump();
        check(said.evaluate()).isEmpty();
        final now = tester.widget<EditableText>(input(id));
        check(now.focusNode).identicalTo(focused);
        check(now.focusNode.hasFocus).isTrue();
        check(now.controller.text).equals(text);
        tester.testTextInput.enterText(blank);
        await tester.pump();
        check(said.evaluate()).isNotEmpty();
        tester.testTextInput.enterText(text);
        await tester.pump();
      }
      check(find.textContaining('Refused').evaluate()).isEmpty();
    },
  );
}
