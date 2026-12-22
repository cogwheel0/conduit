import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show TextField;

import 'support/adaptive_auth_harness.dart';

/// What the sign-in page says for a sign-in that failed.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  // The sign-in reads the auth manager's own words for a server out of
  // reach or too slow, and shows the page's specific message for each
  // rather than the general "couldn't sign you in".
  for (final (failure, shown) in [
    (signInUnreachableMessage, 'Unable to connect to server'),
    (signInTimedOutMessage, 'The request timed out'),
    (openWebUiAccountArchivedMessage, 'Your account has been archived'),
  ]) {
    testWidgets('a sign-in that fails with "$failure" says so', (tester) async {
      debugIsWebViewSupportedOverride = false;
      addTearDown(() => debugIsWebViewSupportedOverride = null);
      final harness = AdaptiveAuthHarness(
        server: server,
        backendConfig: const BackendConfig(enableLdap: true),
        authActions: _FailingAuthActions(failure),
      );
      addTearDown(harness.dispose);

      await tester.pumpWidget(
        harness.build(initialLocation: Routes.authentication),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('LDAP'));
      await tester.pumpAndSettle();
      final fields = find.descendant(
        of: find.byKey(const ValueKey('ldap_form')),
        matching: find.byType(TextField),
      );
      await tester.enterText(fields.at(0), 'ldapuser');
      await tester.enterText(fields.at(1), 'password');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sign In with LDAP'));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 500));
      }

      expect(find.textContaining(shown), findsOneWidget);
      expect(find.textContaining("couldn't sign you in"), findsNothing);

      await harness.unmount(tester);
    });
  }

  // The saved password was refused at launch, before the page opened.
  testWidgets('a saved sign-in of an archived account says so when the page '
      'opens', (tester) async {
    final harness = AdaptiveAuthHarness(
      server: server,
      savedUsername: 'riley@example.test',
      authState: const AuthState(
        status: AuthStatus.credentialError,
        error: openWebUiAccountArchivedMessage,
      ),
    );
    addTearDown(harness.dispose);

    await tester.pumpWidget(
      harness.build(initialLocation: Routes.authentication),
    );
    await tester.pumpAndSettle();

    expect(
      find.textContaining('Your account has been archived'),
      findsOneWidget,
    );

    await harness.unmount(tester);
  });

  // The auth state's error is the active account's. Change Server opens the
  // sign-in of a server that becomes active only with its first attempt.
  for (final (name, onNewServer) in [
    ('is not told on the form of another server', true),
    ('is told when its own sign-in opens again', false),
  ]) {
    testWidgets('a refusal of the account in use $name', (tester) async {
      final harness = AdaptiveAuthHarness(
        server: onNewServer
            ? const ServerConfig(
                id: 'server-2',
                name: 'Open WebUI',
                url: 'https://second.example',
              )
            : server,
        activeServer: server,
        backendConfig: onNewServer ? const BackendConfig() : null,
        serverSays: const BackendConfig(),
        authState: const AuthState(
          status: AuthStatus.error,
          error: openWebUiAccountArchivedMessage,
        ),
      )..routeExtraLost.value = !onNewServer;
      addTearDown(harness.dispose);

      await tester.pumpWidget(
        harness.build(initialLocation: Routes.authentication),
      );
      await tester.pumpAndSettle();

      expect(find.byType(TextField), findsNWidgets(2));
      expect(
        find.textContaining('Your account has been archived'),
        onNewServer ? findsNothing : findsOneWidget,
      );

      await harness.unmount(tester);
    });
  }
}

/// Fails every LDAP sign-in with [message], as the auth manager words a
/// failure (the sign-in page reads a refused attempt's error the same way).
class _FailingAuthActions extends Fake implements AuthActions {
  _FailingAuthActions(this.message);

  final String message;

  @override
  Future<bool> ldapLogin(
    String username,
    String password, {
    bool rememberCredentials = false,
  }) async => throw Exception(message);
}
