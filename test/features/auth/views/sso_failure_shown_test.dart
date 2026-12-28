import 'package:checks/checks.dart';
import 'package:conduit/features/auth/views/proxy_auth_page.dart';
import 'package:conduit/features/auth/views/sso_auth_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart' hide Fake;

import 'support/web_sign_in_rig.dart';

/// What the SSO page (before Open WebUI 0.14.2) says once its window has a
/// token and the sign-in with it fails, and what it and the proxy's page say
/// when a page can't be loaded: a sentence, never the error's own text.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  Future<(WebSignInRig, InAppWebViewController)> open(
    WidgetTester tester, {
    Widget page = const SsoAuthPage(serverConfig: server),
    Object? failure,
  }) async {
    final rig = WebSignInRig(server);
    InAppWebViewPlatform.instance = rig.webViews;
    await tester.pumpWidget(
      rig.app(
        page,
        actions: _FailingActions(failure ?? 'unused'),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final window = InAppWebViewController.fromPlatform(platform: _Window());
    rig.lastWebView!.onWebViewCreated!(window);
    await tester.pump();
    return (rig, window);
  }

  AppLocalizations l10n(WidgetTester tester) =>
      AppLocalizations.of(tester.element(find.byType(Text).first))!;

  for (final (failure, shown)
      in <(Object, String Function(AppLocalizations l10n))>[
        (
          Exception('signOutUnfinished'),
          (l10n) => l10n.earlierSignInNotCleared,
        ),
        (
          Exception(signInUnreachableMessage),
          (l10n) => l10n.unableToConnectServer,
        ),
        (StateError('made-up detail'), (l10n) => l10n.genericSignInFailed),
      ]) {
    testWidgets('a sign-in that fails with "$failure" says so in words', (
      tester,
    ) async {
      final (rig, window) = await open(tester, failure: failure);
      rig.lastWebView!.onLoadStop!(window, WebUri('${server.url}/auth'));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text(shown(l10n(tester))), findsOneWidget);
    });
  }

  // The window opens after the clean-up, for the account as that left it: a
  // token comes in too late to clear anything for.
  for (final (what, selected, clears) in [
    ('is finished before its window opens', server.id, true),
    ('is left alone for an account no longer selected', 'server-2', false),
  ]) {
    testWidgets('an earlier sign-out $what', (tester) async {
      const kept = ServerConfig(
        id: 'server-1',
        name: 'Open WebUI',
        url: 'https://open-webui.example',
        customHeaders: {'Cookie': 'proxy_session=old'},
      );
      final rig = WebSignInRig(server);
      InAppWebViewPlatform.instance = rig.webViews;
      await rig.preferences.setBool(PreferenceKeys.incompleteLogoutFence, true);
      var saved = kept;
      when(rig.storage.getActiveServerId).thenAnswer((_) async => selected);
      when(rig.storage.getServerConfigsStrict).thenAnswer(
        (_) async => [
          saved,
          const ServerConfig(
            id: 'server-2',
            name: 'Other',
            url: 'https://other.example',
          ),
        ],
      );
      registerFallbackValue(() => true);
      when(
        () => rig.storage.clearAuthDataIf(canClear: any(named: 'canClear'), whose: any(named: 'whose')),
      ).thenAnswer((call) async {
        check(rig.webViewsBuilt).equals(0);
        final clear = (call.namedArguments[#canClear] as bool Function())();
        if (clear) saved = server;
        return clear;
      });
      final actions = _FailingActions('refused');
      await tester.pumpWidget(
        rig.app(const SsoAuthPage(serverConfig: kept), actions: actions),
      );
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      final window = InAppWebViewController.fromPlatform(platform: _Window());
      rig.lastWebView!.onWebViewCreated!(window);
      await tester.pump();
      rig.lastWebView!.onLoadStop!(window, WebUri('${server.url}/auth'));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      check(saved).equals(clears ? server : kept);
      check(actions.askedFor!.customHeaders)
          .deepEquals(clears ? const {} : kept.customHeaders);
    });
  }

  for (final page in const <Widget>[
    SsoAuthPage(serverConfig: server),
    ProxyAuthPage(config: ProxyAuthConfig(serverConfig: server)),
  ]) {
    testWidgets('${page.runtimeType}: a page that cannot be loaded says to '
        'check the connection', (tester) async {
      final (rig, window) = await open(tester, page: page);
      rig.lastWebView!.onReceivedError!(
        window,
        WebResourceRequest(url: WebUri(server.url), isForMainFrame: true),
        WebResourceError(
          type: WebResourceErrorType.HOST_LOOKUP,
          description: 'net::ERR_NAME_NOT_RESOLVED',
        ),
      );
      await tester.pump();
      expect(find.text(l10n(tester).pleaseCheckConnection), findsOneWidget);
    });

    testWidgets('${page.runtimeType}: the server\'s own reason is shown on one '
        'line of bounded length', (tester) async {
      final (rig, window) = await open(tester, page: page);
      final url = WebUri(
        Uri.parse('${server.url}/auth')
            .replace(queryParameters: {'error': 'Not allowed.\n${'x' * 5000}'})
            .toString(),
      );
      (window.platform as _Window).url = url;
      rig.lastWebView!.onLoadStart!(window, url);
      rig.lastWebView!.onPageCommitVisible?.call(window, url);
      rig.lastWebView!.onLoadStop!(window, url);
      await tester.pump();
      await tester.pump();
      final shown = tester
          .widget<Text>(find.textContaining('Not allowed. x'))
          .data!;
      expect(shown.length, lessThanOrEqualTo(200));
      expect(shown, endsWith('…'));
    });
  }
}

class _FailingActions extends Fake implements AuthActions {
  _FailingActions(this.failure);

  final Object failure;

  /// The account the last sign-in was for.
  ServerConfig? askedFor;

  @override
  Future<bool> loginWithApiKey(
    String apiKey, {
    bool rememberCredentials = false,
    String authType = 'token',
    ServerConfig? expectedServerConfig,
    bool Function()? canCommit,
  }) async {
    askedFor = expectedServerConfig;
    throw failure;
  }
}

/// The server's page once it signed in: its token is in its cookie.
final class _Window extends PlatformInAppWebViewController {
  _Window()
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: 'sso'),
      );

  @override
  Future<bool> isLoading() async => false;

  WebUri url = WebUri('https://open-webui.example/auth');

  @override
  Future<WebUri?> getUrl() async => url;

  @override
  Future<void> loadUrl({
    required URLRequest urlRequest,
    WebUri? allowingReadAccessTo,
    @Deprecated('Use `allowingReadAccessTo` instead')
    Uri? iosAllowingReadAccessTo,
  }) async {}

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async => 'header.${'a' * 60}.signature';
}
