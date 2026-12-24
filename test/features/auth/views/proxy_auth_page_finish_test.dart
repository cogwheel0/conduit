import 'package:checks/checks.dart';
import 'package:conduit/features/auth/views/proxy_auth_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

/// The proxy page tells its host how it was left, once, whichever way: a
/// host cannot count on the push's future, which a router refresh leaves
/// unanswered.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  /// The page open over home, and what it answered.
  Future<(GoRouter, List<ProxyAuthResult?>)> open(WidgetTester tester) async {
    // No web view: the page shows its error, with Retry and Back.
    debugIsWebViewSupportedOverride = false;
    addTearDown(() => debugIsWebViewSupportedOverride = null);
    final answers = <ProxyAuthResult?>[];
    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (_, _) => const Text('home')),
        GoRoute(
          path: '/proxy',
          builder: (_, _) => ProxyAuthPage(
            config: ProxyAuthConfig(
              serverConfig: server,
              onFinished: answers.add,
            ),
          ),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        child: AdaptiveApp.router(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: router,
        ),
      ),
    );
    router.push('/proxy');
    await tester.pumpAndSettle();
    return (router, answers);
  }

  for (final byButton in [true, false]) {
    testWidgets('left ${byButton ? 'with its Back button' : 'by a pop'}, it '
        'answers ${byButton ? 'a failure' : 'nothing'} once', (tester) async {
      final (router, answers) = await open(tester);

      if (byButton) {
        await tester.tap(find.text('Back').last);
      } else {
        router.pop();
      }
      // While it animates away, it has answered already: a capture that
      // lands now cannot answer a sign-in the user left.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(ProxyAuthPage), findsOneWidget);
      check(answers).length.equals(1);
      await tester.pumpAndSettle();

      expect(find.text('home'), findsOneWidget);
      check(answers).length.equals(1);
      if (byButton) {
        check(answers.single)
            .isNotNull()
            .has((r) => r.success, 'success')
            .isFalse();
      } else {
        check(answers.single).isNull();
      }
    });
  }

  testWidgets('gone with all around it in the frame in which its window gives '
      'way to the next, it still answers', (tester) async {
    final (_, answers) = await open(tester);
    await tester.tap(find.text('Retry'));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    check(answers).deepEquals([null]);
  });

  // Before the next frame, the window that gave way is still in the tree, and
  // the one that takes its place does not exist yet.
  for (final leftFirst in [true, false]) {
    for (final popped in [true, false]) {
      testWidgets('${popped ? 'popped' : 'taken away'} in the frame in which '
          'its window gives way to the next, ${leftFirst ? 'before' : 'after'} '
          'that, it answers nothing once', (tester) async {
        final (router, answers) = await open(tester);
        void leave() => popped ? router.pop() : router.go('/');

        if (leftFirst) leave();
        await tester.tap(find.text('Retry'));
        if (!leftFirst) leave();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pumpAndSettle();

        expect(find.text('home'), findsOneWidget);
        check(answers).deepEquals([null]);
      });
    }
  }
}
