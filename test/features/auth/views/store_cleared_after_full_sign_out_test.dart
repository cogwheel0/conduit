import 'dart:async';

import 'package:conduit/features/auth/views/openwebui_web_sign_in_page.dart';
import 'package:conduit/features/auth/views/proxy_auth_page.dart';
import 'package:conduit/features/auth/views/sso_auth_page.dart';
import 'package:conduit/platform/flutter_cookie_jar.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/web_sign_in_rig.dart';

/// Signing in doesn't wait for the web views' store to be cleared after a
/// sign-out: the device keeps that it is to be, and each page that uses the
/// store clears it before it shows, also once the app was closed meanwhile.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );
  Future<void> shows(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// A sign-out, of all accounts or of one, and then the app closed if
  /// [closed]. No clearing is under way.
  Future<void> signOut({required bool all, required bool closed}) async {
    expect(
      await const FlutterCookieJar().clearBeforeNextSignIn(everything: all),
      isTrue,
    );
    if (closed) await resetWebViewCookieHelperForTesting();
  }

  for (final (name, page) in <(String, Widget)>[
    (
      "a proxy's page",
      const ProxyAuthPage(config: ProxyAuthConfig(serverConfig: server)),
    ),
    ('the SSO page', const SsoAuthPage(serverConfig: server)),
    (
      "Open WebUI's own page",
      const OpenWebUiWebSignInPage(serverConfig: server),
    ),
  ]) {
    for (final closed in [false, true]) {
      testWidgets('$name shows only once the store is cleared after signing '
          'out of all accounts${closed ? ' and closing the app' : ''}', (
        tester,
      ) async {
        final rig = WebSignInRig(server);
        InAppWebViewPlatform.instance = rig.webViews;
        OpenWebUiServerVersions.heard(server.url, '0.14.3');
        await signOut(all: true, closed: closed);
        expect(rig.markOnDisk, 'full');
        final held = Completer<void>();
        rig.storeHeld = held.future;

        await tester.pumpWidget(rig.app(page));
        await shows(tester);
        expect(rig.storeClears, 1);
        expect(rig.webViewsBuilt, 0);

        held.complete();
        await shows(tester);
        expect(rig.webViewsBuilt, 1);
        expect(rig.markWhenBuilt.single, isNot('full'));
      });
    }
  }
}
