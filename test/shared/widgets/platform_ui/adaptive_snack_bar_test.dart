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
