import 'package:conduit/features/auth/views/connection_issue_page.dart';
import 'package:conduit/features/auth/views/proxy_auth_page.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show kTailscaleNotConnectedMessage;
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import 'support/adaptive_auth_harness.dart';

/// A session kept for a server set to Always, whose Retry Tailscale refused.
final class _Refused extends AuthStateManager {
  @override
  Future<AuthState> build() async => const AuthState(
    status: AuthStatus.error,
    token: 'kept-token',
    error: kTailscaleNotConnectedMessage,
  );
}

void main() {
  testWidgets('a kept session refused for a server set to Always says why', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authStateManagerProvider.overrideWith(_Refused.new),
          connectivityStatusProvider.overrideWithValue(
            ConnectivityStatus.online,
          ),
          activeServerProvider.overrideWith((ref) async => null),
        ],
        child: const MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ConnectionIssuePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(
        "This server is set to always use Tailscale, and Tailscale isn't "
        'connected.',
      ),
      findsOneWidget,
    );
  });

  // The app's router refreshes on any change it follows, and a refresh
  // leaves an awaited push unanswered: the page then never heard back.
  testWidgets('Sign In to Proxy Again left after a router refresh says the '
      'proxy sign-in did not finish', (tester) async {
    debugIsWebViewSupportedOverride = true;
    addTearDown(() => debugIsWebViewSupportedOverride = null);
    const server = ServerConfig(
      id: 'server-1',
      name: 'Open WebUI',
      url: 'https://open-webui.example',
      customHeaders: {'Cookie': 'proxy_session=expired'},
    );
    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (_, _) => const ConnectionIssuePage()),
        GoRoute(
          path: Routes.proxyAuth,
          name: RouteNames.proxyAuth,
          builder: (_, state) => ProxyPageStandIn(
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
        overrides: [
          authStateManagerProvider.overrideWith(_ProxyExpired.new),
          connectivityStatusProvider.overrideWithValue(
            ConnectivityStatus.online,
          ),
          activeServerProvider.overrideWith((ref) async => server),
        ],
        child: AdaptiveApp.router(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Sign In to Proxy Again'));
    await tester.pumpAndSettle();
    expect(find.text('Proxy page'), findsOneWidget);
    router.refresh();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.text('Proxy authentication failed'), findsOneWidget);
  });
}

/// A kept session whose proxy cookie the proxy no longer takes.
final class _ProxyExpired extends AuthStateManager {
  @override
  Future<AuthState> build() async => const AuthState(
    status: AuthStatus.error,
    token: 'kept-token',
    error: 'proxy session expired',
  );
}
