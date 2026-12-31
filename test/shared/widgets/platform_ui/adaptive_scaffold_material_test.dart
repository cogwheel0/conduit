import 'package:checks/checks.dart';
import 'package:conduit/features/notes/utils/note_document_codec.dart';
import 'package:conduit/shared/widgets/adaptive_route_shell.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:fleather/fleather.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Pages on iOS are hosted by a [CupertinoPageScaffold], which provides no
/// [Material]. Material controls that pages place directly in their body
/// (the note checklist box, the channel message edit field, the reaction
/// chips) then rendered Flutter's "No Material widget found" error widget.
void main() {
  setUp(() {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
  });

  tearDown(() {
    PlatformUiCapabilities.resetDebugOverrides();
  });

  Future<void> pumpRoute(WidgetTester tester, Widget body) {
    return tester.pumpWidget(
      MaterialApp(
        home: AdaptiveRouteShell(
          backgroundColor: const Color(0xFFFFFFFF),
          body: body,
        ),
      ),
    );
  }

  testWidgets('the route colour also fills the strip under the keyboard', (
    tester,
  ) async {
    const grouped = Color(0xFFF2F2F7);
    await tester.pumpWidget(
      const MaterialApp(
        home: AdaptiveRouteShell(
          backgroundColor: grouped,
          body: Center(child: TextField()),
        ),
      ),
    );

    // The keyboard's rounded corners show the scaffold behind the inset
    // page; it must be the page's colour, not the default white.
    final scaffold = tester.widget<CupertinoPageScaffold>(
      find.byType(CupertinoPageScaffold),
    );
    check(scaffold.backgroundColor).equals(grouped);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final (what, whole) in [('its sides', false), ('all of them', true)]) {
    testWidgets('a route body keeps clear of the safe areas at $what, once', (
      tester,
    ) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(900, 400)
        ..padding = const FakeViewPadding(
          left: 62,
          top: 10,
          right: 44,
          bottom: 21,
        )
        ..viewPadding = const FakeViewPadding(
          left: 62,
          top: 10,
          right: 44,
          bottom: 21,
        );
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: AdaptiveRouteShell(
            bodySafeArea: whole,
            // What a page's own bar at its foot does.
            body: const SizedBox.expand(
              key: Key('body'),
              child: SafeArea(
                top: false,
                bottom: false,
                child: SizedBox.expand(key: Key('bar')),
              ),
            ),
          ),
        ),
      );
      for (final part in ['body', 'bar']) {
        check(because: part, tester.getRect(find.byKey(Key(part)))).equals(
          whole
              ? const Rect.fromLTRB(62, 10, 856, 379)
              : const Rect.fromLTRB(62, 0, 856, 400),
        );
      }
    });
  }

  testWidgets('a text field in an iOS route body has a Material ancestor', (
    tester,
  ) async {
    await pumpRoute(tester, const Center(child: TextField()));

    check(tester.takeException()).isNull();
    check(find.byType(CupertinoPageScaffold).evaluate()).isNotEmpty();
    check(find.byType(EditableText).evaluate()).isNotEmpty();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('action chips in an iOS route body render', (tester) async {
    await pumpRoute(
      tester,
      Center(
        child: ActionChip(label: const Text('👍 1'), onPressed: () {}),
      ),
    );

    check(tester.takeException()).isNull();
    check(find.text('👍 1').evaluate()).isNotEmpty();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('a note checklist renders its checkbox in an iOS route', (
    tester,
  ) async {
    final controller = FleatherController(
      document: documentFromMarkdown('- [ ] task\n'),
    );
    addTearDown(controller.dispose);

    await pumpRoute(
      tester,
      FleatherEditor(controller: controller, scrollable: false),
    );

    check(tester.takeException()).isNull();
    check(find.byType(ErrorWidget).evaluate()).isEmpty();
    check(
      find
          .byWidgetPredicate(
            (widget) => widget.runtimeType.toString() == 'FleatherCheckbox',
          )
          .evaluate(),
    ).isNotEmpty();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('the iOS body keeps the Cupertino text style', (tester) async {
    late TextStyle bodyStyle;
    await pumpRoute(
      tester,
      Builder(
        builder: (context) {
          bodyStyle = DefaultTextStyle.of(context).style;
          return const SizedBox.shrink();
        },
      ),
    );

    final context = tester.element(find.byType(SizedBox).last);
    check(bodyStyle.fontFamily)
        .equals(CupertinoTheme.of(context).textTheme.textStyle.fontFamily);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
