import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit/features/auth/views/connection_issue_page.dart';
import 'package:conduit/features/auth/views/proxy_auth_page.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_route_resolver.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show kTailscaleNotConnectedMessage;
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';

import 'support/adaptive_auth_harness.dart';
import 'support/in_memory_http.dart';

/// A session kept for a server set to Always, whose Retry Tailscale refused.
final class _Refused extends AuthStateManager {
  @override
  Future<AuthState> build() async => const AuthState(
    status: AuthStatus.error,
    token: 'kept-token',
    error: kTailscaleNotConnectedMessage,
  );
}

void main() {
  testWidgets('a kept session refused for a server set to Always says why', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authStateManagerProvider.overrideWith(_Refused.new),
          connectivityStatusProvider.overrideWithValue(
            ConnectivityStatus.online,
          ),
          activeServerProvider.overrideWith((ref) async => null),
        ],
        child: const MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ConnectionIssuePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(
        "This server is set to always use Tailscale, and Tailscale isn't "
        'connected.',
      ),
      findsOneWidget,
    );
  });

  // The app's router refreshes on any change it follows, and a refresh
  // leaves an awaited push unanswered: the page then never heard back.
  testWidgets('Sign In to Proxy Again left after a router refresh says the '
      'proxy sign-in did not finish', (tester) async {
    debugIsWebViewSupportedOverride = true;
    addTearDown(() => debugIsWebViewSupportedOverride = null);
    const server = ServerConfig(
      id: 'server-1',
      name: 'Open WebUI',
      url: 'https://open-webui.example',
      customHeaders: {'Cookie': 'proxy_session=expired'},
    );
    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (_, _) => const ConnectionIssuePage()),
        GoRoute(
          path: Routes.proxyAuth,
          name: RouteNames.proxyAuth,
          builder: (_, state) => ProxyPageStandIn(
            config: state.extra is ProxyAuthConfig
                ? state.extra as ProxyAuthConfig
                : null,
          ),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authStateManagerProvider.overrideWith(_ProxyExpired.new),
          connectivityStatusProvider.overrideWithValue(
            ConnectivityStatus.online,
          ),
          activeServerProvider.overrideWith((ref) async => server),
        ],
        child: AdaptiveApp.router(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Sign In to Proxy Again'));
    await tester.pumpAndSettle();
    expect(find.text('Proxy page'), findsOneWidget);
    // The page keeps the session if this account signed in there last.
    expect(
      tester
          .widget<ProxyPageStandIn>(find.byType(ProxyPageStandIn))
          .config!
          .serverConfig
          .id,
      server.id,
    );
    router.refresh();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.text('Proxy authentication failed'), findsOneWidget);
  });

  // Signed in at the proxy, the page renews; then it goes. What a renewal
  // keeps and puts back in every other order is the core's to test
  // (`proxy_renewal_test.dart`); here it is when the page goes.
  for (final (moment, fails, cookie) in [
    ('before anything is saved, stops it', false, 'expired'),
    ('before anything is saved, and the server refuses', true, 'expired'),
    ('once the new proxy session is saved, lets it finish', false, 'signed'),
    ('once the new proxy session is saved, and it fails', true, 'expired'),
  ]) {
    testWidgets('closing the page during a renewal $moment: the '
        '${cookie == 'signed' ? 'new' : 'earlier'} proxy session is on the '
        'account', (tester) async {
      final early = moment.startsWith('before');
      final http = _Asked();
      final previous = HttpOverrides.current;
      HttpOverrides.global = http;
      addTearDown(() => HttpOverrides.global = previous);
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      addTearDown(OpenWebUiServerVersions.debugReset);
      const server = ServerConfig(
        id: 'server-1',
        name: 'Open WebUI',
        url: 'https://open-webui.example',
        customHeaders: {'Cookie': 'proxy_session=expired'},
      );
      late OptimizedStorageService storage;
      final workers = WorkerManager(maxConcurrentTasks: 1);
      addTearDown(workers.dispose);
      // Hive's own futures end on the root zone.
      await tester.runAsync(() async {
        Future<Box<dynamic>> box(String name) async {
          final box = await Hive.openBox<dynamic>(name, bytes: Uint8List(0));
          addTearDown(box.close);
          return box;
        }

        storage = OptimizedStorageService(
          database: () => null,
          secureStorage: InMemorySecureKeyValueStore(),
          boxes: HiveBoxes(
            preferences: await box('renewal-preferences'),
            caches: await box('renewal-caches'),
            attachmentQueue: await box('renewal-queue'),
            metadata: await box('renewal-metadata'),
          ),
          workerManager: workers,
        );
        await storage.saveServerConfigs([server]);
        await storage.setActiveServerId(server.id);
      });
      final auth = _Renewing();
      final routes = _Routes();
      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const ConnectionIssuePage()),
          GoRoute(
            path: Routes.proxyAuth,
            name: RouteNames.proxyAuth,
            builder: (_, state) =>
                ProxyPageStandIn(config: state.extra! as ProxyAuthConfig),
          ),
          GoRoute(path: '/chat', builder: (_, _) => const Text('Chat')),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authStateManagerProvider.overrideWith(() => auth),
            optimizedStorageServiceProvider.overrideWithValue(storage),
            workerManagerProvider.overrideWithValue(workers),
            connectivityStatusProvider.overrideWithValue(
              ConnectivityStatus.online,
            ),
            activeServerProvider.overrideWith(
              (ref) async => (await storage.getServerConfigsStrict()).single,
            ),
            openWebUiRouteResolverProvider.overrideWith(() => routes),
          ],
          child: AdaptiveApp.router(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            routerConfig: router,
          ),
        ),
      );
      Future<void> settle() async {
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(() async {});
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      Future<String?> saved() async =>
          (await tester.runAsync(storage.getServerConfigsStrict))!
              .single
              .customHeaders['Cookie'];

      debugIsWebViewSupportedOverride = true;
      addTearDown(() => debugIsWebViewSupportedOverride = null);
      final mark = Directory.systemTemp.createTempSync('proxy-again');
      SignInStoreMark.debugDirectory = mark;
      addTearDown(() async {
        await resetWebViewCookieHelperForTesting();
        SignInStoreMark.debugDirectory = null;
        mark.deleteSync(recursive: true);
      });
      await settle();
      await tester.tap(find.text('Sign In to Proxy Again'));
      await settle();
      WebViewCookieHelper.claimSignInStore();
      // The window signed in to Open WebUI too: that session is adopted
      // once its cookies are saved.
      tester
          .widget<ProxyPageStandIn>(find.byType(ProxyPageStandIn))
          .config!
          .onFinished!(
        const ProxyAuthResult.success(
          cookies: {'proxy_session': 'signed'},
          jwtToken: 'window-token',
        ),
      );
      router.pop();
      await settle();
      expect(http.cookies, ['proxy_session=signed']);
      expect(await saved(), 'proxy_session=expired');
      if (!early) {
        http.answers.complete(HttpStatus.ok);
        await settle();
        expect(auth.adopting.isCompleted, isTrue);
        expect(await saved(), 'proxy_session=signed');
      }

      final app = ProviderScope.containerOf(
        tester.element(find.byType(ConnectionIssuePage)),
        listen: false,
      );
      router.go('/chat');
      await settle();
      expect(find.byType(ConnectionIssuePage), findsNothing);
      if (early) {
        http.answers.complete(fails ? HttpStatus.badGateway : HttpStatus.ok);
      } else if (fails) {
        auth.adopted.completeError(StateError('not kept'));
      } else {
        auth.adopted.complete(true);
      }
      await settle();

      expect(tester.takeException(), isNull);
      expect(await saved(), 'proxy_session=$cookie');
      // Only a renewal that worked says whose session the web views hold.
      final note = File('${mark.path}/sign_in_store_in_use');
      expect(
        note.existsSync() ? note.readAsStringSync() : null,
        cookie == 'signed' ? 'account:${server.id}' : null,
      );
      // The app goes on with what the account has.
      final active = app.listen(activeServerProvider, (_, _) {});
      await settle();
      expect(
        active.read().value?.customHeaders['Cookie'],
        'proxy_session=$cookie',
      );
      active.close();
      expect(routes.renewed, cookie == 'signed' ? 1 : 0);
      expect(auth.adopting.isCompleted, !early);
      expect(find.text('Chat'), findsOneWidget);
      expect(find.text('Could not connect. Please try again.'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await settle();
    });
  }
}

