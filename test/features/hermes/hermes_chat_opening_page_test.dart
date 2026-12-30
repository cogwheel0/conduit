import 'dart:async';
import 'dart:io';

import 'package:conduit/features/hermes/services/hermes_dashboard_sign_in.dart';
import 'package:conduit/features/hermes/services/hermes_sign_in_again.dart';
import 'package:conduit/features/hermes/widgets/hermes_chat_opening_page.dart';
import 'package:conduit/features/notifications/services/notification_tap_router.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/adaptive_toolbar_components.dart'
    show ConduitAdaptiveAppBarIconButton;
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_chat_opening.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:dio/dio.dart' show CancelToken;
import 'package:material_ui/material_ui.dart' show Scaffold;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../../support/attached_router.dart';

const _config = HermesConfig(
  enabled: true,
  connectionId: 'conn-home',
  baseUrl: 'http://100.64.0.7:9119',
  apiKey: 'test-key',
);

/// A gateway on the tailnet, asked as the app's client asks it: a request waits
/// ten seconds for Tailscale and is then refused.
final class _Gateway extends HermesApiService {
  _Gateway(this.tailnet) : super(config: _config);

  final TailscaleRouter tailnet;
  int reads = 0;

  /// While set, a read that reaches it fails so.
  Object? fails;

  /// While set, its answer waits.
  Completer<void>? holds;

  TailscaleRouteRefused? get _refusal {
    try {
      tailnet.findProxyForUri(Uri.parse(_config.baseUrl));
      return null;
    } on TailscaleRouteRefused catch (refused) {
      return refused;
    }
  }

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String sessionId, {
    CancelToken? cancelToken,
  }) async {
    reads++;
    if (_refusal?.pending ?? false) {
      await Future.any([
        Future<void>.delayed(kTailscaleNodeWait),
        tailnet.changes.firstWhere((_) => _refusal == null),
      ]);
    }
    if (_refusal case final refused?) throw refused;
    await holds?.future;
    if (fails case final error?) throw error;
    return const [
      {'role': 'user', 'content': 'When does the ferry leave?'},
      {'role': 'assistant', 'content': 'At noon.'},
    ];
  }
}

final class _Hermes extends HermesConfigController {
  @override
  HermesConfig build() => _config;
}

/// The list, once [held] lets it go.
final class _Sessions extends HermesSessionsController {
  _Sessions(this.held);

  final Completer<void>? held;

  @override
  Future<List<HermesSessionSummary>> build() async {
    await held?.future;
    return const [HermesSessionSummary(id: 's-1', title: 'Ferry times')];
  }
}

final class _SignIn extends HermesDashboardSignIn {
  @override
  Future<HermesDashboardSignInOutcome> signIn(HermesConfig config) async =>
      HermesDashboardSignInOutcome.signedIn;
}

/// The connection in use.
final class _InUse extends Notifier<String> {
  @override
  String build() => 'conn-home';

  void use(String id) => state = id;
}

final _inUse = NotifierProvider<_InUse, String>(_InUse.new);

/// Whether the gateway's client is there: not before its secrets are read.
final class _Ready extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool ready) => state = ready;
}

final _ready = NotifierProvider<_Ready, bool>(_Ready.new);

/// Whether the device is online.
final class _Online extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool online) => state = online;
}

final _online = NotifierProvider<_Online, bool>(_Online.new);

final _navigator = Provider<AppNotificationTapNavigator>(
  AppNotificationTapNavigator.new,
);

