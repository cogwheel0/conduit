import 'package:conduit/core/router/app_router.dart'
    show NavigationLoggingObserver;
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/auth/services/proxy_sign_in_again.dart';
import 'package:conduit/features/auth/views/proxy_auth_page.dart';
import 'package:conduit/features/chat/widgets/live_connection_button.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/native_chat_page.dart'
    show nativeChatPageChosenProvider;
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/themed_sheets.dart';
import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart' show OutboxKind;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/socket_health.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_route_resolver.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../views/support/adaptive_auth_harness.dart';
import '../../../support/attached_router.dart';

const _server = ServerConfig(
  id: 'server-1',
  name: 'Open WebUI',
  url: 'https://open-webui.example',
  customHeaders: {'Cookie': 'proxy_session=expired'},
);
const _other = ServerConfig(
  id: 'server-2',
  name: 'Other',
  url: 'https://other.example',
);

const _notice = 'Your proxy sign-in has ended.';
const _action = 'Sign In to Proxy Again';

final class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const [];

  void show(String id, {bool failed = false, String? transport}) => state = [
    ChatMessage(
      id: id,
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      error: failed ? const ChatMessageError(content: 'Refused') : null,
      metadata: transport == null ? null : {'transport': transport},
    ),
  ];
}

final class _Disconnected extends Fake implements SocketService {
  @override
  SocketHealth get currentHealth => const SocketHealth(
    latencyMs: -1,
    isConnected: false,
    transport: 'websocket',
    reconnectCount: 2,
  );
}

final class _ActiveId extends Notifier<ServerConfig> {
  @override
  ServerConfig build() => _server;

  void use(ServerConfig server) => state = server;
}

/// Which account the proxy asks, as the core would find out.
final class _Asked extends Notifier<String?> {
  @override
  String? build() => null;

  void say(String? account) => state = account;
}

final _asked = NotifierProvider<_Asked, String?>(_Asked.new);

final _active = NotifierProvider<_ActiveId, ServerConfig>(_ActiveId.new);

