import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show reviewerModeProvider;
import 'package:conduit_core/providers/demo_mode.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'support/adaptive_auth_harness.dart';

const _added = ServerConfig(
  id: 'added-account',
  name: 'Harbour',
  url: 'https://harbour.example',
);

/// Signs out of the account it is asked for, or fails.
final class _Accounts extends Fake implements OpenWebUiAccountsController {
  _Accounts({required this.fails});

  final bool fails;
  final left = <String>[];

  @override
  Future<OpenWebUiAccountChangeResult> signOut(
    String accountId, {
    bool force = false,
  }) async {
    if (fails) throw StateError('locked');
    left.add(accountId);
    return OpenWebUiAccountChangeResult.needsSignIn;
  }
}

/// Back from the pages of a server added from the demo.
void main() {
  for (final (when_, began, fails) in [
    ('before the sign-in began', false, false),
    ('once it began', true, false),
    ('once it began, where the account cannot be removed', true, true),
  ]) {
    testWidgets('Back leads into the demo again: $when_', (tester) async {
      final accounts = _Accounts(fails: fails);
      final harness = AdaptiveAuthHarness(
        server: _added,
        accountsController: accounts,
      );
      addTearDown(harness.dispose);
      when(() => harness.storage.getReviewerMode())
          .thenAnswer((_) async => false);
      when(() => harness.storage.setReviewerMode(any()))
          .thenAnswer((_) async {});
      await tester.pumpWidget(
        harness.build(initialLocation: Routes.serverConnection),
      );
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(Navigator).first),
      );
      await switchDemo(container, on: true);
      if (began) await endDemo(container, added: _added.id);
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('server-connection-back-button')),
      );
      await tester.pumpAndSettle();

      final chat = find.byKey(const ValueKey<String>('chat'));
      expect(chat, fails ? findsNothing : findsOneWidget);
      check(container.read(reviewerModeProvider)).equals(!fails);
      check(accounts.left).deepEquals([if (began && !fails) _added.id]);
      await harness.unmount(tester);
    });
  }

  for (final way in ['Cancel', 'system back']) {
    testWidgets('$way on its sign-in page leads into the demo again', (
      tester,
    ) async {
      final accounts = _Accounts(fails: false);
      final harness = AdaptiveAuthHarness(
        server: _added,
        accountsController: accounts,
      );
      addTearDown(harness.dispose);
      when(() => harness.storage.setReviewerMode(any()))
          .thenAnswer((_) async {});
      await tester.pumpWidget(harness.build(initialLocation: Routes.chat));
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(Navigator).first),
      );
      await switchDemo(container, on: true);
      await endDemo(container, added: _added.id);
      unawaited(harness.router.pushNamed<void>(RouteNames.authentication));
      await tester.pumpAndSettle();

      if (way == 'Cancel') {
        await tester.tap(
          find.byKey(const ValueKey<String>('authentication-back-button')),
        );
      } else {
        await tester.binding.handlePopRoute();
      }
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('chat')),
        findsOneWidget,
      );
      check(container.read(reviewerModeProvider)).isTrue();
      check(accounts.left).deepEquals([_added.id]);
      await harness.unmount(tester);
    });
  }
}
