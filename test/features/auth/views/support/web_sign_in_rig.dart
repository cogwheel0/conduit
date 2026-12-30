import 'dart:io';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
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

/// A signed-out device whose one saved Open WebUI server is [server], with
/// web views (an empty store, and views that show nothing) and the server's
/// web sign-in request answered by [sessionRequest]: a session id, or a
/// status the server refuses it with. Set up for one test, and put back
/// when it ends.
///
/// The test file itself installs [webViews] (`InAppWebViewPlatform.instance
/// = rig.webViews`): the shard runner finds that line in a test file and
/// runs the file in an isolate of its own, as a web view plugin needs.
final class WebSignInRig {
  WebSignInRig(this.server, {this.sessionRequest = 'request-1'}) {
    debugIsWebViewSupportedOverride = true;
    addTearDown(() => debugIsWebViewSupportedOverride = null);
    PreferencesStore.debugOverride(preferences);
    addTearDown(PreferencesStore.debugReset);
    addTearDown(resetWebViewCookieHelperForTesting);
    OpenWebUiServerVersions.debugReset();
    addTearDown(OpenWebUiServerVersions.debugReset);
    final previous = InAppWebViewPlatform.instance;
    addTearDown(() {
      _FakeWebViews._live = null;
      if (previous != null) InAppWebViewPlatform.instance = previous;
    });
    SignInStoreMark.debugDirectory = markDirectory;
    addTearDown(() {
      SignInStoreMark.debugDirectory = null;
      if (markDirectory.existsSync()) markDirectory.deleteSync(recursive: true);
    });
    when(storage.getEffectiveActiveServerId).thenAnswer((_) async => server.id);
    when(storage.getServerConfigsStrict).thenAnswer((_) async => [server]);
    when(storage.getOpenWebUiRegistryStrict).thenAnswer((_) async {
      final saved = savedAccounts;
      if (saved == null) throw StateError('locked');
      return OpenWebUiRegistry(
        accounts: [
          for (var i = 0; i < saved; i++)
            OpenWebUiAccount(id: 'account-$i', serverId: server.id),
        ],
      );
    });
    when(storage.getActiveServerId).thenAnswer((_) async => server.id);
    when(storage.getReviewerMode).thenAnswer((_) async => false);
    registerFallbackValue(server);
    when(
      () => storage.isUncommittedServerConfigCandidate(any()),
    ).thenReturn(false);
    when(storage.getLocalBackendConfig).thenAnswer((_) async => null);
    when(api.verifyAndGetConfig).thenAnswer((_) async => null);
    when(_sessionRequest).thenAnswer((_) async {
      final sessionRequest = this.sessionRequest;
      if (sessionRequest is String) return sessionRequest;
      final request = RequestOptions(path: '/api/v1/auths/sessions/requests');
      if (sessionRequest is! int) {
        throw DioException(requestOptions: request, error: sessionRequest);
      }
      throw DioException(
        requestOptions: request,
        response: Response<void>(
          requestOptions: request,
          statusCode: sessionRequest,
          headers: Headers.fromMap({
            'location': ['https://proxy.example/sign-in'],
          }),
        ),
      );
    });
  }

  final ServerConfig server;

  /// How many Open WebUI accounts are saved; null while that can't be read.
  int? savedAccounts = 1;

  /// What the server answers the next request with: a request, a status, or
  /// the error it fails with.
  Object sessionRequest;

  /// The `Cookie` header of each client the sign-in made.
  final clientCookies = <String?>[];

  /// The cookies put in the window's store, by name, since the last wipe.
  final windowCookies = <String, String>{};

  /// While set, the window's store cannot be cleared.
  bool storeStays = false;

  /// While set, clearing the window's store waits for it.
  Future<void>? storeHeld;

  /// How many times clearing the window's store was begun.
  int storeClears = 0;

  ProviderContainer get _app =>
      ProviderScope.containerOf(find.byType(SizedBox).evaluate().first);

  /// A sign-out that couldn't be finished, begun while the page is open.
  Future<void> leaveSignOutUnfinished() => _app
      .read(incompleteLogoutFenceProvider.notifier)
      .mark(publishState: false);

  /// The app reads its saved accounts again.
  void refreshAccounts() => _app.invalidate(serverConfigsProvider);

  /// The hosts any were put there for.
  final windowCookiesFor = <String>{};
  final preferences = RefusablePreferences();

  /// The web view plugin for this test, for the test file to install.
  late final InAppWebViewPlatform webViews = _FakeWebViews._live =
      _FakeWebViews(this);

  /// Where the sign-in window's mark is kept ([SignInStoreMark]).
  final markDirectory = Directory.systemTemp.createTempSync('web-sign-in');

  /// The mark on disk now: `window`, `full`, or null.
  String? get markOnDisk {
    final file = File('${markDirectory.path}/sign_in_store_in_use');
    return file.existsSync() ? file.readAsStringSync() : null;
  }

  /// An earlier sign-in's data is still owed a clear, from an earlier run.
  void oweClear() => File(
    '${markDirectory.path}/sign_in_store_in_use',
  ).writeAsStringSync('full');

  /// From now on the mark cannot be written: where it would go is a file.
  void refuseMark() {
    final blocked = File('${markDirectory.path}/blocked')
      ..writeAsStringSync('');
    SignInStoreMark.debugDirectory = Directory(blocked.path);
  }

  /// The mark on disk each time a web view was built.
  final markWhenBuilt = <String?>[];
  final storage = _MockStorage();
  final api = _MockApi();

  /// The web view built last: what the page asked of it.
  PlatformInAppWebViewWidgetCreationParams? lastWebView;

  /// How many web views were built.
  int webViewsBuilt = 0;

