import 'dart:async';
import 'dart:io';

import 'package:conduit/features/auth/views/server_connection_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/adaptive_auth_harness.dart';
import 'support/in_memory_http.dart';

/// An http address typed for a server that answers at https too.
void main() {
  final l10n = lookupAppLocalizations(const Locale('en'));

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  for (final takesHttps in [true, false]) {
    testWidgets('it is asked about before it is checked, and '
        '${takesHttps ? 'https is then the address' : 'http stays when '
                  'kept'}', (tester) async {
      debugIsWebViewSupportedOverride = true;
      addTearDown(() => debugIsWebViewSupportedOverride = null);
      final network = _RedirectsToHttps();
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = network;
      addTearDown(() => HttpOverrides.global = previousOverrides);
      final harness = AdaptiveAuthHarness(
        server: const ServerConfig(
          id: 'server-1',
          name: 'Open WebUI',
          url: 'http://chat.example',
          isActive: true,
          customHeaders: {'X-Team': 'blue', 'Cookie': 'proxy_session=old'},
        ),
      );
      addTearDown(harness.dispose);
      await tester.pumpWidget(
        harness.build(initialLocation: Routes.serverConnection),
      );
      await tester.pumpAndSettle();
      final connect = find.byType(ConduitButton).last;
      await tester.ensureVisible(connect);
      await tester.tap(connect);
      await settle(tester);

      expect(find.text(l10n.serverHttpsOfferTitle), findsOneWidget);
      // Asked in the clear without a word of what is the account's.
      expect(network.inTheClear, isEmpty);

      await tester.tap(
        find.text(
          takesHttps
              ? l10n.serverHttpsOfferAccept
              : l10n.serverHttpsOfferDecline,
        ),
      );
      await settle(tester);
      await tester.runAsync(() async {});
      await settle(tester);

      if (takesHttps) {
        expect(find.text('Proxy page'), findsNothing);
        expect(harness.router.state.matchedLocation, Routes.authentication);
        expect(network.inTheClear, isEmpty);
        expect(network.cookies, isEmpty);
      } else {
        // The check takes the redirect for a sign-in proxy.
        expect(find.text('Proxy page'), findsOneWidget);
        expect(network.inTheClear, isNotEmpty);
      }
      await harness.unmount(tester);
    });
  }

  // The account sheet's form hands a server that seems to be behind a proxy to
  // a page of its own, which connects anew.
  testWidgets('http kept in the account sheet is not asked about again on the '
      'page that goes on', (tester) async {
    debugIsWebViewSupportedOverride = true;
    addTearDown(() => debugIsWebViewSupportedOverride = null);
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = _RedirectsToHttps();
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final harness = AdaptiveAuthHarness(
      server: const ServerConfig(
        id: 'server-1',
        name: 'Open WebUI',
        url: 'https://saved.example',
      ),
    );
    addTearDown(harness.dispose);
    await tester.pumpWidget(harness.build(initialLocation: Routes.chat));
    await tester.pumpAndSettle();
    Future<void> answered() async {
      for (var i = 0; i < 3; i++) {
        await settle(tester);
        await tester.runAsync(() async {});
      }
    }

    ServerConnectionHandoff? handed;
    unawaited(
      tester
          .state<NavigatorState>(find.byType(Navigator).first)
          .push(
            PageRouteBuilder<void>(
              pageBuilder: (_, _, _) => AdaptiveScaffold(
                body: SingleChildScrollView(
                  child: ServerConnectionPage(
                    onChecked: (handoff) => handed = handoff,
                  ),
                ),
              ),
            ),
          ),
    );
    await settle(tester);
    await tester.enterText(
      find.descendant(
        of: find.byKey(const ValueKey<String>('server-url-field')),
        matching: find.byType(EditableText),
      ),
      'http://chat.example',
    );
    await tester.pump();
    await tester.tap(find.byType(ConduitButton).last);
    await answered();
    await tester.tap(find.text(l10n.serverHttpsOfferDecline));
    await answered();

    harness.router.goNamed(RouteNames.addServer, extra: handed!);
    await answered();

    expect(find.text(l10n.serverHttpsOfferTitle), findsNothing);
    expect(find.text('Proxy page'), findsOneWidget);
    await harness.unmount(tester);
  });
}

/// A server that redirects http to https, and answers there as Open WebUI.
final class _RedirectsToHttps extends InMemoryHttp {
  /// Requests over http that carried a header of the account's.
  final inTheClear = <Uri>[];

  /// The cookies sent to https.
  final cookies = <String>[];

  @override
  String? redirectOf(Uri url) =>
      url.isScheme('http') ? '${url.replace(scheme: 'https')}' : null;

  @override
  Future<InMemoryAnswer> answer(Uri url, HttpHeaders headers) async {
    final cookie = headers.value(HttpHeaders.cookieHeader);
    if (url.isScheme('http')) {
      if (cookie != null || headers.value('X-Team') != null) {
        inTheClear.add(url);
      }
    } else if (cookie != null) {
      cookies.add(cookie);
    }
    return (
      status: HttpStatus.ok,
      type: 'application/json',
      body: '{"status":true,"version":"0.14.2","features":{}}',
    );
  }
}
