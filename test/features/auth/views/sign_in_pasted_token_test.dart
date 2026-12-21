import 'dart:async';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:dio/dio.dart';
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

  // The start found the saved token refused (Open WebUI's words for a token
  // it takes no more), cleared it, and left that refusal as the auth error.
  testWidgets('after the start cleared a refused pasted token, the notice '
      'stays over the refusal', (tester) async {
    final request = RequestOptions(path: '/api/v1/auths/');
    final refusal = DioException(
      requestOptions: request,
      type: DioExceptionType.badResponse,
      response: Response<Object>(
        requestOptions: request,
        statusCode: 401,
        data: {'detail': '401 Unauthorized'},
      ),
    );
    final harness = AdaptiveAuthHarness(
      server: server,
      backendConfig: const BackendConfig(version: '0.14.3'),
      lastSignedInWithPastedToken: true,
      authState: AuthState(
        status: AuthStatus.credentialError,
        error: safeLoginFailureMessage(refusal, credentialRequest: true),
      ),
    );
    addTearDown(harness.dispose);

    await tester.pumpWidget(
      harness.build(initialLocation: Routes.authentication),
    );
    await tester.pumpAndSettle();

    expect(find.text(notice), findsOneWidget);

    await harness.unmount(tester);
  });

  // Opened with no server of its own, the page reads the active one once the
  // saved sign-in is read.
  testWidgets('left while it reads the saved sign-in, it does nothing when '
      'the read ends', (tester) async {
    final held = Completer<void>();
    final harness =
        AdaptiveAuthHarness(
            server: server,
            backendConfig: null,
            serverSays: const BackendConfig(version: '0.14.3'),
          )
          ..routeExtraLost.value = true
          ..savedSignInHeld = held;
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
}
