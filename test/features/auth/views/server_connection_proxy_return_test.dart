import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit/features/auth/views/proxy_auth_result.dart';
import 'package:conduit/features/auth/views/server_connection_page.dart';
import 'package:conduit/features/tailscale/widgets/tailscale_peer_picker.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/adaptive_auth_harness.dart';
import 'support/in_memory_http.dart';

/// Leaving the sign-in proxy's page, however it is left, gives the server
/// connection page back ready, and its answer is the one the page goes on
/// with.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  // Frames: the button's spinner never settles.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('signing in at the proxy again goes on with its new cookies '
      'alone, and the headers typed', (tester) async {
    debugIsWebViewSupportedOverride = true;
    addTearDown(() => debugIsWebViewSupportedOverride = null);
    final proxy = _SignInProxy();
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = proxy;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    // The page is filled in from the account in use, whose proxy has split
    // its session into other cookies since.
    final harness = AdaptiveAuthHarness(
      server: server.copyWith(
        customHeaders: const {'X-Team': 'blue', 'Cookie': 'proxy_whole=old'},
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
    await tester.runAsync(() async {});
    await settle(tester);
    expect(proxy.asked.toSet(), {'proxy_whole=old'});
    proxy.asked.clear();

    await tester.tap(find.text('Sign in'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(proxy.asked.toSet(), {'proxy_session=signed'});
    expect(proxy.teams, everyElement('blue'));

    await harness.unmount(tester);
  });

  testWidgets('signed in by the proxy, what the server said before the session '
      'is not kept as an answer to it', (tester) async {
    debugIsWebViewSupportedOverride = true;
    addTearDown(() => debugIsWebViewSupportedOverride = null);
    final proxy = _SignInProxy();
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = proxy;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final actions = _ProxySession();
    var kept = 0;
    final harness = AdaptiveAuthHarness(
      server: server,
      authActions: actions,
      saveServerSettings: () async => kept++,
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
    await tester.runAsync(() async {});
    await settle(tester);

    proxy.letsIn = true;
    tester
        .widget<ProxyPageStandIn>(find.byType(ProxyPageStandIn))
        .config!
        .onFinished!(
      const ProxyAuthResult.success(
        cookies: {'proxy_session': 'signed'},
        jwtToken: 'token-a',
      ),
    );
    await settle(tester);

    // The account signed in to is the one in use, and its session begins.
    final (:account, :token) = actions.committed!;
    expect(token, 'token-a');
    harness.switchTo(tester, account);
    actions.done.complete(true);
    await settle(tester);
    expect(kept, 0);
    await harness.unmount(tester);
  });

  // The app's router refreshes on any change it follows (auth, the active
  // server, the backend), and a refresh leaves an awaited push unanswered.
  for (final refreshed in [false, true]) {
    for (final signedIn in [false, true]) {
      testWidgets('${signedIn ? 'signed in at' : 'back from'} the proxy page'
          '${refreshed ? ' after the router refreshed' : ''}: the page goes '
          'on with ${signedIn ? 'its cookie' : 'nothing'}, and Connect is '
          'ready again', (tester) async {
        debugIsWebViewSupportedOverride = true;
        addTearDown(() => debugIsWebViewSupportedOverride = null);
        final proxy = _SignInProxy();
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = proxy;
        addTearDown(() => HttpOverrides.global = previousOverrides);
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
          'https://proxied.example',
        );
        await tester.pump();
        final connect = find.byType(ConduitButton).last;
        final answers = Completer<void>();
        proxy.held = answers.future;
        await tester.tap(connect);
        await settle(tester);
        // What is checked is what is saved: the form takes no input meanwhile.
        final l10n = lookupAppLocalizations(const Locale('en'));
        await tester.tap(find.text(l10n.advancedSettings), warnIfMissed: false);
        await settle(tester);
        expect(find.byType(TailscaleServerRoutingSelector), findsNothing);
        answers.complete();
        await settle(tester);
        // The address check lets go of the proxy's answer through Dio's own
        // stream, whose cancel completes on the root zone's microtask queue:
        // one turn of it, and no time.
        await tester.runAsync(() async {});
        await settle(tester);
        expect(find.text('Proxy page'), findsOneWidget);
        // Not let in as whoever signed in at this proxy before.
        expect(
          tester
              .widget<ProxyPageStandIn>(find.byType(ProxyPageStandIn))
              .config!
              .freshSession,
          isTrue,
        );

        if (refreshed) {
          harness.router.refresh();
          await settle(tester);
        }
        await tester.tap(find.text(signedIn ? 'Sign in' : 'Cancel'));
        // Not settled: a button left connecting spins for ever.
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        expect(find.text('Proxy page'), findsNothing);
        expect(
          find.text('Proxy authentication failed'),
          signedIn ? findsNothing : findsOneWidget,
        );
        // Signed in, the page checks the server through the proxy's cookie.
        expect(
          proxy.asked.any((cookie) => cookie == 'proxy_session=signed'),
          signedIn,
        );
        final ready = tester.widget<ConduitButton>(connect);
        expect(ready.isLoading, isFalse);
        expect(ready.onPressed, isNotNull);

        await harness.unmount(tester);
      });
    }
  }

  // Sign in's Change fills the page in from the account in use, whose
  // connection carries the cookie its proxy sign-in captured.
  for (final (address, keepsCookie) in [
    ('https://open-webui.example', true),
    ('https://elsewhere.example', false),
  ]) {
    testWidgets('connecting to $address '
        '${keepsCookie ? 'keeps' : 'leaves behind'} the cookie captured for '
        'the account in use, and keeps the headers typed', (tester) async {
      debugIsWebViewSupportedOverride = true;
      addTearDown(() => debugIsWebViewSupportedOverride = null);
      final proxy = _SignInProxy();
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = proxy;
      addTearDown(() => HttpOverrides.global = previousOverrides);
      final harness = AdaptiveAuthHarness(
        server: server.copyWith(
          customHeaders: const {
            'X-Team': 'blue',
            'Cookie': 'proxy_session=captured',
          },
        ),
      );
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
        address,
      );
      await tester.pump();
      final connect = find.byType(ConduitButton).last;
      await tester.ensureVisible(connect);
      await tester.tap(connect);
      await settle(tester);
      await tester.runAsync(() async {});
      await settle(tester);

      const cookie = 'proxy_session=captured';
      expect(proxy.asked, isNotEmpty);
      expect(proxy.asked.toSet(), {keepsCookie ? cookie : null});
      expect(proxy.teams.toSet(), {'blue'});
      // What sign-in goes on with, and saves.
      expect(
        tester
            .widget<ProxyPageStandIn>(find.byType(ProxyPageStandIn))
            .config!
            .serverConfig
            .customHeaders,
        {'X-Team': 'blue', if (keepsCookie) 'Cookie': cookie},
      );

      await harness.unmount(tester);
    });
  }

  // Change fills the form from the account just signed out of, before what
  // that sign-out left was cleared.
  for (final (clears, late) in [(true, false), (false, false), (true, true)]) {
    testWidgets(
      'an earlier sign-out is ${clears ? 'finished' : 'not '
                'finishable'} as Connect is pressed: the cookie the form remembers'
      '${late ? ', though read only then,' : ''} is '
      'forgotten, and the new one is ${clears ? 'kept' : 'refused, and why '
                'is said'}',
      (tester) async {
        debugIsWebViewSupportedOverride = true;
        addTearDown(() => debugIsWebViewSupportedOverride = null);
        final proxy = _SignInProxy();
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = proxy;
        addTearDown(() => HttpOverrides.global = previousOverrides);
        final harness = AdaptiveAuthHarness(
          server: server.copyWith(
            customHeaders: const {'Cookie': 'proxy_session=old'},
          ),
        );
        addTearDown(harness.dispose);
        final cleaned = Completer<void>();
        if (late) {
          harness
            ..signOutUnfinished(clears: clears, answers: cleaned.future)
            ..activeServerHeld = Completer<void>();
        } else {
          harness.signOutUnfinished(clears: clears);
        }
        await tester.pumpWidget(
          harness.build(initialLocation: Routes.serverConnection),
        );
        await tester.pumpAndSettle();
        await tester.enterText(
          find.descendant(
            of: find.byKey(const ValueKey<String>('server-url-field')),
            matching: find.byType(EditableText),
          ),
          server.url,
        );
        await tester.pump();
        final connect = find.byType(ConduitButton).last;
        await tester.ensureVisible(connect);
        await tester.tap(connect);
        if (late) {
          await tester.pump();
          harness.activeServerHeld!.complete();
          await tester.pump();
          cleaned.complete();
        }
        await settle(tester);
        await tester.runAsync(() async {});
        await settle(tester);

        expect(proxy.asked.toSet(), {null});
        expect(
          tester
              .widget<ProxyPageStandIn>(find.byType(ProxyPageStandIn))
              .config!
              .serverConfig
              .customHeaders,
          isEmpty,
        );
        await tester.tap(find.text('Sign in'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        final l10n = lookupAppLocalizations(const Locale('en'));
        expect(
          find.text(l10n.earlierSignInNotCleared),
          clears ? findsNothing : findsOneWidget,
        );
        expect(proxy.asked.contains('proxy_session=signed'), clears);
        await harness.unmount(tester);
      },
    );
  }

  // Storage holds its lock: the page is told only when it gives up waiting.
  for (final (leaves, from) in [
    (false, Routes.serverConnection),
    (true, Routes.serverConnection),
    // Back waits here too: for whether the added account can be dropped.
    (true, Routes.addServer),
  ]) {
    testWidgets(
      'the clean-up of an earlier sign-out waits for storage as '
      'Connect is pressed on $from: ${leaves ? 'Back calls it off at once' : 'the page says why it stops'}, and no server is asked',
      (tester) async {
        final proxy = _SignInProxy();
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = proxy;
        addTearDown(() => HttpOverrides.global = previousOverrides);
        final harness = AdaptiveAuthHarness(server: server);
        addTearDown(harness.dispose);
        final answers = Completer<void>();
        harness
          ..signOutUnfinished(clears: true, answers: answers.future)
          ..abandonableHeld = answers.future;
        await tester.pumpWidget(harness.build(initialLocation: from));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.descendant(
            of: find.byKey(const ValueKey<String>('server-url-field')),
            matching: find.byType(EditableText),
          ),
          server.url,
        );
        await tester.pump();
        final connect = find.byType(ConduitButton).last;
        await tester.ensureVisible(connect);
        await tester.tap(connect);
        await tester.pump();
        if (leaves) {
          await tester.tap(
            find.byKey(const ValueKey<String>('server-connection-back-button')),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          expect(
            find.byType(ServerConnectionPage, skipOffstage: false),
            findsOneWidget,
          );
          answers.complete();
          await tester.pump();
          expect(harness.cleared, isFalse);
        } else {
          await tester.pump(const Duration(seconds: 11));
          final l10n = lookupAppLocalizations(const Locale('en'));
          expect(find.text(l10n.earlierSignInNotCleared), findsOneWidget);
          answers.complete();
        }
        await settle(tester);
        expect(proxy.asked, isEmpty);
        await harness.unmount(tester);
      },
    );
  }
}

/// A sign-in proxy every request reaches: each path answers its sign-in
/// page.
final class _SignInProxy extends InMemoryHttp {
  /// The `Cookie` header of each request.
  final asked = <String?>[];

  /// Completes when answers may go out.
  Future<void> held = Future<void>.value();

  /// The `X-Team` header of each request.
  final teams = <String?>[];

  /// Whether it lets requests through to the server, one before 0.14.2.
  bool letsIn = false;

  @override
  Future<InMemoryAnswer> answer(Uri url, HttpHeaders headers) async {
    asked.add(headers.value(HttpHeaders.cookieHeader));
    teams.add(headers.value('X-Team'));
    await held;
    if (letsIn) {
      return (
        status: HttpStatus.ok,
        type: 'application/json',
        body: jsonEncode(switch (url.path) {
          '/api/config' => {
            'status': true,
            'version': '0.14.1',
            'features': <String, Object?>{},
          },
          '/api/v1/auths/' => {
            'id': 'ada',
            'name': 'Ada',
            'email': 'ada@example.test',
            'role': 'user',
          },
          _ => <String, Object?>{},
        }),
      );
    }
    return (
      status: HttpStatus.ok,
      type: 'text/html',
      body: '<html><body>Sign in</body></html>',
    );
  }
}

/// Takes the session a sign-in proxy brought.
final class _ProxySession extends Fake implements AuthActions {
  ({ServerConfig account, String token})? committed;
  final done = Completer<bool>();

  @override
  Future<bool> commitPrevalidatedProxySession({
    required ServerConfig serverConfig,
    required String token,
    required User user,
    bool Function()? canCommit,
    bool Function()? mayBegin,
    int? configRevision,
  }) {
    committed = (account: serverConfig, token: token);
    return done.future;
  }
}
