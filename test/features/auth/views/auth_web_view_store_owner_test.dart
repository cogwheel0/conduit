import 'package:checks/checks.dart';
import 'package:conduit/features/auth/views/openwebui_web_sign_in_page.dart';
import 'package:conduit/features/auth/views/proxy_auth_page.dart';
import 'package:conduit/features/auth/views/sso_auth_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

/// The web views share one store. A sign-in window wipes it once it is
/// left and again once its web view is gone, which is after its closing
/// animation: any auth page starting meanwhile takes the store, so the
/// older window's wipe leaves the new page's alone.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  final pages = <String, Widget Function()>{
    'the proxy page': () =>
        const ProxyAuthPage(config: ProxyAuthConfig(serverConfig: server)),
    'the SSO page': () => const SsoAuthPage(serverConfig: server),
    "the server's sign-in page": () =>
        const OpenWebUiWebSignInPage(serverConfig: server),
  };

  for (final MapEntry(key: name, value: page) in pages.entries) {
    testWidgets('$name takes the store from a window closing', (tester) async {
      debugIsWebViewSupportedOverride = false;
      addTearDown(() => debugIsWebViewSupportedOverride = null);
      final closing = WebViewCookieHelper.claimSignInStore();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [authStateManagerProvider.overrideWith(_SignedOut.new)],
          child: AdaptiveApp.router(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            routerConfig: GoRouter(
              routes: [GoRoute(path: '/', builder: (_, _) => page())],
            ),
          ),
        ),
      );
      await tester.pump();

      check(WebViewCookieHelper.ownsSignInStore(closing)).isFalse();
    });
  }

  testWidgets('the proxy page leaves the store to the page that opened it and '
      'owns it', (tester) async {
    debugIsWebViewSupportedOverride = false;
    addTearDown(() => debugIsWebViewSupportedOverride = null);
    final opener = WebViewCookieHelper.claimSignInStore();
    await tester.pumpWidget(
      ProviderScope(
        child: AdaptiveApp.router(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: GoRouter(
            routes: [
              GoRoute(
                path: '/',
                builder: (_, _) => const ProxyAuthPage(
                  config: ProxyAuthConfig(
                    serverConfig: server,
                    storeIsOpeners: true,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    check(WebViewCookieHelper.ownsSignInStore(opener)).isTrue();
  });
}

class _SignedOut extends AuthStateManager {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.unauthenticated);
}
