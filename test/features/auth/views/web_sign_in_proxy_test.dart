import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/auth/views/openwebui_web_sign_in_page.dart';
import 'package:conduit/features/auth/views/proxy_auth_result.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart' show when;

import 'support/web_sign_in_rig.dart';

/// The server's sign-in page when the account's sign-in proxy turns its
/// request away: the proxy's own page comes first, once for each start.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
    customHeaders: {'Cookie': 'proxy_session=old'},
  );

  /// The proxy's pages opened, each still waiting for its answer.
  Future<(WebSignInRig, List<ProxyAuthConfig>)> open(
    WidgetTester tester, {
    void Function(WebSignInRig rig)? given,
  }) async {
    final rig = WebSignInRig(server, sessionRequest: 302);
    given?.call(rig);
    InAppWebViewPlatform.instance = rig.webViews;
    final opened = <ProxyAuthConfig>[];
    await tester.pumpWidget(
      rig.app(
        const OpenWebUiWebSignInPage(serverConfig: server),
        routes: [
          GoRoute(
            path: Routes.proxyAuth,
            name: RouteNames.proxyAuth,
            builder: (_, state) {
              final config = state.extra! as ProxyAuthConfig;
              if (!opened.contains(config)) opened.add(config);
              return const Text('the proxy');
            },
          ),
        ],
      ),
    );
    return (rig, opened);
  }

  // Spinners turn for as long as they show: no settling.
  Future<void> wait(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> answer(
    WidgetTester tester,
    ProxyAuthConfig page,
    ProxyAuthResult? result,
  ) async {
    page.onFinished!(result);
    GoRouter.of(tester.element(find.text('the proxy'))).pop();
    await wait(tester);
  }

  testWidgets('signed in at the proxy, it begins again through the fresh '
      'cookies, which its window starts with', (tester) async {
    final (rig, opened) = await open(tester);
    await wait(tester);
    check(opened).length.equals(1);
    check(opened.single.serverConfig.url).equals(server.url);
    check(rig.webViewsBuilt).equals(0);

    rig.sessionRequest = 'request-1';
    await answer(
      tester,
      opened.single,
      const ProxyAuthResult.success(
        cookies: {'proxy_session': 'fresh', 'token': 'web'},
      ),
    );

    check(rig.clientCookies)
        .deepEquals(['proxy_session=old', 'proxy_session=fresh']);
    check(rig.windowCookies).deepEquals({'proxy_session': 'fresh'});
    check(rig.webViewsBuilt).isGreaterThan(0);
    check(opened).length.equals(1);
  });

  for (final (left, result) in <(String, ProxyAuthResult?)>[
    ('left with Back', null),
    (
      'on a page that was no sign-in and left no cookies',
      const ProxyAuthResult.success(cookies: {}),
    ),
    (
      'signed in, and turned away again',
      const ProxyAuthResult.success(cookies: {'proxy_session': 'fresh'}),
    ),
  ]) {
    testWidgets('$left, it says the proxy\'s sign-in failed, and only '
        'Retry opens the proxy again', (tester) async {
      final (rig, opened) = await open(tester);
      await wait(tester);

      await answer(tester, opened.single, result);

      check(opened).length.equals(1);
      check(rig.webViewsBuilt).equals(0);
      check(rig.windowCookies).isEmpty();
      expect(find.text('Proxy authentication failed'), findsOneWidget);
      await tester.tap(find.text('Retry'));
      await wait(tester);
      check(opened).length.equals(2);
    });
  }

  testWidgets('the proxy\'s page opens with the store marked on disk, in this '
      'page\'s store, which leaving wipes', (tester) async {
    final (rig, opened) = await open(tester);
    await wait(tester);
    check(opened).length.equals(1);
    check(rig.markOnDisk).equals('window');
    check(opened.single.storeIsOpeners).isTrue();

    // The proxy's page and Open WebUI behind it leave their cookies.
    rig.windowCookies['proxy_session'] = 'abandoned';
    await tester.pumpWidget(const SizedBox());
    await wait(tester);

    check(rig.windowCookies).isEmpty();
    check(rig.markOnDisk).isNull();
  });

  testWidgets('unmarked, the proxy\'s page does not open', (tester) async {
    final (_, opened) = await open(tester, given: (rig) => rig.refuseMark());
    await wait(tester);
    check(opened).isEmpty();
    expect(find.text('Retry'), findsOneWidget);
  });

  testWidgets('it opens the proxy of the address that refused, not of the one '
      'the page was opened with', (tester) async {
    final moved = server.copyWith(url: 'https://home.example');
    final (rig, opened) = await open(
      tester,
      given: (rig) => when(
        rig.storage.getServerConfigsStrict,
      ).thenAnswer((_) async => [moved]),
    );
    await wait(tester);
    check(opened.single.serverConfig).equals(moved);

    rig.sessionRequest = 'request-1';
    await answer(
      tester,
      opened.single,
      const ProxyAuthResult.success(cookies: {'proxy_session': 'fresh'}),
    );
    check(rig.clientCookies.last).equals('proxy_session=fresh');
    check(rig.windowCookiesFor).deepEquals({'home.example'});
  });

  testWidgets('moved to another address while the proxy\'s page was open, its '
      'window goes there, with what the account keeps for it', (tester) async {
    final (rig, opened) = await open(tester);
    await wait(tester);
    final away = server.copyWith(url: 'https://away.example');
    when(rig.storage.getServerConfigsStrict).thenAnswer((_) async => [away]);

    rig.sessionRequest = 'request-1';
    await answer(
      tester,
      opened.single,
      const ProxyAuthResult.success(cookies: {'proxy_session': 'fresh'}),
    );
    check(rig.clientCookies.last).equals('proxy_session=old');
    check(rig.windowCookies).deepEquals({'proxy_session': 'old'});
    check(rig.windowCookiesFor).deepEquals({'away.example'});
    check(rig.webViewsBuilt).isGreaterThan(0);
  });

  testWidgets('left before its sign-in has begun, it asks the server for '
      'nothing', (tester) async {
    final account = Completer<String?>();
    final (rig, _) = await open(
      tester,
      given: (rig) => when(
        rig.storage.getEffectiveActiveServerId,
      ).thenAnswer((_) => account.future),
    );
    await wait(tester);
    GoRouter.of(tester.element(find.byType(OpenWebUiWebSignInPage))).go(
      Routes.proxyAuth,
      extra: const ProxyAuthConfig(serverConfig: server),
    );
    await wait(tester);
    expect(find.byType(OpenWebUiWebSignInPage), findsNothing);
    account.complete(server.id);
    await wait(tester);
    check(rig.clientCookies).isEmpty();
  });

  testWidgets('left while it still asks what the store owes, it clears '
      'nothing for a sign-in nobody wants', (tester) async {
    final storeBusy = Completer<void>();
    final (rig, _) = await open(
      tester,
      given: (rig) {
        rig.oweClear();
        unawaited(
          WebViewCookieHelper.runSerializedDataOperation(
            () => storeBusy.future,
          ),
        );
      },
    );
    await wait(tester);
    GoRouter.of(tester.element(find.byType(OpenWebUiWebSignInPage))).go(
      Routes.proxyAuth,
      extra: const ProxyAuthConfig(serverConfig: server),
    );
    await wait(tester);
    storeBusy.complete();
    await wait(tester);
    check(rig.markOnDisk).equals('full');
  });

  for (final owed in [true, false]) {
    testWidgets('${owed ? 'what an earlier sign-in left' : 'its own store'} '
        'cannot be cleared: it says ${owed ? 'so' : 'the sign-in did not '
        'finish'}, asks nothing of the server, and Retry goes on once it '
        'can', (tester) async {
      final (rig, opened) = await open(
        tester,
        given: (rig) {
          rig.storeStays = true;
          if (owed) rig.oweClear();
        },
      );
      await wait(tester);
      final l10n = AppLocalizations.of(tester.element(find.text('Retry')))!;
      final said = find.text(
        owed ? l10n.earlierSignInNotCleared : l10n.webSignInNotFinished,
      );
      expect(said, findsOneWidget);
      // Its own store owes a clear by now too: that is no earlier sign-in's.
      await tester.tap(find.text('Retry'));
      await wait(tester);
      expect(said, findsOneWidget);
      check(rig.clientCookies).isEmpty();

      rig.storeStays = false;
      await tester.tap(find.text('Retry'));
      await wait(tester);
      check(opened).length.equals(1);
    });
  }
}
