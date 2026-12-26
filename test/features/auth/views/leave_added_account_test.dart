import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/auth/views/authentication_page.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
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

  Future<(AdaptiveAuthHarness, _Leaving)> open(
    WidgetTester tester, {
    AuthStatus status = AuthStatus.authenticated,
  }) async {
    final leaving = _Leaving();
    final harness = AdaptiveAuthHarness(
      server: _added,
      abandonablePendingSignIn: true,
      accountsController: leaving,
      authState: AuthState(
        status: status,
        token: status == AuthStatus.authenticated ? 'synthetic-session' : null,
      ),
    );
    addTearDown(harness.dispose);
    await tester.pumpWidget(harness.build(initialLocation: Routes.chat));
    await tester.pumpAndSettle();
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

  testWidgets('an account whose session ended meanwhile gets its own sign-in '
      'page once the addition is over', (tester) async {
    final (harness, leaving) = await open(
      tester,
      status: AuthStatus.unauthenticated,
    );
    expect(find.textContaining('harbour.example'), findsWidgets);

    // Its page asks the server, with progress shown.
    Future<void> pass() async {
      for (var frame = 0; frame < 5; frame++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
    }

    harness.switchTo(tester, _before);
    await pass();
    expect(find.textContaining('harbour.example'), findsWidgets);
    leaving.endAddition();
    await pass();

    expect(find.textContaining('harbour.example'), findsNothing);
    expect(find.textContaining('library.example'), findsWidgets);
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
