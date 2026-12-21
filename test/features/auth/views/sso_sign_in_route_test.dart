import 'package:conduit/features/auth/views/openwebui_web_sign_in_page.dart';
import 'package:conduit/features/auth/views/sso_auth_page.dart';
import 'package:conduit/features/auth/views/sso_sign_in_route.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';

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
          overrides: [authStateManagerProvider.overrideWith(_SignedOut.new)],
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
      final state = tester.state(page);

      extra.value = null;
      await tester.pump();

      expect(page, findsOneWidget);
      expect(tester.state(page), same(state));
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
    debugIsWebViewSupportedOverride = true;
    addTearDown(() => debugIsWebViewSupportedOverride = null);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    addTearDown(OpenWebUiServerVersions.debugReset);
    OpenWebUiServerVersions.debugReset();
    _WebViews.install();
    final storage = _MockStorage();
    when(storage.getEffectiveActiveServerId).thenAnswer((_) async => server.id);
    when(storage.getServerConfigsStrict).thenAnswer((_) async => [server]);
    when(storage.getLocalBackendConfig).thenAnswer((_) async => null);
    final api = _MockApi();
    when(api.verifyAndGetConfig).thenAnswer((_) async => null);
    when(
      () => api.requestWebSignIn(
        name: any(named: 'name'),
        redirectUri: any(named: 'redirectUri'),
        state: any(named: 'state'),
        codeChallenge: any(named: 'codeChallenge'),
      ),
    ).thenAnswer((_) async {
      final request = RequestOptions(path: '/api/v1/auths/sessions/requests');
      throw DioException(
        requestOptions: request,
        response: Response<void>(requestOptions: request, statusCode: 404),
      );
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authStateManagerProvider.overrideWith(_SignedOut.new),
          optimizedStorageServiceProvider.overrideWithValue(storage),
          savedCredentialAuthApiFactoryProvider.overrideWithValue(
            ({required serverConfig, required workerManager}) => api,
          ),
        ],
        child: AdaptiveApp.router(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: GoRouter(
            routes: [
              GoRoute(
                path: '/',
                builder: (_, _) =>
                    const OpenWebUiSsoRoute(serverConfig: server),
              ),
            ],
          ),
        ),
      ),
    );
    expect(find.byType(OpenWebUiWebSignInPage), findsOneWidget);
    // Its spinner turns for as long as it shows: no settling.
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    verify(
      () => api.requestWebSignIn(
        name: any(named: 'name'),
        redirectUri: any(named: 'redirectUri'),
        state: any(named: 'state'),
        codeChallenge: any(named: 'codeChallenge'),
      ),
    ).called(1);
    expect(find.byType(OpenWebUiWebSignInPage), findsNothing);
    expect(find.byType(SsoAuthPage), findsOneWidget);
    expect(
      tester.widget<SsoAuthPage>(find.byType(SsoAuthPage)).serverConfig,
      same(server),
    );
  });
}

class _MockStorage extends Mock implements OptimizedStorageService {}

class _MockApi extends Mock implements ApiService {}

/// Plays the web view plugin for this test only: an empty cookie store, and
/// web views that show nothing. `CookieManager` keeps the first manager it
/// was given for the rest of the run, so once the test ends this one acts
/// as if no plugin were there.
final class _WebViews extends InAppWebViewPlatform {
  static bool _live = false;

  static void install() {
    final previous = InAppWebViewPlatform.instance;
    InAppWebViewPlatform.instance = _WebViews();
    _live = true;
    addTearDown(() {
      _live = false;
      if (previous != null) InAppWebViewPlatform.instance = previous;
    });
  }

  @override
  PlatformCookieManager createPlatformCookieManager(
    PlatformCookieManagerCreationParams params,
  ) => _Cookies(params);

  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) => _WebView(params);
}

final class _Cookies extends PlatformCookieManager {
  _Cookies(super.params) : super.implementation();

  static void _needsPlugin() {
    if (!_WebViews._live) throw StateError('No web view plugin');
  }

  @override
  Future<bool> deleteAllCookies() async {
    _needsPlugin();
    return true;
  }

  @override
  Future<List<Cookie>> getAllCookies() async {
    _needsPlugin();
    return const [];
  }
}

final class _WebView extends PlatformInAppWebViewWidget {
  _WebView(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const SizedBox.expand();

  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      throw UnimplementedError();

  @override
  void dispose() {}
}

class _SignedOut extends AuthStateManager {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.unauthenticated);
}
