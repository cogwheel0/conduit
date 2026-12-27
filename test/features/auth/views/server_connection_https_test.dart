import 'dart:async';
import 'dart:io';

import 'package:conduit/features/auth/views/authentication_page.dart';
import 'package:conduit/features/auth/views/server_connection_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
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

  /// [settle], with the answers it waits for.
  Future<void> answered(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await settle(tester);
      await tester.runAsync(() async {});
    }
    await settle(tester);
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
      await answered(tester);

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
        // Open WebUI answers behind the redirect: it is no sign-in proxy.
        expect(find.text('Proxy page'), findsNothing);
        expect(harness.router.state.matchedLocation, Routes.authentication);
        expect(
          find.text(l10n.signInHttpsNeeded('https://chat.example')),
          findsOneWidget,
        );
        expect(network.inTheClear, isNotEmpty);
      }
      await harness.unmount(tester);
    });
  }

  testWidgets('typed without a scheme, an address that leads to https on '
      'another port is asked about before a header goes there', (tester) async {
    final network = _RedirectsToHttps();
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = network;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final harness = AdaptiveAuthHarness(
      server: const ServerConfig(
        id: 'server-1',
        name: 'Open WebUI',
        url: 'http://chat.example:8080',
        isActive: true,
        customHeaders: {'X-Team': 'blue'},
      ),
    );
    addTearDown(harness.dispose);
    saved(harness, OpenWebUiRegistry.empty);
    await tester.pumpWidget(
      harness.build(initialLocation: Routes.serverConnection),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.descendant(
        of: find.byKey(const ValueKey<String>('server-url-field')),
        matching: find.byType(EditableText),
      ),
      'chat.example:8080',
    );
    final connect = find.byType(ConduitButton).last;
    await tester.ensureVisible(connect);
    await tester.tap(connect);
    await answered(tester);

    expect(
      find.text(l10n.serverHttpsOfferMessage('https://chat.example:8080')),
      findsOneWidget,
    );
    expect(network.headersAtHttps, 0);
    await tester.tap(find.text(l10n.serverHttpsOfferAccept));
    await answered(tester);
    expect(network.headersAtHttps, isPositive);
    expect(network.inTheClear, isEmpty);
    await harness.unmount(tester);
  });

  for (final (platform, at) in [
    (TargetPlatform.android, 'chat.example'),
    (TargetPlatform.iOS, 'chat.example'),
    (TargetPlatform.android, 'chat.example:8080'),
  ]) {
    testWidgets('on ${platform.name} the sign-in page has no fields for a '
        'password that http would only send on, and goes on at '
        'https: $at', (tester) async {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = _RedirectsToHttps();
      addTearDown(() => HttpOverrides.global = previousOverrides);
      final server = ServerConfig(
        id: 'server-1',
        name: 'Harbour',
        url: 'http://$at',
      );
      final harness = AdaptiveAuthHarness(server: server, platform: platform);
      addTearDown(harness.dispose);
      saved(harness, OpenWebUiRegistry.empty);
      await tester.pumpWidget(
        harness.build(initialLocation: Routes.authentication),
      );
      await settle(tester);

      final password = find.byKey(const ValueKey('credentials_form'));
      final notice = find.text(l10n.signInHttpsNeeded('https://$at'));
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
      expect(find.textContaining('http://$at'), findsNothing);

      // Rebuilt by its route, which still has the address it was opened with.
      harness.router.refresh();
      await settle(tester);
      expect(notice, findsNothing);
      expect(password, findsOneWidget);
      await harness.unmount(tester);
    });
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('on ${platform.name} a password refused for the redirect is '
        'explained once, and a failure of Use https is said', (tester) async {
      final network = _RedirectsToHttps()..redirects = false;
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = network;
      addTearDown(() => HttpOverrides.global = previousOverrides);
      final harness = AdaptiveAuthHarness(
        server: const ServerConfig(
          id: 'server-1',
          name: 'Harbour',
          url: 'http://chat.example',
        ),
        platform: platform,
        backendConfig: const BackendConfig(),
        authActions: _RefusesForTheRedirect(),
      );
      addTearDown(harness.dispose);
      saved(harness, OpenWebUiRegistry.empty);
      await tester.pumpWidget(
        harness.build(initialLocation: Routes.authentication),
      );
      await settle(tester);
      final fields = find.descendant(
        of: find.byKey(const ValueKey('credentials_form')),
        matching: find.byType(EditableText),
      );
      await tester.enterText(fields.at(0), 'ada@example.test');
      await tester.enterText(fields.at(1), 'synthetic-word');
      await settle(tester);

      // It begins to redirect only now.
      network.redirects = true;
      final signIn = platform == TargetPlatform.iOS
          ? find.byKey(const ValueKey('authentication-submit'))
          : find.byKey(const ValueKey('authentication-sign-in-button'));
      await tester.ensureVisible(signIn);
      await tester.tap(signIn);
      await settle(tester);
      expect(
        find.text(l10n.signInHttpsNeeded('https://chat.example')),
        findsOneWidget,
      );
      expect(find.text(l10n.serverRedirectingHttps), findsNothing);

      when(harness.storage.getOpenWebUiRegistryStrict)
          .thenThrow(StateError('locked'));
      await tester.tap(find.text(l10n.serverHttpsOfferAccept));
      await settle(tester);
      expect(find.text(l10n.errorMessage), findsOneWidget);
      await harness.unmount(tester);
    });
  }

  // The page asks without the server's certificate; its client has it.
  testWidgets('a password refused for a redirect only the client was shown '
      'leads to https too', (tester) async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = _RedirectsToHttps()..redirects = false;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final harness = AdaptiveAuthHarness(
      server: const ServerConfig(
        id: 'server-1',
        name: 'Harbour',
        url: 'http://chat.example',
        customHeaders: {'X-Team': 'blue'},
      ),
      backendConfig: const BackendConfig(enableLdap: true),
      authActions: _RefusesForTheRedirect(),
      httpsOfPassword: 'https://chat.example',
    );
    addTearDown(harness.dispose);
    saved(harness, OpenWebUiRegistry.empty);
    await tester.pumpWidget(
      harness.build(initialLocation: Routes.authentication),
    );
    await settle(tester);
    final notice = find.text(l10n.signInHttpsNeeded('https://chat.example'));
    expect(notice, findsNothing);
    final fields = find.descendant(
      of: find.byKey(const ValueKey('credentials_form')),
      matching: find.byType(EditableText),
    );
    await tester.enterText(fields.at(0), 'ada@example.test');
    await tester.enterText(fields.at(1), 'synthetic-word');
    await settle(tester);
    final signIn = find.byKey(const ValueKey('authentication-sign-in-button'));
    await tester.ensureVisible(signIn);
    await tester.tap(signIn);
    await settle(tester);

    expect(notice, findsOneWidget);
    expect(find.text(l10n.serverHttpsOfferAccept), findsOneWidget);

    // Another way to sign in is asked about on its own.
    await tester.ensureVisible(find.text(l10n.ldap));
    await tester.tap(find.text(l10n.ldap));
    await settle(tester);
    expect(notice, findsNothing);
    expect(find.byType(EditableText), findsNWidgets(2));
    // One that ends before anything is asked learns nothing of the other's.
    await tester.enterText(find.byType(EditableText).at(0), 'ada');
    await tester.enterText(find.byType(EditableText).at(1), 'synthetic-word');
    await settle(tester);
    await tester.ensureVisible(signIn);
    await tester.tap(signIn);
    await settle(tester);
    expect(notice, findsNothing);
    expect(find.byType(EditableText), findsNWidgets(2));
    // Refused as well, it leaves what was found out for the password.
    harness.httpsOfLdap = 'https://chat.example';
    await tester.ensureVisible(signIn);
    await tester.tap(signIn);
    await settle(tester);
    expect(notice, findsOneWidget);
    for (final way in [l10n.credentials, l10n.ldap]) {
      await tester.ensureVisible(find.text(way).first);
      await tester.tap(find.text(way).first);
      await settle(tester);
      expect(notice, findsOneWidget, reason: way);
    }
    await harness.unmount(tester);
  });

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
      await answered(tester);

      final asked = find.text(l10n.serverHttpsOfferTitle);
      expect(asked, findsOneWidget);
      if (typed == null) {
        await tester.tap(find.text(l10n.serverHttpsOfferDecline));
        await answered(tester);
        final added = tester
            .widget<AuthenticationPage>(find.byType(AuthenticationPage))
            .serverConfig!;
        expect(added.url, server.url);
        expect(added.id, isNot(server.id));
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
    await answered(tester);
    await tester.tap(find.text(l10n.serverHttpsOfferDecline));
    await answered(tester);

    harness.router.goNamed(RouteNames.addServer, extra: handed!);
    await answered(tester);

    expect(find.text(l10n.serverHttpsOfferTitle), findsNothing);
    expect(find.byType(AuthenticationPage), findsOneWidget);
    await harness.unmount(tester);
  });
}

/// A server that redirects http to https, and answers there as Open WebUI.
final class _RedirectsToHttps extends InMemoryHttp {
  /// Requests over http that carried a header of the account's.
  final inTheClear = <Uri>[];

  /// How many requests to https carried a header of the account's.
  var headersAtHttps = 0;

  /// The cookies sent to https.
  final cookies = <String>[];

  var redirects = true;

  @override
  String? redirectOf(Uri url) => redirects && url.isScheme('http')
      ? '${url.replace(scheme: 'https')}'
      : null;

  @override
  Future<InMemoryAnswer> answer(Uri url, HttpHeaders headers) async {
    final cookie = headers.value(HttpHeaders.cookieHeader);
    if (url.isScheme('https') && headers.value('X-Team') != null) {
      headersAtHttps++;
    }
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

final class _RefusesForTheRedirect extends Fake implements AuthActions {
  @override
  Future<bool> login(
    String username,
    String password, {
    bool rememberCredentials = false,
  }) async => throw Exception('Server redirect detected.');

  @override
  Future<bool> ldapLogin(
    String username,
    String password, {
    bool rememberCredentials = false,
  }) async => throw StateError('ended before the request');
}
