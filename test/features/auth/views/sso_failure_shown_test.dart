import 'package:conduit/features/auth/views/sso_auth_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/web_sign_in_rig.dart';

/// What the SSO page (before Open WebUI 0.14.2) says once its window has a
/// token and the sign-in with it fails, or its page can't be loaded: a
/// sentence, never the error's own text.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  Future<(WebSignInRig, InAppWebViewController)> open(
    WidgetTester tester, [
    Object? failure,
  ]) async {
    final rig = WebSignInRig(server);
    InAppWebViewPlatform.instance = rig.webViews;
    await tester.pumpWidget(
      rig.app(
        const SsoAuthPage(serverConfig: server),
        actions: _FailingActions(failure ?? 'unused'),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final window = InAppWebViewController.fromPlatform(platform: _Window());
    rig.view!.onWebViewCreated!(window);
    await tester.pump();
    return (rig, window);
  }

  AppLocalizations l10n(WidgetTester tester) =>
      AppLocalizations.of(tester.element(find.byType(SsoAuthPage)))!;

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
      final (rig, window) = await open(tester, failure);
      rig.view!.onLoadStop!(window, WebUri('${server.url}/auth'));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text(shown(l10n(tester))), findsOneWidget);
    });
  }

  testWidgets('a page that cannot be loaded says to check the connection', (
    tester,
  ) async {
    final (rig, window) = await open(tester);
    rig.view!.onReceivedError!(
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
}

class _FailingActions extends Fake implements AuthActions {
  _FailingActions(this.failure);

  final Object failure;

  @override
  Future<bool> loginWithApiKey(
    String apiKey, {
    bool rememberCredentials = false,
    String authType = 'token',
    ServerConfig? expectedServerConfig,
  }) async => throw failure;
}

/// The server's page once it signed in: its token is in its cookie.
final class _Window extends PlatformInAppWebViewController {
  _Window()
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: 'sso'),
      );

  @override
  Future<WebUri?> getUrl() async => WebUri('https://open-webui.example/auth');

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
