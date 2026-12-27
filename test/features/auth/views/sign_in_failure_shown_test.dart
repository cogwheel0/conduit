import 'dart:async';

import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/connection_components.dart';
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
  for (final (failure, shown, settingsKept) in [
    (signInUnreachableMessage, 'Unable to connect to server', true),
    (signInTimedOutMessage, 'The request timed out', true),
    (openWebUiAccountArchivedMessage, 'Your account has been archived', true),
    // It is reached even when what the server offers cannot be saved first, or
    // the save never ends.
    (openWebUiAccountArchivedMessage, 'Your account has been archived', false),
    (openWebUiAccountArchivedMessage, 'Your account has been archived', null),
  ]) {
    testWidgets('a sign-in that fails with "$failure" says so'
        '${switch (settingsKept) {
          true => '',
          false => ', the server\'s settings not saved',
          null => ', the server\'s settings still being saved',
        }}', (
      tester,
    ) async {
      debugIsWebViewSupportedOverride = false;
      addTearDown(() => debugIsWebViewSupportedOverride = null);
      final harness = AdaptiveAuthHarness(
        server: server,
        backendConfig: const BackendConfig(enableLdap: true),
        authActions: _FailingAuthActions(failure),
        saveServerSettings: switch (settingsKept) {
          true => null,
          false => () async => throw StateError('nothing can be saved'),
          null => () => Completer<void>().future,
        },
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

  testWidgets('a username typed before the saved one is read stays, and so '
      'does the cursor', (tester) async {
    final savedRead = Completer<void>();
    final harness = AdaptiveAuthHarness(
      server: server,
      platform: TargetPlatform.iOS,
      savedUsername: 'avery@example.test',
    )..savedSignInHeld = savedRead;
    addTearDown(harness.dispose);
    await tester.pumpWidget(
      harness.build(initialLocation: Routes.authentication),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(EditableText).first, 'riley@ex');
    savedRead.complete();
    await tester.pumpAndSettle();

    expect(find.text('riley@ex'), findsOneWidget);
    expect(find.text('avery@example.test'), findsNothing);
    final [username, password] = tester
        .widgetList<EditableText>(find.byType(EditableText))
        .toList();
    expect(username.focusNode.hasFocus, isTrue);
    expect(password.focusNode.hasFocus, isFalse);

    await harness.unmount(tester);
  });

  // The auth state's error, and the saved sign-in, are the active account's.
  // Change Server opens the sign-in of a server that becomes active only with
  // its first attempt.
  for (final (name, onNewServer, savedOf, filledIn) in [
    ('is not told on the form of another server', true, null, ''),
    (
      'is told when its own sign-in opens again',
      false,
      null,
      'avery@example.test',
    ),
    (
      'is told, without the name of another account whose sign-in is saved',
      false,
      'server-3',
      '',
    ),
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
        savedUsername: 'avery@example.test',
        savedAccountId: savedOf,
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
        tester
            .widget<EditableText>(find.byType(EditableText).first)
            .controller
            .text,
        filledIn,
      );
      expect(
        find.textContaining('Your account has been archived'),
        onNewServer ? findsNothing : findsOneWidget,
      );

      await harness.unmount(tester);
    });
  }

  // Which account is in use can take a while to read. The form is usable
  // meanwhile: the late answer adds the message, and leaves a form the user
  // has typed in or picked as it is.
  for (final (error, shown, did, form, platform) in [
    (
      openWebUiAccountArchivedMessage,
      'Your account has been archived',
      'typed',
      'credentials_form',
      TargetPlatform.iOS,
    ),
    (
      'apiKeyNotSupported',
      'API key',
      'typed',
      'credentials_form',
      TargetPlatform.iOS,
    ),
    (
      'apiKeyNotSupported',
      'API key',
      'picked LDAP',
      'ldap_form',
      TargetPlatform.iOS,
    ),
    // Untouched, it opens the token's form, as when known at once.
    (
      'apiKeyNotSupported',
      'API key',
      'touched nothing',
      'api_key_form',
      TargetPlatform.iOS,
    ),
    for (final platform in [TargetPlatform.iOS, TargetPlatform.android])
      (
        'apiKeyNotSupported',
        'API key',
        'only tapped a field',
        'api_key_form',
        platform,
      ),
  ]) {
    testWidgets('"$error" learned late, the user having $did, shows on the '
        '$form (${platform.name})', (tester) async {
      debugIsWebViewSupportedOverride = false;
      addTearDown(() => debugIsWebViewSupportedOverride = null);
      const saved = 'avery@example.test';
      final held = Completer<void>();
      final savedRead = Completer<void>();
      final harness =
          AdaptiveAuthHarness(
              server: server,
              platform: platform,
              backendConfig: const BackendConfig(enableLdap: true),
              savedUsername: did == 'only tapped a field' ? null : saved,
              authState: AuthState(
                status: AuthStatus.credentialError,
                error: error,
              ),
            )
            ..activeServerHeld = held
            ..savedSignInHeld = savedRead;
      addTearDown(harness.dispose);

      await tester.pumpWidget(
        harness.build(initialLocation: Routes.authentication),
      );
      await tester.pumpAndSettle();
      // The saved sign-in is read once the form shows, as on a device.
      savedRead.complete();
      await tester.pumpAndSettle();
      List<(String, bool)> fields() => [
        for (final field in tester.widgetList<EditableText>(
          find.byType(EditableText),
        ))
          (field.controller.text, field.focusNode.hasFocus),
      ];
      // The first empty field has the focus at once, on Apple's form only.
      final ios = platform == TargetPlatform.iOS;
      expect(
        fields(),
        did == 'only tapped a field'
            ? [('', ios), ('', false)]
            : [(saved, false), ('', true)],
      );
      switch (did) {
        case 'typed':
          await tester.enterText(find.byType(EditableText).first, 'riley@ex');
        case 'picked LDAP':
          await tester.tap(find.text('LDAP'));
        case 'only tapped a field':
          await tester.tap(find.byType(EditableText).last);
          await tester.tap(
            ios
                ? find.byKey(
                    const ValueKey<String>(
                      'authentication-password-visibility',
                    ),
                  )
                : find.bySemanticsLabel('Show Password'),
          );
      }
      await tester.pumpAndSettle();
      final before = fields();
      // Android's token form names API keys in its hint as well.
      final message = ios
          ? find.textContaining(shown)
          : find.descendant(
              of: find.byType(ConnectionAttemptBanner),
              matching: find.textContaining(shown),
            );
      expect(message, findsNothing);

      held.complete();
      await tester.pumpAndSettle();

      expect(find.byKey(ValueKey(form)), findsOneWidget);
      expect(message, findsOneWidget);
      if (form == 'api_key_form') {
        // The keyboard stays, and the token is hidden.
        expect(fields(), [('', true)]);
        expect(
          tester
              .widget<EditableText>(find.byType(EditableText))
              .obscureText,
          isTrue,
        );
      } else {
        expect(fields(), before);
      }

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
