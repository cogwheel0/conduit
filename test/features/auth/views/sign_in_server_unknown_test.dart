import 'package:checks/checks.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/adaptive_auth_harness.dart';

/// A sign-in page opened without what the server offers (restored at
/// launch, or reached after a sign-out or an account change) asks the
/// server first, and never guesses the methods.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );
  const sso = OAuthProviders(google: 'Google');

  for (final (version, methods) in [
    ('0.14.3', ['Password', 'SSO']),
    ('0.14.1', ['Password', 'SSO', 'Token']),
  ]) {
    testWidgets('opened without the server\'s config, on $version it offers '
        '${methods.join(', ')} as the server says', (tester) async {
      debugIsWebViewSupportedOverride = true;
      addTearDown(() => debugIsWebViewSupportedOverride = null);
      final harness = AdaptiveAuthHarness(
        server: server,
        backendConfig: null,
        serverSays: BackendConfig(version: version, oauthProviders: sso),
      );
      addTearDown(harness.dispose);

      await tester.pumpWidget(
        harness.build(initialLocation: Routes.authentication),
      );
      await tester.pumpAndSettle();

      final selector = tester.widget<AdaptiveSegmentedControl>(
        find.byType(AdaptiveSegmentedControl),
      );
      check(selector.labels).deepEquals(methods);

      await harness.unmount(tester);
    });
  }

  testWidgets('opened without the server\'s config and unable to reach it, it '
      'offers no method and says so, with Retry', (tester) async {
    debugIsWebViewSupportedOverride = true;
    addTearDown(() => debugIsWebViewSupportedOverride = null);
    final harness = AdaptiveAuthHarness(server: server, backendConfig: null);
    addTearDown(harness.dispose);

    await tester.pumpWidget(
      harness.build(initialLocation: Routes.authentication),
    );
    await tester.pumpAndSettle();

    expect(find.byType(AdaptiveSegmentedControl), findsNothing);
    expect(
      find.text("Couldn't connect. Double-check the address and try again."),
      findsOneWidget,
    );
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Continue with SSO'), findsNothing);

    await harness.unmount(tester);
  });
}
