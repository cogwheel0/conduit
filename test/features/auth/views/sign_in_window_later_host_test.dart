import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/auth/views/openwebui_web_sign_in_page.dart';
import 'package:conduit/features/auth/views/proxy_auth_page.dart';
import 'package:conduit/features/auth/views/sso_auth_page.dart';
import 'package:conduit/features/hermes/views/hermes_dashboard_auth_page.dart';
import 'package:conduit/features/librechat/views/librechat_sso_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/tailscale_webview_proxy.dart';
import 'package:conduit/shared/widgets/connection_components.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_server_info.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart' show Icons;

import 'support/web_sign_in_rig.dart';

/// #2143: where the web views take no Tailscale rule, a sign-in that goes on
/// to a server set to Always stops before the request, in every window. The
/// tool sign-in window's test is in tool_sign_in_page_test.dart.
void main() {
  const url = 'https://open-webui.example';
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: url,
    isActive: true,
  );

  // [clears]: the window starts with an empty store, so Retry clears what
  // the stopped sign-in left in it.
  final windows = <({String name, bool clears, Widget page})>[
    (
      name: 'the SSO window',
      clears: true,
      page: const SsoAuthPage(serverConfig: server),
    ),
    (
      name: 'the proxy window',
      clears: false,
      page: const ProxyAuthPage(config: ProxyAuthConfig(serverConfig: server)),
    ),
    (
      name: 'the proxy window for another account',
      clears: true,
      page: const ProxyAuthPage(
        config: ProxyAuthConfig(serverConfig: server, freshSession: true),
      ),
    ),
    (
      name: "the server's sign-in window",
      clears: true,
      page: const OpenWebUiWebSignInPage(serverConfig: server),
    ),
    (
      name: 'the LibreChat window',
      clears: true,
      page: const LibreChatSsoPage(
        server: LibreChatServer(baseUrl: url),
        info: LibreChatServerInfo(appTitle: 'LibreChat'),
        provider: LibreChatSsoProvider(kind: LibreChatSsoKind.openid),
      ),
    ),
    (
      name: 'the Hermes window',
      clears: false,
      page: const HermesDashboardAuthPage(config: HermesConfig(baseUrl: url)),
    ),
  ];

  for (final (:name, :clears, :page) in windows) {
    testWidgets('$name stops at a later server that needs Tailscale, says '
        'which, and Retry starts over', (tester) async {
      final rig = WebSignInRig(server);
      InAppWebViewPlatform.instance = rig.webViews;
      _noRuleInForce();
      // Spinners turn for as long as they show: no settling.
      Future<void> wait() async {
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      await tester.pumpWidget(rig.app(page));
      await wait();
      final view = tester
          .widget<InAppWebView>(find.byType(InAppWebView))
          .platform
          .params;
      final controller = InAppWebViewController.fromPlatform(
        platform: _Controller(),
      );
      Future<NavigationActionPolicy?> goTo(
        String url, {
        bool frame = false,
      }) async => view.shouldOverrideUrlLoading!(
        controller,
        NavigationAction(
          request: URLRequest(url: WebUri(url)),
          isForMainFrame: !frame,
        ),
      );

      check(await goTo('https://idp.example.org/authorize'))
          .equals(NavigationActionPolicy.ALLOW);
      const later = 'https://ai.internal.lan/login';
      check(await goTo(later, frame: true))
          .equals(NavigationActionPolicy.CANCEL);
      await wait();
      expect(find.byType(InAppWebView), findsOneWidget);

      rig.windowCookies['half'] = 'signed-in';
      check(await goTo(later)).equals(NavigationActionPolicy.CANCEL);
      // iOS reports the cancelled navigation as a failed one.
      view.onReceivedError!(
        controller,
        WebResourceRequest(url: WebUri(later), isForMainFrame: true),
        WebResourceError(
          type: WebResourceErrorType.UNKNOWN,
          description: 'domain=WebKitErrorDomain, code=102, interrupted',
        ),
      );
      await wait();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(page.runtimeType)),
      )!;
      expect(
        find.text(l10n.signInNeedsTailscale('ai.internal.lan')),
        findsOneWidget,
      );
      expect(find.byType(InAppWebView), findsNothing);

      final retry = find.text(l10n.retry);
      await tester.tap(
        retry.evaluate().isEmpty ? find.byIcon(Icons.refresh) : retry,
      );
      await wait();
      expect(find.byType(InAppWebView), findsOneWidget);
      expect(
        find.text(l10n.signInNeedsTailscale('ai.internal.lan')),
        findsNothing,
      );
      check(rig.windowCookies.containsKey('half')).equals(!clears);
      // Its window is gone before the rig is.
      await tester.pumpWidget(const SizedBox());
      await wait();
    });
  }

  for (final (:name, clears: _, :page) in windows) {
    testWidgets('$name keeps the page it shows when that asks for another app', (
      tester,
    ) async {
      final rig = WebSignInRig(server);
      InAppWebViewPlatform.instance = rig.webViews;
      await tester.pumpWidget(rig.app(page));
      Future<void> wait() async {
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      await wait();
      final view = tester
          .widget<InAppWebView>(find.byType(InAppWebView))
          .platform
          .params;
      const provider = 'https://idp.example.org/authorize';
      final controller = InAppWebViewController.fromPlatform(
        platform: _Controller()..url = WebUri(provider),
      );
      view.onLoadStart?.call(controller, WebUri(provider));
      view.onLoadStop!(controller, WebUri(provider));
      await wait();
      expect(find.byType(InAppWebView), findsOneWidget);
      final helper = WebUri('passkey-helper://sign-in');
      check(
        await view.shouldOverrideUrlLoading!(
          controller,
          NavigationAction(
            request: URLRequest(url: helper),
            isForMainFrame: true,
          ),
        ),
      ).equals(NavigationActionPolicy.CANCEL);
      for (final (type, description) in [
        // iOS, of the navigation cancelled here, and of one it can't load.
        (
          WebResourceErrorType.UNKNOWN,
          'domain=WebKitErrorDomain, code=102, interrupted',
        ),
        (WebResourceErrorType.UNSUPPORTED_SCHEME, 'unsupported URL'),
      ]) {
        view.onReceivedError!(
          controller,
          WebResourceRequest(url: helper, isForMainFrame: true),
          WebResourceError(type: type, description: description),
        );
        await wait();
        expect(
          find.byType(InAppWebView),
          findsOneWidget,
          reason: description,
        );
      }
      await tester.pumpWidget(const SizedBox());
      await wait();
    });
  }

  // #2240: a list of saved servers that can't be read refuses every page.
  for (final (:name, clears: _, :page) in windows) {
    testWidgets('$name says that the saved servers could not be read, at each '
        'point it can fail', (tester) async {
      var inForce = false;
      final router = TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(),
          status: const TailscaleStatus(),
        );
      void unread(bool heldBack) =>
          router.setServerOverrides(const [], heldBack: heldBack);
      TailscaleWebViewGate.debugEmbedRule = (
        router: router,
        sync: WebViewProxySync<TailscaleRouter>((_, _) async => inForce),
        takes: Future.value(WebViewRules.someHosts),
      );
      addTearDown(() => TailscaleWebViewGate.debugEmbedRule = null);
      final controller = InAppWebViewController.fromPlatform(
        platform: _Controller(),
      );
      const provider = 'https://idp.example.org/authorize';
      PlatformInAppWebViewWidgetCreationParams view() => tester
          .widget<InAppWebView>(find.byType(InAppWebView))
          .platform
          .params;
      Future<void> open() async {
        final rig = WebSignInRig(server);
        InAppWebViewPlatform.instance = rig.webViews;
        await tester.pumpWidget(rig.app(page));
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      Future<void> says(String point) async {
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          find.text(
            "This page can't be shown because Conduit couldn't read your list "
            'of saved servers. Restart Conduit.',
          ),
          findsOneWidget,
          reason: point,
        );
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      }

      unread(true);
      await open();
      await says('not ready');

      inForce = true;
      await open();
      view().onReceivedError!(
        controller,
        WebResourceRequest(url: WebUri(provider), isForMainFrame: true),
        WebResourceError(
          type: WebResourceErrorType.CANNOT_CONNECT_TO_HOST,
          description: 'refused',
        ),
      );
      await says('a load that failed');

      inForce = false;
      unread(false);
      await open();
      unread(true);
      check(
        await view().shouldOverrideUrlLoading!(
          controller,
          NavigationAction(
            request: URLRequest(url: WebUri(provider)),
            isForMainFrame: true,
          ),
        ),
      ).equals(NavigationActionPolicy.CANCEL);
      await says('stopped on the way');
    });
  }

  // The rule was not asked yet: Retry clears the store again, and a restart
  // is not what is needed.
  for (final (name, page) in [
    ('SSO', const SsoAuthPage(serverConfig: server)),
    (
      'LibreChat',
      LibreChatSsoPage(
        server: const LibreChatServer(baseUrl: url),
        info: const LibreChatServerInfo(appTitle: 'LibreChat'),
        provider: const LibreChatSsoProvider(kind: LibreChatSsoKind.openid),
        prepareSession: () async => false,
      ),
    ),
  ]) {
    testWidgets('the $name window whose store stays full says that, not that '
        'the saved servers could not be read', (tester) async {
      final rig = WebSignInRig(server)..storeStays = true;
      InAppWebViewPlatform.instance = rig.webViews;
      _noRuleInForce(heldBack: true);
      await tester.pumpWidget(rig.app(page));
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      final l10n = AppLocalizations.of(
        tester.element(find.byType(page.runtimeType)),
      )!;
      expect(find.text(l10n.ssoAuthFailed), findsWidgets);
      expect(find.text(l10n.webPageServersUnread), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });
  }

  testWidgets("the server's sign-in window says it too when its request for "
      'the page is refused', (tester) async {
    final rig = WebSignInRig(server)
      ..sessionRequest = const TailscaleRouteRefused(
        TailscaleRefusalReason.savedServersUnread,
      );
    InAppWebViewPlatform.instance = rig.webViews;
    await tester.pumpWidget(
      rig.app(const OpenWebUiWebSignInPage(serverConfig: server)),
    );
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final l10n = AppLocalizations.of(
      tester.element(find.byType(OpenWebUiWebSignInPage)),
    )!;
    expect(find.text(l10n.savedServersUnread), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  // A step of the stopped window that still waits touches nothing of the one
  // Retry opens.
  group('a window stopped while a step of it waits:', () {
    late WebSignInRig rig;

    setUp(() {
      rig = WebSignInRig(server);
      InAppWebViewPlatform.instance = rig.webViews;
      _noRuleInForce();
    });

    /// What the device answers for the web views' cookies.
    void cookiesAre(Future<Map<String, String>> Function() answer) {
      const cookies = MethodChannel('com.conduit.app/cookies');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(cookies, (_) => answer());
      addTearDown(() => messenger.setMockMethodCallHandler(cookies, null));
    }

    /// What the step waits for, made in the test, whose time it goes by.
    Completer<void> hold() {
      final held = Completer<void>();
      addTearDown(() => held.isCompleted ? null : held.complete());
      return held;
    }

    Future<void> wait(WidgetTester tester, [int tenths = 12]) async {
      for (var i = 0; i < tenths; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    PlatformInAppWebViewWidgetCreationParams view(WidgetTester tester) =>
        tester.widget<InAppWebView>(find.byType(InAppWebView)).platform.params;

    InAppWebViewController show(WidgetTester tester, _Controller page) {
      final controller = InAppWebViewController.fromPlatform(platform: page);
      view(tester).onWebViewCreated?.call(controller);
      return controller;
    }

    Future<void> stop(
      WidgetTester tester,
      InAppWebViewController window,
    ) async {
      check(
        await view(tester).shouldOverrideUrlLoading!(
          window,
          NavigationAction(
            request: URLRequest(url: WebUri('https://ai.internal.lan/login')),
            isForMainFrame: true,
          ),
        ),
      ).equals(NavigationActionPolicy.CANCEL);
    }

    Finder stopped() => find.textContaining('ai.internal.lan');

    testWidgets('the SSO window\'s refresh loads nothing any more, and Retry '
        'opens another', (tester) async {
      await tester.pumpWidget(rig.app(const SsoAuthPage(serverConfig: server)));
      await wait(tester);
      final held = hold();
      final page = _Controller();
      final window = show(tester, page);
      await wait(tester, 1);
      page.loaded.clear();

      rig.storeHeld = held.future;
      tester
          .widget<ConnectionWebAuthScaffold>(
            find.byType(ConnectionWebAuthScaffold),
          )
          .onRefresh!();
      await wait(tester, 1);
      await stop(tester, window);
      held.complete();
      rig.storeHeld = null;
      await wait(tester);
      check(page.loaded).isEmpty();
      expect(stopped(), findsOneWidget);

      await tester.tap(find.text('Retry'));
      await wait(tester);
      expect(find.byType(InAppWebView), findsOneWidget);
    });

    testWidgets('the SSO window\'s token, still being checked, signs nobody in '
        'any more', (tester) async {
      final held = hold();
      final actions = _Finishing(held.future);
      await tester.pumpWidget(
        rig.app(const SsoAuthPage(serverConfig: server), actions: actions),
      );
      await wait(tester);
      final page = _Controller((_) => 'header.${'a' * 60}.signature')
        ..url = WebUri('$url/auth');
      final window = show(tester, page);
      view(tester).onLoadStop!(window, page.url);
      await wait(tester);
      check(actions.canCommit!()).isTrue();

      await stop(tester, window);
      check(actions.canCommit!()).isFalse();
      await wait(tester, 1);
      await tester.tap(find.text('Retry'));
      await wait(tester);
      check(actions.canCommit!()).isFalse();
      held.complete();
      await wait(tester);
      expect(find.byType(InAppWebView), findsOneWidget);
    });

    // Another load took over, or the window cancelled one to send it again
    // with its headers: the sign-in goes on.
    for (final (name, page) in [
      (
        'proxy',
        const ProxyAuthPage(config: ProxyAuthConfig(serverConfig: server)),
      ),
      (
        'Hermes',
        const HermesDashboardAuthPage(config: HermesConfig(baseUrl: url)),
      ),
    ]) {
      testWidgets('the $name window goes on after a load that gave way, and '
          'stops at one that failed', (tester) async {
        await tester.pumpWidget(rig.app(page));
        await wait(tester);
        final window = show(tester, _Controller());
        void fail(WebResourceErrorType type, String description) =>
            view(tester).onReceivedError!(
              window,
              WebResourceRequest(url: WebUri(url), isForMainFrame: true),
              WebResourceError(type: type, description: description),
            );
        fail(WebResourceErrorType.CANCELLED, 'cancelled');
        fail(
          WebResourceErrorType.UNKNOWN,
          'domain=WebKitErrorDomain, code=102, interrupted',
        );
        await wait(tester, 1);
        expect(find.byType(InAppWebView), findsOneWidget);
        fail(WebResourceErrorType.HOST_LOOKUP, 'no such host');
        await wait(tester, 1);
        expect(find.byType(InAppWebView), findsNothing);
      });
    }

    testWidgets('the Hermes window says so when its page leads where it '
        'doesn\'t go, and starts over', (tester) async {
      await tester.pumpWidget(
        rig.app(const HermesDashboardAuthPage(config: HermesConfig(baseUrl: url))),
      );
      await wait(tester);
      Future<NavigationActionPolicy?> goTo(String to) async =>
          view(tester).shouldOverrideUrlLoading!(
            show(tester, _Controller()),
            NavigationAction(
              request: URLRequest(url: WebUri(to)),
              isForMainFrame: true,
            ),
          );
      check(await goTo('https://idp.example.org/authorize'))
          .equals(NavigationActionPolicy.ALLOW);
      await wait(tester, 1);
      expect(find.byType(InAppWebView), findsOneWidget);

      check(await goTo('http://127.0.0.1:8191/authorize'))
          .equals(NavigationActionPolicy.CANCEL);
      await wait(tester, 1);
      expect(find.byType(InAppWebView), findsNothing);
      expect(find.text('Hermes sign-in could not be loaded.'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.refresh));
      await wait(tester);
      expect(find.byType(InAppWebView), findsOneWidget);
    });

    testWidgets('the LibreChat window\'s cookie read neither closes the page '
        'nor clears the next one\'s cookies', (tester) async {
      final held = hold();
      cookiesAre(() async {
        await held.future;
        return {'refreshToken': 'invented'};
      });
      await tester.pumpWidget(
        rig.app(
          const LibreChatSsoPage(
            server: LibreChatServer(baseUrl: url),
            info: LibreChatServerInfo(appTitle: 'LibreChat'),
            provider: LibreChatSsoProvider(kind: LibreChatSsoKind.openid),
          ),
        ),
      );
      await wait(tester);
      final window = show(tester, _Controller());
      view(tester).onLoadStart!(window, WebUri('$url/oauth/openid/callback'));
      view(tester).onLoadStart!(window, WebUri('$url/c/new'));
      await stop(tester, window);
      await wait(tester, 1);
      await tester.tap(find.text('Retry'));
      await wait(tester);
      rig.windowCookies['next'] = 'signing-in';

      held.complete();
      await wait(tester);
      expect(find.byType(InAppWebView), findsOneWidget);
      check(rig.windowCookies).containsKey('next');
    });

    testWidgets('the Hermes window\'s check signs nobody in, and the next '
        'window makes its own', (tester) async {
      final held = hold();
      var checks = 0;
      await tester.pumpWidget(
        rig.app(
          const Text('home'),
          routes: [
            GoRoute(
              path: '/hermes',
              builder: (_, _) => const HermesDashboardAuthPage(
                config: HermesConfig(baseUrl: url),
              ),
            ),
          ],
        ),
      );
      GoRouter.of(tester.element(find.text('home'))).push('/hermes');
      await wait(tester);
      Future<Object?> answer(String _) async {
        if (++checks == 1) await held.future;
        return checks == 1 || held.isCompleted;
      }

      final window = show(tester, _Controller(answer));
      final root = WebUri('$url/');
      view(tester).onLoadStop!(window, root);
      await stop(tester, window);
      await wait(tester, 1);
      await tester.tap(find.byIcon(Icons.refresh));
      await wait(tester);

      view(tester).onLoadStop!(show(tester, _Controller(answer)), root);
      await wait(tester, 1);
      check(checks).equals(2);
      held.complete();
      await wait(tester);
      expect(find.byType(InAppWebView), findsOneWidget);
    });

    testWidgets('the server\'s sign-in window says why it stopped, whatever '
        'becomes of the sign-in it was finishing', (tester) async {
      final held = hold();
      await tester.pumpWidget(
        rig.app(
          const OpenWebUiWebSignInPage(serverConfig: server),
          actions: _Finishing(held.future),
        ),
      );
      await wait(tester);
      final window = show(tester, _Controller());
      final shown = tester.widget<InAppWebView>(find.byType(InAppWebView));
      final callback = (shown.key! as ValueKey<String>).value;
      await view(tester).shouldOverrideUrlLoading!(
        window,
        NavigationAction(
          request: URLRequest(url: WebUri('$callback?code=c&state=s')),
          isForMainFrame: true,
        ),
      );
      await wait(tester, 1);
      await stop(tester, window);
      held.complete();
      await wait(tester);
      expect(stopped(), findsOneWidget);
    });

    testWidgets('the proxy window\'s wait for a token is not the next one\'s, '
        'which finishes without', (tester) async {
      cookiesAre(() async => {'proxy_session': 'invented'});
      final answers = <ProxyAuthResult?>[];
      await tester.pumpWidget(
        rig.app(
          const Text('home'),
          routes: [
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
        ),
      );
      GoRouter.of(tester.element(find.text('home'))).push('/proxy');
      await wait(tester);
      Future<InAppWebViewController> finish(String path) async {
        final page = _Controller(
          (source) => source.contains('isOpenWebUI') ? 'true' : '',
        );
        final window = show(tester, page);
        await wait(tester, 1);
        final at = page.url = WebUri('$url$path');
        view(tester).onLoadStart!(window, at);
        view(tester).onLoadStop!(window, at);
        await wait(tester, 20);
        return window;
      }

      final window = await finish('/oauth/oidc/callback');
      check(answers).isEmpty();
      await stop(tester, window);
      await wait(tester, 1);
      check(answers).isEmpty();
      await tester.tap(find.text('Retry'));
      await wait(tester);

      await finish('/');
      check(answers.single)
          .isNotNull()
          .has((it) => it.success, 'success')
          .isTrue();
    });
  });
}

/// Finishes a sign-in as refused, once told to.
final class _Finishing extends Fake implements AuthActions {
  _Finishing(this._answer);

  final Future<void> _answer;

  /// Whether the last token sign-in may still sign in.
  bool Function()? canCommit;

  @override
  Future<bool> loginWithApiKey(
    String apiKey, {
    bool rememberCredentials = false,
    String authType = 'token',
    ServerConfig? expectedServerConfig,
    bool Function()? canCommit,
  }) async {
    this.canCommit = canCommit;
    await _answer;
    return false;
  }

  @override
  Future<bool> completeOpenWebUiWebSignIn(String callbackUrl) async {
    await _answer;
    return false;
  }
}

/// A device whose web views take no rule, with one server set to Always.
void _noRuleInForce({bool heldBack = false}) {
  TailscaleWebViewGate.debugEmbedRule = (
    router: TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(),
        status: const TailscaleStatus(),
      )
      ..setServerOverrides(const [
        (
          url: 'https://ai.internal.lan',
          routing: ServerTailscaleRouting.always,
        ),
      ], heldBack: heldBack),
    sync: WebViewProxySync<TailscaleRouter>((_, _) async => false),
    takes: Future.value(WebViewRules.none),
  );
  addTearDown(() => TailscaleWebViewGate.debugEmbedRule = null);
}

final class _Controller extends PlatformInAppWebViewController {
  _Controller([this.answer])
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: null),
      );

  /// What the page's scripts answer.
  final Object? Function(String source)? answer;
  final loaded = <String>[];
  WebUri? url;

  @override
  Future<WebUri?> getUrl() async => url;

  @override
  Future<bool> isLoading() async => false;

  @override
  Future<void> loadUrl({
    required URLRequest urlRequest,
    WebUri? allowingReadAccessTo,
    @Deprecated('Use `allowingReadAccessTo` instead')
    Uri? iosAllowingReadAccessTo,
  }) async => loaded.add('${url = urlRequest.url}');

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async => answer?.call(source);

  @override
  Future<CallAsyncJavaScriptResult?> callAsyncJavaScript({
    required String functionBody,
    Map<String, dynamic> arguments = const <String, dynamic>{},
    ContentWorld? contentWorld,
  }) async => CallAsyncJavaScriptResult(
    value: await (answer?.call(functionBody) as Future<Object?>?),
  );
}