  Future<String> _sessionRequest() => api.requestWebSignIn(
    name: any(named: 'name'),
    redirectUri: any(named: 'redirectUri'),
    state: any(named: 'state'),
    codeChallenge: any(named: 'codeChallenge'),
  );

  /// How many web sign-in requests the server was asked for.
  int get sessionRequests => verify(_sessionRequest).callCount;

  /// The app showing [page], signed out, with [routes] beside it.
  Widget app(
    Widget page, {
    List<RouteBase> routes = const [],
    AuthActions? actions,
  }) => ProviderScope(
    overrides: [
      if (actions != null) authActionsProvider.overrideWithValue(actions),
      authStateManagerProvider.overrideWith(SignedOut.new),
      optimizedStorageServiceProvider.overrideWithValue(storage),
      savedCredentialAuthApiFactoryProvider.overrideWithValue(
        ({required serverConfig, required workerManager}) {
          clientCookies.add(serverConfig.customHeaders['Cookie']);
          return api;
        },
      ),
    ],
    child: AdaptiveApp.router(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      routerConfig: GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => page),
          ...routes,
        ],
      ),
    ),
  );
}

/// The app's preferences, whose disk can refuse every write.
final class RefusablePreferences extends InMemoryKeyValueStore {
  RefusablePreferences([super.seed]);

  bool refuseWrites = false;

  /// Whether a sign-out is still owed can't be read: it throws.
  bool breakFence = false;

  @override
  bool? getBool(String key) =>
      breakFence && key == PreferenceKeys.incompleteLogoutFence
      ? throw StateError('unreadable')
      : super.getBool(key);

  @override
  Future<bool> setBool(String key, bool value) async =>
      !refuseWrites && await super.setBool(key, value);

  @override
  Future<bool> remove(String key) async =>
      !refuseWrites && await super.remove(key);
}

class SignedOut extends AuthStateManager {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.unauthenticated);
}

class _MockStorage extends Mock implements OptimizedStorageService {}

class _MockApi extends Mock implements ApiService {}

/// Plays the web view plugin for one test. `CookieManager` keeps the first
/// manager it was given for the rest of the run, so once the test ends this
/// one acts as if no plugin were there.
final class _FakeWebViews extends InAppWebViewPlatform {
  _FakeWebViews(this.rig);

  final WebSignInRig rig;
  static _FakeWebViews? _live;

  @override
  PlatformCookieManager createPlatformCookieManager(
    PlatformCookieManagerCreationParams params,
  ) => _Cookies(params);

  @override
  PlatformInAppWebViewController createPlatformInAppWebViewControllerStatic() =>
      _Controller();

  @override
  PlatformHeadlessInAppWebView createPlatformHeadlessInAppWebView(
    PlatformHeadlessInAppWebViewCreationParams params,
  ) => _HiddenPage(params);

  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) {
    rig.webViewsBuilt++;
    rig.lastWebView = params;
    rig.markWhenBuilt.add(rig.markOnDisk);
    return _WebView(params);
  }
}

/// A hidden page that loads at once and whose every request is answered `{}`.
final class _HiddenPage extends PlatformHeadlessInAppWebView {
  _HiddenPage(super.params) : super.implementation();

  @override
  Future<void> run() async {
    final url = params.initialUrlRequest?.url;
    final controller = params.controllerFromPlatform!(_HiddenController(url));
    params.onWebViewCreated?.call(controller);
    params.onLoadStop?.call(controller, url);
  }

  @override
  Future<void> dispose() async {}
}

final class _HiddenController extends PlatformInAppWebViewController {
  _HiddenController(this.url)
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: null),
      );

  final WebUri? url;

  @override
  Future<WebUri?> getUrl() async => url;

  @override
  Future<CallAsyncJavaScriptResult?> callAsyncJavaScript({
    required String functionBody,
    Map<String, dynamic> arguments = const <String, dynamic>{},
    ContentWorld? contentWorld,
  }) async => CallAsyncJavaScriptResult(value: {'status': 200, 'body': '{}'});
}

final class _Cookies extends PlatformCookieManager {
  _Cookies(super.params) : super.implementation();

  static void _needsPlugin() {
    if (_FakeWebViews._live == null) throw StateError('No web view plugin');
  }

  @override
  Future<bool> deleteAllCookies() async {
    _needsPlugin();
    final rig = _FakeWebViews._live!.rig;
    rig.storeClears++;
    await rig.storeHeld;
    if (rig.storeStays) throw StateError('the store stays');
    rig.windowCookies.clear();
    return true;
  }

  @override
  Future<bool> setCookie({
    required WebUri url,
    required String name,
    required String value,
    String path = '/',
    String? domain,
    int? expiresDate,
    int? maxAge,
    bool? isSecure,
    bool? isHttpOnly,
    HTTPCookieSameSitePolicy? sameSite,
    PlatformInAppWebViewController? iosBelow11WebViewController,
    PlatformInAppWebViewController? webViewController,
  }) async {
    _needsPlugin();
    _FakeWebViews._live!.rig
      ..windowCookies[name] = value
      ..windowCookiesFor.add(url.host);
    return true;
  }

  @override
  Future<List<Cookie>> getCookies({
    required WebUri url,
    PlatformInAppWebViewController? iosBelow11WebViewController,
    PlatformInAppWebViewController? webViewController,
  }) async => const [];

  @override
  Future<List<Cookie>> getAllCookies() async {
    _needsPlugin();
    return const [];
  }
}

final class _Controller extends PlatformInAppWebViewController {
  _Controller()
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: null),
      );

  @override
  Future<void> clearAllCache({bool includeDiskFiles = true}) async {}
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
