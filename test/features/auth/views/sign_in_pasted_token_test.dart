import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/adaptive_auth_harness.dart';

/// The sign-in page on a server that takes no pasted token any more.
void main() {
  const notice =
      'This server no longer accepts pasted tokens. Choose another sign-in '
      'method.';
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  // Open WebUI 0.14.2 and later take no pasted token from an app.
  for (final (version, retired) in [('0.14.3', true), ('0.14.1', false)]) {
    testWidgets('an account last signed in with a pasted token, on $version, '
        '${retired ? 'is told the server takes none' : 'keeps the token'}', (
      tester,
    ) async {
      final harness = AdaptiveAuthHarness(
        server: server,
        backendConfig: BackendConfig(version: version),
        savedUsername: 'jwt_user',
        savedAuthType: AuthTypes.token,
      );
      addTearDown(harness.dispose);

      await tester.pumpWidget(
        harness.build(initialLocation: Routes.authentication),
      );
      await tester.pumpAndSettle();

      expect(find.text(notice), retired ? findsOneWidget : findsNothing);
      // Password and the token, or password alone, with no methods to pick.
      expect(
        find.byType(AdaptiveSegmentedControl),
        retired ? findsNothing : findsOneWidget,
      );

      await harness.unmount(tester);
    });
  }

  // A server that takes none refuses the saved token, and the core deletes
  // that saved sign-in; the account keeps the fact.
  for (final (version, retired) in [('0.14.3', true), ('0.14.1', false)]) {
    testWidgets('an account whose refused pasted token was cleared, on '
        '$version, ${retired ? 'is told the server takes none' : 'is told '
              'nothing'}', (tester) async {
      final harness = AdaptiveAuthHarness(
        server: server,
        backendConfig: BackendConfig(version: version),
        lastSignedInWithPastedToken: true,
      );
      addTearDown(harness.dispose);

      await tester.pumpWidget(
        harness.build(initialLocation: Routes.authentication),
      );
      await tester.pumpAndSettle();

      expect(find.text(notice), retired ? findsOneWidget : findsNothing);

      await harness.unmount(tester);
    });
  }
}
