import 'dart:async';
import 'dart:io';

import 'package:conduit/features/auth/views/server_connection_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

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

  void saved(AdaptiveAuthHarness harness, OpenWebUiRegistry servers) =>
      when(harness.storage.getOpenWebUiRegistryStrict)
          .thenAnswer((_) async => servers);

  for (final (takesHttps, what) in [
    (true, 'https is then the address'),
    (false, 'http stays when kept'),
    (null, 'Back is no answer: nothing is checked'),
  ]) {
    testWidgets('it is asked about before it is checked, and '
        '$what', (tester) async {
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
      saved(harness, OpenWebUiRegistry.empty);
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

      if (takesHttps == null) {
        await tester.binding.handlePopRoute();
      } else {
        await tester.tap(
          find.text(
            takesHttps
                ? l10n.serverHttpsOfferAccept
                : l10n.serverHttpsOfferDecline,
          ),
        );
      }
      await settle(tester);
      await tester.runAsync(() async {});
      await settle(tester);

      if (takesHttps == null) {
        expect(find.text(l10n.serverHttpsOfferTitle), findsNothing);
        expect(harness.router.state.matchedLocation, Routes.serverConnection);
        expect(find.text('http://chat.example'), findsOneWidget);
        expect(network.inTheClear, isEmpty);
        expect(network.cookies, isEmpty);
      } else if (takesHttps) {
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

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('on ${platform.name} the sign-in page has no fields for a '
        'password that http would only send on, and goes on at '
        'https', (tester) async {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = _RedirectsToHttps();
      addTearDown(() => HttpOverrides.global = previousOverrides);
      const server = ServerConfig(
        id: 'server-1',
        name: 'Harbour',
        url: 'http://chat.example',
      );
      final harness = AdaptiveAuthHarness(server: server, platform: platform);
      addTearDown(harness.dispose);
      saved(harness, OpenWebUiRegistry.empty);
      await tester.pumpWidget(
        harness.build(initialLocation: Routes.authentication),
      );
      await settle(tester);

      final password = find.byKey(const ValueKey('credentials_form'));
      final notice = find.text(l10n.signInHttpsNeeded('https://chat.example'));
      expect(notice, findsOneWidget);
      expect(password, findsNothing);

      // A pasted token has a way of its own.
      await tester.tap(find.text(l10n.jwt));
      await settle(tester);
      expect(notice, findsNothing);
      await tester.tap(find.text(l10n.credentials));
      await settle(tester);

      await tester.tap(find.text(l10n.serverHttpsOfferAccept));
      await settle(tester);
      expect(notice, findsNothing);
      expect(password, findsOneWidget);
      expect(find.textContaining('http://chat.example'), findsNothing);
      await harness.unmount(tester);
    });
  }

  // Kept at http, an account joins the saved server that has its very address.
  for (final (way, typed) in [
    ('the page', null),
    ('the account sheet', null),
    ('the page', 'http://other.example'),
  ]) {
    testWidgets('an account added on a saved server from $way '
        '${typed == null ? 'joins it at its http address when that is '
                  'kept' : 'is asked about another address typed '
                  'there'}', (tester) async {
      debugIsWebViewSupportedOverride = true;
      addTearDown(() => debugIsWebViewSupportedOverride = null);
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = _RedirectsToHttps();
      addTearDown(() => HttpOverrides.global = previousOverrides);
      const server = ServerConfig(
        id: 'server-1',
        name: 'Harbour',
        url: 'http://chat.example',
      );
      final harness = AdaptiveAuthHarness(server: server);
      addTearDown(harness.dispose);
      final registry = OpenWebUiRegistry.empty.mergeServerConfigs([server]);
      saved(harness, registry);
      await tester.pumpWidget(harness.build(initialLocation: Routes.chat));
      await tester.pumpAndSettle();
      final serverId = registry.servers.single.id;

      harness.router.goNamed(
        RouteNames.addServer,
        extra: way == 'the page'
            ? serverId
            : ServerConnectionHandoff(serverId: serverId),
      );
      await settle(tester);
      if (typed != null) {
        await tester.enterText(
          find.descendant(
            of: find.byKey(const ValueKey<String>('server-url-field')),
            matching: find.byType(EditableText),
          ),
          typed,
        );
        await tester.pump();
      }
      if (way == 'the page') {
        await tester.ensureVisible(find.byType(ConduitButton).last);
        await tester.tap(find.byType(ConduitButton).last);
      }
      await settle(tester);
      await tester.runAsync(() async {});
      await settle(tester);

      final asked = find.text(l10n.serverHttpsOfferTitle);
      expect(asked, findsOneWidget);
      if (typed == null) {
        await tester.tap(find.text(l10n.serverHttpsOfferDecline));
        await settle(tester);
        await tester.runAsync(() async {});
        await settle(tester);
        final added = tester
            .widget<ProxyPageStandIn>(find.byType(ProxyPageStandIn))
            .config!
            .serverConfig;
        expect(
          registry.mergeServerConfigs([server, added]).servers,
          hasLength(1),
        );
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
    saved(harness, OpenWebUiRegistry.empty);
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
