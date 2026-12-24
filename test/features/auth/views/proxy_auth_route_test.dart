import 'package:conduit/features/auth/views/proxy_auth_page.dart';
import 'package:conduit/features/auth/views/proxy_auth_route.dart';
import 'package:conduit/features/auth/utils/sign_in_windows.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'support/web_sign_in_rig.dart';

/// The router builds its pages again without their `extra` when it
/// refreshes (auth, the active server, the backend). The proxy route keeps
/// the page it opened with, and that page still answers whoever opened it.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  testWidgets('a refresh keeps the proxy page and the host it answers', (
    tester,
  ) async {
    final rig = WebSignInRig(server);
    InAppWebViewPlatform.instance = rig.webViews;
    final answers = <ProxyAuthResult?>[];
    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (_, _) => const Text('home')),
        // As the app's router builds the route.
        GoRoute(
          path: Routes.proxyAuth,
          name: RouteNames.proxyAuth,
          builder: (_, state) => ProxyAuthRoute(
            config: state.extra is ProxyAuthConfig
                ? state.extra as ProxyAuthConfig
                : null,
          ),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [authStateManagerProvider.overrideWith(SignedOut.new)],
        child: AdaptiveApp.router(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: router,
        ),
      ),
    );
    router.pushNamed(
      RouteNames.proxyAuth,
      extra: ProxyAuthConfig(serverConfig: server, onFinished: answers.add),
    );
    await _frames(tester);
    final page = find.byType(ProxyAuthPage);
    expect(page, findsOneWidget);
    final state = tester.state(find.byType(SignInWindows));

    router.refresh();
    await _frames(tester);

    expect(page, findsOneWidget);
    expect(tester.state(find.byType(SignInWindows)), same(state));
    router.pop();
    await _frames(tester);
    expect(find.text('home'), findsOneWidget);
    expect(answers, [null]);
  });
}

/// The proxy page's spinner turns for as long as it shows: frames, not
/// settling.
Future<void> _frames(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}
