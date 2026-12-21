import 'dart:async';
import 'dart:io';

import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/adaptive_auth_harness.dart';

/// Leaving the sign-in proxy's page, however it is left, gives the server
/// connection page back ready: its button is not left connecting.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  // The app's router refreshes on any change it follows (auth, the active
  // server, the backend), and a refresh leaves an awaited push unanswered.
  for (final refreshed in [false, true]) {
    testWidgets('back from the proxy page'
        '${refreshed ? ' after the router refreshed' : ''}: Connect is ready '
        'again', (tester) async {
      debugIsWebViewSupportedOverride = true;
      addTearDown(() => debugIsWebViewSupportedOverride = null);
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = _RealHttpOverrides();
      addTearDown(() => HttpOverrides.global = previousOverrides);
      // A sign-in proxy: every path answers with its sign-in page.
      final origin = (await tester.runAsync(() async {
        final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => proxy.close(force: true));
        proxy.listen((request) {
          request.response
            ..headers.contentType = ContentType.html
            ..write('<html><body>Sign in</body></html>');
          unawaited(request.response.close());
        });
        return 'http://127.0.0.1:${proxy.port}';
      }))!;
      final harness = AdaptiveAuthHarness(server: server);
      addTearDown(harness.dispose);
      await tester.pumpWidget(
        harness.build(initialLocation: Routes.serverConnection),
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey<String>('server-url-field')),
          matching: find.byType(EditableText),
        ),
        origin,
      );
      await tester.pump();
      final connect = find.byType(ConduitButton).last;
      await tester.tap(connect);
      for (
        var i = 0;
        i < 100 && find.text('Proxy page').evaluate().isEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pumpAndSettle();
      expect(find.text('Proxy page'), findsOneWidget);

      if (refreshed) {
        harness.router.refresh();
        await tester.pumpAndSettle();
      }
      harness.router.pop();
      // Not settled: a button left connecting spins for ever.
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(find.text('Proxy page'), findsNothing);
      final ready = tester.widget<ConduitButton>(connect);
      expect(ready.isLoading, isFalse);
      expect(ready.onPressed, isNotNull);

      await harness.unmount(tester);
    });
  }
}

class _RealHttpOverrides extends HttpOverrides {}
