import 'package:checks/checks.dart';
import 'package:conduit/features/navigation/widgets/responsive_drawer_layout.dart';
import 'package:conduit/platform/notice_time.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'responsive_drawer_layout_test_support.dart';

/// A page in a navigator and a scaffold of its own, as the app's pages are, beside
/// the sidebar.
Future<(ResponsiveDrawerLayoutState, BuildContext page, BuildContext sidebar)>
_open(
  WidgetTester tester,
  TargetPlatform platform, {
  Size size = drawerTestMobileSize,
  VoidCallback? onSend,
}) async {
  PlatformUiCapabilities.debugPlatformOverride = platform;
  PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
  PlatformUiCapabilities.debugNativeIOS26Override =
      platform == TargetPlatform.iOS;
  addTearDown(PlatformUiCapabilities.resetDebugOverrides);
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: ResponsiveDrawerLayout(
        drawer: const Material(child: Center(child: Text('Chats'))),
        child: Navigator(
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => Scaffold(
              body: RoomForNotice(
                child: Column(
                  children: [
                    const Expanded(child: Text('A chat')),
                    TextButton(onPressed: onSend, child: const Text('Send')),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  final layout = tester.state<ResponsiveDrawerLayoutState>(
    find.byType(ResponsiveDrawerLayout),
  );
  layout.open();
  await tester.pumpAndSettle();
  return (
    layout,
    tester.element(find.text('A chat')),
    tester.element(find.text('Chats')),
  );
}

void main() {
  const said = 'A change of the profile was not saved.';
  final notice = find.text(said);

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    for (final fromPage in [true, false]) {
      for (final action in [null, 'Undo']) {
        testWidgets('on ${platform.name}, a notice '
            '${action == null ? '' : 'with a button '}of the '
            '${fromPage ? 'page' : 'sidebar'} stands over the open sidebar, '
            'whole, and is read out', (tester) async {
          final semantics = tester.ensureSemantics();
          final (_, page, sidebar) = await _open(tester, platform);
          var undone = 0;
          AdaptiveSnackBar.show(
            fromPage ? page : sidebar,
            message: said,
            action: action,
            onActionPressed: () => undone++,
          );
          await tester.pump();
          await tester.pump(const Duration(seconds: 1));

          check(notice.evaluate()).length.equals(1);
          final there = tester.getRect(notice);
          check(there.left).isGreaterOrEqual(0);
          check(there.right).isLessOrEqual(drawerTestMobileSize.width);
          expect(find.bySemanticsLabel(RegExp(said)), findsWidgets);
          if (action != null) {
            await tester.tap(find.text(action));
            check(undone).equals(1);
          }
          await tester.pump(const Duration(seconds: 6));
          await tester.pumpAndSettle();
          expect(notice, findsNothing);
          semantics.dispose();
        });
      }
    }
  }

  testWidgets('beside a docked sidebar, a notice stays on the page', (
    tester,
  ) async {
    final (_, page, _) = await _open(
      tester,
      TargetPlatform.android,
      size: drawerTestTabletSize,
    );
    AdaptiveSnackBar.show(page, message: said);
    await tester.pumpAndSettle();
    final scaffold = find.byType(Scaffold);
    expect(find.descendant(of: scaffold, matching: notice), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  for (final waits in [false, true]) {
    testWidgets('one that stays ${waits ? 'and waits for another ' : ''}leaves '
        'the message box free once the sidebar closes', (tester) async {
      debugSetNoticeTime((untilClosed: true, atLeast: Duration.zero));
      addTearDown(debugSetNoticeTime);
      var sent = 0;
      final (layout, page, _) = await _open(
        tester,
        TargetPlatform.android,
        onSend: () => sent++,
      );
      if (waits) AdaptiveSnackBar.show(page, message: 'Saved');
      final close = AdaptiveSnackBar.show(page, message: said, action: 'Retry');
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      layout.close();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      check(notice.hitTestable().evaluate()).length.equals(1);
      await tester.tap(find.text('Send'));
      check(sent).equals(1);
      // What took it away over the sidebar does so here.
      close();
      await tester.pumpAndSettle();
      expect(notice, findsNothing);
    });
  }

  for (final closes in [false, true]) {
    testWidgets('one that waited is over a dialog, not on the page under it'
        '${closes ? ', once the sidebar has closed, too' : ''}', (
      tester,
    ) async {
      final (layout, page, sidebar) = await _open(
        tester,
        TargetPlatform.android,
      );
      AdaptiveSnackBar.show(page, message: 'Saved');
      await tester.pumpAndSettle();
      showDialog<void>(
        context: sidebar,
        builder: (_) => const AlertDialog(content: Text('Rename')),
      ).ignore();
      await tester.pumpAndSettle();
      AdaptiveSnackBar.show(
        tester.element(find.text('Rename')),
        message: said,
      );
      if (closes) layout.close();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      expect(find.text('Saved'), findsNothing);
      check(notice.hitTestable().evaluate()).length.equals(1);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(notice, findsNothing);
    });
  }

  testWidgets('one said as the sidebar goes is the page\'s', (tester) async {
    final (layout, page, _) = await _open(tester, TargetPlatform.android);
    layout.close();
    await tester.pump();
    AdaptiveSnackBar.show(page, message: said);
    await tester.pumpAndSettle();
    final scaffold = find.byType(Scaffold);
    expect(find.descendant(of: scaffold, matching: notice), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(notice, findsNothing);
  });
}
