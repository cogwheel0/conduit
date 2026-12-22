import 'package:conduit/features/auth/views/openwebui_web_sign_in_page.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/web_sign_in_rig.dart';

/// The server's sign-in window on Open WebUI 0.14.2 and later marks the
/// web views' store on disk before it shows anything: its web view is built
/// only once the mark's synced write returned, and a mark the disk refuses
/// keeps the window shut.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  for (final refused in [false, true]) {
    testWidgets(
      refused
          ? 'a mark the disk refuses: no window, and Try again'
          : 'the window shows once its mark is on disk, and the mark stays '
                'until the window is gone and its store wiped',
      (tester) async {
        final rig = WebSignInRig(server);
        InAppWebViewPlatform.instance = rig.webViews;
        OpenWebUiServerVersions.heard(server.url, '0.14.3');
        if (refused) rig.refuseMark();

        await tester.pumpWidget(
          rig.app(const OpenWebUiWebSignInPage(serverConfig: server)),
        );
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }

        expect(rig.sessionRequests, 1);
        if (refused) {
          expect(rig.webViewsBuilt, 0);
          expect(
            find.text("The sign-in didn't finish. Try again."),
            findsOneWidget,
          );
          expect(rig.markOnDisk, isNull);
          return;
        }
        expect(rig.webViewsBuilt, 1);
        // On disk already when the web view was built.
        expect(rig.markWhenBuilt, ['window']);

        await tester.pumpWidget(const SizedBox());
        await WebViewCookieHelper.waitForPendingDataOperations();
        expect(rig.markOnDisk, isNull);
      },
    );
  }
}
