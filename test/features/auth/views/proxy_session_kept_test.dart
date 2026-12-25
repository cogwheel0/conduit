import 'package:checks/checks.dart';
import 'package:conduit/features/auth/views/proxy_auth_page.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/web_sign_in_rig.dart';

/// The web views hold the proxy session of whoever signed in there last. The
/// proxy's page goes on with it only while that can be nobody else.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );
  const renewal = ProxyAuthConfig(serverConfig: server);

  for (final (what, accounts, config, keeps) in [
    ('one account is saved', 1, renewal, true),
    ('two accounts are saved', 2, renewal, false),
    ('the saved accounts cannot be read', null, renewal, false),
    (
      'an account is connected beside the one saved',
      1,
      const ProxyAuthConfig(serverConfig: server, freshSession: true),
      false,
    ),
    (
      'a sign-in page with a store of its own opened it, two saved',
      2,
      const ProxyAuthConfig(serverConfig: server, storeIsOpeners: true),
      true,
    ),
  ]) {
    testWidgets('$what: the proxy session ${keeps ? 'stays' : 'goes'}', (
      tester,
    ) async {
      final rig = WebSignInRig(server)..savedAccounts = accounts;
      InAppWebViewPlatform.instance = rig.webViews;
      rig.windowCookies['proxy_session'] = 'earlier';

      await tester.pumpWidget(rig.app(ProxyAuthPage(config: config)));
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      check(rig.webViewsBuilt).equals(1);
      check(rig.windowCookies.containsKey('proxy_session')).equals(keeps);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }

  testWidgets('a connection left before its account is saved leaves no proxy '
      'session to the one account that is', (tester) async {
    final rig = WebSignInRig(server)..savedAccounts = 1;
    InAppWebViewPlatform.instance = rig.webViews;
    Future<void> show(ProxyAuthConfig config) async {
      await tester.pumpWidget(rig.app(ProxyAuthPage(config: config)));
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await show(
      const ProxyAuthConfig(serverConfig: server, freshSession: true),
    );
    // Somebody else signs in at the proxy, and goes back.
    rig.windowCookies['proxy_session'] = 'somebody else';
    await tester.pumpWidget(const SizedBox());
    await tester.pump();

    await show(renewal);
    check(rig.webViewsBuilt).equals(2);
    check(rig.windowCookies).isEmpty();
    // Cleared once, the session of who signs in now stays.
    rig.windowCookies['proxy_session'] = 'own';
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    await show(renewal);
    check(rig.windowCookies).deepEquals({'proxy_session': 'own'});
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
