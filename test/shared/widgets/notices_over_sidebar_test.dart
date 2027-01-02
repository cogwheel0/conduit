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

  testWidgets('one with a button that goes by itself leaves the message box free '
      'once the sidebar closes, for the rest of its time', (tester) async {
    var sent = 0;
    final (layout, page, _) = await _open(
      tester,
      TargetPlatform.android,
      onSend: () => sent++,
    );
    AdaptiveSnackBar.show(page, message: said, action: 'Retry');
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    layout.close();
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    check(layout.isOpen).isFalse();
    expect(notice.hitTestable(), findsOneWidget);
    await tester.tap(find.text('Send'));
    check(sent).equals(1);
    await tester.pump(const Duration(milliseconds: 1500));
    await tester.pump(const Duration(seconds: 1));
    expect(notice, findsNothing);
  });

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
      AdaptiveSnackBar.show(tester.element(find.text('Rename')), message: said);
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

  final onPage = find.descendant(of: find.byType(Scaffold), matching: notice);
  // iOS draws it over the scaffold.
  final inPage = find.descendant(
    of: find.byType(Navigator).last,
    matching: notice,
  );

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    for (final drags in [0.0, 200.0, 400.0]) {
      testWidgets('on ${platform.name}, one that is on the page as the sidebar '
          '${drags > 0 ? 'is dragged $drags' : 'goes'} open stands over it, and is taken '
          'away there', (tester) async {
        final (layout, page, _) = await _open(tester, platform);
        layout.close();
        await tester.pumpAndSettle();
        final drag = drags > 0
            ? await tester.startGesture(const Offset(5, 400))
            : null;
        await drag?.moveBy(const Offset(40, 0));
        await drag?.moveBy(Offset(drags, 0));
        await tester.pump();
        final close = AdaptiveSnackBar.show(
          page,
          message: said,
          action: 'Undo',
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(inPage, findsOneWidget);

        drag == null ? layout.open() : await drag.up();
        await tester.pump();
        expect(inPage, findsNothing);
        await tester.pump(const Duration(seconds: 1));
        check(layout.isOpen).isTrue();
        expect(inPage, findsNothing);
        check(notice.evaluate()).length.equals(1);
        check(tester.getRect(notice).right)
            .isLessOrEqual(drawerTestMobileSize.width);
        close();
        await tester.pumpAndSettle();
        expect(notice, findsNothing);
      });
    }
  }

  testWidgets('those that wait on the page come over the sidebar, each in its '
      'turn', (tester) async {
    final (layout, page, _) = await _open(tester, TargetPlatform.android);
    layout.close();
    await tester.pumpAndSettle();
    AdaptiveSnackBar.show(page, message: 'Saved');
    AdaptiveSnackBar.show(page, message: said);
    await tester.pumpAndSettle();
    layout.open();
    await tester.pumpAndSettle();
    final scaffold = find.byType(Scaffold);
    expect(find.text('Saved'), findsOneWidget);
    expect(
      find.descendant(of: scaffold, matching: find.text('Saved')),
      findsNothing,
    );
    expect(notice, findsNothing);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.text('Saved'), findsNothing);
    expect(notice, findsOneWidget);
    expect(onPage, findsNothing);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(notice, findsNothing);
  });

  testWidgets('one that waited and means nothing any more is not seen once the '
      'sidebar has closed', (tester) async {
    final (layout, page, _) = await _open(tester, TargetPlatform.android);
    AdaptiveSnackBar.show(page, message: 'Saved');
    AdaptiveSnackBar.show(page, message: said, whileMeant: () => false);
    await tester.pumpAndSettle();
    expect(find.text('Saved'), findsOneWidget);
    layout.close();
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      expect(notice, findsNothing);
    }
    expect(find.text('Saved'), findsNothing);
  });

  testWidgets('after a drag that ended closed, though it was asked to open in '
      'the middle, one is the page\'s', (tester) async {
    final (layout, page, _) = await _open(tester, TargetPlatform.android);
    layout.close();
    await tester.pumpAndSettle();
    final drag = await tester.startGesture(const Offset(5, 400));
    await drag.moveBy(const Offset(40, 0));
    await drag.moveBy(const Offset(60, 0));
    layout.open();
    await drag.moveBy(const Offset(-200, 0));
    await tester.pump(const Duration(seconds: 1));
    await drag.up();
    await tester.pumpAndSettle();
    check(layout.isOpen).isFalse();
    AdaptiveSnackBar.show(page, message: said);
    await tester.pumpAndSettle();
    expect(onPage, findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('one that stays goes to the page as the sidebar is docked, and '
      'over it again on a phone\'s width', (tester) async {
    debugSetNoticeTime((untilClosed: true, atLeast: Duration.zero));
    addTearDown(debugSetNoticeTime);
    final (_, page, _) = await _open(tester, TargetPlatform.android);
    final close = AdaptiveSnackBar.show(page, message: said, action: 'Retry');
    await tester.pumpAndSettle();
    expect(onPage, findsNothing);
    tester.view.physicalSize = drawerTestTabletSize;
    await tester.pumpAndSettle();
    expect(onPage, findsOneWidget);
    tester.view.physicalSize = drawerTestMobileSize;
    await tester.pumpAndSettle();
    expect(notice, findsOneWidget);
    expect(onPage, findsNothing);
    close();
    await tester.pumpAndSettle();
    expect(notice, findsNothing);
  });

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
