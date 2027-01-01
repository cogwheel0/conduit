import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/features/settings/views/settings_page_view.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Keeps what the page sends, and lets it have its turn when the test says so.
final class _Queue extends SettingsController {
  final changes = <(String, Object?)>[];

  /// How many of the changes have had their turn; null for all of them.
  int? handled;

  @override
  void handle(
    NativeSheetEvent event, {
    SettingsEventSource source = SettingsEventSource.nativeSheet,
  }) {
    if (event case NativeSheetControlChanged(:final id, :final value)) {
      changes.add((id, value));
    }
  }

  @override
  int get controlsQueued => changes.length;

  @override
  bool controlWaits(int number) => number > (handled ?? controlsQueued);
}

void main() {
  testWidgets('a field keeps its focus and what is typed in it as the page is '
      'described again, until the page has another text for it', (tester) async {
    NativeSheetDetailConfig form({
      String name = 'Home',
      String url = '',
      required String profile,
    }) => NativeSheetDetailConfig(
      id: 'connection',
      title: 'Connection',
      items: [
        NativeSheetItemConfig(
          id: 'name',
          title: 'Name',
          kind: NativeSheetItemKind.textField,
          value: name,
        ),
        NativeSheetItemConfig(
          id: 'url',
          title: 'URL',
          kind: NativeSheetItemKind.textField,
          value: url,
        ),
        NativeSheetItemConfig(
          id: 'profile',
          title: 'Profile',
          subtitle: profile,
        ),
      ],
    );
    final page = ValueNotifier(form(profile: 'Loading'));
    final controller = _Queue();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [settingsControllerProvider.overrideWithValue(controller)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ValueListenableBuilder(
            valueListenable: page,
            builder: (_, detail, _) => SettingsPageView(detail: detail),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Finder field(String id) => find.descendant(
      of: find.byKey(ValueKey<String>('settings-row-$id')),
      matching: find.byType(EditableText),
    );
    String text(String id) =>
        tester.widget<EditableText>(field(id)).controller.text;
    bool focused(String id) =>
        tester.widget<EditableText>(field(id)).focusNode.hasFocus;
    Future<void> describe(NativeSheetDetailConfig detail) async {
      page.value = detail;
      await tester.pump();
    }

    // Read in the meantime, the profile fills in; the URL is as it was.
    await tester.tap(field('url'));
    await tester.pump();
    await describe(form(profile: 'Default'));
    check(focused('url')).isTrue();
    await tester.enterText(field('url'), 'https://home');
    await describe(form(profile: 'Work'));
    check(text('url')).equals('https://home');
    check(focused('url')).isTrue();
    // Not done yet, so not sent either.
    check(controller.changes).isEmpty();

    // Done, and typed on while the page has still to say what it was given.
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.enterText(field('url'), 'https://home.example');
    await describe(form(url: 'https://home', profile: 'Work'));
    check(text('url')).equals('https://home.example');
    check(focused('url')).isTrue();

    // A text of the page's own takes its place.
    await describe(form(url: 'https://work', profile: 'Work'));
    check(text('url')).equals('https://work');

    // Two done together: the page drawn for the first has the second as it was.
    await tester.enterText(field('url'), 'https://a');
    await tester.enterText(field('name'), 'Shed');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    controller.handled = controller.controlsQueued - 1;
    await tester.enterText(field('name'), 'Shed 2');
    await describe(form(url: 'https://a', profile: 'Work'));
    check(text('name')).equals('Shed 2');
    await describe(form(name: 'Shed', url: 'https://a', profile: 'Work'));
    check(text('name')).equals('Shed 2');

    // Refused, its turn has come: the page's own text stands there again.
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    controller.handled = controller.controlsQueued - 1;
    await describe(form(name: 'Shed', url: 'https://a', profile: 'Home'));
    check(text('name')).equals('Shed 2');
    controller.handled = null;
    await describe(form(name: 'Shed', url: 'https://a', profile: 'Work'));
    check(text('name')).equals('Shed');
  });
}
