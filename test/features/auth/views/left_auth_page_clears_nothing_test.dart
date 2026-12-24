import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/auth/views/openwebui_web_sign_in_page.dart';
import 'package:conduit/features/auth/views/proxy_auth_page.dart';
import 'package:conduit/features/auth/views/sso_auth_page.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'support/web_sign_in_rig.dart';

/// Every page that signs in through a web view first clears what an earlier
/// sign-out still owes. Left while that waits its turn, it clears nothing, as
/// soon as it is popped: not once it is gone, after it animated away.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  for (final page in const <Widget>[
    OpenWebUiWebSignInPage(serverConfig: server),
    SsoAuthPage(serverConfig: server),
    ProxyAuthPage(config: ProxyAuthConfig(serverConfig: server)),
  ]) {
    testWidgets('${page.runtimeType}, popped while its clean-up waits, clears '
        'nothing', (tester) async {
      final rig = WebSignInRig(server);
      InAppWebViewPlatform.instance = rig.webViews;
      await tester.pumpWidget(
        rig.app(
          const Text('home'),
          routes: [GoRoute(path: '/page', builder: (_, _) => page)],
        ),
      );
      final router = GoRouter.of(tester.element(find.text('home')));
      rig.oweClear();
      final storeBusy = Completer<void>();
      unawaited(
        WebViewCookieHelper.runSerializedDataOperation(() => storeBusy.future),
      );
      unawaited(router.push<void>('/page'));
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      router.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(
        find.byType(page.runtimeType, skipOffstage: false),
        findsOneWidget,
      );
      storeBusy.complete();
      await tester.pump();
      await tester.pump();
      check(rig.markOnDisk).equals('full');

      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      check(rig.markOnDisk).equals('full');
      check(rig.webViewsBuilt).equals(0);
    });
  }
}
