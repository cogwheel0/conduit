import 'package:checks/checks.dart';
import 'package:conduit/features/auth/views/openwebui_web_sign_in_page.dart';
import 'package:conduit/features/auth/views/proxy_auth_result.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'support/web_sign_in_rig.dart';

/// The server's sign-in page when the account's sign-in proxy turns its
/// request away: the proxy's own page comes first, once for each start.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
    customHeaders: {'Cookie': 'proxy_session=old'},
  );

  /// The proxy's pages opened, each still waiting for its answer.
  Future<(WebSignInRig, List<ProxyAuthConfig>)> open(
    WidgetTester tester,
  ) async {
    final rig = WebSignInRig(server, sessionRequest: 302);
    InAppWebViewPlatform.instance = rig.webViews;
    final opened = <ProxyAuthConfig>[];
    await tester.pumpWidget(
      rig.app(
        const OpenWebUiWebSignInPage(serverConfig: server),
        routes: [
          GoRoute(
            path: Routes.proxyAuth,
            name: RouteNames.proxyAuth,
            builder: (_, state) {
              final config = state.extra! as ProxyAuthConfig;
              if (!opened.contains(config)) opened.add(config);
              return const Text('the proxy');
            },
          ),
        ],
      ),
    );
    return (rig, opened);
  }

  // Spinners turn for as long as they show: no settling.
  Future<void> wait(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> answer(
    WidgetTester tester,
    ProxyAuthConfig page,
    ProxyAuthResult? result,
  ) async {
    page.onFinished!(result);
    GoRouter.of(tester.element(find.text('the proxy'))).pop();
    await wait(tester);
  }

  testWidgets('signed in at the proxy, it begins again through the fresh '
      'cookies, which its window starts with', (tester) async {
    final (rig, opened) = await open(tester);
    await wait(tester);
    check(opened).length.equals(1);
    check(opened.single.serverConfig).identicalTo(server);
    check(rig.webViewsBuilt).equals(0);

    rig.sessionRequest = 'request-1';
    await answer(
      tester,
      opened.single,
      const ProxyAuthResult.success(
        cookies: {'proxy_session': 'fresh', 'token': 'web'},
      ),
    );

    check(rig.clientCookies)
        .deepEquals(['proxy_session=old', 'proxy_session=fresh']);
    check(rig.windowCookies).deepEquals({'proxy_session': 'fresh'});
    check(rig.webViewsBuilt).isGreaterThan(0);
    check(opened).length.equals(1);
  });

  for (final (left, result) in <(String, ProxyAuthResult?)>[
    ('left with Back', null),
    (
      'on a page that was no sign-in and left no cookies',
      const ProxyAuthResult.success(cookies: {}),
    ),
    (
      'signed in, and turned away again',
      const ProxyAuthResult.success(cookies: {'proxy_session': 'fresh'}),
    ),
  ]) {
    testWidgets('$left, it says the proxy\'s sign-in failed, and only '
        'Retry opens the proxy again', (tester) async {
      final (rig, opened) = await open(tester);
      await wait(tester);

      await answer(tester, opened.single, result);

      check(opened).length.equals(1);
      check(rig.webViewsBuilt).equals(0);
      check(rig.windowCookies).isEmpty();
      expect(find.text('Proxy authentication failed'), findsOneWidget);
      await tester.tap(find.text('Retry'));
      await wait(tester);
      check(opened).length.equals(2);
    });
  }
}
