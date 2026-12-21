import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/adaptive_auth_harness.dart';

/// Leaving the in-app SSO page, however it is left, gives the sign-in page
/// back ready: its button is not left signing in.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  // The app's router refreshes on any change it follows (auth, the active
  // server, the backend), and a refresh leaves an awaited push unanswered.
  for (final refreshed in [false, true]) {
    testWidgets('back from the SSO page'
        '${refreshed ? ' after the router refreshed' : ''}: the sign-in '
        'button is ready again', (tester) async {
      debugIsWebViewSupportedOverride = true;
      addTearDown(() => debugIsWebViewSupportedOverride = null);
      final harness = AdaptiveAuthHarness(
        server: server,
        backendConfig: null,
        serverSays: const BackendConfig(
          version: '0.14.3',
          oauthProviders: OAuthProviders(google: 'Google'),
        ),
      )..routeExtraLost.value = true;
      addTearDown(harness.dispose);
      await tester.pumpWidget(
        harness.build(initialLocation: Routes.authentication),
      );
      await tester.pumpAndSettle();
      final button = find.byKey(
        const ValueKey<String>('authentication-sign-in-button'),
      );

      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.text('SSO page'), findsOneWidget);
      if (refreshed) {
        harness.router.refresh();
        await tester.pumpAndSettle();
      }
      harness.router.pop();
      // Not settled: a button left signing in spins for ever.
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(find.text('SSO page'), findsNothing);
      final ready = tester.widget<ConduitButton>(button);
      expect(ready.isLoading, isFalse);
      expect(ready.onPressed, isNotNull);

      await harness.unmount(tester);
    });
  }
}
