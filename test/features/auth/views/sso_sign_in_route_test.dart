import 'package:conduit/features/auth/views/openwebui_web_sign_in_page.dart';
import 'package:conduit/features/auth/views/sso_auth_page.dart';
import 'package:conduit/features/auth/views/sso_sign_in_route.dart';
import 'package:conduit/features/auth/utils/sign_in_windows.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'support/web_sign_in_rig.dart';

/// The router builds a route again without its `extra` after a redirect;
/// the SSO route keeps the page it opened with, and that page's sign-in.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  for (final (version, serverPage) in [('0.14.3', true), ('0.14.1', false)]) {
    testWidgets('on $version the route keeps '
        '${serverPage ? "the server's page" : 'the page that reads the token'}'
        ' when built again without its server', (tester) async {
      debugIsWebViewSupportedOverride = false;
      addTearDown(() => debugIsWebViewSupportedOverride = null);
      addTearDown(OpenWebUiServerVersions.debugReset);
      OpenWebUiServerVersions.heard(server.url, version);
      final extra = ValueNotifier<ServerConfig?>(server);
      addTearDown(extra.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [authStateManagerProvider.overrideWith(SignedOut.new)],
          // The app's own shell, as the router shows the route.
          child: AdaptiveApp.router(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            routerConfig: GoRouter(
              routes: [
                GoRoute(
                  path: '/',
                  builder: (_, _) => ValueListenableBuilder<ServerConfig?>(
                    valueListenable: extra,
                    builder: (_, config, _) =>
                        OpenWebUiSsoRoute(serverConfig: config),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      final page = serverPage
          ? find.byType(OpenWebUiWebSignInPage)
          : find.byType(SsoAuthPage);
      final kept = serverPage ? page : find.byType(SignInWindows);
      final state = tester.state(kept);

      extra.value = null;
      await tester.pump();

      expect(page, findsOneWidget);
      expect(tester.state(kept), same(state));
      expect(
        find.byType(serverPage ? SsoAuthPage : OpenWebUiWebSignInPage),
        findsNothing,
      );
      if (!serverPage) {
        expect(tester.widget<SsoAuthPage>(page).serverConfig, same(server));
      }
    });
  }

  // As the Mac's window: the core asks the server, and only a server with
  // no web sign-in for apps (before 0.14.2) gets the page that reads the
  // token.
  testWidgets('on a server that said no version, the server\'s page asks '
      'the core first, and gives way to the page that reads the token when '
      'the server has no web sign-in', (tester) async {
    final rig = WebSignInRig(server, sessionRequest: 404);
    InAppWebViewPlatform.instance = rig.webViews;

    await tester.pumpWidget(
      rig.app(const OpenWebUiSsoRoute(serverConfig: server)),
    );
    expect(find.byType(OpenWebUiWebSignInPage), findsOneWidget);
    // Its spinner turns for as long as it shows: no settling.
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(rig.sessionRequests, 1);
    expect(find.byType(OpenWebUiWebSignInPage), findsNothing);
    expect(find.byType(SsoAuthPage), findsOneWidget);
    expect(
      tester.widget<SsoAuthPage>(find.byType(SsoAuthPage)).serverConfig,
      same(server),
    );
  });
}
