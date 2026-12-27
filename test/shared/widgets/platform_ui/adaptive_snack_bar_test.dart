import 'package:checks/checks.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// The workspace editors keep the root navigator's context to report a save
/// after their page may be gone. That context sits above the navigator's
/// overlay, so the iOS banner threw "No Overlay widget found" and a prompt
/// the server had saved was reported as "Couldn't save".
void main() {
  setUp(() {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
  });

  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  testWidgets('an iOS banner shows from a root navigator context', (
    tester,
  ) async {
    final navigatorKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigatorKey,
        home: const Scaffold(body: SizedBox.expand()),
      ),
    );

    AdaptiveSnackBar.show(
      navigatorKey.currentContext!,
      message: 'Prompt saved',
      type: AdaptiveSnackBarType.success,
    );
    await tester.pump();

    check(tester.takeException()).isNull();
    check(find.text('Prompt saved').evaluate()).isNotEmpty();

    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('an Android notice with an action leaves by itself', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: SizedBox.expand())),
    );
    AdaptiveSnackBar.show(
      tester.element(find.byType(SizedBox).first),
      message: 'Draft not saved',
      action: 'Retry',
    );
    await tester.pumpAndSettle();
    check(find.text('Draft not saved').evaluate()).isNotEmpty();

    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    check(find.text('Draft not saved').evaluate()).isEmpty();
  });

  group('on Android, over what lies on the page,', () {
    late BuildContext page;
    BuildContext? popup;

    Future<void> open(WidgetTester tester, {bool dialog = false}) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
      popup = null;
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox.expand())),
      );
      page = tester.element(find.byType(SizedBox).first);
      Widget build(BuildContext context) {
        popup = context;
        return Material(
          child: SizedBox(
            height: 500,
            width: double.infinity,
            child: TextButton(onPressed: () {}, child: const Text('Copy')),
          ),
        );
      }

      dialog
          ? showDialog<void>(context: page, builder: build).ignore()
          : showModalBottomSheet<void>(
              context: page,
              isScrollControlled: true,
              builder: build,
            ).ignore();
      await tester.pumpAndSettle();
    }

    final seen = find.text('Not shared').hitTestable();

    for (final dialog in [false, true]) {
      for (final (asked, context) in [
        ('it', () => popup!),
        ('the page', () => page),
        ('the navigator', () => Navigator.of(page).context),
      ]) {
        testWidgets('a notice of $asked is seen above a '
            '${dialog ? 'dialog' : 'sheet'}, once, and leaves', (tester) async {
          await open(tester, dialog: dialog);
          AdaptiveSnackBar.show(context(), message: 'Not shared');
          await tester.pumpAndSettle();

          check(seen.evaluate()).length.equals(1);
          check(find.text('Not shared').evaluate()).length.equals(1);
          await tester.pump(const Duration(seconds: 5));
          await tester.pumpAndSettle();
          check(find.text('Not shared').evaluate()).isEmpty();
        });
      }
    }

    testWidgets('the sheet can still be used, and closed under the '
        'notice', (tester) async {
      await open(tester);
      AdaptiveSnackBar.show(popup!, message: 'Not shared');
      await tester.pumpAndSettle();
      check(find.text('Copy').hitTestable().evaluate()).isNotEmpty();

      Navigator.of(popup!).pop();
      await tester.pumpAndSettle();
      check(seen.evaluate()).isNotEmpty();
      await tester.drag(seen, const Offset(0, 200));
      await tester.pumpAndSettle();
      check(find.text('Not shared').evaluate()).isEmpty();
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('its action runs once and takes it away', (tester) async {
      await open(tester);
      var tried = 0;
      AdaptiveSnackBar.show(
        popup!,
        message: 'Not shared',
        action: 'Retry',
        onActionPressed: () => tried++,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      check(tried).equals(1);
      check(find.text('Not shared').evaluate()).isEmpty();
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('a newer one takes its place, and what each gave takes away '
        'its own only', (tester) async {
      await open(tester);
      final first = AdaptiveSnackBar.show(popup!, message: 'Not shared');
      await tester.pumpAndSettle();
      final second = AdaptiveSnackBar.show(popup!, message: 'Shared');
      await tester.pumpAndSettle();
      check(find.text('Not shared').evaluate()).isEmpty();
      first();
      await tester.pumpAndSettle();
      check(find.text('Shared').hitTestable().evaluate()).isNotEmpty();
      second();
      await tester.pumpAndSettle();
      check(find.text('Shared').evaluate()).isEmpty();
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('one said as the sheet closes is the page\'s', (tester) async {
      await open(tester);
      Navigator.of(popup!).pop();
      AdaptiveSnackBar.show(page, message: 'Not shared');
      await tester.pumpAndSettle();
      check(
        find
            .descendant(
              of: find.byType(Scaffold),
              matching: find.text('Not shared'),
            )
            .evaluate(),
      ).length.equals(1);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('clear takes away the notice shown and one behind it '
        '(${platform.name})', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = platform;
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox.expand())),
      );
      final context = tester.element(find.byType(SizedBox).first);
      AdaptiveSnackBar.show(context, message: 'About the herons');
      AdaptiveSnackBar.show(context, message: 'About the egrets');
      await tester.pump(const Duration(seconds: 1));
      check(find.textContaining('About the').evaluate()).isNotEmpty();

      AdaptiveSnackBar.clear(context);
      await tester.pumpAndSettle();
      check(find.textContaining('About the').evaluate()).isEmpty();
      await tester.pump(const Duration(seconds: 5));
    });
  }
}
