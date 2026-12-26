import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/auth/views/authentication_page.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeServerProvider;
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/adaptive_auth_harness.dart';

const _added = ServerConfig(
  id: 'added-account',
  name: 'Harbour',
  url: 'https://harbour.example',
);
const _before = ServerConfig(
  id: 'ada-account',
  name: 'Library',
  url: 'https://library.example',
);

/// Leaving the sign-in of an added account takes the one it was added from
/// into use again, while the sign-in page is still open.
void main() {
  final chat = find.byKey(const ValueKey<String>('chat'));

  /// A few frames: a page that asks its server shows progress meanwhile.
  Future<void> pass(WidgetTester tester) async {
    for (var frame = 0; frame < 5; frame++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<(AdaptiveAuthHarness, _Leaving)> open(
    WidgetTester tester, {
    AuthState state = const AuthState(
      status: AuthStatus.authenticated,
      token: 'synthetic-session',
    ),
    bool noServerInUse = false,
  }) async {
    final leaving = _Leaving();
    final harness = AdaptiveAuthHarness(
      server: _added,
      abandonablePendingSignIn: true,
      accountsController: leaving,
      authState: state,
      noServerInUse: noServerInUse,
    );
    addTearDown(harness.dispose);
    await tester.pumpWidget(harness.build(initialLocation: Routes.chat));
    await tester.pumpAndSettle();
    // Known before the page opens, as in the app.
    await ProviderScope.containerOf(tester.element(chat))
        .read(activeServerProvider.future);
    unawaited(harness.router.pushNamed<void>(RouteNames.authentication));
    await tester.pumpAndSettle();
    leaving.container = ProviderScope.containerOf(
      tester.element(find.byType(AuthenticationPage)),
    );
    return (harness, leaving);
  }

  for (final (way, leave) in [
    (
      'Cancel',
      (WidgetTester tester) => tester.tap(
        find.byKey(const ValueKey<String>('authentication-back-button')),
      ),
    ),
    ('system back', (WidgetTester tester) => tester.binding.handlePopRoute()),
  ]) {
    testWidgets('$way goes to the chat, by no sign-in page of the account '
        'that is back in use', (tester) async {
      final (harness, leaving) = await open(tester);
      final page = tester.state(find.byType(AuthenticationPage));

      await leave(tester);
      await tester.pump();
      harness.switchTo(tester, _before);
      for (var frame = 0; frame < 5; frame++) {
        await tester.pump(const Duration(milliseconds: 20));
        check(tester.state(find.byType(AuthenticationPage))).identicalTo(page);
      }
      leaving.done.complete();
      await tester.pumpAndSettle();

      expect(chat, findsOneWidget);
      expect(find.byType(AuthenticationPage), findsNothing);
      await harness.unmount(tester);
    });
  }

  // Whoever took it into use: Cancel, or a notification of that account.
  for (final (status, error, token, signsIn) in [
    (AuthStatus.unauthenticated, null, null, true),
    (AuthStatus.error, 'Connection issue', null, true),
    (AuthStatus.error, 'Connection issue', 'synthetic-session', false),
    (AuthStatus.loading, null, null, false),
  ]) {
    testWidgets('an account back in use gets a sign-in page of its own only '
        'when it has to sign in: ${status.name}, '
        '${token == null ? 'no session' : 'a session kept'}', (tester) async {
      final (harness, _) = await open(
        tester,
        state: AuthState(status: status, error: error, token: token),
      );
      expect(find.textContaining('harbour.example'), findsWidgets);

      harness.switchTo(tester, _before);
      await pass(tester);

      final (shown, gone) = signsIn
          ? ('library.example', 'harbour.example')
          : ('harbour.example', 'library.example');
      expect(find.textContaining(shown), findsWidgets);
      expect(find.textContaining(gone), findsNothing);
      await harness.unmount(tester);
    });
  }

  testWidgets('so does one that comes into use while an account is added from '
      'LibreChat', (tester) async {
    final (harness, _) = await open(
      tester,
      state: const AuthState(status: AuthStatus.unauthenticated),
      noServerInUse: true,
    );
    expect(find.textContaining('harbour.example'), findsWidgets);

    harness.switchTo(tester, _before);
    await pass(tester);

    expect(find.textContaining('library.example'), findsWidgets);
    expect(find.textContaining('harbour.example'), findsNothing);
    await harness.unmount(tester);
  });

  testWidgets('Cancel goes on also when the account back in use got a '
      'sign-in page of its own', (tester) async {
    final (harness, leaving) = await open(
      tester,
      state: const AuthState(status: AuthStatus.unauthenticated),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('authentication-back-button')),
    );
    await tester.pump();
    harness.switchTo(tester, _before);
    await pass(tester);
    leaving.done.complete();
    await pass(tester);
    await tester.pump(const Duration(seconds: 1));

    // The router takes it on from there.
    expect(chat, findsOneWidget);
    expect(find.byType(AuthenticationPage), findsNothing);
    await harness.unmount(tester);
  });
}

/// Leaves the addition once [done], and ends it as the core does.
final class _Leaving extends Fake implements OpenWebUiAccountsController {
  final done = Completer<void>();
  late final ProviderContainer container;

  void endAddition() =>
      container.read(accountAdditionOriginProvider.notifier).endLater()();

  @override
  Future<bool> abandonPendingSignIn() async {
    await done.future;
    endAddition();
    return true;
  }
}
