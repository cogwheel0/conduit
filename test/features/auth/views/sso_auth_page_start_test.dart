import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/auth/views/sso_auth_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/connection_components.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart' hide Fake;

import 'support/web_sign_in_rig.dart';

/// How the SSO page (before Open WebUI 0.14.2) starts while an earlier
/// sign-out is unfinished: with the account as the clean-up left it, for its
/// window, for the token and for Retry alike.
void main() {
  const opened = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
    customHeaders: {'Cookie': 'proxy_session=old'},
  );

  /// The page, opened over another with the account as [opened]; the clean-up
  /// leaves it as [left].
  Future<(WebSignInRig, _Actions)> open(
    WidgetTester tester, {
    required ServerConfig left,
    void Function(WebSignInRig rig)? given,
  }) async {
    final rig = WebSignInRig(opened);
    InAppWebViewPlatform.instance = rig.webViews;
    await rig.preferences.setBool(PreferenceKeys.incompleteLogoutFence, true);
    var saved = opened;
    when(rig.storage.getServerConfigsStrict).thenAnswer((_) async => [saved]);
    registerFallbackValue(() => true);
    when(
      () => rig.storage.clearAuthDataIf(
        canClear: any(named: 'canClear'),
        only: any(named: 'only'),
      ),
    ).thenAnswer((call) async {
      final clear = (call.namedArguments[#canClear] as bool Function())();
      if (clear) saved = left;
      return clear;
    });
    given?.call(rig);
    final actions = _Actions();
    await tester.pumpWidget(
      rig.app(
        const Text('home'),
        actions: actions,
        routes: [
          GoRoute(
            path: '/sso',
            builder: (_, _) => const SsoAuthPage(serverConfig: opened),
          ),
        ],
      ),
    );
    unawaited(
      GoRouter.of(tester.element(find.text('home'))).push<void>('/sso'),
    );
    return (rig, actions);
  }

  // A spinner turns for as long as it shows: no settling.
  Future<void> wait(WidgetTester tester, [int tenths = 10]) async {
    for (var i = 0; i < tenths; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// The window's page signs in, and leaves its token.
  Future<_Window> signIn(WidgetTester tester, WebSignInRig rig) async {
    final page = _Window();
    final window = InAppWebViewController.fromPlatform(platform: page);
    rig.lastWebView!.onWebViewCreated!(window);
    await wait(tester, 1);
    rig.lastWebView!.onLoadStop!(window, page.url);
    await wait(tester, 5);
    return page;
  }

  testWidgets('Retry, after a start that failed past the clean-up, signs in '
      'for the account as the clean-up left it', (tester) async {
    final left = opened.copyWith(customHeaders: const {});
    final (rig, actions) = await open(
      tester,
      left: left,
      given: (rig) => rig.storeStays = true,
    );
    await wait(tester);
    check(rig.webViewsBuilt).equals(0);

    rig.storeStays = false;
    await tester.tap(find.text('Retry'));
    await wait(tester);
    await signIn(tester, rig);
    check(actions.askedFor.single).equals(left);
  });

  testWidgets('Retry, after a token was refused, signs in for the account as '
      'it is by then', (tester) async {
    final (rig, actions) = await open(tester, left: opened);
    await wait(tester);
    await signIn(tester, rig);

    final moved = opened.copyWith(url: 'https://moved.example');
    when(rig.storage.getServerConfigsStrict).thenAnswer((_) async => [moved]);
    rig.refreshAccounts();
    await tester.tap(find.text('Retry'));
    await wait(tester);
    final page = await signIn(tester, rig);
    check(actions.askedFor.last).equals(moved);
    check('${page.url}').equals('https://moved.example/auth');
  });

  testWidgets('Retry shows no window before its clean-up is done, and the one '
      'it shows then is read', (tester) async {
    Completer<void>? cleaning;
    final (rig, actions) = await open(
      tester,
      left: opened,
      given: (rig) => when(
        () => rig.storage.clearAuthDataIf(
          canClear: any(named: 'canClear'),
          only: any(named: 'only'),
        ),
      ).thenAnswer((call) async {
        // Not at the first start: that one goes on without it.
        if (cleaning == null) throw StateError('refused');
        await cleaning.future;
        return (call.namedArguments[#canClear] as bool Function())();
      }),
    );
    await wait(tester);
    await signIn(tester, rig);
    check(actions.askedFor).length.equals(1);
    final built = rig.webViewsBuilt;
    final old = rig.lastWebView!;

    cleaning = Completer<void>();
    await tester.tap(find.text('Retry'));
    await wait(tester);
    // What the window that is gone still says changes nothing.
    final gone = InAppWebViewController.fromPlatform(platform: _Window());
    old.onLoadStart!(gone, WebUri('${opened.url}/auth'));
    old.onLoadStop!(gone, WebUri('${opened.url}/auth?error=late'));
    old.onReceivedError!(
      gone,
      WebResourceRequest(url: WebUri(opened.url), isForMainFrame: true),
      WebResourceError(type: WebResourceErrorType.CANCELLED, description: ''),
    );
    await wait(tester);
    expect(find.byType(InAppWebView), findsNothing);
    expect(find.text('Retry'), findsNothing);
    check(rig.webViewsBuilt).equals(built);

    cleaning.complete();
    await wait(tester);
    expect(find.byType(InAppWebView), findsOneWidget);
    await signIn(tester, rig);
    check(actions.askedFor).length.equals(2);
  });

  // A page that gives way to another, or to a rule, has not failed. iOS tells
  // the last one by WebKit's own code, which the plugin only writes down.
  // [replaced]: the page that takes over ends the loading; nothing else does
  // when a rule or a download stopped the load.
  for (final (what, replaced, error) in [
    (
      'cancelled',
      true,
      WebResourceError(type: WebResourceErrorType.CANCELLED, description: ''),
    ),
    (
      'interrupted',
      false,
      WebResourceError(
        type: WebResourceErrorType.FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE,
        description: '',
      ),
    ),
    (
      "interrupted, in WebKit's words",
      false,
      WebResourceError(
        type: WebResourceErrorType.UNKNOWN,
        description: 'domain=WebKitErrorDomain, code=102, Interrupted',
      ),
    ),
  ]) {
    testWidgets('a load $what leaves the window, and its token is read', (
      tester,
    ) async {
      final (rig, actions) = await open(tester, left: opened);
      await wait(tester);
      final window = InAppWebViewController.fromPlatform(platform: _Window());
      final loading = find.text(
        AppLocalizations.of(
          tester.element(find.byType(SsoAuthPage)),
        )!.ssoLoadingLogin,
      );
      rig.lastWebView!.onLoadStop!(window, WebUri('https://idp.example/'));
      await wait(tester, 1);
      expect(loading, findsNothing);
      rig.lastWebView!.onLoadStart!(window, WebUri('https://idp.example/file'));
      await wait(tester, 1);
      expect(loading, findsOneWidget);
      rig.lastWebView!.onReceivedError!(
        window,
        WebResourceRequest(url: WebUri(opened.url), isForMainFrame: true),
        error,
      );
      await wait(tester, 2);
      expect(find.byType(InAppWebView), findsOneWidget);
      expect(loading, replaced ? findsOneWidget : findsNothing);
      await signIn(tester, rig);
      check(actions.askedFor).length.equals(1);
    });
  }

  testWidgets('an error of the page a refresh replaces does not end the '
      'window, one of the new page does, and Retry works', (tester) async {
    final (rig, actions) = await open(tester, left: opened);
    await wait(tester);
    final page = _Window();
    final window = InAppWebViewController.fromPlatform(platform: page);
    rig.lastWebView!.onWebViewCreated!(window);
    await wait(tester, 1);
    void fails() => rig.lastWebView!.onReceivedError!(
      window,
      WebResourceRequest(url: WebUri(opened.url), isForMainFrame: true),
      WebResourceError(type: WebResourceErrorType.HOST_LOOKUP, description: ''),
    );

    final held = Completer<void>();
    // The rig waits for the store as the test ends, however it ends.
    addTearDown(() => held.isCompleted ? null : held.complete());
    rig.storeHeld = held.future;
    tester
        .widget<ConnectionWebAuthScaffold>(
          find.byType(ConnectionWebAuthScaffold),
        )
        .onRefresh!();
    await wait(tester, 1);
    fails();
    await wait(tester, 1);
    expect(find.byType(InAppWebView), findsOneWidget);
    held.complete();
    rig.storeHeld = null;
    await wait(tester, 2);

    // Now the new page's own, before it even started.
    fails();
    await wait(tester, 1);
    await tester.tap(find.text('Retry'));
    await wait(tester);
    await signIn(tester, rig);
    check(actions.askedFor).length.equals(1);
  });

  testWidgets('a late word from the window that failed does not show it again', (
    tester,
  ) async {
    final (rig, _) = await open(tester, left: opened);
    await wait(tester);
    await signIn(tester, rig);
    expect(find.text('Retry'), findsOneWidget);
    rig.lastWebView!.onLoadStart!(
      InAppWebViewController.fromPlatform(platform: _Window()),
      WebUri('${opened.url}/auth'),
    );
    await wait(tester, 2);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.byType(InAppWebView), findsNothing);
  });

  testWidgets('moved to another address meanwhile, the window opens the '
      'address its token is checked against', (tester) async {
    final (rig, actions) = await open(
      tester,
      left: opened.copyWith(url: 'https://moved.example'),
    );
    await wait(tester);
    final page = await signIn(tester, rig);
    check('${page.url}').equals('https://moved.example/auth');
    check(actions.askedFor.single.url).equals('https://moved.example');
  });

  testWidgets('a token from an address the account has left is not used: the '
      'page starts again at the new one', (tester) async {
    final (rig, actions) = await open(tester, left: opened);
    await wait(tester);
    final moved = opened.copyWith(url: 'https://moved.example');
    when(rig.storage.getServerConfigsStrict).thenAnswer((_) async => [moved]);
    rig.refreshAccounts();
    await wait(tester, 1);
    final before = await signIn(tester, rig);
    check('${before.url}').equals('https://open-webui.example/auth');
    check(actions.askedFor).isEmpty();

    await wait(tester);
    final after = await signIn(tester, rig);
    check('${after.url}').equals('https://moved.example/auth');
    check(actions.askedFor.single).equals(moved);
  });

  testWidgets('a token from an address the account has left finishes no '
      'sign-out begun since', (tester) async {
    final (rig, actions) = await open(tester, left: opened);
    await wait(tester);
    clearInteractions(rig.storage);
    await rig.preferences.setBool(PreferenceKeys.incompleteLogoutFence, true);
    when(rig.storage.getServerConfigsStrict).thenAnswer(
      (_) async => [opened.copyWith(url: 'https://moved.example')],
    );
    rig.refreshAccounts();
    await signIn(tester, rig);
    await wait(tester);
    verifyNever(
      () => rig.storage.clearAuthDataIf(
        canClear: any(named: 'canClear'),
        only: any(named: 'only'),
      ),
    );
    check(actions.askedFor).isEmpty();
    expect(find.text('Retry'), findsOneWidget);
  });

  testWidgets('left while the window\'s store is made ready, it builds no '
      'window and clears no more', (tester) async {
    final held = Completer<void>();
    final (rig, _) = await open(
      tester,
      left: opened,
      given: (rig) => rig.storeHeld = held.future,
    );
    await wait(tester);
    GoRouter.of(tester.element(find.byType(SsoAuthPage))).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.byType(SsoAuthPage, skipOffstage: false), findsOneWidget);
    final cleared = rig.storeClears;
    held.complete();
    rig.storeHeld = null;
    await wait(tester, 1);
    check(rig.storeClears).equals(cleared);
    await wait(tester);
    check(rig.webViewsBuilt).equals(0);
  });

  test('a clear that waits its turn is dropped once nobody wants it', () async {
    final rig = WebSignInRig(opened);
    InAppWebViewPlatform.instance = rig.webViews;
    final busy = Completer<void>();
    unawaited(
      WebViewCookieHelper.runSerializedDataOperation(() => busy.future),
    );
    var wanted = true;
    final cleared = [
      WebViewCookieHelper.clearCookies(wanted: () => wanted),
      WebViewCookieHelper.clearWebsiteData(wanted: () => wanted),
    ];
    wanted = false;
    busy.complete();
    check(await Future.wait(cleared)).deepEquals([false, false]);
    check(rig.storeClears).equals(0);
  });

  for (final fails in [false, true]) {
    testWidgets('an account that ${fails ? 'cannot be read' : 'takes for ever '
        'to read'} stops it within 15 seconds, in words, and Retry reads it '
        'again', (tester) async {
      final (rig, _) = await open(
        tester,
        left: opened,
        given: (rig) => when(rig.storage.getServerConfigsStrict).thenAnswer(
          (_) => fails
              ? Future.error(StateError('made-up detail'))
              : Completer<List<ServerConfig>>().future,
        ),
      );
      await wait(tester, 155);
      final l10n = lookupAppLocalizations(const Locale('en'));
      expect(find.text(l10n.earlierSignInNotCleared), findsOneWidget);

      when(
        rig.storage.getServerConfigsStrict,
      ).thenAnswer((_) async => [opened]);
      await tester.tap(find.text('Retry'));
      await wait(tester);
      check(rig.webViewsBuilt).isGreaterThan(0);
      await tester.pumpWidget(const SizedBox());
      await wait(tester);
    });
  }
}

final class _Actions extends Fake implements AuthActions {
  /// The account of each sign-in, every one refused.
  final askedFor = <ServerConfig>[];

  @override
  Future<bool> loginWithApiKey(
    String apiKey, {
    bool rememberCredentials = false,
    String authType = 'token',
    ServerConfig? expectedServerConfig,
  }) async {
    askedFor.add(expectedServerConfig!);
    throw Exception('refused');
  }
}

/// A window, on the page it was last sent to, whose cookie holds a token.
final class _Window extends PlatformInAppWebViewController {
  _Window()
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: 'sso'),
      );

  WebUri? url;

  @override
  Future<bool> isLoading() async => false;

  @override
  Future<WebUri?> getUrl() async => url;

  @override
  Future<void> loadUrl({
    required URLRequest urlRequest,
    WebUri? allowingReadAccessTo,
    @Deprecated('Use `allowingReadAccessTo` instead')
    Uri? iosAllowingReadAccessTo,
  }) async => url = urlRequest.url;

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async => 'header.${'a' * 60}.signature';
}
