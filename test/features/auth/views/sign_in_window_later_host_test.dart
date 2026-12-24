import 'package:checks/checks.dart';
import 'package:conduit/features/auth/views/openwebui_web_sign_in_page.dart';
import 'package:conduit/features/auth/views/proxy_auth_page.dart';
import 'package:conduit/features/auth/views/sso_auth_page.dart';
import 'package:conduit/features/hermes/views/hermes_dashboard_auth_page.dart';
import 'package:conduit/features/librechat/views/librechat_sso_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/tailscale_webview_proxy.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_server_info.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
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
          ]),
        sync: WebViewProxySync<TailscaleRouter>((_, _) async => false),
        takesRules: Future.value(false),
      );
      addTearDown(() => TailscaleWebViewGate.debugEmbedRule = null);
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
}

final class _Controller extends PlatformInAppWebViewController {
  _Controller()
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: null),
      );
}