/// A kept session whose proxy cookie the proxy no longer takes.
final class _ProxyExpired extends AuthStateManager {
  @override
  Future<AuthState> build() async => const AuthState(
    status: AuthStatus.error,
    token: 'kept-token',
    error: 'proxy session expired',
  );
}

/// The server, asked who the window's session is; it answers once told.
final class _Asked extends InMemoryHttp {
  final cookies = <String?>[];
  final answers = Completer<int>();

  @override
  Future<InMemoryAnswer> answer(Uri url, HttpHeaders headers) async {
    cookies.add(headers.value(HttpHeaders.cookieHeader));
    return (
      status: await answers.future,
      type: 'application/json',
      body: '{"id":"user-a","name":"a","email":"a@example.test","role":"user"}',
    );
  }
}

/// A kept session behind an expired proxy session, whose adoption of the
/// window's own waits for [adopted].
final class _Renewing extends AuthStateManager {
  final adopting = Completer<void>();
  final adopted = Completer<bool>();

  @override
  Future<AuthState> build() async => const AuthState(
    status: AuthStatus.error,
    token: 'kept-token',
    user: User(
      id: 'user-a',
      username: 'a',
      email: 'a@example.test',
      role: 'user',
    ),
    error: 'proxy session expired',
  );

  @override
  Future<bool> commitPrevalidatedProxySession({
    required ServerConfig serverConfig,
    required String token,
    required User user,
    bool Function()? canCommit,
    bool Function()? mayBegin,
    int? configRevision,
  }) {
    adopting.complete();
    return adopted.future;
  }
}

/// Counts the renewals whose earlier refusals the app was told to forget.
final class _Routes extends OpenWebUiRouteResolver {
  int renewed = 0;

  @override
  void proxySessionRenewed(String? endpointId) {
    renewed++;
    super.proxySessionRenewed(endpointId);
  }
}
