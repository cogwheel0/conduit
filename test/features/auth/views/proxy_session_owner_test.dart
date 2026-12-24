import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/features/auth/views/proxy_auth_page.dart';
import 'package:conduit/features/auth/views/sso_auth_page.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/web_sign_in_rig.dart';

/// The sign-in proxy's page keeps the session the web views hold only for
/// the account that signed in there last, and names nobody while it is open.
void main() {
  const server = ServerConfig(
    id: 'account-b',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  for (final (what, note, keeps) in [
    ('this account signed in there last', 'account:account-b', true),
    ('another account signed in there last', 'account:account-a', false),
    ('nothing says who did', null, false),
    ('someone signed out since', 'window', false),
    ('a clean-up failed', 'full', false),
  ]) {
    testWidgets('$what: the proxy ${keeps ? 'goes on with' : 'does not get'} '
        'the session', (tester) async {
      final rig = WebSignInRig(server);
      InAppWebViewPlatform.instance = rig.webViews;
      if (note != null) {
        File('${rig.markDirectory.path}/sign_in_store_in_use')
            .writeAsStringSync(note);
      }
      rig.windowCookies['proxy_session'] = 'earlier';

      await tester.pumpWidget(
        rig.app(
          const ProxyAuthPage(config: ProxyAuthConfig(serverConfig: server)),
        ),
      );
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      check(rig.webViewsBuilt).equals(1);
      check(rig.windowCookies.containsKey('proxy_session')).equals(keeps);
      check(rig.markOnDisk).isNull();

      // Left without an answer, it is nobody's: the next one starts fresh.
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      check(await WebViewCookieHelper.takeSessionOf(server.id)).isFalse();
    });
  }

  testWidgets('a single sign-on leaves its own session there: no account is '
      'named any more', (tester) async {
    final rig = WebSignInRig(server);
    InAppWebViewPlatform.instance = rig.webViews;
    File('${rig.markDirectory.path}/sign_in_store_in_use')
        .writeAsStringSync('account:account-b');

    await tester.pumpWidget(rig.app(const SsoAuthPage(serverConfig: server)));
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    check(rig.webViewsBuilt).equals(1);
    check(rig.markOnDisk).isNull();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