void main() {
  /// Where the router sends who opens the proxy's page, if elsewhere.
  String? instead;
  setUp(() => instead = null);

  Future<ProviderContainer> openChat(
    WidgetTester tester, {
    String initialLocation = '/',
    AppDatabase? database,
  }) async {
    final router = GoRouter(
      navigatorKey: NavigationService.navigatorKey,
      observers: [NavigationLoggingObserver()],
      initialLocation: initialLocation,
      redirect: (_, state) =>
          state.matchedLocation == Routes.proxyAuth ? instead : null,
      routes: [
        GoRoute(
          path: Routes.connectionIssue,
          builder: (_, _) => const Scaffold(body: Text('Issue')),
        ),
        // In a navigator of its own, as the app's chat is.
        ShellRoute(
          builder: (_, _, child) => child,
          routes: [
            GoRoute(
              path: '/',
              builder: (_, _) => const Scaffold(
                body: Column(children: [Text('Chat'), LiveConnectionButton()]),
              ),
            ),
          ],
        ),
        GoRoute(
          path: Routes.splash,
          builder: (_, _) => const Scaffold(body: Text('Starting')),
        ),
        GoRoute(
          path: Routes.proxyAuth,
          name: RouteNames.proxyAuth,
          builder: (_, state) => Scaffold(
            body: ProxyPageStandIn(config: state.extra! as ProxyAuthConfig),
          ),
        ),
      ],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeServerProvider.overrideWith((ref) async => ref.watch(_active)),
          socketServiceProvider.overrideWithValue(_Disconnected()),
          chatMessagesProvider.overrideWith(_Messages.new),
          proxySignInNeededProvider.overrideWithBuild((ref, _) {
            final asked = ref.watch(_asked);
            return asked == ref.watch(_active).id ? asked : null;
          }),
          appDatabaseProvider.overrideWithValue(database),
        ],
        child: AdaptiveApp.router(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: router,
        ),
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(Scaffold)),
      listen: false,
    );
    container.read(apiAuthTokenMirrorProvider.notifier).set('kept-token', account: _server.id);
    container.listen(activeServerProvider, (_, _) {});
    container.listen(proxySignInNoticeProvider, (_, _) {});
    await tester.pumpAndSettle();
    return container;
  }

  Future<void> answered(
    WidgetTester tester,
    ProviderContainer container, {
    required bool byProxy,
  }) async {
    container.read(_asked.notifier).say(byProxy ? _server.id : null);
    await tester.pumpAndSettle();
  }

  Future<void> noticeGoes(WidgetTester tester) async {
    expect(find.text(_notice), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.text(_notice), findsNothing);
  }

  final phones = TargetPlatformVariant({
    TargetPlatform.android,
    TargetPlatform.iOS,
  });

  testWidgets('a proxy put in front of the server later has no sign-in that '
      'ended', (tester) async {
    final container = await openChat(tester);
    container.read(_active.notifier).use(_other);
    await tester.pumpAndSettle();
    container.read(_asked.notifier).say(_other.id);
    await tester.pumpAndSettle();
    expect(find.text(_notice), findsNothing);
    expect(
      find.text('This server requires proxy authentication'),
      findsOneWidget,
    );
    await tester.tap(find.text('Authenticate'));
    await tester.pumpAndSettle();
    expect(find.byType(ProxyPageStandIn), findsOneWidget);
  });

  testWidgets('the notice comes once each time the proxy begins to ask', (
    tester,
  ) async {
    final container = await openChat(tester);
    expect(find.text(_notice), findsNothing);

    await answered(tester, container, byProxy: true);
    expect(find.text('Chat'), findsOneWidget);
    await noticeGoes(tester);
    await answered(tester, container, byProxy: true);
    expect(find.text(_notice), findsNothing);

    await answered(tester, container, byProxy: false);
    await answered(tester, container, byProxy: true);
    await noticeGoes(tester);
  }, variant: phones);

  testWidgets('an answer that fails meanwhile brings the notice back', (
    tester,
  ) async {
    final container = await openChat(tester);
    final messages = container.read(chatMessagesProvider.notifier) as _Messages;
    messages.show('before');
    messages.show('before', failed: true);
    await tester.pumpAndSettle();
    expect(find.text(_notice), findsNothing);

    await answered(tester, container, byProxy: true);
    await noticeGoes(tester);

    messages.show('sent');
    await tester.pumpAndSettle();
    expect(find.text(_notice), findsNothing);
    messages.show('sent', failed: true);
    await tester.pumpAndSettle();
    await noticeGoes(tester);

    // Another chat, opened at an answer that failed long ago.
    messages.show('earlier', failed: true);
    await tester.pumpAndSettle();
    expect(find.text(_notice), findsNothing);

    // No proxy stands in front of a Direct connection's answer.
    messages.show('direct', transport: kDirectTransport);
    messages.show('direct', transport: kDirectTransport, failed: true);
    await tester.pumpAndSettle();
    expect(find.text(_notice), findsNothing);
  });

  testWidgets('a message sent meanwhile brings the notice back, though it '
      'only waits', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    Future<int> send(String id) async => (await tester.runAsync(
      () => db.outboxDao.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'local:$id',
        payload: {'assistantMessageId': id, 'model': 'm', 'toolIds': []},
      ),
    ))!;
    Future<void> seen() async {
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    // On its way as the proxy is first noticed, and back in the queue after.
    final before = await send('before');
    Future<int?> claim() async => (await tester.runAsync(
      () => db.outboxDao.claimNextRunnable(nowEpochSeconds: 1, busyChatIds: {}),
    ))?.seq;
    Future<void> turnedAway(int seq) => tester.runAsync(
      () => db.outboxDao.markFailedRetryable(
        seq,
        error: 'refused',
        nextAttemptAt: 0,
      ),
    );
    expect(await claim(), before);
    final container = await openChat(tester, database: db);
    await answered(tester, container, byProxy: true);
    await seen();
    await noticeGoes(tester);
    await turnedAway(before);
    await seen();
    expect(find.text(_notice), findsNothing);

    final sent = await send('sent');
    await seen();
    await noticeGoes(tester);

    // Tried again by itself, it is the same message.
    await tester.runAsync(() => db.outboxDao.markDone(before));
    expect(await claim(), sent);
    await seen();
    await turnedAway(sent);
    await seen();
    expect(find.text(_notice), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await seen();
  });

  testWidgets("the notice opens the proxy's page over the chat, and leaving it "
      'comes back there', (tester) async {
    final container = await openChat(tester);
    await answered(tester, container, byProxy: true);

    await tester.tap(find.text(_action));
    await tester.pumpAndSettle();
    expect(find.text('Proxy page'), findsOneWidget);
    // The router lets a signed-in user onto that page while this is set.
    expect(container.read(proxySignInForRouteEditingProvider), isTrue);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.text('Chat'), findsOneWidget);
    expect(find.text('Proxy authentication failed'), findsNothing);
    expect(container.read(proxySignInForRouteEditingProvider), isFalse);
    expect(container.read(proxySignInNeededProvider), _server.id);
  }, variant: phones);

  testWidgets('a renewal that fails says so over the chat', (tester) async {
    final container = await openChat(tester);
    await answered(tester, container, byProxy: true);
    await tester.tap(find.text(_action));
    await tester.pumpAndSettle();
    // Nothing is stored here to renew.
    await tester.tap(find.text('Sign in'));
    await tester.pumpAndSettle();

    expect(find.text('Chat'), findsOneWidget);
    expect(
      find.text("Couldn't connect. Double-check the address and try again."),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets("with the proxy's page open there is no notice, and no second "
      'page', (tester) async {
    final container = await openChat(tester);
    await answered(tester, container, byProxy: true);
    expect(find.text(_notice), findsOneWidget);

    // Not from the notice, which would go by its own button.
    final navigator = NavigationService.context!;
    signInToProxyAgain(navigator);
    signInToProxyAgain(navigator);
    await tester.pumpAndSettle();
    expect(find.text(_notice), findsNothing);
    signInToProxyAgain(navigator);
    final messages = container.read(chatMessagesProvider.notifier) as _Messages;
    messages.show('sent');
    await tester.pump();
    messages.show('sent', failed: true);
    await tester.pumpAndSettle();
    expect(find.text(_notice), findsNothing);
    expect(find.byType(ProxyPageStandIn, skipOffstage: false), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Chat'), findsOneWidget);
    signInToProxyAgain(navigator);
    await tester.pumpAndSettle();
    expect(find.text('Proxy page'), findsOneWidget);
  }, variant: phones);

  testWidgets('asked for while a proxy page is open, the notice comes as that '
      'page is left', (tester) async {
    final container = await openChat(tester);
    openProxyRenewal(
      NavigationService.context!,
      _server,
      onFinished: (_, _) {},
    );
    await tester.pumpAndSettle();
    await answered(tester, container, byProxy: true);
    expect(find.text(_notice), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Chat'), findsOneWidget);
    expect(find.text(_notice), findsOneWidget);
    await noticeGoes(tester);
  }, variant: phones);

  testWidgets("a proxy page the router sends elsewhere can be opened again", (
    tester,
  ) async {
    final container = await openChat(tester);
    instead = Routes.connectionIssue;
    final answers = <ProxyAuthResult?>[];
    void open() => openProxyRenewal(
      NavigationService.context!,
      _server,
      onFinished: (result, _) => answers.add(result),
    );
    open();
    await tester.pumpAndSettle();
    expect(find.text('Issue'), findsOneWidget);
    expect(answers, [null]);
    expect(container.read(proxySignInForRouteEditingProvider), isFalse);

    instead = null;
    open();
    await tester.pumpAndSettle();
    expect(find.text('Proxy page'), findsOneWidget);
    expect(container.read(proxySignInForRouteEditingProvider), isTrue);
    await tester.tap(find.text('Sign in'));
    await tester.pumpAndSettle();
    expect(answers, hasLength(2));
    expect(answers.last?.success, isTrue);
    expect(container.read(proxySignInForRouteEditingProvider), isFalse);
  }, variant: phones);

  testWidgets('a proxy page that is left before it is built can be opened '
      'again', (tester) async {
    final container = await openChat(tester);
    final answers = <ProxyAuthResult?>[];
    final router = GoRouter.of(NavigationService.context!);
    void open() => openProxyRenewal(
      NavigationService.context!,
      _server,
      onFinished: (result, _) => answers.add(result),
    );
    open();
    expect(router.state.matchedLocation, Routes.proxyAuth);
    router.go(Routes.connectionIssue);
    await tester.pumpAndSettle();
    expect(find.text('Issue'), findsOneWidget);
    expect(answers, [null]);
    expect(container.read(proxySignInForRouteEditingProvider), isFalse);
    open();
    await tester.pumpAndSettle();
    expect(find.text('Proxy page'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(answers, [null, null]);
  }, variant: phones);

  testWidgets("asked for while a sheet of the chat's is open, the notice comes "
      'once that is closed', (tester) async {
    final container = await openChat(tester);
    ThemedSheets.showCustom<void>(
      context: tester.element(find.text('Chat')),
      builder: (_) => const Text('Models'),
    ).ignore();
    await tester.pumpAndSettle();
    final sheet = tester.element(find.text('Models'));
    // Not where dialogs open.
    expect(
      Navigator.of(sheet),
      isNot(NavigationService.navigator),
    );
    await answered(tester, container, byProxy: true);
    expect(find.text('Models'), findsOneWidget);
    expect(find.text(_notice), findsNothing);
    Navigator.of(sheet).pop();
    await tester.pumpAndSettle();
    await noticeGoes(tester);
  }, variant: phones);

  testWidgets('asked for while a dialog is open, the notice comes once that '
      'is closed', (tester) async {
    final container = await openChat(tester);
    final navigator = NavigationService.navigator!;
    showDialog<void>(
      context: navigator.context,
      builder: (_) => const AlertDialog(title: Text('Question')),
    ).ignore();
    await tester.pumpAndSettle();
    await answered(tester, container, byProxy: true);
    expect(find.text('Question'), findsOneWidget);
    expect(find.text(_notice), findsNothing);
    navigator.pop();
    await tester.pumpAndSettle();
    await noticeGoes(tester);
  }, variant: phones);

  testWidgets('signed in there after another account was taken into use, '
      'nothing is renewed', (tester) async {
    final container = await openChat(tester);
    await answered(tester, container, byProxy: true);
    signInToProxyAgain(NavigationService.context!);
    await tester.pumpAndSettle();
    container.read(_active.notifier).use(_other);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sign in'));
    await tester.pumpAndSettle();
    // Begun, it would fail here and say so.
    expect(
      find.text("Couldn't connect. Double-check the address and try again."),
      findsNothing,
    );
  });

  // The host's own guard speaks of the session its window was opened for,
  // which a renewal can have replaced itself: a failure after that is said.
  for (final other in [false, true]) {
    test('a renewal that fails says so '
        '${other ? 'nowhere once another account is in use' : 'though the '
            'session is another by now'}', () async {
      final container = ProviderContainer(
        overrides: [
          activeServerProvider.overrideWith(
            (ref) async => other ? _other : _server,
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(activeServerProvider.future);
      var asked = 0;
      final failure = await renewProxySignIn(
        container,
        _server,
        const ProxyAuthResult.success(cookies: {'proxy_session': 'signed'}),
        AppLocalizationsEn(),
        inUse: () => asked++ == 0,
      );
      expect(failure, other ? isNull : isNotNull);
    });
  }

  test('said in Flutter only where its chat page is the one shown', () {
    for (final native in [false, true]) {
      final container = ProviderContainer(
        overrides: [
          nativeChatPageChosenProvider.overrideWithValue(native),
          proxySignInShownInPlaceProvider.overrideWith(
            proxySignInShownByFlutter,
          ),
        ],
      );
      addTearDown(container.dispose);
      expect(container.read(proxySignInShownInPlaceProvider), !native);
    }
  });

  testWidgets('the notice goes once the proxy lets the app through', (
    tester,
  ) async {
    final container = await openChat(tester);
    await answered(tester, container, byProxy: true);
    expect(find.text(_notice), findsOneWidget);
    await answered(tester, container, byProxy: false);
    expect(find.text(_notice), findsNothing);

    // Or once another account is in use.
    await answered(tester, container, byProxy: true);
    expect(find.text(_notice), findsOneWidget);
    container.read(_active.notifier).use(_other);
    await tester.pumpAndSettle();
    expect(find.text(_notice), findsNothing);
  }, variant: phones);

  for (final (how, open) in <(String, void Function(BuildContext))>[
    ('through the router', (context) => context.push(Routes.splash)),
    ('to another place', (context) => context.go(Routes.splash)),
    (
      'on the navigator itself',
      (context) => NavigationService.navigator!.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Add Account')),
        ),
      ),
    ),
  ]) {
    testWidgets('the notice goes with the page it was over, left $how', (
      tester,
    ) async {
      final container = await openChat(tester);
      await answered(tester, container, byProxy: true);
      expect(find.text(_notice), findsOneWidget);
      open(tester.element(find.text('Chat')));
      await tester.pumpAndSettle();
      expect(find.text('Chat'), findsNothing);
      expect(find.text(_notice), findsNothing);
    }, variant: phones);
  }

  testWidgets('as the app starts, the notice waits for the first page', (
    tester,
  ) async {
    final container = await openChat(tester, initialLocation: Routes.splash);
    await answered(tester, container, byProxy: true);
    expect(find.text(_notice), findsNothing);
    NavigationService.router.go('/');
    await tester.pumpAndSettle();
    expect(find.text('Chat'), findsOneWidget);
    await noticeGoes(tester);
  }, variant: phones);

  testWidgets('the live updates details offer it while the proxy asks', (
    tester,
  ) async {
    final container = await openChat(tester);
    await tester.tap(find.byType(LiveConnectionButton));
    await tester.pumpAndSettle();
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text(_action), findsNothing);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    await answered(tester, container, byProxy: true);
    await noticeGoes(tester);
    await tester.tap(find.byType(LiveConnectionButton));
    await tester.pumpAndSettle();
    expect(find.text('Retry'), findsOneWidget);
    await tester.tap(find.text(_action));
    await tester.pumpAndSettle();
    expect(find.text('Proxy page'), findsOneWidget);
  }, variant: phones);

  testWidgets("iOS 26's own details sheet offers it above Retry", (
    tester,
  ) async {
    const channel = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentResultSheet',
      NativeSheetHostApi.pigeonChannelCodec,
    );
    final container = await openChat(tester);
    await answered(tester, container, byProxy: true);
    await noticeGoes(tester);
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    addTearDown(() {
      PlatformUiCapabilities.resetDebugOverrides();
      NativeSheetBridge.instance.debugIsIOSOverride = null;
      tester.binding.defaultBinaryMessenger
          .setMockDecodedMessageHandler<Object?>(channel, null);
    });
    final offered = <String?>[];
    tester.binding.defaultBinaryMessenger.setMockDecodedMessageHandler<Object?>(
      channel,
      (message) async {
        final request =
            (message! as List<Object?>).single!
                as PlatformNativeSheetResultRequest;
        offered.addAll([
          for (final item in request.root.sections.last.items) item.title,
        ]);
        PlatformUiCapabilities.debugNativeIOS26Override = false;
        return [
          PlatformNativeSheetActionResult(
            actionId: request.root.sections.last.items.first.actionId!,
            values: {},
          ),
        ];
      },
    );
    await tester.tap(find.byType(LiveConnectionButton));
    await tester.pumpAndSettle();

    expect(offered, [_action, 'Retry']);
    expect(find.text('Proxy page'), findsOneWidget);
  });
}