void main() {
  late TailscaleRouter tailnet;
  late _Gateway gateway;

  /// The one of the other connection, which knows none of these sessions.
  late _Gateway elsewhere;
  late ProviderContainer container;
  Completer<void>? list;

  setUp(() => list = null);

  void node(TailscaleConnectionState state) => tailnet.updateState(
    config: const TailscaleConfig(enabled: true),
    status: TailscaleStatus(
      state: state,
      proxyPort: state == TailscaleConnectionState.connected ? 41000 : 0,
      proxyUsername: 'conduit',
      proxyTailnetUsername: 'conduit-tailnet',
      proxyPassword: 'invented',
    ),
  );

  Future<void> app(
    WidgetTester tester, {
    TailscaleConnectionState state = TailscaleConnectionState.connected,
  }) async {
    tailnet = TailscaleRouter();
    node(state);
    gateway = _Gateway(tailnet);
    elsewhere = _Gateway(tailnet);
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        tailscaleRouterProvider.overrideWithValue(tailnet),
        isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
        hermesConfigProvider.overrideWith(_Hermes.new),
        hermesActiveConnectionIdProvider.overrideWith(
          (ref) => ref.watch(_inUse),
        ),
        hermesApiServiceProvider.overrideWith(
          (ref) => !ref.watch(_ready)
              ? null
              : ref.watch(_inUse) == 'conn-home'
              ? gateway
              : elsewhere,
        ),
        hermesSessionsProvider.overrideWith(() => _Sessions(list)),
        hermesDashboardSignInProvider.overrideWithValue(_SignIn()),
      ],
    );
    addTearDown(container.dispose);
    final router = GoRouter(
      navigatorKey: NavigationService.navigatorKey,
      initialLocation: Routes.profile,
      routes: [
        GoRoute(
          path: Routes.chat,
          // As the app's router has it.
          pageBuilder: (_, _) => NoTransitionPage(
            child: HermesChatOpeningOver(
              child: Consumer(
                builder: (_, ref, _) => Scaffold(
                  body: Center(
                    child: Text(
                      'chat ${ref.watch(activeConversationProvider)?.title}',
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        GoRoute(path: Routes.profile, builder: (_, _) => const Text('profile')),
      ],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: AdaptiveApp.router(
          routerConfig: router,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
        ),
      ),
    );
    await tester.pump();
  }

  /// A Hermes notification is tapped, and one frame drawn.
  Future<void> tap(WidgetTester tester) async {
    unawaited(
      container
          .read(_navigator)
          .openHermesSession(
            's-1',
            connectionId: 'conn-home',
            title: 'Ferry times',
          ),
    );
    await tester.pump();
    await tester.pump();
  }

  Future<void> seconds(WidgetTester tester, int count) async {
    for (var i = 0; i < count; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
  }

  String? open() => container.read(activeConversationProvider)?.id;
  final page = find.text('Connecting...');
  final tryAgain = find.text('Retry');

  testWidgets('a tapped notification shows the chat\'s page at once, and the '
      'chat opens by itself when Tailscale comes up after 25 seconds', (
    tester,
  ) async {
    await app(tester, state: TailscaleConnectionState.starting);
    await tap(tester);
    expect(page, findsOneWidget);
    expect(find.text('Ferry times'), findsOneWidget);

    await seconds(tester, 25);
    expect(page, findsOneWidget);
    expect(tryAgain, findsNothing);
    expect(open(), isNull);

    node(TailscaleConnectionState.connected);
    await seconds(tester, 5);
    expect(open(), 'local:hermes_s-1');
    expect(find.text('chat Ferry times'), findsOneWidget);
    expect(page, findsNothing);
  });

  testWidgets('Back leaves the page, and what comes in late opens nothing', (
    tester,
  ) async {
    await app(tester);
    gateway.holds = Completer<void>();
    await tap(tester);
    await seconds(tester, 1);
    expect(gateway.reads, 1);

    await tester.tap(find.byType(ConduitAdaptiveAppBarIconButton));
    await tester.pump();
    expect(container.read(hermesChatOpeningProvider), isNull);
    expect(page, findsNothing);

    gateway.holds!.complete();
    await seconds(tester, 5);
    expect(open(), isNull);
    expect(find.text('chat null'), findsOneWidget);
  });

  testWidgets('Back while it waits for Tailscale: it is not read again', (
    tester,
  ) async {
    await app(tester, state: TailscaleConnectionState.starting);
    await tap(tester);
    await seconds(tester, 15);
    final before = gateway.reads;
    await tester.tap(find.byType(ConduitAdaptiveAppBarIconButton));
    node(TailscaleConnectionState.connected);
    await seconds(tester, 5);
    expect(gateway.reads, before);
    expect(open(), isNull);
  });

  testWidgets('gone to another page meanwhile, the chat does not come over '
      'it', (tester) async {
    await app(tester);
    gateway.holds = Completer<void>();
    await tap(tester);
    NavigationService.router.go(Routes.profile);
    await seconds(tester, 1);
    gateway.holds!.complete();
    await seconds(tester, 5);
    expect(find.text('profile'), findsOneWidget);
    expect(open(), isNull);
    expect(container.read(hermesChatOpeningProvider), isNull);
  });

  testWidgets('another chat chosen meanwhile stays', (tester) async {
    await app(tester);
    gateway.holds = Completer<void>();
    await tap(tester);
    final now = DateTime(2026);
    container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: 'other',
            title: 'Oil',
            createdAt: now,
            updatedAt: now,
          ),
        );
    await tester.pump();
    expect(page, findsNothing);
    gateway.holds!.complete();
    await seconds(tester, 5);
    expect(open(), 'other');
  });

  testWidgets('a gateway that is down says so with Retry, which opens it', (
    tester,
  ) async {
    await app(tester);
    gateway.fails = const SocketException('Connection refused');
    await tap(tester);
    await seconds(tester, 5);
    expect(page, findsNothing);
    expect(
      find.textContaining('Could not load this conversation'),
      findsOneWidget,
    );

    gateway.fails = null;
    await tester.tap(tryAgain);
    await seconds(tester, 2);
    expect(open(), 'local:hermes_s-1');
  });

  for (final (where, what) in [
    ('Settings opened over it', 'page'),
    ('another connection in use', 'connection'),
  ]) {
    testWidgets('a page that waits for Retry is over with $where, for good', (
      tester,
    ) async {
      await app(tester);
      gateway.fails = const SocketException('Connection refused');
      // From the list: that names no connection.
      unawaited(
        openHermesSessionOnItsPage(
          tester.element(find.text('profile')),
          const HermesSessionSummary(id: 's-1', title: 'Ferry times'),
        ),
      );
      await tester.pump();
      await seconds(tester, 1);
      expect(tryAgain, findsOneWidget);
      final before = gateway.reads;

      gateway.fails = null;
      if (what == 'page') {
        unawaited(NavigationService.router.push(Routes.profile));
        await tester.pump();
        await seconds(tester, 1);
        expect(find.text('profile'), findsOneWidget);
      } else {
        container.read(_inUse.notifier).use('conn-work');
        await seconds(tester, 1);
      }
      // What would have it read again.
      container.read(_online.notifier).set(false);
      await tester.pump();
      container.read(_online.notifier).set(true);
      await seconds(tester, 1);
      if (what == 'page') {
        expect(find.text('profile'), findsOneWidget);
        NavigationService.router.pop();
      } else {
        container.read(_inUse.notifier).use('conn-home');
      }
      await seconds(tester, 5);
      expect(find.text('chat null'), findsOneWidget);
      expect(tryAgain, findsNothing);
      expect(gateway.reads, before);
      expect(elsewhere.reads, 0);
      expect(open(), isNull);
    });
  }

  testWidgets('its sign-in ended: signed in again, it opens by itself', (
    tester,
  ) async {
    await app(tester);
    gateway.fails = const SocketException('Connection refused');
    await tap(tester);
    await seconds(tester, 1);
    expect(tryAgain, findsOneWidget);

    gateway.fails = null;
    final dashboard = HermesDesktopApiService(
      config: const HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
      ),
    );
    addTearDown(dashboard.close);
    expect(await signInToHermesAgain(container, dashboard), isTrue);
    await seconds(tester, 2);
    expect(open(), 'local:hermes_s-1');
  });

  testWidgets('Tailscale that stops starting because it needs its sign-in ends '
      'the wait with Retry', (tester) async {
    await app(tester, state: TailscaleConnectionState.starting);
    await tap(tester);
    await seconds(tester, 15);
    node(TailscaleConnectionState.needsLogin);
    await seconds(tester, 5);
    expect(page, findsNothing);
    expect(tryAgain, findsOneWidget);
  });

  testWidgets('a gateway refused as if Tailscale were starting, though it is '
      'up, is not asked again and again', (tester) async {
    await app(tester);
    gateway.fails = const TailscaleRouteRefused(
      TailscaleRefusalReason.starting,
    );
    await tap(tester);
    await seconds(tester, 5);
    expect(gateway.reads, 1);
    expect(tryAgain, findsOneWidget);

    gateway.fails = null;
    await tester.tap(tryAgain);
    await seconds(tester, 5);
    expect(open(), 'local:hermes_s-1');
  });

  testWidgets('the chat already open is only brought to the front', (
    tester,
  ) async {
    await app(tester);
    await tap(tester);
    await seconds(tester, 5);
    expect(open(), 'local:hermes_s-1');
    NavigationService.router.go(Routes.profile);
    await seconds(tester, 1);

    node(TailscaleConnectionState.starting);
    await tap(tester);
    expect(find.text('chat Ferry times'), findsOneWidget);
    expect(page, findsNothing);
    await seconds(tester, 15);
    expect(open(), 'local:hermes_s-1');
  });

  testWidgets('a connection switched to meanwhile: the page goes, and nothing '
      'is read there', (tester) async {
    list = Completer<void>();
    await app(tester);
    await tap(tester);
    expect(page, findsOneWidget);

    container.read(_inUse.notifier).use('conn-work');
    list!.complete();
    await seconds(tester, 5);
    expect(page, findsNothing);
    expect(gateway.reads, 0);
    expect(elsewhere.reads, 0);
    expect(open(), isNull);
  });

  testWidgets('a gateway whose client is not there in time says so, and opens '
      'the chat once it is', (tester) async {
    await app(tester);
    container.read(_ready.notifier).set(false);
    await tap(tester);
    await seconds(tester, 3);
    expect(page, findsOneWidget);
    await seconds(tester, 4);
    expect(tryAgain, findsOneWidget);

    container.read(_ready.notifier).set(true);
    await seconds(tester, 5);
    expect(open(), 'local:hermes_s-1');
  });
}
