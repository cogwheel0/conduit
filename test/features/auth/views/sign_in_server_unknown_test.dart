import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/services/api_service.dart';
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

  testWidgets('opened without the server\'s config, a server that is there '
      'but gives none this app can read gets today\'s methods', (
    tester,
  ) async {
    debugIsWebViewSupportedOverride = true;
    addTearDown(() => debugIsWebViewSupportedOverride = null);
    final harness = AdaptiveAuthHarness(server: server, backendConfig: null)
      ..serverHealth = HealthCheckResult.healthy;
    addTearDown(harness.dispose);
    await tester.pumpWidget(
      harness.build(initialLocation: Routes.authentication),
    );
    await tester.pumpAndSettle();

    final selector = tester.widget<AdaptiveSegmentedControl>(
      find.byType(AdaptiveSegmentedControl),
    );
    check(selector.labels).deepEquals(['Password', 'SSO', 'Token']);
    expect(find.text('Retry'), findsNothing);
    await harness.unmount(tester);
  });

  testWidgets('a Retry that reaches a server taking no pasted token says so '
      'to an account last signed in with one', (tester) async {
    debugIsWebViewSupportedOverride = true;
    addTearDown(() => debugIsWebViewSupportedOverride = null);
    final harness = AdaptiveAuthHarness(
      server: server,
      backendConfig: null,
      savedUsername: 'jwt_user',
      savedAuthType: AuthTypes.token,
    );
    addTearDown(harness.dispose);
    await tester.pumpWidget(
      harness.build(initialLocation: Routes.authentication),
    );
    await tester.pumpAndSettle();
    expect(find.text('Retry'), findsOneWidget);

    harness.serverSays = const BackendConfig(version: '0.14.3');
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(
      find.text(
        'This server no longer accepts pasted tokens. Choose another '
        'sign-in method.',
      ),
      findsOneWidget,
    );
    await harness.unmount(tester);
  });

  testWidgets('left while it still asks the server, it does nothing when '
      'the answer comes', (tester) async {
    debugIsWebViewSupportedOverride = true;
    addTearDown(() => debugIsWebViewSupportedOverride = null);
    final held = Completer<void>();
    final harness = AdaptiveAuthHarness(
      server: server,
      backendConfig: null,
      serverSays: const BackendConfig(version: '0.14.3'),
    )..serverAnswerHeld = held;
    addTearDown(harness.dispose);
    await tester.pumpWidget(
      harness.build(initialLocation: Routes.authentication),
    );
    await tester.pump();

    await harness.unmount(tester);
    held.complete();
    await tester.pump();

    expect(tester.takeException(), isNull);
  });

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
